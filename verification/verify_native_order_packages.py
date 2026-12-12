"""Offline byte check for the two public synthetic order books.

Read-only reference command, NOT an archive loader or a restore command.
Requires separately retained trusted identifiers. Only use complete, closed,
owner-controlled fixture directories and files that are stable during review.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
import stat
import sys

HEADER, DETAIL = "Orders_2026", "OrderLines_2026"
# Fixed public fixture shape. Actual identities come from the owner's two
# pins; neither the code nor files under review stand in for a trusted pin.
SHAPE = {HEADER: (3, 4, 7), DETAIL: (4, 7, 12)}  # epoch, rows, files
LIMIT = 1024 * 1024


class Unavailable(Exception):
    pass


def checked_file(path):
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_size > LIMIT:
        raise Unavailable
    with path.open("rb") as f:
        data = f.read(LIMIT + 1)
    if len(data) != st.st_size:
        raise Unavailable
    return data


def description(folder, name, expected):
    epoch, rows, count = SHAPE[name]
    if (not stat.S_ISDIR(folder.lstat().st_mode) or folder.name != str(epoch)
            or folder.parent.name != name):
        raise Unavailable
    leaves = {}
    for item in folder.iterdir():
        # Only direct files in the explicitly named, frozen directory. No
        # paths from the catalog, metadata or journal are ever dereferenced.
        if (len(leaves) >= count or item.name not in expected or not item.name.startswith(name + ".")
                or not re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", item.name)):
            raise Unavailable
        data = checked_file(item)
        leaves[item.name] = dict(sha256=sha256(data).hexdigest(), size=len(data))
    if len(leaves) != count or not {name + ".meta", name + ".sadb-schema"} <= leaves.keys():
        raise Unavailable
    return dict(table=name, epoch=epoch, rows=rows, files=leaves)


def verify(args):
    if not args.set_sha256 or not args.cutoff_sha256 or not args.receipts:
        return "unverified", "missing-owner-evidence"
    if not all(re.fullmatch("[0-9a-f]{64}", pin) for pin in (args.cutoff_sha256, args.set_sha256)):
        return "unverified", "unsupported-reference"
    raw = checked_file(args.catalog)
    if sha256(raw).hexdigest() != args.set_sha256:
        return "stopped", "different-catalog"
    log = checked_file(args.receipts)
    actual = sha256(log).hexdigest()
    if actual != args.cutoff_sha256:
        return "stopped", "different-receipts"
    # Only parse the two independently identified owner records. The native
    # package files, including table metadata, are treated as opaque bytes.
    try:
        record, receipts = json.loads(raw), json.loads(log)
        book = record["book"]
        if record["version"] != "owned-native-order-set/1" or book not in ("north", "south"):
            raise Unavailable
        if record["cutoff_sha256"] != actual or book != receipts["book"]:
            return "stopped", "anchors-disagree"
        if receipts["table_cutoffs"] != {name: limits[0] for name, limits in SHAPE.items()}:
            raise Unavailable
        names = {name: set(record["members"][name]["files"]) for name in SHAPE}
    except (ValueError, KeyError, TypeError, RecursionError):
        raise Unavailable from None
    observed = {name: description(path, name, names[name])
                for name, path in ((HEADER, args.orders), (DETAIL, args.details))}
    want = dict(version="owned-native-order-set/1", book=book, cutoff_sha256=actual, members=observed)
    if raw != json.dumps(want, sort_keys=True, separators=(",", ":")).encode():
        return "stopped", "not-one-anchored-set"
    return "matched", "historical-bytes-only"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--catalog", type=Path, required=True, help="owner's closed .set file")
    p.add_argument("--receipts", type=Path, help="owner's accepted .receipts file")
    p.add_argument("--orders", type=Path, required=True, help="closed Orders_2026/3 directory")
    p.add_argument("--details", type=Path, required=True, help="closed OrderLines_2026/4 directory")
    p.add_argument("--set-sha256", help="separately trusted SHA-256 of the original catalog")
    p.add_argument("--cutoff-sha256", help="separately trusted SHA-256 of the accepted ledger")
    args = p.parse_args()
    try:
        status, reason = verify(args)
    except (OSError, Unavailable):
        status, reason = "unverified", "unavailable-or-unsupported-input"
    print(json.dumps(dict(status=status, reason=reason, files_checked=19 if status == "matched" else None,
                          restore_performed=False, activation_allowed=False, replay_allowed=False),
                     separators=(",", ":"), sort_keys=True))
    return {"matched": 0, "unverified": 3, "stopped": 4}[status]


if __name__ == "__main__":
    sys.exit(main())
