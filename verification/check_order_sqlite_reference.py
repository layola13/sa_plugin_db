"""Test-only SQLite reference for the two-table order visibility contract.

A single private SQLite database per schedule, no ATTACH or migration. This
compares business views only: SQLite does not implement the proposed root
receipt and sa_plugin_db does not yet have this transaction. No timing.
"""
import argparse
from contextlib import closing, ExitStack
from itertools import permutations, product
import json
from pathlib import Path
import sqlite3
import tempfile

from model_order_generation import BASE, PARTS


HEADERS = "SELECT ID, TOTAL FROM Orders_2026 ORDER BY ID"
DETAILS = "SELECT ORDERID, LINE, CENTS FROM OrderLines_2026 ORDER BY ORDERID, LINE"
HEADER = "INSERT INTO Orders_2026 VALUES (?, ?)"
LINE = "INSERT INTO OrderLines_2026 VALUES (?, ?, ?)"


def connect(file, create=False):
    db = sqlite3.connect(file, isolation_level=None)
    db.execute("PRAGMA temp_store = MEMORY")
    db.execute("PRAGMA foreign_keys = ON")
    if create:
        db.execute("PRAGMA journal_mode = WAL").fetchone()
    db.execute("PRAGMA synchronous = FULL")
    assert db.execute("PRAGMA journal_mode").fetchone() == ("wal",)
    assert db.execute("PRAGMA synchronous").fetchone() == (2,)
    assert db.execute("PRAGMA foreign_keys").fetchone() == (1,)
    assert db.execute("PRAGMA database_list").fetchall() == [(0, "main", str(file))]
    return db


def setup(writer):
    writer.execute("BEGIN IMMEDIATE")
    writer.execute("CREATE TABLE Orders_2026 (ID INTEGER PRIMARY KEY, TOTAL INTEGER NOT NULL)")
    writer.execute("""CREATE TABLE OrderLines_2026 (
        ORDERID INTEGER NOT NULL, LINE INTEGER NOT NULL, CENTS INTEGER NOT NULL,
        PRIMARY KEY (ORDERID, LINE),
        FOREIGN KEY (ORDERID) REFERENCES Orders_2026(ID) DEFERRABLE INITIALLY DEFERRED)""")
    writer.executemany(HEADER, BASE.headers)
    writer.executemany(LINE, BASE.lines)
    writer.execute("COMMIT")


def expected(keys):
    headers, details = BASE.headers, BASE.lines
    if 305 in keys:
        headers += ((305, 420),)
        details += ((305, 1, 500), (305, 2, -80))
    if 306 in keys:
        headers += ((306, 0),)
        details += ((306, 1, 0),)
    return headers, details


def check(db, keys):
    assert db.in_transaction
    pair = (tuple(db.execute(HEADERS)), tuple(db.execute(DETAILS)))
    assert pair == expected(keys), keys
    assert {k for k, _, _ in pair[1]} == set(dict(pair[0]))
    for key, total in pair[0]:
        assert sum(c for k, _, c in pair[1] if k == key) == total
    return pair


def fresh(file, keys):
    with closing(connect(file)) as db:
        db.execute("BEGIN")
        pair = check(db, keys)
        db.execute("COMMIT")
        return pair


def trace(file, stages, choices):
    accepted, held = (), []
    with ExitStack() as stack:
        writer = stack.enter_context(closing(connect(file, create=True)))
        setup(writer)
        for key, parts, commit in zip((305, 306), stages, choices, strict=True):
            reader = stack.enter_context(closing(connect(file)))
            reader.execute("BEGIN")
            # Opening a connection alone does not pin the read generation.
            # Read the headers now, but not the lines until after resolution.
            assert tuple(reader.execute(HEADERS)) == expected(accepted)[0]
            held.append((reader, accepted))
            writer.execute("BEGIN IMMEDIATE")
            for n, amount in parts:
                if n is None:
                    writer.execute(HEADER, (key, amount))
                else:
                    writer.execute(LINE, (key, n, amount))
                fresh(file, accepted)
            check(writer, accepted + (key,))
            writer.execute("COMMIT" if commit else "ROLLBACK")
            if commit:
                accepted += (key,)
            fresh(file, accepted)
            for pinned, at_open in held:
                assert tuple(pinned.execute(DETAILS)) == expected(at_open)[1]
                check(pinned, at_open)
        for reader, _ in held:
            reader.execute("COMMIT")
    # Closed/reopened connections in one process, not a power-loss test.
    headers, details = fresh(file, accepted)
    assert fresh(file, accepted) == (headers, details)
    with closing(connect(file)) as db:
        assert db.execute("PRAGMA quick_check").fetchall() == [("ok",)]
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
    return {"headers": len(headers), "lines": len(details), "total_cents": sum(v for _, v in headers)}


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    work = parser.parse_args().work.resolve(strict=True)
    fixture = Path(__file__).parent / "evidence/order-generation-model.json"
    model = json.loads(fixture.read_bytes())
    results = {}
    count = 0
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-sqlite-order-control-") as folder:
        for choices in product((False, True), repeat=2):
            key = "/".join("commit" if outcome else "rollback" for outcome in choices)
            target = model["outcomes"][key]
            cases = 0
            for stages in product(*(permutations(PARTS[k]) for k in (305, 306))):
                path = Path(folder) / f"orders-{count}.db"
                assert not path.exists()
                result = trace(path, stages, choices)
                assert result == {k: target[k] for k in ("headers", "lines", "total_cents")}
                count += 1
                cases += 1
            assert cases == target["staging_orders"] == 12
            results[key] = {**result, "staging_orders": cases}
    assert count == model["schedules"] == 48
    print(json.dumps({"sqlite": sqlite3.sqlite_version, "journal_mode": "wal",
                      "synchronous": "FULL", "database_files_per_schedule": 1,
                      "deferred_header_key": True, "schedules": count, "outcomes": results,
                      "fresh_connection_reopens_per_schedule": 2, "held_views_per_schedule": 2,
                      "scope": "SQLite-only logical reference, not a native implementation or benchmark"},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
