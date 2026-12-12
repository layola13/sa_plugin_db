"""Linux private order table: two new writers correct two earlier pending receipts.

Read only the real installed service through the ordinary narrow SELECT grants.
No managed mutation is needed to reconcile the orders. Native completion and
two independent reopens are separate from the pre-checkpoint checks.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

from check_managed_writer_recovery import request
from check_mixed_order_recovery import (MANIFEST, TOTAL, WAL, Native, child, corrections, edit,
                                        expected, init, narrow_read, publish_pair, scan)
from check_writer_recovery import COUNT, TX_BYTES, digest, orders, run
from owned_project_state import snapshot

HERE = Path(__file__).resolve()
KEYS = (5001, 7001, 7104, 7105, 7108, 7205, 7208, 6001, 6104, 6108, 17001)
ROWS = TOTAL + COUNT * 2


def edits(batch):
    if batch == 6:
        # An entire transaction with no INSERT at all.
        return [(k, -60000 - i) for i, (k, _) in enumerate(orders(6), 1)], [], []
    assert batch == 7
    updates, removed, replacements = corrections(7)
    # This key in the later block moves when the earlier block shrinks.
    updates.append((6104, 77104))
    return updates, removed, replacements


def business_orders(receipts):
    state = dict(pair for b in (1, 2, 3, 4, 5, 7, 6) for pair in orders(b))
    for receipt in receipts:
        b = receipt["batch"]
        for i in range(1, COUNT + 1):
            key = b * 1000 + i
            if b == 7 and i > 104:
                del state[key]
                state[key + 100] = key * 3  # the original invoice, not the replacement ID
            else:
                state[key] = -10000 * b - i
        if b == 7:
            state[6104] = 77104
    assert len(state) == ROWS and state[6104] == (77104 if receipts[-1]["batch"] == 7 else -60104)
    return state


def current(host, home, project, state, previous=None, before_fold=False):
    baseline = snapshot(project)
    omit, column = narrow_read(project)
    results = {}
    if before_fold:
        for name in (WAL, column):
            for key in (6104, 7105, 17001):
                fail = request(host, home, project, key, omit_reads=(*omit, name))
                assert fail.returncode == 1 and not fail.stdout and "access denied" in fail.stderr.lower(), fail
                assert snapshot(project) == baseline
        write = request(host, home, project, 17001, -19)
        assert write.returncode == 1 and not write.stdout and "unsupported managed INSERT" in write.stderr
        assert snapshot(project) == baseline
    for key in KEYS:
        if previous:
            prior = request(host, previous, project, key, omit_reads=omit)
            assert prior.returncode == 1 and not prior.stdout and "current managed read unavailable" in prior.stderr
            assert snapshot(project) == baseline
        result = request(host, home, project, key, omit_reads=omit)
        assert result.returncode == 0 and not result.stderr, result
        view = json.loads(result.stdout)
        assert (view["epoch"], view["view"], view["wal_tip"]) == (10, "current-locked", "read")
        assert view["rows"] == ([[key, state[key]]] if key in state else []), (key, state.get(key), view)
        results[str(key)] = view["rows"]
        assert snapshot(project) == baseline
    return results


def partial_controls(host, home, project, area, prefix, full, last):
    # Model only ordinary prefixes of the last transaction in private copies.
    assert full.startswith(prefix)
    unit = full[len(prefix):]
    assert len(unit) == (TX_BYTES if last == 6 else 29 + 105 * 38 + 4 * 22 + 4 * 38 + 29)
    cuts = [29, 29 + 104 * 38, len(unit) - 29, len(unit) - 1]
    for n in cuts:
        copy = area / f"part-{n}"
        shutil.copytree(project, copy)
        (copy / WAL).write_bytes(prefix + unit[:n])
        baseline = snapshot(copy)
        omit, _ = narrow_read(copy)
        for key in (6104, 17001):
            err = request(host, home, copy, key, omit_reads=omit)
            assert err.returncode == 1 and not err.stdout
            assert "current managed read unavailable" in err.stderr and "not permission to resubmit" in err.stderr
            assert snapshot(copy) == baseline
    return cuts


def verify(host, home, lib, area, previous, handoff):
    root = area / "orders"
    root.mkdir()
    init(lib, root)
    for b in range(1, 6):
        assert run(lib, root, "commit", b) == {"batch": b, "epoch": b + 1, "rows": b * COUNT}
    assert child(lib, root, "scan") == expected([])
    db = Native(lib, root)
    with db.reader() as h:
        initial = scan(db, h)
        assert initial == expected([])

        def retained():
            assert scan(db, h) == initial

        seeds = [run(lib, root, "commit", b) for b in (7, 6)]
        assert seeds == [{"batch": 7, "epoch": 7, "rows": TOTAL + COUNT}, {"batch": 6, "epoch": 8, "rows": ROWS}]
        prefix = (root / WAL).read_bytes()
        assert len(prefix) == 2 * TX_BYTES

        def worker(role, b):
            return [sys.executable, str(HERE), str(host), str(home), str(root), "--worker", role, str(b)]

        ids = (6, 7) if handoff != "six-first" else (7, 6)
        receipts = publish_pair(ids, worker, retained if handoff else None)
        assert [(r["epoch"], r["rows"]) for r in receipts] == [(9, ROWS), (10, ROWS)]
        retained()
        state = business_orders(receipts)
        full = (root / WAL).read_bytes()
        assert json.loads((root / MANIFEST).read_bytes())["epoch"] == 6
        assert full.startswith(prefix) and len(full) == len(prefix) + TX_BYTES + 29 + 105 * 38 + 4 * 22 + 4 * 38 + 29
        before = current(host, home, root, state, previous, True)
        retained()
        first = receipts[0]["batch"]
        boundary = len(prefix) + (TX_BYTES if first == 6 else len(full) - len(prefix) - TX_BYTES)
        cuts = partial_controls(host, home, root, area, full[:boundary], full, receipts[1]["batch"])
        assert (root / WAL).read_bytes() == full and json.loads((root / MANIFEST).read_bytes())["epoch"] == 6
        want = {"epoch": 10, "rows": ROWS, "sha256": digest(state.items()), "shared_cents": state[5001]}
        for _ in range(2):
            assert child(lib, root, "scan") == want
        assert json.loads((root / MANIFEST).read_bytes())["epoch"] == 10 and not (root / WAL).read_bytes()
        assert before == current(host, home, root, state)
        retained()
    return {"seed_receipts": seeds, "edit_receipts": receipts, "answers_before_equal_after": before,
            "wal_pending_bytes": len(full), "physical_epoch_before": 6, "retained": initial,
            "two_native_reopens": want, "shared_key_6104_cents": state[6104],
            "incomplete_final_tx_bytes": cuts, "unavailable_per_partial": 2,
            "previous_unavailable": len(KEYS) if previous else None, "narrow_missing_read_denials": 6,
            "managed_append_refused": True, "objects_unchanged_on_reads_and_denials": True}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, assertions and ordinary durability")
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("host", "home", "work"):
        parser.add_argument(key, type=Path)
    parser.add_argument("--worker", nargs=2, help=argparse.SUPPRESS)
    parser.add_argument("--previous-home", type=Path, help="installed DB 34a18ef1 on the same paired host")
    parser.add_argument("--hold", choices=["six-first", "seven-first"])
    args = parser.parse_args()
    host, home = args.host.resolve(strict=True), args.home.resolve(strict=True)
    lib = home / "installed/db/current/libdb.so"
    if args.worker:
        role, b = args.worker[0], int(args.worker[1])
        assert role in ("following", "leading", "writer") and b in (6, 7)
        print("ready", flush=True)
        assert input() == "go"
        result = edit(lib, args.work, b, role, pending_changes=edits(b))
    else:
        previous = args.previous_home.resolve(strict=True) if args.previous_home else None
        args.work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.work.resolve(), prefix="owned-handoff-") as d:
            result = verify(host, home, lib, Path(d), previous, args.hold)
        result.update(host_sha256=sha(host), db_sha256=sha(lib), held_leader=args.hold,
                      prior_sha256=sha(previous / "installed/db/current/libdb.so") if previous else None)
    print(json.dumps(result, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
