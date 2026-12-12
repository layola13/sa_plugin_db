"""Build secondary indexes after accepted native transactions in new owned books.

The previous release gets an ordinary intervening read. The candidate gets
no such read. Both must see the same exact ordered prefix and constraints.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import ctypes as C
import json
import os
from pathlib import Path
import platform
import tempfile

from check_column_order_receipts import (CTX, SEED, Info, Native, Ptr, U, exports,
                                         inspect, setup, sha)
from check_first_order_compact import fields
from check_mixed_order_recovery import MANIFEST, configure
from check_order_column_handoff import publication
from check_order_line_receipts import HEAD, Table
from check_writer_recovery import COUNT, TX_BYTES, orders, run
from order_native_builds import COMPACTION, INDEXES
from owned_project_state import snapshot


I, Word, Slot = C.c_int64, C.c_uint32, C.POINTER(Info)
SIGNED, PAIR = 2, 12
CASES = {"signed": (SIGNED,), "pair": (PAIR,), "batch": (SIGNED, PAIR),
         "signed_conflict": (SIGNED,), "batch_conflict": (SIGNED, PAIR)}


class Request(C.Structure):
    _fields_ = [("kind", Word), ("unique", Word), ("reserved", U), ("column", U),
                ("column2", U), ("store", C.c_char_p), ("size", U)]


def create(lib, root, case, last):
    table = Table(lib, root, HEAD)
    out = Info(*last)
    if case.startswith("batch"):
        records = (Request * 2)(Request(SIGNED, 1, 0, 1, 0, None, 0),
                                Request(PAIR, 1, 0, 0, 1, None, 0))
        suffix, types, args = "indexes", (C.POINTER(Request), U), (records, len(records))
    elif case == "pair":
        suffix, types, args = "u64_i64_pair_index", (U, U, Word), (0, 1, 1)
    else:
        suffix, types, args = "i64_index", (U, Word), (1, 1)
    call = configure(table.lib, "create_" + suffix, *table.fields, *types, Slot)
    rc = call(*table.address, *args, C.byref(out))
    return rc, fields(out)


def inventory(root, epoch, additions):
    m = json.loads((root / MANIFEST).read_bytes())
    meta = json.loads((root / m["meta_path"]).read_bytes())
    assert m["epoch"] == meta["epoch"] == epoch
    kinds = [("u64", 0, None)]
    if SIGNED in additions:
        kinds.append(("i64", 1, None))
    if PAIR in additions:
        kinds.append(("u64_i64_pair", 0, 1))
    indexes = meta["indexes"]
    assert len(indexes) == len(kinds)
    for idx, key in zip(indexes, kinds):
        assert idx["unique"] and (idx["kind"], idx["column_index"], idx.get("column_index2")) == key
        path = root / idx["path"]
        assert path.parent == root and path.stat().st_size == idx["bytes"] and sha(path) == idx["sha256"]
    return [kind for kind, _, _ in kinds]


def read_keys(lib, root, rows, epoch, kinds):
    table, db = Table(lib, root, HEAD), Native(lib, root)
    signed = configure(table.lib, "find_i64_handle", Ptr, U, I, C.POINTER(U), C.POINTER(U))
    pair = configure(table.lib, "find_u64_i64_pair_handle", Ptr, U, U, U, I, C.POINTER(U), C.POINTER(U))
    with db.reader() as handle:
        full = inspect(db, handle, rows, epoch, (999, 91001))
        def check(call, args, want):
            hit, offset = U(), U()
            assert call(handle, *args, C.byref(hit), C.byref(offset)) == 0
            if want is not None:
                assert (hit.value, offset.value) == (1, want)
            else:
                assert hit.value == 0
        for pos, (key, cents) in enumerate(rows):
            if SIGNED in kinds:
                check(signed, (1, cents), pos)
            if PAIR in kinds:
                check(pair, (0, 1, key, cents), pos)
        if SIGNED in kinds:
            check(signed, (1, -81002), None)
        if PAIR in kinds:
            # Both components are present, but not in the same order.
            check(pair, (0, 1, rows[0][0], rows[1][1]), None)
            check(pair, (0, 1, 91001, 0), None)
    result = Info()
    table.call("verify", (*table.fields, Slot), *table.address, C.byref(result))
    assert (result.rows, result.epoch, result.locked) == (len(rows), epoch, 0)
    return dict(verified=fields(result), signed_hits=len(rows) if SIGNED in kinds else 0,
                pair_hits=len(rows) if PAIR in kinds else 0, original=full,
                selected_indexes=inventory(root, epoch, kinds))


def independent(call, *args):
    with ProcessPoolExecutor(max_workers=1, mp_context=CTX) as worker:
        return worker.submit(call, *args).result()


def ordinary(lib, root, case, control):
    setup(lib, root, 512)
    db = Native(lib, root)
    conflict = case.endswith("_conflict")
    # Two distinct order IDs can have the same amount. Batches 1 and 2
    # share eight signed amounts; 1 and 3 are disjoint in both columns.
    batches = (1, 2) if conflict or case == "pair" else (1, 3)
    rows = SEED + tuple(row for batch in batches for row in orders(batch))
    repeated = len(rows) - len({r[1] for r in rows})
    assert repeated == (8 if batches == (1, 2) else 0)
    assert len(rows) == len(set(rows)) == len(SEED) + 2 * COUNT
    with db.reader() as held:
        old = inspect(db, held, SEED, 2, (1001, 3001))
        receipts = [run(lib, root, "commit", n) for n in batches]
        assert receipts == [dict(batch=n, epoch=i + 3, rows=len(SEED) + (i + 1) * COUNT)
                            for i, n in enumerate(batches)]
        assert publication(root) == (2, 2 * TX_BYTES)
        if control:
            with db.reader() as pre:
                inspect(db, pre, rows, 4, (999, 91001))
            assert publication(root) == (4, 0)
        # On the candidate, no open, checkpoint or verification since the
        # last writer. Pre-fill with nonzero values to distinguish old output.
        initial = (0, 0, 0, 0) if control else (len(rows), 1, 4, 0)
        rc, slot = independent(create, lib, root, case, initial)
        if conflict:
            assert (rc, slot) == (9, (0, 0, 0, 0)), (case, rc, slot)
            epoch, kinds = 4, ()
        else:
            assert rc == 0 and slot[0] == len(rows) and slot[2:] == (5, 0), (case, rc, slot)
            epoch, kinds = 5, CASES[case]
        assert publication(root) == (epoch, 0)
        assert inspect(db, held, SEED, 2, (1001, 3001)) == old
    state = snapshot(root)
    observed = independent(read_keys, lib, root, rows, epoch, kinds)
    assert snapshot(root) == state
    assert independent(read_keys, lib, root, rows, epoch, kinds) == observed
    assert snapshot(root) == state
    if not conflict:
        assert observed["verified"] == slot
    # On an already folded table, an idempotent declaration or a repeat of
    # the same rejected constraint must not change the directory or epoch.
    again = independent(create, lib, root, case, initial)
    assert again == (rc, slot) and snapshot(root) == state
    return dict(rows_accepted=receipts, prior_wal_bytes=2 * TX_BYTES, held=old,
                repeated_amounts=repeated, create_status=rc, output=slot, current=observed,
                independent_reopens=2, repeat_without_change=True)


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("normal durability; no development loader")
    arg = argparse.ArgumentParser(description=__doc__)
    for field in ("previous", "candidate", "work"):
        arg.add_argument(field, type=Path)
    args = arg.parse_args()
    prior, now, work = (p.resolve(strict=True) for p in (args.previous, args.candidate, args.work))
    assert sha(prior) == COMPACTION and sha(now) == INDEXES != COMPACTION
    assert exports(prior) == exports(now) and len(exports(now)) == 323
    cases = {}
    for lib in (prior, now):
        for case in CASES:
            with tempfile.TemporaryDirectory(dir=work, prefix="owned-secondary-index-") as tmp:
                result = ordinary(lib, Path(tmp), case, lib == prior)
                if lib == prior:
                    cases[case] = result
                else:
                    assert result == cases[case], (case, result, cases[case])
    print(json.dumps(dict(candidate=INDEXES, control=COMPACTION, control_intervening_read=True,
                          candidate_intervening_calls=0, receipt_order=["rows", "segments", "epoch", "locked"],
                          cases=cases, scope="normal single table; refusal may fold earlier accepted WAL"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
