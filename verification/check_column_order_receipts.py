"""Native Linux column commits: same-base staging, ordered handoff and normal reopens.

Only two reviewed ReleaseSafe libraries and new disposable ordinary order books.
No installed plugin, external service, interruption or physical durability claim.
"""
import argparse
from contextlib import contextmanager
import ctypes as C
import hashlib
import json
import multiprocessing
import os
from pathlib import Path
import platform
import re
import struct
import subprocess
import tempfile

from check_cross_process_order_snapshots import Info, Native, Snapshot
from check_mixed_order_recovery import configure
from check_order_line_receipts import HEAD, SCHEMAS, Table, sha, span
from owned_project_state import snapshot


BASE = "199bbe836128edc6e02753aea436a86fecd911c8205e36ce2fc4f5a12e392ddd"
CANDIDATE = "f894497397b11edc2dc8a4c95378c48c20ba56a4a8d7c62a9e0e9028bb194bf4"
SEED = ((301, 1200), (302, 0))
CASES = {"inline": (4, 128), "staged": (8193, 32768), "capacity": (4, 8)}
CTX = multiprocessing.get_context("spawn")
U, Ptr = C.c_uint64, C.c_void_p


class Column(C.Structure):
    _fields_ = [("data", Ptr), ("size", U)]


def exports(path):
    data = subprocess.check_output(["nm", "-D", "--defined-only", path], text=True)
    return {line.split()[-1] for line in data.splitlines()}


def rows(label, count):
    base = {"A": 10000, "B": 30000}[label]
    return tuple((base + i, (base - i) * (-1 if i % 3 == 0 else 1)) for i in range(count))


def setup(lib, root, capacity):
    table, out = Table(lib, root, HEAD), Info()
    schema = SCHEMAS[HEAD].replace(b"MAX_ROWS = 128", b"MAX_ROWS = " + str(capacity).encode())
    table.call("init_schema", (*table.fields, C.c_char_p, U, C.POINTER(Info)),
               *table.address[:2], *span((HEAD + ".sadb-schema").encode()), *span(schema), C.byref(out))
    table.call("create_u64_index", (*table.fields, U, C.c_uint32, C.POINTER(Info)),
               *table.address, 0, 1, C.byref(out))
    assert (out.rows, out.epoch) == (0, 1)
    assert table.write(SEED) == {"table": HEAD, "epoch": 2, "rows": len(SEED)}


def writer(lib, root, label, count, link):
    table, tx = Table(lib, root, HEAD), Ptr()
    table.call("coltx_begin", (*table.fields, C.POINTER(Ptr)), *table.address, C.byref(tx))
    assert tx.value
    ids, amounts = zip(*rows(label, count))
    arrays = [(U * count)(*ids), (C.c_int64 * count)(*amounts)]
    cols = (Column * 2)(*(Column(C.cast(a, Ptr), C.sizeof(a)) for a in arrays))
    table.call("coltx_add_columns", (Ptr, U, C.POINTER(Column), U), tx, count, cols, 2)
    link.send("ready")
    earlier = link.recv()
    if earlier is None:
        table.call("coltx_rollback", (Ptr,), tx)
    else:
        # A normal caller may reuse the slot from the preceding successful call.
        info = Info(*earlier)
        commit = configure(table.lib, "coltx_commit", Ptr, C.POINTER(Info))
        rc = commit(tx, C.byref(info))
        link.send((rc, (info.rows, info.segments, info.epoch, info.locked)))
    link.close()


@contextmanager
def staged(lib, root, count):
    workers = {}
    try:
        for label in "AB":
            left, right = CTX.Pipe()
            task = CTX.Process(target=writer, args=(lib, root, label, count, right))
            task.start()
            right.close()
            workers[label] = (left, task)
            assert left.recv() == "ready"
        yield workers
    finally:
        for link, task in workers.values():
            if not link.closed:
                link.send(None)
                link.close()
            task.join()
            assert task.exitcode == 0


def inspect(db, handle, expected, epoch, misses):
    meta, buf, digest = Snapshot(), C.create_string_buffer(16), hashlib.sha256()
    assert db.meta(handle, C.byref(meta)) == 0
    assert (meta.rows, meta.columns, meta.width, meta.epoch) == (len(expected), 2, 16, epoch)
    assert len(set(key for key, _ in expected)) == len(expected)
    for position, row in enumerate(expected):
        assert db.get(handle, position, buf, 16) == 0
        assert struct.unpack("<Qq", buf.raw) == row
        digest.update(buf.raw)
        hit, index = U(), U()
        assert db.find(handle, 0, row[0], C.byref(hit), C.byref(index)) == 0
        assert (hit.value, index.value) == (1, position)
    for key in misses:
        hit, index = U(), U()
        assert db.find(handle, 0, key, C.byref(hit), C.byref(index)) == 0 and not hit.value
    return {"epoch": epoch, "rows_and_hits": len(expected), "misses": list(misses),
            "sum_cents": sum(amount for _, amount in expected), "sha256": digest.hexdigest()}


def reopen(lib, root, expected, epoch, misses, link):
    db = Native(lib, root)
    with db.reader() as handle:
        observed = inspect(db, handle, expected, epoch, misses)
    link.send(observed)
    link.close()


