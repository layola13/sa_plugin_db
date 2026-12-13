"""Independent synthetic books, compared offline by business key and actual API reads.

Run: python3 -B verification/check_sqlite_native_orders.py LIBDB WORK
No input database is accepted. Creation is separate from read-only comparison;
no data is transferred between engines or read from a running application.
"""
from contextlib import closing
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import platform
import sqlite3
import struct
import tempfile

from check_order_line_receipts import FORMATS, HEAD, LINES, TABLES, Snapshot, Table, separate, sha
from check_sqlite_order_preflight import D, H, create
from order_native_builds import INDEXES
from owned_project_state import snapshot
from sqlite_order_preflight import image, inspect, reconcile


# Source: explicit, independently accounted header and line records.
SQL_ROWS = {
    HEAD: ((117, 1300), (311, -150), (401, 0), (9007199254741001, 700)),
    LINES: ((117, 1, 1600), (117, 2, -300), (117, 3, 0), (311, 1, -150),
            (401, 1, 0), (9007199254741001, 1, 410), (9007199254741001, 2, 290)),
}
LARGE = (1 << 53) + 9
# Independent business verdicts, not derived from comparing the two scans.
# Missing is distinct from an order or detail of zero cents.
EXPECTED = {
    "different_row_order": ({}, {}),
    "reallocated": ({"117": [1300, 1400], str(LARGE): [700, 600]},
                    {"117/1": [1600, 1700], f"{LARGE}/2": [290, 190]}),
    "same_headers_new_split": ({}, {"117/1": [1600, 1650], "117/2": [-300, -350]}),
    "same_headers_zero_detail_moved": ({}, {"117/3": [0, None], "311/2": [None, 0]}),
    "zero_order_reissued": ({"401": [0, None], "404": [None, 0]},
                            {"401/1": [0, None], "404/1": [None, 0]}),
}


def native_rows(case):
    """Target-side synthetic postings, independent of the SQLite file and rows."""
    parts = {LARGE: (410, 290), 401: (0,), 117: (1600, -300, 0), 311: (-150,)}
    if case == "reallocated":
        parts[117], parts[LARGE] = (1700, -300, 0), (410, 190)
    elif case == "same_headers_new_split":
        parts[117] = (1650, -350, 0)
    elif case == "same_headers_zero_detail_moved":
        parts[117], parts[311] = (1600, -300), (-150, 0)
    elif case == "zero_order_reissued":
        parts[404] = parts.pop(401)
    else:
        assert case == "different_row_order"
    return {HEAD: tuple((key, sum(values)) for key, values in parts.items()),
            LINES: tuple((key, i, values[i - 1]) for key, values in parts.items()
                         for i in range(len(values), 0, -1))}


def prepare_native(lib, folder, case):
    assert sha(lib) == INDEXES
    folder.mkdir()
    entries = native_rows(case)
    for name in TABLES:
        table = Table(lib, folder, name)
        table.setup()
        assert table.write(entries[name]) == {"table": name, "epoch": 2, "rows": len(entries[name])}
    # Small, synchronously published test rows only. No live target or cutover.


def check_scan(name, rows, points):
    positions = {row[:-1]: i for i, row in enumerate(rows)}
    assert len(rows) == len(positions) and positions.keys() <= points.keys(), name
    for key, row in points.items():
        assert row == (rows[positions[key]] if key in positions else None), (name, key)
    return {key: None if row is None else row[-1] for key, row in points.items()}


def sqlite_read(source, digest, work, probes):
    before = snapshot(source.parent)
    data, _ = image(source)
    assert hashlib.sha256(data).hexdigest() == digest
    keys = {HEAD: "ID=?", LINES: "ORDERID=? AND LINE=?"}
    plans, scans, values = {}, {}, {}
    # SQLite may create WAL auxiliary files in scratch, never at source.
    with tempfile.TemporaryDirectory(dir=work, prefix="read-") as area:
        copy = Path(area) / "closed.db"
        copy.write_bytes(data)
        with closing(sqlite3.connect(copy.as_uri() + "?mode=ro", uri=True,
                                     isolation_level=None)) as db:
            assert inspect(db)["status"] == "exact_rows"  # starts one query-only read transaction
            for name in TABLES:
                scans[name] = tuple(db.execute(f"SELECT * FROM {name} NOT INDEXED ORDER BY rowid"))
                assert scans[name] == SQL_ROWS[name]
                query = f"SELECT * FROM {name} WHERE {keys[name]}"
                plans[name] = [r[-1] for r in db.execute("EXPLAIN QUERY PLAN " + query, probes[name][0])]
                token = "INTEGER PRIMARY KEY" if name == HEAD else "USING INDEX"
                assert any("SEARCH " in line and token in line for line in plans[name]), plans[name]
                points = {}
                for key in probes[name]:
                    found = db.execute(query, key).fetchall()
                    assert len(found) <= 1
                    points[key] = found[0] if found else None
                values[name] = check_scan(name, scans[name], points)
            assert db.in_transaction
        assert copy.read_bytes() == data
    assert snapshot(source.parent) == before
    return scans, values, plans


