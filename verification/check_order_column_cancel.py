"""One ordinary rollback beside one accepted column transaction on a new Linux book.

Run: python3 -B verification/check_order_column_cancel.py LIBDB WORK
Use the reviewed Linux ReleaseSafe library (INDEXES) and a scratch parent.
Each case creates a fresh book. Compare the JSON to evidence/order-column-cancel.json.
The ordered cases check rollback-only changes between calls. The shared-event
case compares outcomes, without assuming kernel scheduling or proving crash safety.
"""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import platform
import tempfile

from check_column_order_receipts import (CTX, SEED, Native, inspect, rows, setup, sha,
                                         stage_files, stage_hashes, writer)
from check_order_column_handoff import two_reopens
from order_native_builds import INDEXES
from owned_project_state import snapshot


class Finish:
    """The existing SDK driver asserts status 0 on rollback; only commit has an info slot."""

    def __init__(self, link, event, permission):
        self.send, self.close = link.send, link.close
        self.event, self.permission = event, permission

    def recv(self):
        self.event.wait()
        if self.permission is not None and self.permission.is_set():
            return (0, 0, 0, 0)
        return None


@contextmanager
def sessions(lib, root, count, winner, together):
    gates = {"A": CTX.Event(), "B": CTX.Event()}
    if together:
        gates["B"] = gates["A"]
    crew, authorize = {}, CTX.Event()
    try:
        for label in "AB":
            parent, child = CTX.Pipe(duplex=False)
            finish = Finish(child, gates[label], authorize if label == winner else None)
            task = CTX.Process(target=writer, args=(lib, root, label, count, finish))
            task.start()
            child.close()
            crew[label] = parent, task
            assert parent.recv() == "ready"

        def done(label):
            parent, task = crew[label]
            if label == winner:
                authorize.set()
            gates[label].set()
            receipt = parent.recv() if label == winner else None
            task.join()
            assert task.exitcode == 0
            return receipt

        yield done
    finally:
        for event in gates.values():
            event.set()
        for parent, task in crew.values():
            task.join()
            parent.close()
            assert task.exitcode == 0


def rollback_only(before, after, owned):
    # The containing directory's entry times may change; object identity may not.
    removed = {path for path, entry in before.items() if entry[:2] in owned}
    assert len(removed) == len(owned) and set(after) == set(before) - removed
    directories = {str(Path(path).parent) for path in removed}
    for path, entry in after.items():
        if path in directories:
            assert entry[:4] == before[path][:4] and entry[6:] == before[path][6:]
        else:
            assert entry == before[path], path


def check(lib, root, count, winner, schedule):
    setup(lib, root, 32768)
    db, loser = Native(lib, root), ("B" if winner == "A" else "A")
    batches = {label: rows(label, count) for label in "AB"}
    expected = SEED + batches[winner]
    absent = tuple(key for key, _ in batches[loser]) + (999,)
    pending_keys = tuple(batches[label][0][0] for label in "AB")
    with db.reader() as held, sessions(lib, root, count, winner, schedule == "together") as done:
        seed = inspect(db, held, SEED, 2, pending_keys)
        pending = stage_files(root)
        owned = {}
        for label, batch in batches.items():
            hashes = stage_hashes(batch) if count == 8193 else set()
            owned[label] = {identity: value for identity, value in pending.items() if value in hashes}
            assert len(owned[label]) == len(hashes) and set(owned[label].values()) == hashes
        assert not owned["A"].keys() & owned["B"].keys()
        assert pending == owned["A"] | owned["B"]

        def cancel():
            before = snapshot(root)
            assert done(loser) is None
            rollback_only(before, snapshot(root), owned[loser])

        if schedule == "cancel-first":
            cancel()
            assert stage_files(root) == owned[winner]
            with db.reader() as fresh:
                assert inspect(db, fresh, SEED, 2, pending_keys) == seed
        status, receipt = done(winner)
        assert (status, receipt) == (0, (len(expected), 2, 3, 0))
        if schedule == "commit-first":
            assert stage_files(root) == owned[loser]
            with db.reader() as current:
                first = inspect(db, current, expected, 3, absent)
                cancel()
                assert inspect(db, current, expected, 3, absent) == first
        elif schedule == "together":
            # One release event; no assumption on OS scheduling inside either call.
            assert done(loser) is None
        assert not stage_files(root)
        assert inspect(db, held, SEED, 2, pending_keys) == seed
        with db.reader() as fresh:
            end = inspect(db, fresh, expected, 3, absent)
    two_reopens(lib, root, expected, 3, absent, end)
    assert len(end.pop("misses")) == count + 1
    return dict(view=end, receipt=receipt, cancelled_keys_absent=count, independent_reopens=2,
                staged_files_per_session=len(owned[winner]))


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 and assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    lib = args.library.resolve(strict=True)
    assert sha(lib) == INDEXES
    schedules = ("cancel-first", "commit-first", "together")
    views = {}
    for count in (4, 8193):
        for winner in "AB":
            for schedule in schedules:
                with tempfile.TemporaryDirectory(dir=args.work, prefix="book-cancel-") as area:
                    result = check(lib, Path(area), count, winner, schedule)
                assert views.setdefault(f"{count}-accept-{winner}", result) == result
    print(json.dumps(dict(library=INDEXES, schedules=schedules, agreed_views=views,
                          receipt_fields=["rows", "segments", "epoch", "locked"],
                          new_books=len(views) * len(schedules), power_failure_tested=False,
                          scope="Linux native SDK; one cancellation and one commit per book"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
