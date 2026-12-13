"""Exercise the preflight CLI against fresh, ordinarily closed synthetic WAL books."""
from collections import Counter
from contextlib import closing
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

from check_order_line_receipts import BATCHES, FORMATS, HEAD, LINES, SCHEMAS
from check_order_sqlite_reference import connect, setup
from owned_project_state import snapshot


HERE = Path(__file__).resolve().parent
TOOL = HERE / "sqlite_order_preflight.py"
H = "CREATE TABLE Orders_2026 (ID INTEGER PRIMARY KEY, TOTAL INTEGER NOT NULL)"
D = ("CREATE TABLE OrderLines_2026 (ORDERID INTEGER NOT NULL, LINE INTEGER NOT NULL, "
     "CENTS INTEGER NOT NULL, PRIMARY KEY (ORDERID, LINE), "
     "FOREIGN KEY (ORDERID) REFERENCES Orders_2026(ID) DEFERRABLE INITIALLY DEFERRED)")
NO_FK = D.split(", FOREIGN KEY")[0] + ")"
LIMIT = (1 << 63) - 1


def cases():
    # Arbitrary non-seed IDs; do not compare only order count or net amount.
    heads = [(8, 1200), (7, -120), (20, 0)]
    lines = [(8, 2, -300), (7, 1, -120), (8, 1, 1500), (20, 1, 0)]
    yield "same_net_wrong_orders", H, D, [(8, 1300), (7, -220), (20, 0)], lines, "per_order_cents_mismatch"
    yield "missing_zero_detail", H, D, heads, lines[:-1], "missing_details"
    yield "gap", H, D, heads, [(8, 3, -300)] + lines[1:], "nonconsecutive_line_numbers"
    yield "orphan", H, NO_FK, heads, lines + [(22, 1, 0)], "orphan_detail"
    yield "missing_fk", H, NO_FK, heads, lines, "review_detail_reference"
    yield "null", H.replace(" NOT NULL", ""), D, [(7, None)], [(7, 1, 0)], HEAD + ".TOTAL.null"
    yield "nullable_ddl", H.replace(" NOT NULL", ""), D, heads, lines, HEAD + ".review_ddl"
    yield "fraction", H, D, [(7, 12)], [(7, 1, 12.5)], LINES + ".CENTS.real"
    yield "text_amount", H, D, [(7, "to quote")], [(7, 1, 0)], HEAD + ".TOTAL.text"
    yield "negative_key", H, D, [(-1, 5)], [(-1, 1, 5)], HEAD + ".negative_unsigned_key"
    yield "note", H[:-1] + ", NOTE TEXT UNIQUE)", D, [
        (8, 1200, "已记账"), (7, -120, ""), (20, 0, None)], lines, HEAD + ".unmapped_column"
    # Legitimate earlier schemas that did not impose one or both unique keys.
    loose = NO_FK.split(", PRIMARY KEY")[0] + ")"
    yield "missing_key", H, loose, heads, lines, LINES + ".missing_declared_key"
    yield "repeat_line", H, loose, [(7, 100)], [(7, 1, 50)] * 2, LINES + ".duplicate_business_key"
    yield ("repeat_id", H.replace("PRIMARY KEY", "NOT NULL"), loose,
           heads + heads[:1], lines, HEAD + ".duplicate_business_key")
    yield "large_integers", H.replace("PRIMARY KEY", "NOT NULL UNIQUE"), D.replace("PRIMARY KEY", "UNIQUE"), [
        (LIMIT, LIMIT), (901, LIMIT), (1234, -1 - LIMIT), (999, 10)], [
        (901, 1, LIMIT), (1234, 1, -1 - LIMIT), (LIMIT, 1, LIMIT), (999, 1, 10)], None
    for n in (128, 129):
        yield f"count_{n}", H, D, [(i, -i) for i in range(1, n + 1)], [
            (i, 1, -i) for i in range(1, n + 1)], None if n == 128 else HEAD + ".over_capacity"


def create(file, header, detail, heads, lines):
    with closing(connect(file, create=True)) as db:
        if header is None:
            setup(db)  # The same schema and order set used by the SQLite transaction oracle.
        else:
            db.execute("BEGIN")
            db.execute(header)
            db.execute(detail)
            placeholders = ",".join("?" for _ in heads[0])
            db.executemany(f"INSERT INTO Orders_2026 VALUES ({placeholders})", heads)
            db.executemany("INSERT INTO OrderLines_2026 VALUES (?,?,?)", lines)
            db.execute("COMMIT")
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone() == (0, 0, 0)
    assert list(file.parent.iterdir()) == [file]
    return hashlib.sha256(file.read_bytes()).hexdigest()


