"""Read-only verifier for an owner-identified offline order snapshot set.

The application retains two independent digests before handing off the
closed packages. This tool is not an archive loader, a source of authority,
a current-ledger check, a restore command or an activation decision.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys

HEAD, LINES = "Orders_2026", "OrderLines_2026"
TABLES = HEAD, LINES
# Existing fixed-width public schema contract; neither book IDs nor content
# hashes of particular orders or receipts are built into the verifier.
SCHEMAS = {
    HEAD: (83, "b66898025c4f1968c51b28809bffbfa1f92e3fe8173f5fa0ccac6e7fa938930a"),
    LINES: (120, "dff6b0235a574c810c56777604185c749b811ccc5a3bd895957ac720f8dad94a"),
}
MIB = 1024 * 1024
MAX_ROWS, MAX_FILES, MAX_PACKAGE_BYTES = 128, 64, 8 * MIB


class Unknown(Exception):
    """No supported contract, or insufficient evidence."""


class Different(Exception):
    """An identified, ordinary input does not match the intended set."""


def require(value):
    if not value:
        raise Unknown


def keys(value, *names):
    require(type(value) is dict and value.keys() == set(names))


def number(value, low, high):
    require(type(value) is int and low <= value <= high)
    return value


def is_hash(text):
    return isinstance(text, str) and re.fullmatch("[0-9a-f]{64}", text)


def read(path, expected_size=None):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= MIB)
    if expected_size is not None and st.st_size != expected_size:
        raise Different("not-one-anchored-set")
    with path.open("rb") as f:
        data = f.read(st.st_size + 1)
    require(len(data) == st.st_size)
    return data


def pinned_record(path, owner_hash, mismatch):
    raw = read(path)
    if sha256(raw).hexdigest() != owner_hash:
        raise Different(mismatch)
    value = json.loads(raw)
    require(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode() == raw)
    return value


def ledger(log):
    """Only complete insert-only histories from initial table epoch one."""
    keys(log["table_cutoffs"], *TABLES)
    entries = log["acknowledged"]
    require(type(entries) is list and 2 <= len(entries) <= MAX_ROWS * 2)
    epochs = dict.fromkeys(TABLES, 1)
    rows = {name: [] for name in TABLES}
    unique = {name: set() for name in TABLES}
    for entry in entries:
        keys(entry, "receipt", "requested_rows")
        reply, batch = entry["receipt"], entry["requested_rows"]
        keys(reply, "table", "epoch", "rows")
        name = reply["table"]
        require(name in TABLES and isinstance(batch, list) and 0 < len(batch) <= MAX_ROWS - len(rows[name]))
        epochs[name] += 1
        require(number(reply["epoch"], 2, MAX_ROWS + 1) == epochs[name])
        for row in batch:
            require(type(row) is list and len(row) == (2 if name == HEAD else 3))
            key = tuple(number(k, 1, (1 << 64) - 1) for k in row[:-1])
            require(key not in unique[name])
            unique[name].add(key)
            number(row[-1], -(1 << 63), (1 << 63) - 1)
            rows[name].append(row)
        require(number(reply["rows"], 1, MAX_ROWS) == len(rows[name]))
    for name in TABLES:
        require(number(log["table_cutoffs"][name], 2, MAX_ROWS + 1) == epochs[name])
    details = {order: {} for order, _ in rows[HEAD]}
    for order, line, cents in rows[LINES]:
        require(order in details)
        details[order][line] = cents
    for order, cents in rows[HEAD]:
        parts = details[order]
        require(parts and sorted(parts) == list(range(1, len(parts) + 1)) and sum(parts.values()) == cents)
    return epochs, rows


def checked_member(name, member, epoch, rows):
    keys(member, "table", "epoch", "rows", "files")
    require(member["table"] == name and number(member["epoch"], 2, MAX_ROWS + 1) == epoch)
    require(number(member["rows"], 1, MAX_ROWS) == len(rows))
    files = member["files"]
    require(type(files) is dict and 1 <= len(files) <= MAX_FILES)
    for leaf, entry in files.items():
        keys(entry, "size", "sha256")
        require(len(leaf) <= 128 and is_hash(entry["sha256"]))
        number(entry["size"], 1, MIB)
    width = 2 if name == HEAD else 3
    suffix = "u64.0" if name == HEAD else "u64_pair.0.1"
    index = f"{name}.idx.{suffix}.{epoch}.dat"
    schema = name + ".sadb-schema"
    wanted = {name + ".meta", schema, index}
    require(wanted <= files.keys())
    require((files[schema]["size"], files[schema]["sha256"]) == SCHEMAS[name])
    require(files[index]["size"] == len(rows) * width * 8)
    # The owner record is not a substitute for the rows. Reconstruct the
    # expected column bytes from the independent order requests and compare
    # their digests as well as every declared file's length and hash.
    segments, extra = divmod(len(files) - 3, width)
    require(segments > 0 and not extra)
    start = 0
    for segment in range(segments):
        leaves = [f"{name}.col{i}.{segment}.dat" for i in range(width)]
        wanted.update(leaves)
        require(wanted <= files.keys())
        count, extra = divmod(files[leaves[0]]["size"], 8)
        require(not extra and count > 0 and start + count <= len(rows))
        for col, leaf in enumerate(leaves):
            fmt = "<q" if col == width - 1 else "<Q"
            data = b"".join(struct.pack(fmt, row[col]) for row in rows[start:start + count])
            if files[leaf] != {"size": len(data), "sha256": sha256(data).hexdigest()}:
                raise Different("receipt-columns-disagree")
        start += count
    require(wanted == files.keys() and start == len(rows))
    return files


def package(folder, name, epoch, files):
    # No path from either sidecar or the native metadata is opened. Explicit
    # input directories must be trusted, local, closed and stable throughout.
    require(stat.S_ISDIR(folder.lstat().st_mode))
    if folder.name != str(epoch) or folder.parent.name != name:
        raise Different("not-one-anchored-set")
    seen = set()
    with os.scandir(folder) as listed:
        for item in listed:
            require(len(seen) < MAX_FILES)
            if item.name not in files:
                raise Different("not-one-anchored-set")
            entry = files[item.name]
            if sha256(read(Path(item.path), entry["size"])).hexdigest() != entry["sha256"]:
                raise Different("not-one-anchored-set")
            seen.add(item.name)
    require(seen == files.keys())
    return len(seen)


def verify(args):
    if not all((args.catalog, args.receipts, args.set_sha256, args.cutoff_sha256)):
        return "unverified", "missing-owner-evidence", None
    require(is_hash(args.set_sha256) and is_hash(args.cutoff_sha256))
    record = pinned_record(args.catalog, args.set_sha256, "different-catalog")
    log = pinned_record(args.receipts, args.cutoff_sha256, "different-receipts")
    keys(record, "version", "book", "cutoff_sha256", "members")
    keys(log, "book", "acknowledged", "table_cutoffs")
    require(record["version"] == "owned-native-order-set/1" and is_hash(record["cutoff_sha256"]))
    require(re.fullmatch("[A-Za-z0-9][A-Za-z0-9_-]{0,63}", record["book"]))
    if record["cutoff_sha256"] != args.cutoff_sha256 or record["book"] != log["book"]:
        raise Different("anchors-disagree")
    keys(record["members"], *TABLES)
    epochs, rows = ledger(log)
    files = {t: checked_member(t, record["members"][t], epochs[t], rows[t]) for t in TABLES}
    require(sum(f["size"] for leaves in files.values() for f in leaves.values()) <= MAX_PACKAGE_BYTES)
    count = sum(package(folder, name, epochs[name], files[name])
                for name, folder in ((HEAD, args.orders), (LINES, args.details)))
    return "matched", "historical-bytes-only", count


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--catalog", type=Path, help="closed application set catalog")
    p.add_argument("--receipts", type=Path, help="independent accepted requests and receipts")
    p.add_argument("--orders", type=Path, required=True, help="offline Orders_2026/<epoch> directory")
    p.add_argument("--details", type=Path, required=True, help="offline OrderLines_2026/<epoch> directory")
    p.add_argument("--set-sha256", help="trusted SHA-256 of the original catalog")
    p.add_argument("--cutoff-sha256", help="trusted SHA-256 of the accepted ledger")
    args = p.parse_args()
    try:
        status, reason, count = verify(args)
    except Different as exc:
        status, reason, count = "stopped", str(exc), None
    except (Unknown, OSError, KeyError, ValueError, TypeError, RecursionError):
        status, reason, count = "unverified", "unavailable-or-unsupported-input", None
    print(json.dumps(dict(status=status, reason=reason, files_checked=count,
                          restore_performed=False, activation_allowed=False, replay_allowed=False),
                     separators=(",", ":"), sort_keys=True))
    return {"matched": 0, "unverified": 3, "stopped": 4}[status]


if __name__ == "__main__":
    sys.exit(main())
