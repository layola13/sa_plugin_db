"""One ordinary single-row SDK insertion after an accepted WAL transaction.

No intervening read or explicit checkpoint. Independently reopen after closing
the writer processes. Only owned synthetic orders and the pinned library.
"""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import struct
import sys
import tempfile

from check_column_order_receipts import SEED, Info, Native, U, inspect, setup
from check_first_order_compact import fields
from check_mixed_order_recovery import configure
from check_order_column_handoff import publication, two_reopens
from check_order_line_receipts import HEAD, Table, separate, span
from check_order_release import inventory
from check_writer_recovery import COUNT, TX_BYTES, orders, run
from owned_project_state import snapshot


LAST = (91001, -1103)
ABSENT = (999, 91002)


def insert_one(lib, project):
    table = Table(lib, project, HEAD)
    call = configure(table.lib, "insert_row", *table.fields, C.c_char_p, U, C.POINTER(Info))
    row = struct.pack("<Qq", *LAST)
    result = Info()
    rc = call(*table.address, *span(row), C.byref(result))
    assert rc == 0 and (result.rows, result.epoch, result.locked) == (len(SEED) + COUNT + 1, 4, 0)
    return fields(result)


def first_open(lib, project, expected):
    db = Native(lib, project)
    with db.reader() as current:
        return inspect(db, current, expected, 4, ABSENT)


def exercise(lib, project):
    setup(lib, project, 512)
    db = Native(lib, project)
    not_yet = (orders(5)[0][0], LAST[0])
    with db.reader() as held:
        initial = inspect(db, held, SEED, 2, not_yet)
        accepted = run(lib, project, "commit", 5)
        assert accepted == dict(batch=5, epoch=3, rows=len(SEED) + COUNT)
        before = publication(project)
        assert before == (2, TX_BYTES)
        receipt = separate(insert_one, lib, project)
        after = publication(project)
        # Pin this build: the new manifest includes the prefix but its old
        # WAL still exists. A later reader must not apply the prefix twice.
        assert receipt == (len(SEED) + COUNT + 1, 2, 4, 0)
        assert after == (4, TX_BYTES)
        assert inspect(db, held, SEED, 2, not_yet) == initial
    rows = SEED + tuple(orders(5)) + (LAST,)
    state = snapshot(project)
    current = separate(first_open, lib, project, rows)
    post_read = publication(project)
    housekeeping = state != snapshot(project)
    assert post_read == (4, 0) and housekeeping
    two_reopens(lib, project, rows, 4, ABSENT, current)
    return dict(earlier=initial, tx_commit=accepted, insert_row=receipt,
                full_reopen=current, manifest_and_wal_bytes=dict(before_insert=before,
                after_insert=after, after_first_open=post_read),
                first_open_changed_files=housekeeping, extra_unchanged_reopens=2)


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("requires Linux, assertions and normal durability")
    parser = argparse.ArgumentParser(description=__doc__)
    for item in ("lib", "sci", "work"):
        parser.add_argument(item, type=Path)
    args = parser.parse_args()
    lib, sci, parent = (p.resolve(strict=True) for p in (args.lib, args.sci, args.work))
    pins = inventory(lib, sci)
    with tempfile.TemporaryDirectory(prefix="owned-native-single-", dir=parent) as tmp:
        observed = exercise(lib, Path(tmp))
    print(json.dumps(dict(scope="ordinary Linux single table, no interruption or fault",
                          pins=pins, observed=observed,
                          insert_receipt_fields=["rows", "segments", "epoch", "locked"]),
                     sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
