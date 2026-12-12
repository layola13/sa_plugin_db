"""Normal acknowledged WAL -> first native snapshot -> separate fresh restore.

Use only a local pinned release library and disposable synthetic tables.
No direct edits to database artifacts, unfinished transactions, live copying,
managed plugin load, external input data or claim about interrupted recovery.
"""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import shutil
from struct import unpack
import sys
import tempfile

from check_column_order_receipts import BASE, CANDIDATE
from check_closed_order_pair import PACKAGES, same_copies
from check_closed_order_snapshot import closed, exact_rows, manifest, package_digest, sha
from check_cross_process_order_snapshots import Native
from check_mixed_order_recovery import MANIFEST, WAL, child, expected, reference
from check_writer_recovery import COUNT, TABLE, run
from owned_project_state import snapshot


def closed_package(root, epoch):
    meta = manifest(root, epoch)
    data = json.loads(meta.read_bytes())
    assert not data.get("dicts") and not data.get("blobs")
    index, = data["indexes"]
    assert index["kind"] == "u64" and index["unique"] and index["column_index"] == 0
    schema = TABLE + ".sadb-schema"
    assert sha(root / schema) == data["schema_hash"]
    files = {TABLE + ".meta": meta, schema: root / schema}
    for part in [index, *(f for seg in data["segments"] for f in seg["files"])]:
        entry = root / part["path"]
        assert entry.parent == root and entry.name not in files
        assert sha(entry) == part["sha256"] and entry.stat().st_size == part["bytes"]
        files[entry.name] = entry
    package = root / PACKAGES / TABLE / str(epoch)
    same_copies(files, package)
    return package


def samples(lib, root, pairs):
    state, actual = dict(pairs), {}
    db = Native(lib, root)
    with db.reader() as handle:
        for key in (5001, 6001, 6105, 6205, 17001):
            hit, slot = C.c_uint64(2), C.c_uint64()
            assert db.find(handle, 0, key, C.byref(hit), C.byref(slot)) == 0
            assert hit.value == int(key in state)
            amount = None
            if hit.value:
                row = C.create_string_buffer(16)
                assert db.get(handle, slot.value, row, len(row)) == 0
                observed, amount = unpack("<Qq", row.raw)
                assert observed == key and amount == state[key]
            actual[str(key)] = amount
    return actual


def trial(lib, area, changes):
    area.mkdir()
    source, destination = area / "source", area / "destination"
    source.mkdir()
    closed(lib, source, "init")
    journal = area / "accepted.jsonl"
    with journal.open("x") as log:
        for batch in range(1, 6):
            receipt = run(lib, source, "commit", batch)
            assert receipt == {"batch": batch, "epoch": batch + 1, "rows": batch * COUNT}
            log.write(json.dumps(receipt, sort_keys=True) + "\n")
        if changes:
            assert changes == [6]
            receipt = child(lib, source, "commit", 6)
            assert receipt == {"batch": 6, "epoch": 7, "rows": 6 * COUNT}
            log.write(json.dumps(receipt, sort_keys=True) + "\n")
    ledger = [json.loads(line) for line in journal.read_text().splitlines()]
    assert [r["epoch"] for r in ledger] == list(range(2, len(ledger) + 2))
    want, pairs = expected(changes), reference(changes)
    epoch = ledger[-1]["epoch"]
    assert epoch == want["epoch"] and ledger[-1]["rows"] == len(pairs)
    # Metadata observation only. No reader, verify, checkpoint or SDK call
    # since the last completed writer exited.
    prior = json.loads((source / MANIFEST).read_bytes())["epoch"]
    wal_bytes = (source / WAL).stat().st_size
    assert prior < epoch and wal_bytes > 0 and not (source / PACKAGES / TABLE / str(epoch)).exists()
    result = closed(lib, source, "snapshot")
    assert (result["epoch"], result["rows"]) == (epoch, len(pairs))
    # The snapshot operation may checkpoint its source. Require a complete
    # package before any subsequent native call, including verification.
    package = closed_package(source, epoch)
    baseline = snapshot(source)
    package_hash = package_digest(package)
    copied = shutil.copytree(package, destination / PACKAGES / TABLE / str(epoch))
    same_copies({p.name: p for p in package.iterdir()}, copied)
    assert package_digest(copied) == package_hash
    frozen = snapshot(copied)
    assert list(destination.iterdir()) == [destination / ".sa"]
    restored = closed(lib, destination, "restore", epoch)
    assert restored == {**result, "epoch": epoch + 1}
    assert closed(lib, destination, "verify") == restored
    manifest(destination, epoch + 1)
    for base, generation in ((source, epoch), (destination, epoch + 1)):
        for _ in range(2):
            assert child(lib, base, "scan") == {**want, "epoch": generation}
        exact_rows(lib, base, generation, pairs)
    found = samples(lib, destination, pairs)
    assert found == samples(lib, source, pairs)
    assert snapshot(copied) == frozen and snapshot(source) == baseline
    if changes:
        assert found["6001"] == -60001 and found["6105"] is None and found["6205"] == 18315
    return dict(receipts=len(ledger), receipt_log_sha256=sha(journal), rows=len(pairs),
                manifest_before_snapshot=prior, wal_bytes_before_snapshot=wal_bytes,
                acknowledged_epoch=epoch, package_epoch=result["epoch"], restore_epoch=restored["epoch"],
                package_files=len(frozen) - 1, rows_sha256=want["sha256"],
                samples=found)


def main():
    if not __debug__ or sys.platform != "linux" or os.uname().machine != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability; no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    lib, work = (p.resolve(strict=True) for p in (args.library, args.work))
    assert sha(lib) in (BASE, CANDIDATE)
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-first-snapshot-") as folder:
        base = Path(folder)
        results = {name: trial(lib, base / name, edits) for name, edits in
                   (("append", []), ("append_correct_cancel_reissue", [6]))}
    print(json.dumps(dict(native_library_sha256=sha(lib), cases=results, native_reopens_per_root=2,
                          first_action_after_commit="sa_db_snapshot", source_checkpoint_allowed=True,
                          direct_wal_edits=False, atomic_database_backup=False,
                          interruption_or_power_failure_test=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
