"""Two closed native table snapshots, never an atomic whole-database backup.

Only packages generated in this private fixture are copied. Both writes are
complete and all source readers have closed before the first snapshot; the
destination is not used by the application until both restores succeed.
"""
import json
from pathlib import Path
import shutil
import tempfile

from check_closed_order_snapshot import package_digest
from check_order_line_receipts import (EPOCHS, HEAD, LINES, SCHEMAS, TABLES, Table, args_for,
                                       inventory, reconcile, seed, separate, sha)
from owned_project_state import snapshot


PACKAGES = Path(".sa/db/snapshots")


def operation(so, root, name, op, epoch):
    return Table(so, root, name).maintenance(op, epoch)


def catalog(root, name, epoch, rows):
    manifest = json.loads((root / (name + ".manifest")).read_bytes())
    assert manifest["epoch"] == epoch and manifest["meta_path"] == f"{name}.meta.{epoch}"
    meta = root / manifest["meta_path"]
    assert meta.stat().st_size == manifest["meta_bytes"] and sha(meta) == manifest["meta_sha256"]
    wal = root / (name + ".wal")
    assert not wal.exists() or wal.stat().st_size == 0
    data = json.loads(meta.read_bytes())
    assert (data["table_name"], data["epoch"], data["row_count"]) == (name, epoch, rows)
    assert not data.get("dicts") and not data.get("blobs")
    schema = root / (name + ".sadb-schema")
    assert Path(data["schema_path"]) == schema
    assert schema.read_bytes() == SCHEMAS[name] and sha(schema) == data["schema_hash"]
    index, = data["indexes"]
    expected = ("u64", 0, None) if name == HEAD else ("u64_pair", 0, 1)
    assert index["unique"] and (index["kind"], index["column_index"], index.get("column_index2")) == expected
    artifacts = {name + ".meta": meta, schema.name: schema}
    assert sum(s["rows"] for s in data["segments"]) == rows
    files = [f for s in data["segments"] for f in s["files"]]
    for f in [*files, index]:
        path = root / f["path"]
        assert path.parent == root and path.name not in artifacts
        assert path.stat().st_size == f["bytes"] and sha(path) == f["sha256"]
        artifacts[path.name] = path
    return artifacts


def active_files(root):
    # Snapshot creation itself creates directories. Compare all top-level
    # table files, not the timestamp of the directory containing the packages.
    return {p: sha(p) for p in root.iterdir() if p.is_file()}


def same_copies(files, folder):
    assert {p.name for p in folder.iterdir()} == files.keys()
    for name, active in files.items():
        p = folder / name
        assert p.is_file() and not p.is_symlink() and not active.samefile(p)
        assert sha(active) == sha(p)


def capture(so, source, receipts):
    before = active_files(source)
    evidence, ledger = {}, {}
    for name, group in zip(TABLES, receipts["single_table_receipts"], strict=True):
        epoch = EPOCHS[name]
        assert all(tx["table"] == name for tx in group)
        assert group[-1]["epoch"] == epoch and len(group) == epoch - 1
        rows = group[-1]["rows"]
        files = catalog(source, name, epoch, rows)
        for op in ("verify", "snapshot"):
            status = separate(operation, so, source, name, op, epoch)
            assert status == {"epoch": epoch, "rows": rows}
        folder = source / PACKAGES / name / str(epoch)
        same_copies(files, folder)
        # Private application-side record; not an engine-wide commit point.
        ledger[name] = (epoch, rows, package_digest(folder))
        evidence[name] = {"epoch": epoch, "rows": rows, "transactions": len(group),
                          "package_files": len(files)}
        assert active_files(source) == before
    return ledger, evidence


def restore(so, root, source, ledger, order, expected):
    root.mkdir()
    for name in TABLES:
        epoch, _, digest = ledger[name]
        relative = PACKAGES / name / str(epoch)
        folder = shutil.copytree(source / relative, root / relative)
        same_copies({p.name: p for p in (source / relative).iterdir()}, folder)
        assert package_digest(folder) == digest
    assert list(root.iterdir()) == [root / ".sa"]
    frozen_packages = snapshot(root / PACKAGES)
    restored = {}
    for name in order:
        epoch, rows, _ = ledger[name]
        result = separate(operation, so, root, name, "restore", epoch)
        assert result == {"epoch": epoch + 1, "rows": rows}
        restored[name] = result
    # This is the first point at which the owner application opens the pair.
    for name in TABLES:
        epoch = restored[name]["epoch"]
        assert separate(operation, so, root, name, "verify", epoch) == restored[name]
        catalog(root, name, epoch, restored[name]["rows"])
    epochs = {name: restored[name]["epoch"] for name in TABLES}
    want = {**expected, "epochs": epochs}
    for _ in range(2):
        observed = separate(reconcile, so, root, epochs)
        assert observed == want
    assert snapshot(root / PACKAGES) == frozen_packages
    return {"restore_order": order, "independent_reopens": 2, "packages_unchanged": True,
            "restored": restored, "application_reconciliation": observed}


def main():
    host, home, work = args_for(__doc__)
    so = home / "installed/db/current/libdb.so"
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-closed-order-line-pair-") as folder:
        area = Path(folder)
        binaries = inventory(host, home, area)
        source = area / "source"
        receipts = seed(so, source)
        ledger, saved = capture(so, source, receipts)
        before = snapshot(source)
        tests = []
        for i, order in enumerate(((HEAD, LINES), (LINES, HEAD))):
            tests.append(restore(so, area / f"restored-{i}", source, ledger, order,
                                 receipts["application_reconciliation"]))
            assert snapshot(source) == before
        # Per-package digests include this run's private schema location.
        # Validate them within the run; compare business results across runs.
        result = {"installed_db_sha256": binaries["installed_db_sha256"],
                  "host_sha256": binaries["host_sha256"], "source": receipts, "saved": saved,
                  "restores": tests, "all_package_bytes_checked": True,
                  "source_unchanged_during_restore": True, "atomic_whole_database_backup": False}
        print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
