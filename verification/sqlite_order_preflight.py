"""Read-only source check for the two fixed native order tables, NOT an importer.

Only trusted, synthetic, fully checkpointed and closed single-file SQLite copies.
Use a separate local work folder and the digest retained by the snapshot owner:
  python3 -B verification/sqlite_order_preflight.py CLOSED_COPY WORK \
      --closed-sha256 SHA
Exit 0: exact existing row values only; 2: explicit policy required;
3: cannot represent/reconcile this book; 4: input or evidence unverified.
"""
from collections import Counter, defaultdict
from contextlib import closing
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import struct
import tempfile

HEAD = "Orders_2026"
ITEM = "OrderLines_2026"
LAYOUT = {HEAD: ("ID", "TOTAL"), ITEM: ("ORDERID", "LINE", "CENTS")}
PACK = {HEAD: "<Qq", ITEM: "<QQq"}
MAX_BYTES, MAX_ROWS = 4 * 1024 * 1024, 128
EXIT = {"exact_rows": 0, "needs_policy": 2, "rejected": 3, "unverified": 4}


class Unverified(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Unverified(reason)


def image(file):
    """No SQLite connection, lock, checkpoint or sidecar at the input location."""
    for suffix in ("-wal", "-shm", "-journal"):
        require(not os.path.lexists(str(file) + suffix), "not_a_closed_standalone_copy")
    meta = file.lstat()
    require(stat.S_ISREG(meta.st_mode) and 0 < meta.st_size <= MAX_BYTES, "file_profile")
    with file.open("rb") as f:
        require(os.path.samestat(meta, os.fstat(f.fileno())), "source_changed")
        data = f.read(MAX_BYTES + 1)
    require(len(data) == meta.st_size, "source_changed")
    stamp = (meta.st_dev, meta.st_ino, meta.st_mode, meta.st_nlink, meta.st_size,
             meta.st_mtime_ns, meta.st_ctime_ns)
    return data, stamp


def shape(sql):
    # Small allowlist of plain, unquoted DDL; never evaluate DDL as SQL.
    return re.sub(r"\s*([(),])\s*", r"\1", " ".join(sql.upper().split()))


def profile(name, sql):
    if name == HEAD:
        for key in ("PRIMARY KEY", "NOT NULL UNIQUE"):
            if shape(sql) == shape(f"CREATE TABLE Orders_2026 "
                                   f"(ID INTEGER {key}, TOTAL INTEGER NOT NULL)"):
                return key
    else:
        for key in ("PRIMARY KEY", "UNIQUE"):
            if shape(sql) == shape(f"""CREATE TABLE OrderLines_2026 (
                  ORDERID INTEGER NOT NULL, LINE INTEGER NOT NULL, CENTS INTEGER NOT NULL,
                  {key} (ORDERID, LINE), FOREIGN KEY (ORDERID) REFERENCES Orders_2026(ID)
                  DEFERRABLE INITIALLY DEFERRED)"""):
                return key
    return None


def storage(value):
    if value == "":
        return "empty_text"
    return {int: "integer", type(None): "null", float: "real", str: "text", bytes: "blob"}[type(value)]


def read_table(db, name, ddl, policy, errors):
    names = LAYOUT[name]
    columns = list(db.execute(f"PRAGMA table_xinfo({name})"))
    require(columns and len(columns) <= 16 and all(c[6] == 0 for c in columns),
            "ordinary_visible_columns_required")
    labels = [c[1].upper() for c in columns]
    require(all(k in labels for k in names), "missing_business_column")
    declared = profile(name, ddl)
    if not declared:
        policy.add(name + ".review_ddl")
    # A rowid INTEGER PRIMARY KEY has no separate autoindex.
    primary = tuple(c[1].upper() for c in sorted(columns, key=lambda c: c[5]) if c[5])
    unique = []
    for _, idx, is_unique, origin, partial in db.execute(f"PRAGMA index_list({name})"):
        if not is_unique or partial:
            policy.add(name + ".additional_index")
            continue
        cols = tuple(c[0] for c in db.execute(
            "SELECT upper(name) FROM pragma_index_info(?) ORDER BY seqno", (idx,)))
        unique.append((origin, cols))
    keys = names[:-1]
    has_unique = any(cols == keys for _, cols in unique)
    if primary != keys and not has_unique:
        policy.add(name + ".missing_declared_key")
    if any(cols != keys for _, cols in unique) or len(unique) > 1:
        policy.add(name + ".additional_unique_rule")
    if declared == "PRIMARY KEY":
        require(primary == keys and (name == HEAD or ("pk", keys) in unique),
                "unverified_primary_key")
    elif declared:
        require(not primary and ("u", keys) in unique, "unverified_unique_key")

    raw = list(db.execute(f"SELECT * FROM {name} LIMIT ?", (MAX_ROWS + 1,)))
    if len(raw) > MAX_ROWS:
        errors.add(name + ".over_capacity")
        return None, {"rows_at_least": MAX_ROWS + 1}
    observations = {}
    for i, column in enumerate(labels):
        counts = Counter(storage(row[i]) for row in raw)
        observations[column] = dict(counts)
        if column not in names:
            policy.add(name + ".unmapped_column")
        else:
            for kind in counts.keys() - {"integer"}:
                errors.add(name + "." + column + "." + kind)
    positions = [labels.index(c) for c in names]
    rows = [tuple(r[i] for i in positions) for r in raw]
    if any(type(v) is not int for r in rows for v in r):
        rows = None  # No implicit conversion of text, real, bytes or NULL.
    elif any(k < 0 for r in rows for k in r[:-1]):
        errors.add(name + ".negative_unsigned_key")
        rows = None
    elif len({r[:-1] for r in rows}) != len(rows):
        errors.add(name + ".duplicate_business_key")
        rows = None
    return rows, {"rows": len(raw), "storage": observations, "source_key": "primary" if primary == keys else "unique" if has_unique else None,
                  "native_unique_columns": list(keys)}


def reconcile(headers, lines, errors):
    totals, groups = dict(headers), defaultdict(list)
    for order, number, cents in sorted(lines):
        groups[order].append((number, cents))
    if groups.keys() - totals.keys():
        errors.add("orphan_detail")
    if totals.keys() - groups.keys():
        errors.add("missing_details")
    for order, parts in groups.items():
        if [n for n, _ in parts] != list(range(1, len(parts) + 1)):
            errors.add("nonconsecutive_line_numbers")
        # Python integers keep per-order sums exact, even outside signed i64.
        if order in totals and totals[order] != sum(v for _, v in parts):
            errors.add("per_order_cents_mismatch")


def project(name, rows):
    # Hash sorted fixed-width business values, not physical order or a DB file.
    fmt = struct.Struct(PACK[name])
    digest = hashlib.sha256()
    for row in sorted(rows):
        encoded = fmt.pack(*row)
        require(fmt.unpack(encoded) == row, "nonroundtripping_fixed_value")
        digest.update(encoded)
    return digest.hexdigest()


def inspect(db):
    db.execute("PRAGMA temp_store=MEMORY")
    db.execute("PRAGMA foreign_keys=ON")
    db.execute("PRAGMA query_only=ON")
    require(db.execute("PRAGMA query_only").fetchone() == (1,), "query_only_unavailable")
    require(db.execute("PRAGMA foreign_keys").fetchone() == (1,), "foreign_keys_unavailable")
    db.execute("BEGIN")
    require(db.execute("PRAGMA journal_mode").fetchone() == ("wal",), "expected_wal_book")
    policy, errors = set(), set()
    objects = list(db.execute("SELECT type,name,sql FROM sqlite_schema LIMIT 33"))
    require(len(objects) <= 32, "too_many_schema_objects")
    tables = {n: sql for kind, n, sql in objects if kind == "table"}
    require(all(n in tables for n in LAYOUT), "two_order_tables_required")
    ordinary = {t[1] for t in db.execute("PRAGMA table_list") if t[0] == "main" and t[2] == "table"}
    require(LAYOUT.keys() <= ordinary, "ordinary_tables_required")
    if any(not (kind == "table" and n in LAYOUT or kind == "index" and sql is None)
           for kind, n, sql in objects):
        policy.add("additional_schema_objects")
    require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "integrity_unverified")
    fk = list(db.execute("PRAGMA foreign_key_list(OrderLines_2026)"))
    if len(fk) != 1 or tuple((s or "").upper() for s in fk[0][2:5]) != (HEAD.upper(), "ORDERID", "ID"):
        policy.add("review_detail_reference")
    if db.execute("PRAGMA foreign_key_check").fetchone() is not None:
        errors.add("inconsistent_source_reference")
    values, evidence = {}, {}
    for name in LAYOUT:
        values[name], evidence[name] = read_table(db, name, tables[name], policy, errors)
    if all(v is not None for v in values.values()):
        reconcile(values[HEAD], values[ITEM], errors)
    result = {"status": "rejected" if errors else "needs_policy" if policy else "exact_rows",
              "rejected": sorted(errors), "policy": sorted(policy), "tables": evidence}
    if not errors and not policy:
        result["row_sha256"] = {n: project(n, rows) for n, rows in values.items()}
        result["total_cents_decimal"] = str(sum(v for _, v in values[HEAD]))
    require(db.in_transaction, "read_view_unverified")
    return result


