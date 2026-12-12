"""Real, complete, closed native snapshots for the offline verifier only.

No restoration or active database is handed to either command. Check exact
compatibility against the prior public reports and two new fixture sizes.
"""
import argparse
from collections import Counter
import ctypes as C
from dataclasses import dataclass
from itertools import product
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_closed_order_pair import PACKAGES, catalog, same_copies
from check_native_pair_preflight import BOOKS, LIB, save
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import (EPOCHS, HEAD, LINES, TABLES, Info, Table,
                                       separate, sha, transact)
from owned_project_state import snapshot

HERE = Path(__file__).resolve().parent
APP = HERE / "verify_order_snapshot_set.py"
OLD = HERE / "verify_native_order_packages.py"
BASELINE = HERE / "evidence/native-package-command.json"
NEW = ("Studio-241", "Batch_72")
SHAPES = {NEW[0]: ((2, 2, 1), (4, 5)), NEW[1]: ((6,), (3, 2, 2, 3))}


@dataclass(frozen=True)
class Set:
    anchor: str
    cutoff: str
    epochs: dict
    counts: dict
    sizes: dict


def batches(book):
    offset = 8100 if book == NEW[0] else 5100000000
    parts = ((301, -100), (0,), (-120,), (502, -2, 5), (300, 11), (45,))
    output = {}
    for name, lengths in zip(TABLES, SHAPES[book], strict=True):
        rows = []
        for n, amounts in enumerate(parts[:sum(SHAPES[book][0])], 1):
            if name == HEAD:
                rows.append((offset + n, sum(amounts)))
            else:
                rows.extend((offset + n, line, cents) for line, cents in enumerate(amounts, 1))
        assert len(rows) == sum(lengths)
        output[name] = []
        for size in lengths:
            output[name].append(rows[:size])
            rows = rows[size:]
    return output


def native_snapshot(so, root, name):
    table, result = Table(so, root, name), Info()
    table.call("snapshot", (*table.fields, C.POINTER(Info)), *table.address, C.byref(result))
    return result.epoch, result.rows


def prepare(so, source, book):
    data = batches(book)
    source.mkdir()
    epochs, counts, entries = {}, {}, []
    for name in TABLES:
        replies = separate(transact, so, source, name, data)
        for reply, batch in zip(replies, data[name], strict=True):
            entries.append(dict(receipt=reply, requested_rows=batch))
        epochs[name], counts[name] = replies[-1]["epoch"], replies[-1]["rows"]
    journal = source.parent / (book + ".receipts")
    create(journal, encode(dict(book=book, acknowledged=entries, table_cutoffs=epochs)))
    ledger_id = sha(journal)
    members, sizes = {}, {}
    for name in TABLES:
        epoch, rows = separate(native_snapshot, so, source, name)
        assert (epoch, rows) == (epochs[name], counts[name])
        folder = source / PACKAGES / name / str(epoch)
        same_copies(catalog(source, name, epoch, rows), folder)
        files = {p.name: dict(sha256=sha(p), size=p.stat().st_size) for p in folder.iterdir()}
        members[name] = dict(table=name, epoch=epoch, rows=rows, files=files)
        sizes[name] = len(files)
    record = encode(dict(version="owned-native-order-set/1", book=book, cutoff_sha256=ledger_id, members=members))
    create(source.parent / (book + ".set"), record)
    return Set(digest(record), ledger_id, epochs, counts, sizes)


def archive(so, area, offline):
    owner = area / "owner"
    owner.mkdir()
    selected = {}
    for book in (*BOOKS, *NEW):
        if book in BOOKS:
            source = save(so, owner, book)
            b = Set(source.set_id, source.ledger_id, EPOCHS, {HEAD: 4, LINES: 7}, {HEAD: 7, LINES: 12})
        else:
            b = prepare(so, owner / book, book)
        selected[book] = b
        for ext in (".set", ".receipts"):
            shutil.copyfile(owner / (book + ext), offline / (book + ext))
        for table in TABLES:
            path = Path(book) / PACKAGES / table / str(b.epochs[table])
            shutil.copytree(owner / path, offline / path)
    assert len({record.anchor for record in selected.values()}) == 4
    return selected


