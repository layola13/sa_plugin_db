"""Public native maintenance on an already checked, synthetic order book.

A normal read reconciles the book before archiving it. No interruption, live
database, hosted plugin, or power-loss claim. This is NOT first-maintenance
while WAL data is pending. Run against the reviewed Linux SDK build:
  python3 -B verification/check_order_maintenance.py LIBDB WORK
"""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import platform
import struct
import tempfile

from check_column_order_receipts import Info, Native, U, inspect, sha
from check_mixed_order_recovery import configure
from check_order_column_handoff import publication, two_reopens
from check_order_line_receipts import BATCHES, HEAD, Table, span
from check_writer_recovery import TX_BYTES, orders
from order_native_builds import INDEXES
from owned_project_state import snapshot


EMPTY = (0, 0, 0, 0)
ADD = (305, -85)


def fields(slot):
    return (slot.rows, slot.segments, slot.epoch, slot.locked)


def admin(table, op, previous):
    assert op in ("lock", "unlock", "verify")
    slot = Info(*previous)
    send = configure(table.lib, op, *table.fields, C.POINTER(Info))
    rc = send(*table.address, C.byref(slot))
    return rc, fields(slot)


def check_book(lib, root, db, table, receipt, expected, absent):
    assert admin(table, "verify", EMPTY) == (0, receipt)
    with db.reader() as handle:
        view = inspect(db, handle, expected, receipt[2], absent)
    two_reopens(lib, root, expected, receipt[2], absent, view)
    return {"receipt": receipt, "view": view, "fresh_processes": 2}


def ordinary(lib, root, journal):
    table, db = Table(lib, root, HEAD), Native(lib, root)
    table.setup()
    seed, next_rows = BATCHES[HEAD]
    if journal:
        next_rows = tuple(orders(7))
    expect = seed + next_rows
    count = len(expect)
    first_misses = (next_rows[0][0], next_rows[-1][0], ADD[0], 999)
    missing = (ADD[0], 999)
    first = table.write(seed)
    assert first == dict(table=HEAD, epoch=2, rows=2)
    with db.reader() as held:
        origin = inspect(db, held, seed, 2, first_misses)
        second = table.write(next_rows)
        assert second == dict(table=HEAD, epoch=3, rows=count)
        if journal:
            assert publication(root) == (2, TX_BYTES)
        with db.reader() as reviewed:
            before = inspect(db, reviewed, expect, 3, missing)
            rc, start = admin(table, "verify", EMPTY)
            assert rc == 0 and start == (count, 2, 3, 0), (rc, start)
            if journal:
                assert publication(root) == (3, 0)
            rc, locked = admin(table, "lock", start)
            assert rc == 0 and locked == (count, 2, 4, 1), (rc, locked)
            archived = check_book(lib, root, db, table, locked, expect, missing)
            # A normal extra order must wait for the book to be writable.
            state = snapshot(root)
            put = configure(table.lib, "insert_row", *table.fields, C.c_char_p, U, C.POINTER(Info))
            slot = Info(*locked)
            denied = put(*table.address, *span(struct.pack("<Qq", *ADD)), C.byref(slot))
            assert denied == 4 and fields(slot) == EMPTY and snapshot(root) == state
            with db.reader() as archive:
                assert inspect(db, archive, expect, 4, missing) == archived["view"]
                rc, unlocked = admin(table, "unlock", locked)
                assert rc == 0 and unlocked == (count, 2, 5, 0), (rc, unlocked)
                opened = check_book(lib, root, db, table, unlocked, expect, missing)
                added = table.write((ADD,))
                assert added == dict(table=HEAD, epoch=6, rows=count + 1)
                final = check_book(lib, root, db, table, (count + 1, 3, 6, 0), expect + (ADD,), (999,))
                assert inspect(db, archive, expect, 4, missing) == archived["view"]
            assert inspect(db, reviewed, expect, 3, missing) == before
        assert inspect(db, held, seed, 2, first_misses) == origin
    assert before["sha256"] == archived["view"]["sha256"] == opened["view"]["sha256"]
    return dict(row_receipts=[first, second, added], seed=origin, assessed=before,
                locked=archived, refused_new_order=denied,
                refusal_slot=fields(slot), refused_book_unchanged=True, unlocked=opened,
                first_new_order=final, held_epochs=[2, 3, 4])


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("Linux x86-64 with assertions required")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("normal durability and native SDK only")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("lib", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    lib, work = args.lib.resolve(strict=True), args.work.resolve(strict=True)
    assert sha(lib) == INDEXES
    status = {"sdk_sha256": INDEXES, "reviewed_before_lock": True,
              "journal_before_after_review": [TX_BYTES, 0], "power_failure_tested": False}
    for name in ("small", "journal"):
        with tempfile.TemporaryDirectory(dir=work, prefix="order-maint-") as area:
            status[name] = ordinary(lib, Path(area), name == "journal")
    print(json.dumps(status, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
