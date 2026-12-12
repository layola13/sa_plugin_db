"""Two ordinary writer processes released together on a new indexed order book.

The facilitator synchronizes application calls, not the engine. The original
SDK receipts, rather than process completion order, define the read oracle.
"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import platform
import tempfile

from check_column_order_receipts import (CTX, SEED, Native, inspect, rows, setup, sha,
                                         stage_files, writer)
from check_order_column_handoff import direct, two_reopens
from check_writer_recovery import orders, stage
from order_native_builds import HANDOFF

COUNT = 8193
ROLES = (("coltx", "coltx"), ("row", "coltx"), ("row", "ingest_columns"))


class Start:
    """Provide the application handoff used by the existing column drivers."""

    def __init__(self, channel, release, ready):
        self.send, self.close = channel.send, channel.close
        self.release, self.ready = release, ready

    def recv(self):
        self.release.wait()
        return (0, 0, 0, 0) if self.ready.is_set() else None


def work(lib, root, label, role, channel, release, ready):
    if role == "row":
        channel.send("ready")
        release.wait()
        if not ready.is_set():
            channel.close()
            return
        ack = stage(lib, root, 7)
        assert ack["batch"] == 7
        channel.send((ack["epoch"], ack["rows"]))
        channel.close()
        return
    submit = writer if role == "coltx" else direct
    submit(lib, root, label, COUNT, Start(channel, release, ready))


def together(lib, root, roles):
    gate, ready, crew = CTX.Event(), CTX.Event(), {}
    try:
        for label, role in zip("AB", roles):
            rx, tx = CTX.Pipe(duplex=False)
            task = CTX.Process(target=work, args=(lib, root, label, role, tx, gate, ready))
            task.start()
            tx.close()
            crew[label] = (rx, task)
        for rx, _ in crew.values():
            assert rx.recv() == "ready"
        assert len(stage_files(root)) == 2 * roles.count("coltx")
        ready.set()
        gate.set()
        replies = {label: rx.recv() for label, (rx, _) in crew.items()}
    finally:
        gate.set()
        for rx, task in crew.values():
            rx.close()
            task.join()
            assert task.exitcode == 0
    return replies


def exercise(lib, root, roles):
    setup(lib, root, 32768)
    db = Native(lib, root)
    by_label = {label: tuple(orders(7)) if role == "row" else rows(label, COUNT)
                for label, role in zip("AB", roles)}
    misses = (*[batch[0][0] for batch in by_label.values()], 999)
    with db.reader() as held:
        original = inspect(db, held, SEED, 2, misses)
        replies = together(lib, root, roles)
        ledger = {}
        for label, role in zip("AB", roles):
            if role == "row":
                epoch, total = replies[label]
            else:
                status, (total, segments, epoch, locked) = replies[label]
                assert status == 0 and not locked and segments > 0
            assert epoch not in ledger
            ledger[epoch] = (label, total)
        assert set(ledger) == {3, 4}
        expected = SEED
        for epoch in (3, 4):
            label, total = ledger[epoch]
            expected += by_label[label]
            assert total == len(expected)
        with db.reader() as now:
            end = inspect(db, now, expected, 4, (999,))
        assert inspect(db, held, SEED, 2, misses) == original
        assert not stage_files(root)
    two_reopens(lib, root, expected, 4, (999,), end)
    return ledger[3][0] + ledger[4][0], end


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 with assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability; no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("candidate", type=Path)
    p.add_argument("work", type=Path)
    args = p.parse_args()
    lib = args.candidate.resolve(strict=True)
    assert sha(lib) == HANDOFF
    result = {}
    for roles in ROLES:
        seen, observations = Counter(), {}
        for _ in range(4):
            with tempfile.TemporaryDirectory(dir=args.work, prefix="native-release-pair-") as area:
                order, view = exercise(lib, Path(area), roles)
            assert observations.setdefault(order, view) == view
            seen[order] += 1
        result[" + ".join(roles)] = dict(epochs_3_4=seen, end_by_observed_order=observations)
    print(json.dumps(dict(build=HANDOFF, cases=result, new_books=12, accepted_receipts=24,
                          independent_reopens=24, same_release_event=True, lock_order_forced=False,
                          power_failure_tested=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