def run(source, work, digest, status):
    before = snapshot(source.parent)
    command = [sys.executable, "-B", str(TOOL), str(source), str(work)]
    if digest is not None:
        command.extend(["--closed-sha256", digest])
    call = subprocess.run(command, text=True, capture_output=True, timeout=20)
    assert snapshot(source.parent) == before and not list(work.iterdir())
    assert call.returncode == {"exact_rows": 0, "needs_policy": 2, "rejected": 3,
                               "unverified": 4}[status], (call.returncode, call.stdout, call.stderr)
    report = json.loads(call.stdout)
    assert report["status"] == status and report["migration_ready"] is False
    assert ("row_sha256" in report) == (status == "exact_rows")
    if status != "unverified":
        assert report["closed_sha256"] == digest
    return report


def row_hash(rows):
    # Independent ordered serialization: last field is always signed cents.
    data = b"".join(n.to_bytes(8, "little", signed=i == len(row) - 1)
                    for row in sorted(rows) for i, n in enumerate(row))
    return hashlib.sha256(data).hexdigest()


def check(area):
    assert FORMATS == {HEAD: "<Qq", LINES: "<QQq"}
    assert all(s.startswith(b"#def MAX_ROWS = 128\n") for s in SCHEMAS.values())
    seed = [sum(BATCHES[n], ()) for n in (HEAD, LINES)]
    work = area / "inspection"
    work.mkdir()
    review = {"note", "nullable_ddl", "missing_fk", "missing_key"}
    seen = {}
    for name, h, d, orders, lines, reason in [("prior_book", None, None, *seed, None), *cases()]:
        source = area / name / "closed.sqlite"
        source.parent.mkdir()
        digest = create(source, h, d, orders, lines)
        status = "needs_policy" if name in review else "rejected" if reason else "exact_rows"
        report = run(source, work, digest, status)
        if reason:
            assert reason in report["policy" if name in review else "rejected"]
            seen[name] = {"status": status, "observed": reason}
        else:
            assert report["row_sha256"] == {HEAD: row_hash(orders), LINES: row_hash(lines)}
            key = "unique" if name == "large_integers" else "primary"
            assert all(s["source_key"] == key for s in report["tables"].values())
            assert report["tables"][HEAD]["native_unique_columns"] == ["ID"]
            assert report["tables"][LINES]["native_unique_columns"] == ["ORDERID", "LINE"]
            total = str(sum(v for _, v in orders))
            assert report["total_cents_decimal"] == total
            seen[name] = {"status": status, "rows": [len(orders), len(lines)],
                          "total_cents_decimal": total, "row_sha256": report["row_sha256"]}
        if name == "prior_book":
            native = json.loads((HERE / "evidence/order-maintenance.json").read_bytes())
            assert report["row_sha256"][HEAD] == native["small"]["assessed"]["sha256"]
            first_digest = digest
            assert run(source, work, None, "unverified")["reason"] == "owner_digest_required"
            seen["no_digest"] = {"status": "unverified", "observed": "owner_digest_required"}
        if name == "note":
            column = report["tables"][HEAD]["storage"]["NOTE"]
            assert column == {"null": 1, "empty_text": 1, "text": 1}
            assert HEAD + ".additional_unique_rule" in report["policy"]
            seen[name]["unmapped_values"] = column
        if name == "large_integers":
            assert int(total) > LIMIT
            assert run(source, work, first_digest, "unverified")["reason"] == "owner_digest_mismatch"
            seen["other_book_digest"] = {"status": "unverified", "observed": "owner_digest_mismatch"}
    return {"cases": seen, "counts": dict(Counter(r["status"] for r in seen.values())),
            "source_directories_unchanged_excluding_atime": True, "sqlite": sqlite3.sqlite_version,
            "writer_settings_checked_when_created": "WAL/FULL foreign_keys=ON",
            "real_migration_or_activation": False, "native_database_opened": False}


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("requires Python assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    with tempfile.TemporaryDirectory(dir=parser.parse_args().work, prefix="owned-closed-orders-") as tmp:
        print(json.dumps(check(Path(tmp)), indent=2, sort_keys=True))
