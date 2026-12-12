"""Linux, installed plugin: restore a closed single-table snapshot to a fresh owner root.

Only ordinary synthetic orders generated here. The trusted native API handles
snapshot/restore; managed reads never receive maintenance or write privileges.
No live table copies, imported archives, device failures or application cutover.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import ctypes as C
import hashlib
import json
import multiprocessing
import os
from pathlib import Path
import shutil
import struct
import sys
import tempfile

from check_cross_process_order_snapshots import Snapshot
from check_managed_writer_recovery import request
from check_mixed_order_recovery import (MANIFEST, TOTAL, WAL, Info, Native, child, configure,
                                        expected, init, narrow_read, reference)
from check_writer_recovery import COUNT, TABLE, digest, orders, run
from owned_project_state import snapshot


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def maintenance(lib, project, operation, epoch):
    if operation == "init":
        return init(lib, project)
    assert operation in ("verify", "snapshot", "restore")
    db = Native(lib, project)
    fields = (C.c_char_p, C.c_uint64) * 2
    extra = (C.c_uint64,) if operation == "restore" else ()
    args = (epoch,) if extra else ()
    api = configure(C.CDLL(str(lib)), operation, *fields, *extra, C.POINTER(Info))
    info = Info()
    rc = api(*db.addr, *args, C.byref(info))
    assert rc == 0 and not info.locked, (operation, rc, info.locked)
    return {"epoch": info.epoch, "rows": info.rows, "segments": info.segments}


def closed(lib, project, operation, epoch=None):
    # Join this worker before reading or copying its output. A subsequent
    # caller cannot benefit from its open file handles or memory caches.
    with ProcessPoolExecutor(max_workers=1, mp_context=multiprocessing.get_context("spawn")) as worker:
        return worker.submit(maintenance, lib, project, operation, epoch).result(timeout=40)


def manifest(project, epoch):
    m = json.loads((project / MANIFEST).read_bytes())
    assert m["epoch"] == epoch and m["meta_path"] == f"{TABLE}.meta.{epoch}"
    assert not (project / WAL).exists() or (project / WAL).stat().st_size == 0
    meta = project / m["meta_path"]
    assert sha(meta) == m["meta_sha256"] and meta.stat().st_size == m["meta_bytes"]
    assert Path(json.loads(meta.read_bytes())["schema_path"]) == project / (TABLE + ".sadb-schema"), (
        "published schema location must match this database root", epoch
    )
    return meta


def package_digest(folder):
    files = {p.name: sha(p) for p in folder.iterdir()}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def exact_rows(lib, root, epoch, pairs):
    # In addition to the two independent scan digests, compare each physical
    # row to the expected business record itself, not just a row count.
    db = Native(lib, root)
    with db.reader() as handle:
        info = Snapshot()
        assert db.meta(handle, C.byref(info)) == 0
        assert (info.epoch, info.rows, info.width, info.columns) == (epoch, len(pairs), 16, 2)
        for pos, pair in enumerate(pairs):
            record = C.create_string_buffer(16)
            assert db.get(handle, pos, record, len(record)) == 0
            assert record.raw == struct.pack("<Qq", *pair), (epoch, pos, pair)


def take(lib, source, corrections, receipts):
    want = expected(corrections)
    # First native read completes a normal checkpoint and closes the handle.
    assert child(lib, source, "scan") == want
    epoch = want["epoch"]
    exact_rows(lib, source, epoch, reference(corrections))
    meta_path = manifest(source, epoch)
    meta = json.loads(meta_path.read_bytes())
    accepted = closed(lib, source, "verify")
    assert accepted == {"epoch": epoch, "rows": TOTAL, "segments": len(meta["segments"])}
    assert closed(lib, source, "snapshot") == accepted
    folder = source / ".sa/db/snapshots" / TABLE / str(epoch)
    artifact_names = {TABLE + ".sadb-schema", TABLE + ".meta"}
    artifact_names.update(f["path"] for s in meta["segments"] for f in s["files"])
    assert len(meta["indexes"]) == 1
    artifact_names.add(meta["indexes"][0]["path"])
    assert {f.name for f in folder.iterdir()} == artifact_names
    for p in folder.iterdir():
        active = meta_path if p.name == TABLE + ".meta" else source / p.name
        assert p.is_file() and not p.is_symlink() and not p.samefile(active) and sha(p) == sha(active)
    assert len(receipts) == epoch - 1 and receipts[-1]["epoch"] == epoch
    return {"snapshot": accepted, "order_receipts": len(receipts), "records": want,
            "package_files": len(artifact_names), "package_sha256": package_digest(folder)}


def check_reads(host, home, root, state, epoch):
    # Omit notification and index files from all grants. The read needs only
    # its existing catalog, lock, WAL and projection. No managed maintenance.
    omit, column = narrow_read(root)
    before = snapshot(root)
    keys = (5001, 1001, 1105, 1205, 2108, 2208, 6001, 17001)
    for key in keys:
        answer = request(host, home, root, key, omit_reads=omit)
        assert not answer.returncode and not answer.stderr, (key, answer.stderr)
        view = json.loads(answer.stdout)
        assert (view["epoch"], view["view"], view["wal_tip"]) == (epoch, "current-locked", "read")
        assert view["rows"] == ([[key, state[key]]] if key in state else [])
        assert snapshot(root) == before
    for missing in (WAL, column):
        for key in (5001, 17001):
            refused = request(host, home, root, key, omit_reads=(*omit, missing))
            assert refused.returncode == 1 and not refused.stdout and "access denied" in refused.stderr.lower()
            assert snapshot(root) == before
    return {"points": len(keys), "missing_grant_refusals": 4, "unchanged": True}


def restore(host, home, lib, source, area, corrections, saved, previous):
    epoch = saved["snapshot"]["epoch"]
    root = area / f"restored-{epoch}"
    root.mkdir()
    relative = Path(".sa/db/snapshots") / TABLE / str(epoch)
    # Only the completed engine snapshot crosses roots, never a live data
    # directory, receipt ledger, manifest, WAL or source lock.
    folder = shutil.copytree(source / relative, root / relative)
    assert package_digest(folder) == saved["package_sha256"]
    assert all(not p.samefile(source / relative / p.name) for p in folder.iterdir())
    original_package = snapshot(folder)
    if previous is not None:
        # The old DB accepted the same valid package and copied the schema,
        # but published the donor's location. Compare strings only.
        old = area / f"previous-{epoch}"
        copy = shutil.copytree(source / relative, old / relative)
        assert package_digest(copy) == saved["package_sha256"]
        assert closed(previous, old, "restore", epoch) == {**saved["snapshot"], "epoch": epoch + 1}
        old_meta = json.loads((old / f"{TABLE}.meta.{epoch + 1}").read_bytes())
        assert Path(old_meta["schema_path"]) == source / (TABLE + ".sadb-schema")
        assert sha(old / (TABLE + ".sadb-schema")) == old_meta["schema_hash"]
    result = closed(lib, root, "restore", epoch)
    # A fresh destination publishes a new local generation; it does not
    # inherit the source's transaction history or count as an order sale.
    assert result == {**saved["snapshot"], "epoch": epoch + 1}, result
    manifest(root, epoch + 1)
    assert closed(lib, root, "verify") == result
    state = dict(reference(corrections))
    want = {**saved["records"], "epoch": epoch + 1}
    for _ in range(2):
        assert child(lib, root, "scan") == want
    exact_rows(lib, root, epoch + 1, list(state.items()))
    initial = check_reads(host, home, root, state, epoch + 1)
    # Demonstrate an independent new business transaction in the restored
    # database. The original table and both snapshot packages are untouched.
    successor = run(lib, root, "commit", 6)
    assert successor == {"epoch": epoch + 2, "rows": TOTAL + COUNT, "batch": 6}
    state.update(orders(6))
    following = {"epoch": epoch + 2, "rows": len(state), "shared_cents": state[5001],
                 "sha256": digest(state.items())}
    for _ in range(2):
        assert child(lib, root, "scan") == following
    exact_rows(lib, root, epoch + 2, list(state.items()))
    manifest(root, epoch + 2)
    final = check_reads(host, home, root, state, epoch + 2)
    assert snapshot(folder) == original_package
    return {**saved, "restored": result, "exact_rows_and_index": want, "initial_read": initial,
            "new_order_receipt": successor, "after_new_orders": following, "final_read": final}


def verify(host, home, area, previous_home):
    lib = home / "installed/db/current/libdb.so"
    previous = previous_home / "installed/db/current/libdb.so" if previous_home else None
    source = area / "source"
    source.mkdir()
    closed(lib, source, "init")
    receipts = []
    ledger = area / "orders.jsonl"

    def record(answer, batch, rows):
        assert answer == {"epoch": len(receipts) + 2, "rows": rows, "batch": batch}
        receipts.append(answer)
        with ledger.open("a") as stream:
            stream.write(json.dumps(answer) + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        assert [json.loads(line) for line in ledger.read_text().splitlines()] == receipts

    for b in range(1, 6):
        record(run(lib, source, "commit", b), b, b * COUNT)
    original = take(lib, source, [], receipts)
    for b in (1, 2):
        record(child(lib, source, "commit", b), b, TOTAL)
    corrected = take(lib, source, [1, 2], receipts)
    assert original["records"]["sha256"] != corrected["records"]["sha256"]
    baseline = snapshot(source)
    cases = []
    for changes, saved in (([], original), ([1, 2], corrected)):
        cases.append(restore(host, home, lib, source, area, changes, saved, previous))
        assert snapshot(source) == baseline
    assert child(lib, source, "scan") == corrected["records"]
    assert [json.loads(line) for line in ledger.read_text().splitlines()] == receipts
    return {"host_sha256": sha(host), "db_sha256": sha(lib), "receipts": receipts,
            "prior_db_recorded_source_location": True if previous else None,
            "prior_db_sha256": sha(previous) if previous else None,
            "restore_to_distinct_fresh_roots": cases, "source_unchanged_during_restores": True,
            "independent_native_reopens_per_state": 2, "index_hits_and_misses_per_scan": 9 * COUNT + 32,
            "byte_for_byte_row_comparison": True, "active_schema_belongs_to_each_destination": True,
            "single_table": True, "live_copy": False, "managed_maintenance": False,
            "device_or_power_failure": False}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, ordinary disk synchronization and assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("host", "home", "work"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--previous-home", type=Path, help="optional dedicated installation of DB 5bb4de1a")
    args = parser.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="owned-closed-orders-", dir=args.work.resolve()) as scratch:
        prior = args.previous_home.resolve(strict=True) if args.previous_home else None
        result = verify(args.host.resolve(strict=True), args.home.resolve(strict=True), Path(scratch), prior)
        print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
