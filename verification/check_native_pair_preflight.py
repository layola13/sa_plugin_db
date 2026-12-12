"""Offline, two native snapshots and an independent receipt cutoff.

Use only synthetic books and a pinned, trusted Linux release. No archive,
source database or destination arguments. The owner controls both complete
books and their ledgers. This is not an online or atomic database restore.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
from itertools import product
import json
import os
from pathlib import Path
import sys
import tempfile

from check_closed_order_pair import PACKAGES, capture, catalog, operation
from check_closed_order_snapshot import package_digest
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import (BATCHES, EPOCHS, HEAD, LINES, TABLES, reconcile,
                                       seed, separate, sha)
from check_order_pair_namespace import BOOKS, expected
from owned_project_state import snapshot

LIB = "199bbe836128edc6e02753aea436a86fecd911c8205e36ce2fc4f5a12e392ddd"


def orders(book):
    original = expected(book, 0)
    headers = tuple((r["id"], r["cents"]) for r in original["orders"])
    lines = tuple((r["id"], r["number"], r["cents"]) for r in original["details"])
    batches = {HEAD: (headers[:2], headers[2:]), LINES: (lines[:2], lines[2:4], lines[4:])}
    if book == "north":
        assert batches == BATCHES
    return batches


def cutoff(book, accepted):
    # Application-side requests are independent of the snapshot data. Native
    # receipts identify only one table, its generation and cumulative rows.
    entries = []
    for name, replies in zip(TABLES, accepted, strict=True):
        count = 0
        for epoch, (batch, receipt) in enumerate(zip(orders(book)[name], replies, strict=True), 2):
            count += len(batch)
            assert receipt == dict(table=name, epoch=epoch, rows=count)
            entries.append(dict(receipt=receipt, requested_rows=batch))
    return encode(dict(book=book, acknowledged=entries, table_cutoffs=EPOCHS))


def directory(source, name):
    return source / PACKAGES / name / str(EPOCHS[name])


def freeze(source, name):
    folder = directory(source, name)
    return tuple((p.name, p.read_bytes()) for p in sorted(folder.iterdir()))


def describe(name, image):
    return dict(table=name, epoch=EPOCHS[name], rows=sum(map(len, BATCHES[name])),
                files={leaf: dict(sha256=digest(data), size=len(data)) for leaf, data in image})


@dataclass(frozen=True)
class Book:
    name: str
    source: Path
    record: Path
    ledger: Path
    set_id: str
    ledger_id: str


def save(so, owner, name):
    source, record, journal = owner / name, owner / (name + ".set"), owner / (name + ".receipts")
    result = seed(so, source) if name == "north" else seed(so, source, orders(name))
    create(journal, cutoff(name, result["single_table_receipts"]))
    ledger_id = sha(journal)
    packages, _ = capture(so, source, result)
    members = {}
    for table in TABLES:
        member = describe(table, freeze(source, table))
        assert packages[table] == (member["epoch"], member["rows"], package_digest(directory(source, table)))
        members[table] = member
    create(record, encode(dict(version="owned-native-order-set/1", book=name,
                               cutoff_sha256=ledger_id, members=members)))
    # The owner keeps the expected identity independently of selected paths.
    return Book(name, source, record, journal, sha(record), ledger_id)


@dataclass(frozen=True)
class Plan:
    book: str
    set_id: str
    members: tuple


def preflight(owner, header, detail, log):
    """All-or-neither selection of the already closed packages. No target."""
    encoded = owner.record.read_bytes()
    if digest(encoded) != owner.set_id:
        return "stopped:catalog", None
    if log is None:
        return "unverified:no-cutoff", None
    proof = log.ledger.read_bytes()
    if digest(proof) != owner.ledger_id:
        return "stopped:other-cutoff", None
    evidence = json.loads(proof)
    replies = [[r["receipt"] for r in evidence["acknowledged"] if r["receipt"]["table"] == name]
               for name in TABLES]
    if proof != cutoff(owner.name, replies):
        return "stopped:unmatched-receipts", None
    members = ((HEAD, freeze(header.source, HEAD)), (LINES, freeze(detail.source, LINES)))
    observed = {name: describe(name, image) for name, image in members}
    if encoded != encode(dict(version="owned-native-order-set/1", book=owner.name,
                              cutoff_sha256=digest(proof), members=observed)):
        return "stopped:other-package", None
    # Only these checked bytes can be restored, not a later read of the paths.
    return "matched:cutoff-only", Plan(owner.name, owner.set_id, members)


def restore(so, plan, target):
    target.mkdir()
    for name, image in plan.members:
        path = directory(target, name)
        path.mkdir(parents=True)
        for leaf, data in image:
            create(path / leaf, data)
        assert freeze(target, name) == image
    frozen = snapshot(target / PACKAGES)
    sequence = TABLES if plan.book == "north" else TABLES[::-1]
    epochs = {name: EPOCHS[name] + 1 for name in TABLES}
    # Two separate native commits. The directory stays private throughout.
    for name in sequence:
        observed = separate(operation, so, target, name, "restore", EPOCHS[name])
        assert observed == dict(epoch=epochs[name], rows=sum(map(len, BATCHES[name])))
    for name in TABLES:
        status = separate(operation, so, target, name, "verify", epochs[name])
        catalog(target, name, status["epoch"], status["rows"])
    after = snapshot(target)
    expected_totals = {row["id"]: row["cents"] for row in expected(plan.book, 0)["orders"]}
    for _ in range(2):
        result = separate(reconcile, so, target, epochs, orders(plan.book))
        assert result["header_to_item_total_cents"] == expected_totals
        assert snapshot(target) == after
    assert snapshot(target / PACKAGES) == frozen
    return dict(sequence=sequence, independent_reopens=2, business=result)


def exercise(so, area, show_ids):
    owner = area / "owned"
    owner.mkdir()
    records = {name: save(so, owner, name) for name in BOOKS}
    assert len({b.set_id for b in records.values()}) == len({b.ledger_id for b in records.values()}) == 2
    for name in TABLES:
        # The native receipts alone have identical counts and generations.
        assert [r["receipt"] for r in json.loads(records["north"].ledger.read_bytes())["acknowledged"]
                if r["receipt"]["table"] == name] == [
                    r["receipt"] for r in json.loads(records["south"].ledger.read_bytes())["acknowledged"]
                    if r["receipt"]["table"] == name]
    original = snapshot(owner)
    counts, accepted = Counter(), {}
    for i, (book, head, items, log) in enumerate(product(BOOKS, BOOKS, BOOKS, (*BOOKS, None))):
        target = area / f"fresh-{i}"
        assert not target.exists()
        before = snapshot(area)
        selected = records[book]
        status, plan = preflight(selected, records[head], records[items], records.get(log))
        assert snapshot(area) == before
        counts[status] += 1
        if book == head == items == log:
            assert status == "matched:cutoff-only" and plan.set_id == selected.set_id
            report = restore(so, plan, target)
            report.update(receipt_cutoff_sha256=selected.ledger_id, source_epochs=EPOCHS,
                          packages_verified={n: len(image) for n, image in plan.members})
            if show_ids:
                report["physical_set_sha256"] = plan.set_id
            accepted[book] = report
        else:
            reason = ("unverified:no-cutoff" if log is None else
                      "stopped:other-cutoff" if log != book else "stopped:other-package")
            assert status == reason and plan is None and not target.exists()
            assert snapshot(area) == before
        assert snapshot(owner) == original
    assert counts == {"matched:cutoff-only": 2, "stopped:other-package": 6,
                      "unverified:no-cutoff": 8, "stopped:other-cutoff": 8}
    assert accepted["north"]["business"]["header_to_item_total_cents"] != (
        accepted["south"]["business"]["header_to_item_total_cents"])
    return dict(native_library_sha256=sha(so), outcomes=counts, restored=accepted,
                physical_set_hashes_checked=True, rejected_targets_created=0, source_changes=0,
                private_closed_books_only=True, atomic_restore=False, automatic_replay=False,
                application_write_enabled=False)


def main():
    if not __debug__ or sys.platform != "linux" or os.uname().machine != "x86_64":
        raise SystemExit("requires Linux x86-64 with assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    p.add_argument("--show-set-ids", action="store_true", help="include run-specific physical package IDs")
    args = p.parse_args()
    so, work = (path.resolve(strict=True) for path in (args.library, args.work))
    assert sha(so) == LIB
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-native-pair-") as folder:
        print(json.dumps(exercise(so, Path(folder), args.show_set_ids), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
