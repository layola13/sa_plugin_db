"""First ordinary native compact after accepted rows, on new owned indexed order books.

Process-local, normal durability. The control performs a separate read before
compaction. The candidate has no intervening call, and both must keep the exact
receipt ledger, signed rows, unique index positions and older read handles.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import ctypes as C
import json
import os
from pathlib import Path
import platform
import struct
import tempfile

from check_column_order_receipts import CTX, Info, Native, U, exports, inspect, sha
from check_mixed_order_recovery import (TX_BYTES as MIXED_BYTES, child, configure,
                                        corrections, reference)
from check_order_column_handoff import publication, two_reopens
from check_order_line_receipts import HEAD, SCHEMAS, Table, span
from check_writer_recovery import COUNT, TX_BYTES, orders, run
from order_native_builds import COMPACTION, HANDOFF
from owned_project_state import snapshot


def fields(info):
    return (info.rows, info.segments, info.epoch, info.locked)


def prepare(lib, root, capacity):
    table = Table(lib, root, HEAD)
    schema = SCHEMAS[HEAD].replace(b"MAX_ROWS = 128", b"MAX_ROWS = " + str(capacity).encode())
    out = Info()
    table.call("init_schema", (*table.fields, C.c_char_p, U, C.POINTER(Info)),
               *table.address[:2], *span((HEAD + ".sadb-schema").encode()), *span(schema), C.byref(out))
    table.call("create_u64_index", (*table.fields, U, C.c_uint32, C.POINTER(Info)),
               *table.address, 0, 1, C.byref(out))
    assert fields(out) == (0, 0, 1, 0)
    return table


def compact(lib, root):
    table, out = Table(lib, root, HEAD), Info()
    table.call("compact", (*table.fields, C.POINTER(Info)), *table.address, C.byref(out))
    return fields(out)


def fresh_compact(lib, root):
    with ProcessPoolExecutor(max_workers=1, mp_context=CTX) as pool:
        return pool.submit(compact, lib, root).result()


def empty(lib, root):
    prepare(lib, root, 128)
    state = snapshot(root)
    receipt = fresh_compact(lib, root)
    assert receipt == (0, 0, 1, 0)
    assert snapshot(root) == state
    return receipt


def full_book(table, root, receipt):
    # A compaction changes physical segments, not the application's quota.
    state = snapshot(root)
    info = Info(*receipt)
    insert = configure(table.lib, "insert_row", *table.fields, C.c_char_p, U, C.POINTER(Info))
    row = struct.pack("<Qq", 91001, -110)
    rc = insert(*table.address, *span(row), C.byref(info))
    assert rc == 5 and fields(info) == (0, 0, 0, 0)
    assert snapshot(root) == state
    return {"status": rc, "receipt": fields(info), "unchanged": True}


def ordinary(lib, root, corrected, control):
    last = 6 if corrected else 5
    table, db = prepare(lib, root, COUNT * last), Native(lib, root)
    receipts = [run(lib, root, "commit", 1)]
    first, original_misses = tuple(orders(1)), (2001, 6001, 91001)
    # The old handle establishes the prefix at generation 2. Keep it open
    # across new ordinary writers, compaction, and the capacity check.
    with db.reader() as held:
        old = inspect(db, held, first, 2, original_misses)
        for batch in range(2, 6):
            receipts.append(run(lib, root, "commit", batch))
        if corrected:
            receipts.append(child(lib, root, "commit", 6))
        assert receipts == [dict(batch=n, epoch=n + 1, rows=n * COUNT) for n in range(1, last + 1)]
        expected = tuple(reference([6] if corrected else []))
        misses = (*corrections(6)[1], 91001) if corrected else (6001, 91001)
        prior = publication(root)
        assert prior == (2, 4 * TX_BYTES + (MIXED_BYTES if corrected else 0))
        if control:
            with db.reader() as pre:
                inspect(db, pre, expected, last + 1, misses)
            assert publication(root) == (last + 1, 0)
        # No other DB call since the last row receipt on the candidate.
        receipt = fresh_compact(lib, root)
        assert receipt == (len(expected), 1, last + 2, 0), receipt
        assert publication(root) == (receipt[2], 0)
        verified = Info()
        table.call("verify", (*table.fields, C.POINTER(Info)), *table.address, C.byref(verified))
        assert fields(verified) == receipt
        capacity = full_book(table, root, receipt)
        assert inspect(db, held, first, 2, original_misses) == old
        with db.reader() as fresh:
            final = inspect(db, fresh, expected, receipt[2], misses)
    two_reopens(lib, root, expected, receipt[2], misses, final)
    return dict(row_acks=receipts, manifest_before=prior[0], wal_bytes_before=prior[1],
                compact_receipt=receipt, verify=fields(verified), earlier_held_view=old,
                final=final, capacity=capacity, independent_reopens=2)


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("normal durability; no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    for field in ("previous", "candidate", "work"):
        p.add_argument(field, type=Path)
    args = p.parse_args()
    prior, now, work = (f.resolve(strict=True) for f in (args.previous, args.candidate, args.work))
    assert sha(prior) == HANDOFF and sha(now) == COMPACTION != HANDOFF
    assert exports(prior) == exports(now) and len(exports(now)) == 323
    results = {}
    for lib in (prior, now):
        for case in ("empty", "append", "correct_cancel_reissue"):
            with tempfile.TemporaryDirectory(dir=work, prefix="owned-indexed-compact-") as path:
                root = Path(path)
                observed = (empty(lib, root) if case == "empty" else
                            ordinary(lib, root, case == "correct_cancel_reissue", lib == prior))
                if lib == prior:
                    results[case] = observed
                else:
                    assert observed == results[case]
    print(json.dumps(dict(candidate=COMPACTION, control=HANDOFF, control_intervening_read=True,
                          candidate_intervening_calls=0, receipt_order=["rows", "segments", "epoch", "locked"],
                          cases=results, scope="ordinary native first compact, not a power test"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