def choices(names):
    for book, header, items, log in product(names, names, names, (*names, None)):
        reason = ("missing-owner-evidence" if log is None else "different-receipts" if log != book
                  else "not-one-anchored-set" if not book == header == items else "historical-bytes-only")
        yield book, header, items, log, book, book, reason
    for book, other in (names, names[::-1]):
        yield book, book, book, book, book, None, "missing-owner-evidence"
        yield book, book, book, book, None, book, "missing-owner-evidence"
        yield book, book, book, book, other, book, "different-catalog"
        yield book, book, book, other, book, other, "anchors-disagree"


def run(area, offline, references, case, *, old=False, absent=None):
    book, header, detail, journal, catalog_name, ledger, reason = case
    def leaf(tag, table):
        return offline / tag / PACKAGES / table / str(references[tag].epochs[table])
    args = ["--orders", leaf(header, HEAD), "--details", leaf(detail, LINES)]
    if absent != "no-catalog":
        name = "pending" if absent else (catalog_name or book)
        args.extend(["--catalog", offline / (name + ".set")])
    if journal:
        args.extend(["--receipts", offline / (journal + ".receipts")])
    if catalog_name:
        args.extend(["--set-sha256", references[book].anchor])
    if ledger:
        args.extend(["--cutoff-sha256", references[ledger].cutoff])
    approved = reason == "historical-bytes-only"
    unknown = reason in ("missing-owner-evidence", "unavailable-or-unsupported-input")
    status, code = ("matched", 0) if approved else ("unverified", 3) if unknown else ("stopped", 4)
    answer = dict(status=status, reason=reason, files_checked=sum(references[book].sizes.values()) if approved else None,
                  restore_performed=False, activation_allowed=False, replay_allowed=False)
    previous = None
    for command in ((OLD, APP) if old else (APP,)):
        before = snapshot(area)
        value = subprocess.run([sys.executable, "-I", "-S", "-B", command, *args], cwd=offline,
                               capture_output=True, timeout=15)
        assert snapshot(area) == before
        assert not value.stderr and value.returncode == code, (book, reason, value.returncode, value.stdout)
        assert json.loads(value.stdout) == answer
        assert previous is None or value.stdout == previous
        previous = value.stdout
    return reason


def test(so, area):
    offline = area / "closed"
    offline.mkdir()
    refs = archive(so, area, offline)
    stable = snapshot(area)
    old = Counter(run(area, offline, refs, c, old=True) for c in choices(BOOKS))
    preserved = json.loads(BASELINE.read_bytes())
    assert sha(BASELINE) == "b448dd8c0eb92d70d1d3c15f2da88d82210310a3dd49a1ded9290e99c67182de"
    assert old == preserved["outcomes"] and sum(old.values()) == preserved["invocations"] == 32
    assert sha(OLD) == preserved["command_sha256"] and sha(so) == preserved["setup_library_sha256"]
    current = Counter(run(area, offline, refs, c) for c in choices(NEW))
    assert old == current
    for b in NEW:
        for absent, reason in (("no-catalog", "missing-owner-evidence"),
                               ("catalog-pending", "unavailable-or-unsupported-input")):
            case = (b, b, b, b, b, b, reason)
            current[run(area, offline, refs, case, absent=absent)] += 1
    assert sum(current.values()) == 36 and snapshot(area) == stable
    assert len({sum(refs[b].sizes.values()) for b in (*NEW, BOOKS[0])}) == 3
    books = {b: dict(table_cutoffs=refs[b].epochs, row_counts=refs[b].counts,
                     file_counts=refs[b].sizes, receipt_sha256=refs[b].cutoff) for b in NEW}
    return dict(reference_sha256=sha(BASELINE), previous_command_sha256=sha(OLD),
                command_sha256=sha(APP), native_setup_sha256=sha(so), previous_exact_stdout_and_code=32,
                new_books=books, new_choices=current, offline_inputs_unchanged=True,
                restores=0, activation_allowed=False, replays=0)


def main():
    if not __debug__ or sys.platform != "linux" or os.uname().machine != "x86_64":
        raise SystemExit("requires Linux x86-64 with assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    args = p.parse_args()
    so, work = (path.resolve(strict=True) for path in (args.library, args.work))
    assert sha(so) == LIB
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-contract-") as folder:
        print(json.dumps(test(so, Path(folder)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