def native_read(lib, folder, probes):
    assert sha(lib) == INDEXES
    scans, values = {}, {}
    ptr, u = C.c_void_p, C.c_uint64
    for name in TABLES:
        table, handle, info = Table(lib, folder, name), ptr(), Snapshot()
        table.call("open_read_table", (*table.fields, C.POINTER(ptr)), *table.address, C.byref(handle))
        try:
            table.call("snapshot_info_handle", (ptr, C.POINTER(Snapshot)), handle, C.byref(info))
            fmt = struct.Struct(FORMATS[name])
            assert (info.epoch, info.width, info.columns) == (2, fmt.size, 1 + len(table.columns))
            assert info.rows <= 128

            def row_at(position):
                assert position < info.rows
                out = C.create_string_buffer(fmt.size)
                table.call("get_row_handle", (ptr, u, ptr, u), handle, position, out, fmt.size)
                return fmt.unpack(out.raw)

            scans[name] = tuple(row_at(i) for i in range(info.rows))
            points = {}
            op = "find_u64_handle" if name == HEAD else "find_u64_pair_handle"
            sig = (ptr,) + (u,) * (2 * len(table.columns)) + (C.POINTER(u),) * 2
            for key in probes[name]:
                hit, position = u(2), u()
                table.call(op, sig, handle, *table.columns, *key, C.byref(hit), C.byref(position))
                assert hit.value in (0, 1)
                points[key] = row_at(position.value) if hit.value else None
            values[name] = check_scan(name, scans[name], points)
        finally:
            table.call("close_read_table", (ptr,), handle)
    return scans, values


def diff(left, right):
    assert left.keys() == right.keys()
    return {"/".join(map(str, k)): [left[k], right[k]] for k in sorted(left) if left[k] != right[k]}


def exercise(lib, area):
    source = area / "sqlite" / "orders.sqlite"
    source.parent.mkdir()
    digest = create(source, H, D, SQL_ROWS[HEAD], SQL_ROWS[LINES])
    # Probe both sides of a one-sided key, plus misses not present in either book.
    keys = {HEAD: {(999,), (LARGE - 1,)}, LINES: {(999, 1), (117, 4), (LARGE, 3)}}
    for case in EXPECTED:
        separate(prepare_native, lib, area / case, case)
        for name in TABLES:
            keys[name].update(row[:-1] for row in native_rows(case)[name])
    probes = {name: sorted(keys[name]) for name in TABLES}
    source_rows, left, plans = separate(sqlite_read, source, digest, area, probes)
    assert separate(sqlite_read, source, digest, area, probes) == (source_rows, left, plans)
    outcomes = {}
    for case, expected in EXPECTED.items():
        folder = area / case
        before = snapshot(folder)
        rows, right = separate(native_read, lib, folder, probes)
        assert snapshot(folder) == before
        assert separate(native_read, lib, folder, probes) == (rows, right)
        assert snapshot(folder) == before
        assert rows == native_rows(case)
        errors = set()
        reconcile(rows[HEAD], rows[LINES], errors)
        assert not errors  # Both books separately balance, even when they disagree.
        for name in TABLES:
            assert len(rows[name]) == len(source_rows[name])
            assert sum(r[-1] for r in rows[name]) == sum(r[-1] for r in source_rows[name]) == 1850
            assert [r[:-1] for r in rows[name]] != [r[:-1] for r in source_rows[name]]
        delta = tuple(diff(left[name], right[name]) for name in TABLES)
        assert delta == expected
        match = not any(delta)
        assert match == all(sorted(rows[n]) == sorted(source_rows[n]) for n in TABLES)
        outcomes[case] = {"result": "equal" if match else "stop",
                          "order_diff": delta[0], "detail_diff": delta[1]}
    return {"cases": outcomes, "difference_values": ["sqlite_cents", "native_cents"],
            "null_means": "absent key; both books have only non-null integer fields",
            "per_book": {"orders": 4, "lines": 7, "total_cents": 1850, "independent_reads": 2,
                         "point_hits_per_read": 11,
                         "point_misses_per_read": sum(map(len, probes.values())) - 11},
            "sqlite": sqlite3.sqlite_version, "sqlite_point_plans": plans, "native_library": INDEXES,
            "order_comparison": "SQLite rowid order vs native row positions differ for both tables",
            "closed_sources_unchanged_excluding_atime": True, "data_transfer": False,
            "native_cross_table_transaction": False, "activation": False}


if __name__ == "__main__":
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires Linux x86-64 and assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary native durability only")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("libdb", type=Path)
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    lib = args.libdb.resolve(strict=True)
    assert sha(lib) == INDEXES
    with tempfile.TemporaryDirectory(dir=args.work.resolve(strict=True), prefix="two-engines-") as tmp:
        print(json.dumps(exercise(lib, Path(tmp)), indent=2, sort_keys=True))
