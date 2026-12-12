"""Read-only, opt-in verification of one ordered correction per table.

Input references and both independent digests are supplied by the trusted
owner of the frozen local test set. No database loading, storage writes,
restore action, replay of transactions or product command.
"""
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
import struct

from verify_order_snapshot_set import (Different, HEAD, LINES, MAX_PACKAGE_BYTES, MAX_ROWS,
    MIB, SCHEMAS, TABLES, Unknown, is_hash, keys, ledger, number, package, pinned_record,
    require, verify)


@dataclass(frozen=True)
class Pair:
    catalog: Path
    set_sha256: str
    receipts: Path
    cutoff_sha256: str
    orders: Path
    details: Path


@dataclass(frozen=True)
class History:
    path: Path | None
    sha256: str | None


def corrected(base, book, epochs, initial, history):
    """Apply ordinary before/after amounts in memory, never in the database."""
    require(history and history.path and is_hash(history.sha256))
    try:
        record = pinned_record(history.path, history.sha256, "different-history")
    except Different:
        raise Unknown from None
    keys(record, "version", "book", "base_cutoff_sha256", "updates")
    require(record["version"] == "owned-order-amounts/1")
    require(record["book"] == book and record["base_cutoff_sha256"] == base.cutoff_sha256)
    updates = record["updates"]
    require(type(updates) is list and len(updates) == 2)
    result = {name: [r.copy() for r in initial[name]] for name in TABLES}
    for sequence, (name, tx) in enumerate(zip(TABLES, updates, strict=True), 1):
        keys(tx, "sequence", "receipt", "changes")
        require(number(tx["sequence"], 1, 2) == sequence)
        reply = tx["receipt"]
        keys(reply, "table", "epoch", "rows")
        require(reply["table"] == name and number(reply["epoch"], 3, MAX_ROWS + 2) == epochs[name] + 1)
        require(number(reply["rows"], 1, MAX_ROWS) == len(result[name]))
        target = {tuple(r[:-1]): r for r in result[name]}
        require(type(tx["changes"]) is list and 0 < len(tx["changes"]) <= len(target))
        for change in tx["changes"]:
            keys(change, "key", "before", "after")
            require(type(change["key"]) is list and len(change["key"]) == (1 if name == HEAD else 2))
            key = tuple(number(k, 1, (1 << 64) - 1) for k in change["key"])
            require(key in target)
            row = target.pop(key)
            require(number(change["before"], -(1 << 63), (1 << 63) - 1) == row[-1])
            row[-1] = number(change["after"], -(1 << 63), (1 << 63) - 1)
            require(row[-1] != change["before"])
    for order, amount in result[HEAD]:
        require(sum(c for k, _, c in result[LINES] if k == order) == amount)
    return result


def dense_member(name, old, member, rows):
    """A single dense replacement segment; unchanged keys and index only."""
    keys(member, "table", "epoch", "rows", "segment", "files")
    require(member["table"] == name and number(member["epoch"], 3, MAX_ROWS + 2) == old["epoch"] + 1)
    require(number(member["rows"], 1, MAX_ROWS) == len(rows) == old["rows"])
    segment = number(member["segment"], 0, (1 << 64) - 1)
    width = 2 if name == HEAD else 3
    schema, meta = name + ".sadb-schema", name + ".meta"
    index, = [leaf for leaf in old["files"] if leaf.startswith(name + ".idx.")]
    columns = [f"{name}.col{i}.{segment}.dat" for i in range(width)]
    files = member["files"]
    keys(files, schema, meta, index, *columns)
    for f in files.values():
        keys(f, "size", "sha256")
        number(f["size"], 1, MIB)
        require(is_hash(f["sha256"]))
    require((files[schema]["size"], files[schema]["sha256"]) == SCHEMAS[name])
    require(files[index] == old["files"][index])
    for col, leaf in enumerate(columns):
        fmt = "<q" if col == width - 1 else "<Q"
        raw = b"".join(struct.pack(fmt, row[col]) for row in rows)
        if files[leaf] != dict(size=len(raw), sha256=sha256(raw).hexdigest()):
            raise Different("correction-columns-disagree")
    return files


def verify_new(base, catalog, archived, history, current):
    require(all((archived.catalog, archived.receipts, is_hash(archived.set_sha256),
                 is_hash(archived.cutoff_sha256), archived.orders, archived.details)))
    new = pinned_record(archived.catalog, archived.set_sha256, "different-catalog")
    keys(new, "version", "book", "base_set_sha256", "cutoff_sha256", "members")
    require(new["version"] == "owned-native-corrected-set/1")
    require(new["book"] == catalog["book"] and new["base_set_sha256"] == base.set_sha256)
    require(new["cutoff_sha256"] == history.sha256 == archived.cutoff_sha256)
    try:
        pinned_record(archived.receipts, archived.cutoff_sha256, "different-receipts")
    except Different:
        raise Unknown from None
    keys(new["members"], *TABLES)
    parts = {n: dense_member(n, catalog["members"][n], new["members"][n], current[n]) for n in TABLES}
    require(sum(f["size"] for files in parts.values() for f in files.values()) <= MAX_PACKAGE_BYTES)
    return sum(package(path, n, new["members"][n]["epoch"], parts[n])
               for n, path in ((HEAD, archived.orders), (LINES, archived.details)))


def review(base, history, *, corrected_pair=None):
    """Without a correction history an old set proves only its own cutoff."""
    result = dict(original_status="unverified", selected_status="unverified",
                  against_supplied_history="unverified", delta_cents=None, changes=None,
                  selected_files=None, activation_allowed=False, replay_allowed=False)
    try:
        base_status, _, count = verify(base)
        if base_status != "matched":
            return result
        result["original_status"] = "matched"
        if corrected_pair is None:
            result.update(selected_status="matched", selected_files=count)
        source = pinned_record(base.catalog, base.set_sha256, "different-catalog")
        old_log = pinned_record(base.receipts, base.cutoff_sha256, "different-receipts")
        epochs, initial = ledger(old_log)
        current = corrected(base, source["book"], epochs, initial, history)
        if corrected_pair is None:
            selected = initial
        else:
            count = verify_new(base, source, corrected_pair, history, current)
            result.update(selected_status="matched", selected_files=count)
            # Every requested column was independently bound to the package
            # bytes; no amount is inferred from the table epochs or totals.
            selected = current

        def book(state):
            return {key: (amount, {n: v for k, n, v in state[LINES] if k == key})
                    for key, amount in state[HEAD]}

        previous, latest = book(selected), book(current)
        changes = [dict(order=k, delta_cents=latest[k][0] - prior[0])
                   for k, prior in previous.items() if latest[k] != prior]
        result.update(against_supplied_history="stopped" if changes else "matched-to-cutoff-only",
                      delta_cents=sum(r["delta_cents"] for r in changes), changes=changes)
    except Different:
        result.update(selected_status="stopped", selected_files=None)
    except (Unknown, OSError, KeyError, ValueError, TypeError, RecursionError):
        pass  # no substantive conclusion at or beyond the missing proof
    return result