def stage_files(root):
    return {(p.stat().st_dev, p.stat().st_ino): sha(p)
            for p in root.rglob(HEAD + ".stage.*.dat")}


def stage_hashes(batch):
    return {hashlib.sha256(struct.pack("<" + str(len(batch)) + kind, *column)).hexdigest()
            for kind, column in zip(("Q", "q"), zip(*batch))}


def exercise(lib, root, case, order):
    count, capacity = CASES[case]
    setup(lib, root, capacity)
    db, first, second = Native(lib, root), rows(order[0], count), rows(order[1], count)
    after_first = SEED + first
    result = after_first if case == "capacity" else after_first + second
    seed_misses = (first[0][0], second[0][0], 999)
    first_misses = (second[0][0], second[-1][0], 999)
    final_misses = first_misses if case == "capacity" else (999,)
    with db.reader() as initial, staged(lib, root, count) as workers:
        seed = inspect(db, initial, SEED, 2, seed_misses)
        with db.reader() as pre:
            assert inspect(db, pre, SEED, 2, seed_misses) == seed
        pending = stage_files(root)
        if case == "staged":
            if sha(lib) == BASE:
                # The old two-process control lacks separate storage for
                # both batches. End with normal rollback, not publication.
                assert len(pending) == 2 and set(pending.values()) == stage_hashes(rows("B", count))
                return {"owned_files_after_both_ready": len(pending), "expected": 4,
                        "action": "both rolled back before commit"}
            assert len(pending) == 4
            assert set(pending.values()) == stage_hashes(first) | stage_hashes(second)
        else:
            assert not pending
        a, b = [workers[label][0] for label in order]
        a.send((0, 0, 0, 0))
        rc, receipt = a.recv()
        a.close()
        assert (rc, receipt) == (0, (len(after_first), 2, 3, 0)), (case, order, rc, receipt)
        if case == "staged":
            remaining = stage_hashes(second)
            assert stage_files(root) == {k: v for k, v in pending.items() if v in remaining}
        with db.reader() as held:
            before = inspect(db, held, after_first, 3, first_misses)
            if case == "capacity":
                retained = snapshot(root)
            b.send(receipt)
            rc, last = b.recv()
            b.close()
            if case == "capacity":
                assert rc == 5 and snapshot(root) == retained
                assert last == (receipt if sha(lib) == BASE else (0, 0, 0, 0))
            else:
                assert (rc, last) == (0, (len(result), 3, 4, 0)), (case, order, rc, last)
            epoch = receipt[2] if rc else last[2]
            assert inspect(db, held, after_first, 3, first_misses) == before
            assert inspect(db, initial, SEED, 2, seed_misses) == seed
            with db.reader() as fresh:
                end = inspect(db, fresh, result, epoch, final_misses)
    assert not stage_files(root)
    state = snapshot(root)
    for _ in range(2):
        left, right = CTX.Pipe(duplex=False)
        task = CTX.Process(target=reopen, args=(lib, root, result, epoch, final_misses, right))
        task.start()
        right.close()
        read = left.recv()
        left.close()
        task.join()
        assert task.exitcode == 0 and read == end and snapshot(root) == state
    return {"owned_files_after_both_ready": len(pending), "first": receipt, "second_status": rc, "second_slot": last, "first_view": before,
            "final_view": end, "held_views": 2, "independent_reopens": 2}


def main():
    if not __debug__:
        raise SystemExit("run without -O")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    assert platform.system() == "Linux" and platform.machine() == "x86_64"
    assert sha(args.baseline) == BASE and sha(args.candidate) == CANDIDATE != BASE
    repo = Path(__file__).resolve().parents[1]
    sdk = set(re.findall(r"^@extern (sa_db_\w+)\(", (repo / "db.sai").read_text(), re.M))
    assert sdk == set(re.findall(r"@(sa_db_\w+)", (repo / "db.sal").read_text()))
    assert len(sdk) == 321
    assert exports(args.baseline) == exports(args.candidate) == sdk | {
        "saasm_plugin_descriptor_v1", "saasm_plugin_descriptor_v1_fn"}
    report = {}
    for version, lib in (("baseline", args.baseline), ("candidate", args.candidate)):
        for case in CASES:
            for order in ("AB", "BA"):
                key = case + "-" + order
                with tempfile.TemporaryDirectory(dir=args.work, prefix="col-orders-") as root:
                    current = exercise(lib.resolve(), Path(root), case, order)
                if version == "baseline":
                    report[key] = current
                elif case == "staged":
                    report[key] = {"baseline": report[key], "candidate": current}
                elif case == "capacity":
                    original = report[key].pop("second_slot")
                    changed = current.pop("second_slot")
                    assert current == report[key]
                    report[key]["rejected_slot"] = {"baseline": original, "candidate": changed}
                else:
                    assert current == report[key]
    print(json.dumps({"cases": report, "baseline": BASE, "candidate": CANDIDATE,
                      "receipt_fields": ["rows", "segments", "epoch", "locked"],
                      "sdk": len(sdk), "order": "stage A then B from one base; ordered commit permission",
                      "scope": "ordinary Linux native single-table; no device fault tested"},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