def preflight(source, work, closed_sha256):
    base = {"profile": "native-order-row-v1", "migration_ready": False,
            "not_proven": ["generated_ids", "foreign_key_enforcement", "atomic_pair",
                           "activation_or_rollback", "historical_sync_mode"]}
    try:
        require(re.fullmatch("[0-9a-f]{64}", closed_sha256 or ""), "owner_digest_required")
        require(not source.is_symlink(), "regular_copy_required")
        file, work = source.resolve(strict=True), work.resolve(strict=True)
        require(work.is_dir() and not work.is_relative_to(file.parent), "separate_scratch_required")
        data, stamp = image(file)
        require(hashlib.sha256(data).hexdigest() == closed_sha256, "owner_digest_mismatch")
        # In WAL mode SQLite may create sidecars even on a read-only open.
        # Use its normal locking protocol in a disposable private work folder only.
        with tempfile.TemporaryDirectory(dir=work, prefix="sqlite-order-read-") as folder:
            copy = Path(folder) / "review.sqlite"
            with copy.open("xb") as out:
                out.write(data)
            with closing(sqlite3.connect(copy.as_uri() + "?mode=ro", uri=True,
                                         isolation_level=None)) as db:
                report = inspect(db)
            require(copy.read_bytes() == data, "scratch_image_changed")
        require(image(file) == (data, stamp), "source_changed")
        return {**base, **report, "closed_sha256": closed_sha256}
    except Unverified as exc:
        return {**base, "status": "unverified", "reason": str(exc)}
    except (OSError, sqlite3.Error, UnicodeError):
        return {**base, "status": "unverified", "reason": "read_not_verified"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("closed_copy", type=Path)
    parser.add_argument("work", type=Path)
    parser.add_argument("--closed-sha256", help="owner digest for a closed, checkpointed copy")
    args = parser.parse_args()
    result = preflight(args.closed_copy, args.work, args.closed_sha256)
    print(json.dumps(result, indent=2, sort_keys=True))
    raise SystemExit(EXIT[result["status"]])


if __name__ == "__main__":
    main()
