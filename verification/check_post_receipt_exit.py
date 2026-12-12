"""Linux private transactions: exit each writer after its externally recorded receipt.

Only the fixture's own subprocess exits, after successful API return. Nothing
is interrupted during a commit. This is not an I/O or power-loss simulation.
"""
import argparse
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile

from check_current_order_handoff import (KEYS, ROWS, business_orders, edits, initialize, seed, sha)
from check_managed_writer_recovery import request
from check_mixed_order_recovery import MANIFEST, WAL, Native, child, edit, expected, narrow_read, scan
from check_writer_recovery import TX_BYTES, digest, orders
from owned_project_state import snapshot

HERE = Path(__file__).resolve()
AFTER_ACK = 86  # distinguish the deliberately short exit from normal teardown


def record_then_exit(lib, project, batch, receipts, journal):
    cmd = [sys.executable, str(HERE), "--writer", str(batch), str(lib), str(project)]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            assert select.select([process.stdout], [], [], 30)[0]
            answer = json.loads(process.stdout.readline())
            assert answer == {"batch": batch, "epoch": 9 + len(receipts), "rows": ROWS}
            receipts.append(answer)
            # An independent receipt ledger outside the project. No implicit
            # reopening of the DB between the commit and writer exit.
            with journal.open("a", encoding="ascii") as stream:
                stream.write(json.dumps(answer) + "\n")
                stream.flush()
                os.fsync(stream.fileno())
            assert [json.loads(line) for line in journal.read_text().splitlines()] == receipts
            out, _ = process.communicate(input="recorded\n", timeout=30)
            assert process.returncode == AFTER_ACK and not out
        finally:
            if not process.stdin.closed:
                process.stdin.close()


def read_after_exit(host, home, root, receipts, pending, expected_wal_size):
    epoch = receipts[-1]["epoch"]
    state = business_orders(receipts)
    # No maintenance between process exit and SELECT. For pending orders the
    # old manifest must still be in place. For physical orders it has advanced.
    physical = json.loads((root / MANIFEST).read_bytes())["epoch"]
    length = (root / WAL).stat().st_size
    assert (physical, length) == ((6, expected_wal_size) if pending else (epoch, 0))
    before = snapshot(root)
    omit, _ = narrow_read(root)
    for key in KEYS:
        result = request(host, home, root, key, omit_reads=omit)
        assert result.returncode == 0 and not result.stderr, result
        view = json.loads(result.stdout)
        assert (view["epoch"], view["view"], view["wal_tip"]) == (epoch, "current-locked", "read")
        assert view["rows"] == ([[key, state[key]]] if key in state else []), (key, state.get(key), view)
        assert snapshot(root) == before
    return {"epoch": epoch, "manifest": physical, "wal_bytes": length, "shared_key_6104": state[6104],
            "cancelled_7105_present": 7105 in state, "replacement_7205_present": 7205 in state,
            "verified_keys": len(KEYS), "unchanged": True}


def verify(host, home, lib, area, pending, order):
    root = area / "orders"
    initialize(lib, root)
    if pending:
        original = expected([])
    else:
        seed(lib, root)
        original = {"epoch": 8, "rows": ROWS, "shared_cents": -501,
                    "sha256": digest(pair for b in (1, 2, 3, 4, 5, 7, 6) for pair in orders(b))}
        assert child(lib, root, "scan") == original
    db = Native(lib, root)
    with db.reader() as held:
        assert scan(db, held) == original
        if pending:
            seed(lib, root)
        receipts, views = [], []
        size = 2 * TX_BYTES
        for batch in order:
            record_then_exit(lib, root, batch, receipts, area / "acknowledgements.jsonl")
            size += TX_BYTES if batch == 6 else 29 + 105 * 38 + 4 * 22 + 4 * 38 + 29
            views.append(read_after_exit(host, home, root, receipts, pending, size))
            assert scan(db, held) == original
        state = business_orders(receipts)
        want = {"epoch": 10, "rows": ROWS, "shared_cents": state[5001], "sha256": digest(state.items())}
        # Both subprocesses have already exited. Two independent native
        # readers now reconcile complete row order, amount and index state.
        for _ in range(2):
            assert child(lib, root, "scan") == want
        assert json.loads((root / MANIFEST).read_bytes())["epoch"] == 10 and not (root / WAL).read_bytes()
        assert scan(db, held) == original
    return {"lane": "pending" if pending else "checkpointed", "order": order, "receipts": receipts,
            "seen_after_exit": views, "held_reader": original, "reopened": want}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, assertions and normal durability")
    if len(sys.argv) == 5 and sys.argv[1] == "--writer":
        batch = int(sys.argv[2])
        assert batch in (6, 7)
        result = edit(Path(sys.argv[3]), Path(sys.argv[4]), batch, "writer", pending_changes=edits(batch))
        print(json.dumps(result), flush=True)
        assert input() == "recorded"
        os._exit(AFTER_ACK)
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("host", "home", "work"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    host, home = args.host.resolve(strict=True), args.home.resolve(strict=True)
    lib = home / "installed/db/current/libdb.so"
    args.work.mkdir(parents=True, exist_ok=True)
    cases = []
    for pending in (True, False):
        for order in ((6, 7), (7, 6)):
            with tempfile.TemporaryDirectory(dir=args.work.resolve(), prefix="owned-exit-") as d:
                cases.append(verify(host, home, lib, Path(d), pending, order))
    for i in (0, 1):
        assert cases[i]["reopened"] == cases[i + 2]["reopened"]
    print(json.dumps({"host_sha256": sha(host), "db_sha256": sha(lib), "cases": cases,
                      "writer_exit_code_after_external_receipt": AFTER_ACK,
                      "independent_native_reopens_per_case": 2, "exit_during_commit": False,
                      "device_or_power_failure": False, "blind_resubmission": False}, sort_keys=True))


if __name__ == "__main__":
    main()
