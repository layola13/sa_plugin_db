"""One separately owned, bounded v1 receipt archive after orderly close.

Two explicit historical cutoffs, never a product format or a path to live
data. A new process receives only the private test area and requested cutoff.
There is no claim about interrupted writes or unsupervised archive trust.
"""
from contextlib import ExitStack
import json
import multiprocessing as mp
import os
from pathlib import Path
import tempfile

from check_order_directory import Ledger, hold, identity, read, submitter, trial
from check_order_store_requests import (BOOKS, CALLS, SPACE, args_for, call, digest, encode,
                                        ledger, request, snapshot)


ARCHIVE = "private-owner-confirmations"
FILES = {2: "second.fixture", 3: "third.fixture"}


def seal(folder, leaf, raw):
    """Fresh owner directory, one writer, fixed single-use destinations."""
    assert leaf in ("root.fixture", *FILES.values()) and len(raw) <= 8192
    pending = "pending.fixture"
    fd = os.open(pending, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                 0o600, dir_fd=folder)
    with os.fdopen(fd, "wb") as f:
        assert f.write(raw) == len(raw)
        f.flush()
        os.fsync(f.fileno())
    os.rename(pending, leaf, src_dir_fd=folder, dst_dir_fd=folder)
    os.fsync(folder)
    assert read(folder, leaf) == raw


class Archived(Ledger):
    def __init__(self, folder):
        super().__init__()
        self.folder = folder

    def bind(self, root, expected):
        initial = self.root_id is None
        super().bind(root, expected)
        if initial:
            seal(self.folder, "root.fixture", encode(self.root_id))

    def remember(self, expected):
        # The trusted owner has already checked the exact selected pair
        # and completed root sync. Reuse v1, not a new DB serialization.
        history = dict(tag="private_order_receipts_v1", records=self.pending(expected),
                       selected_sha=expected["selected_sha"])
        seal(self.folder, FILES[expected["generation"]], encode(history))
        super().remember(expected)


def write_book(exe, area, book, *, rows_for=ledger, receive=None):
    with ExitStack() as stack:
        parent = hold(stack, area)
        os.mkdir(ARCHIVE, 0o700, dir_fd=parent)
        folder = hold(stack, ARCHIVE, parent)
        os.fsync(parent)
        synced, ordinary = trial(exe, area / "source", book, owner=Archived(folder), rows_for=rows_for, receive=receive)
        assert len(synced["stages"]) == 2
    return ordinary


def reopen(area, book, cutoff):
    # No read of the DB, selector or native receipt path supplies this ledger.
    # A prior cutoff deliberately has no information about later publications.
    with ExitStack() as stack:
        parent = hold(stack, area)
        folder = hold(stack, ARCHIVE, parent)
        owner = Ledger()
        owner.root_id = json.loads(read(folder, "root.fixture"))
        raw = read(folder, FILES[cutoff])
    history = json.loads(raw)
    assert encode(history) == raw and history["tag"] == "private_order_receipts_v1"
    rows = history["records"]
    assert len(rows) == cutoff and rows[-1]["selected_sha"] == history["selected_sha"]
    assert rows[0]["database_sha"] == list(digest(f"{SPACE}/{book}".encode()))
    assert rows[0]["generation"] == 1
    owner.seed = rows[0]
    for record in rows[1:]:
        owner.remember(record)
    return owner, rows, digest(raw).hex()


def check_book(exe, area, book, cutoff):
    owner, rows, archive_sha = reopen(area, book, cutoff)
    source = area / "source"
    before = snapshot(area)
    events = []
    submit = submitter(owner, events)
    answers = []
    for g, data in enumerate(CALLS[book], 1):
        expected = rows[g-1] if g <= cutoff else None
        query, retry = ("historical", "historical") if g == 1 else (
            ("confirmed", "original") if expected else ("unconfirmed", "unconfirmed"))
        assert submit(exe, source, data["request"], query, expected, query=True) == []
        other_order = dict(data, lines=data["lines"][::-1])
        assert submit(exe, source, other_order, retry, expected) == []
        answers.append([query, retry])
    # Even for the same ID and signed total, a different two-line allocation
    # is a different transaction. Do not confuse an old cutoff with absence.
    known = next(c for c in CALLS[book][1:] if len(c["lines"]) == 2)
    altered = request(known["request"], known["order"], known["total"] + 1, -1)
    assert known["total"] == altered["total"] and known["lines"] != altered["lines"]
    assert submit(exe, source, altered, "conflict") == []
    raw = call(exe, source, SA_DB_TEST_INPUT_MODE="store-current")
    assert raw["receipts"][:cutoff] == rows
    assert not events and snapshot(area) == before
    return dict(cutoff=cutoff, archive_sha256=archive_sha, current_view=digest(encode(raw)).hex(),
                receipt_sha256=[digest(encode(x)).hex() for x in rows], query_and_retry=answers,
                changed_allocation="conflict", republished=0)


def role(channel, exe, area, book, cutoff, rows_for):
    with channel:
        result = (write_book(exe, area, book, rows_for=rows_for) if cutoff is None
                  else check_book(exe, area, book, cutoff))
        channel.send_bytes(encode(result))


def independently(exe, area, book, cutoff, *, rows_for=ledger):
    # Spawn a fresh interpreter, never fork the previous owner's ledger.
    context = mp.get_context("spawn")
    receiver, sender = context.Pipe(duplex=False)
    process = context.Process(target=role, args=(sender, exe, area, book, cutoff, rows_for))
    process.start()
    sender.close()
    try:
        with receiver:
            raw = receiver.recv_bytes(8192)
    finally:
        process.join()
        status = process.exitcode
        process.close()
    assert status == 0
    return json.loads(raw)


def exercise(exe, area, reference):
    book = reference["book"]
    area.mkdir()
    assert independently(exe, area, book, None) == reference
    initial = snapshot(area)
    historical, fresh, again = (independently(exe, area, book, cutoff) for cutoff in (2, 3, 3))
    assert fresh == again and snapshot(area) == initial
    for report in historical, fresh:
        assert report["current_view"] == reference["view_sha256"][-1]
        assert report["receipt_sha256"] == reference["receipt_sha256"][:report["cutoff"]]
    return dict(book=book, prior=historical, complete=fresh, full_independent_reopens=2)


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, work = args_for(__doc__)
    raw = (Path(__file__).parent / "evidence" / "order-store-requests.json").read_bytes()
    assert digest(raw).hex() == "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980"
    books = json.loads(raw)["books"]
    assert [x["book"] for x in books] == list(BOOKS)
    with tempfile.TemporaryDirectory(prefix="private-owner-archive-", dir=work) as folder:
        reports = [exercise(exe, Path(folder)/x["book"], x) for x in books]
    print(json.dumps(dict(books=reports, trusted_owner_only=True, clean_close_only=True,
                          interruption_or_power_test=False, product_receipt=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
