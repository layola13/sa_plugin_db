"""Ordinary native WAL -> column handoff. No file writes outside the public SDK."""
import argparse
from contextlib import contextmanager
import ctypes as C
import json
import os
from pathlib import Path
import platform
import tempfile

from check_column_order_receipts import (CTX, SEED, Column, Info, Native, Ptr, U, exports,
                                         inspect, reopen, rows, setup, sha, stage_files, writer)
from check_mixed_order_recovery import MANIFEST, WAL, configure
from check_order_line_receipts import HEAD, Table
from check_writer_recovery import COUNT, TX_BYTES, orders, run
from order_native_builds import COLUMNS as PREVIOUS, HANDOFF as BUILD
from owned_project_state import snapshot


def direct(lib, root, label, count, link):
    table = Table(lib, root, HEAD)
    ids, amounts = zip(*rows(label, count))
    data = [(U * count)(*ids), (C.c_int64 * count)(*amounts)]
    cols = (Column * 2)(*(Column(C.cast(a, Ptr), C.sizeof(a)) for a in data))
    call = configure(table.lib, "ingest_columns", *table.fields, U, C.POINTER(Column), U,
                     C.POINTER(Info))
    link.send("ready")
    previous = link.recv()
    if previous is not None:
        info = Info(*previous)
        rc = call(*table.address, count, cols, 2, C.byref(info))
        link.send((rc, (info.rows, info.segments, info.epoch, info.locked)))
    link.close()


@contextmanager
def submitter(lib, root, api, count):
    parent, child = CTX.Pipe()
    target = writer if api == "coltx" else direct
    task = CTX.Process(target=target, args=(lib, root, "A", count, child))
    task.start()
    child.close()
    try:
        assert parent.recv() == "ready"
        yield parent
    finally:
        if not parent.closed:
            parent.send(None)
            parent.close()
        task.join()
        assert task.exitcode == 0


def two_reopens(lib, root, expected, epoch, misses, end):
    state = snapshot(root)
    for _ in range(2):
        left, right = CTX.Pipe(duplex=False)
        task = CTX.Process(target=reopen, args=(lib, root, expected, epoch, misses, right))
        task.start()
        right.close()
        observed = left.recv()
        left.close()
        task.join()
        assert task.exitcode == 0 and observed == end
        assert snapshot(root) == state


def publication(root):
    return json.loads((root / MANIFEST).read_bytes())["epoch"], (root / WAL).stat().st_size


def exercise(lib, root, api, count, cap, batches, control):
    setup(lib, root, cap)
    db = Native(lib, root)
    accepted = SEED
    missing = (7001, 10000, 999)
    receipts = []
    with db.reader() as initial:
        seed = inspect(db, initial, SEED, 2, missing)
        with submitter(lib, root, api, count) as submit:
            # The session has already added its columns. The one-shot
            # worker, in contrast, has not called the engine yet.
            assert len(stage_files(root)) == (2 if api == "coltx" and count == 8193 else 0)
            for batch in range(7, 7 + batches):
                ack = run(lib, root, "commit", batch)
                accepted += tuple(orders(batch))
                receipts.append(ack)
                assert ack == dict(epoch=2 + len(receipts), rows=len(accepted), batch=batch)
            assert len(accepted) == len(SEED) + batches * COUNT
            prior = publication(root)
            assert prior == (2, TX_BYTES * batches)
            epoch = receipts[-1]["epoch"]
            if control:
                # The prior build is a positive business oracle, with a
                # separate normal SDK read to fold the accepted row log.
                with db.reader() as now:
                    inspect(db, now, accepted, epoch, (999, 10000))
                assert publication(root) == (epoch, 0)
            # The candidate gets no intervening open, verify or checkpoint.
            submit.send((len(SEED), 1, 2, 0))
            rc, output = submit.recv()
            submit.close()
        if len(accepted) + count > cap:
            assert rc == 5 and output == (0, 0, 0, 0)
            expected, misses = accepted, (999, 10000, 10000 + count - 1)
        else:
            expected, misses = accepted + rows("A", count), (999,)
            epoch += 1
            assert rc == 0 and output[0] == len(expected) and output[2:] == (epoch, 0)
        assert publication(root) == (epoch, 0)
        assert not stage_files(root)
        assert inspect(db, initial, SEED, 2, missing) == seed
        with db.reader() as now:
            end = inspect(db, now, expected, epoch, misses)
    two_reopens(lib, root, expected, epoch, misses, end)
    return dict(row_acks=receipts, row_wal_bytes=prior[1], manifest_before=prior[0],
                column_status=rc, column_slot=output, original_view=seed, final_view=end,
                no_staged_files=True, independent_reopens=2)


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires Linux x86-64 and assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("previous", "candidate", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    assert sha(args.previous) == PREVIOUS and sha(args.candidate) == BUILD != PREVIOUS
    assert exports(args.previous) == exports(args.candidate) and len(exports(args.candidate)) == 323
    results = {}
    for api in ("coltx", "ingest_columns"):
        for name, count, cap, batches in [("small", 4, 128, 1), ("staged", 8193, 32768, 2),
                                          ("capacity", 4, 112, 1)]:
            key = api + "-" + name
            with tempfile.TemporaryDirectory(dir=args.work, prefix="order-handoff-") as area:
                result = exercise(args.candidate.resolve(), Path(area), api, count, cap, batches, False)
            if name != "capacity":
                with tempfile.TemporaryDirectory(dir=args.work, prefix="order-folded-") as area:
                    old = exercise(args.previous.resolve(), Path(area), api, count, cap, batches, True)
                assert old == result
            results[key] = dict(result, previous_with_intervening_read=name != "capacity")
    print(json.dumps(dict(previous=PREVIOUS, candidate=BUILD, candidate_intervening_reads=0,
                          cases=results, power_failure_tested=False, scope="Linux native single table"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
