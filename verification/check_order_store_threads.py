"""Check two real in-memory submitters and one held reader against both legal histories."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from check_native_order_pilot import HEAD, LINE, encode, expected, stimulus
from check_order_pair_namespace import args_for
from check_pending_order_vectors import digest
from owned_project_state import snapshot


SIMULTANEOUS = 16


def view(data, accepted):
    # Build a complete independent view, not just a sum or row count.
    result, orders, lines = expected(dict(data, calls=accepted))
    receipts = result["receipts"]
    by_id = {r["request"]["number"]: r for r in receipts}
    headers = dict(orders)
    items = {(order, line): amount for order, line, amount in lines}
    n = len(accepted)
    assert n == len(headers) == len(receipts) and len(items) == len(lines)
    if n:
        selected = receipts[-1]["selected_sha"]
    else:
        selected = list(digest(b"private-order-memory.empty\0" + bytes(data["owner"])))
        for role, width in (("orders", 2), ("details", 3)):
            result[role] = dict(columns=[{"bytes": []} for _ in range(width)], index=[])
    hits = [dict(header=headers.get(req["order"]), receipt=by_id.get(req["request"]),
                 lines=[items.get((req["order"], pos)) for pos in range(1, 5)])
            for req in data["calls"]]
    assert data["missing_order"] not in headers
    base = dict(database_sha=data["owner"], selected_sha=selected, generation=n,
                orders=dict(epoch=3+n, rows=len(orders), schema_sha=list(HEAD)),
                details=dict(epoch=4+n, rows=len(lines), schema_sha=list(LINE)))
    return dict(base=base, orders=result["orders"], details=result["details"],
                receipts=receipts, hits=hits, absent_header=None, absent_line=None)


def legal(data, kind, winner):
    left, right = data["calls"]
    first = data["calls"][winner]
    second = data["calls"][1-winner]
    once = view(data, [first])
    receipt, = once["receipts"]
    replies = [None, None]
    replies[winner] = {"accepted": receipt}
    final, again = once, None
    if kind == "same":
        assert left["request"] == right["request"] and left["lines"] == right["lines"][::-1]
        replies[1-winner] = {"original": receipt}
    elif kind == "conflict":
        assert left["request"] == right["request"] and left["order"] == right["order"]
        assert left["total"] == right["total"] and left["lines"] != right["lines"]
        replies[1-winner] = {"conflict": {}}
    else:
        assert kind == "distinct" and left["request"] != right["request"]
        assert left["order"] != right["order"]
        replies[1-winner] = {"reprepare": {}}
        final = view(data, [first, second])
        again = final["receipts"][1]
        assert final["receipts"][0] == receipt and again["generation"] == 2
    return dict(replies=replies, reprepared=again, replay=receipt,
                held_empty=view(data, []), held_first=once, current=final)


def audit(exe, folder):
    batch = stimulus("same-root", (138, 420, 9102), (73019, 199, 16), 17, 0)
    initial = snapshot(folder)
    results = {}
    for kind, index in (("same", 4), ("conflict", 5), ("distinct", 9)):
        data = dict(batch, calls=[batch["calls"][3], batch["calls"][index]])
        allowed = [legal(data, kind, n) for n in (0, 1)]
        assert allowed[0] != allowed[1]
        payload = encode(data)
        for release in ["left", "right"] + ["together"] * SIMULTANEOUS:
            run = subprocess.run([exe], cwd=folder, timeout=20, capture_output=True, env={
                "SA_DB_TEST_INPUT_MODE": "pilot-memory", "SA_DB_TEST_ORDER_THREADS": release,
                "SA_DB_TEST_MEMORY_REQUESTS": payload.decode()})
            assert run.returncode == 0 and b"All 1 tests passed." in run.stderr, run.stderr.decode()
            actual = json.loads(run.stdout)
            if release == "together":
                # Either winner is legal; no scheduler preference is required.
                assert actual in allowed, kind
            else:
                assert actual == allowed[int(release == "right")], (kind, release)
            assert snapshot(folder) == initial
        results[kind] = {"input_sha256": digest(payload).hex(),
                         "forced_outcome_sha256": [digest(encode(x)).hex() for x in allowed],
                         "generations": [0, 1, allowed[0]["current"]["base"]["generation"]]}
    return dict(classes=results, forced=2*len(results), together=SIMULTANEOUS*len(results),
                independent_reader=True, owned_allocations_at_close=0,
                scope="Threaded internal memory only. No durability or release activation.")


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("requires Linux and ordinary assertions")
    exe, parent = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="memory-order-writers-", dir=parent) as work:
        data = audit(exe, Path(work))
    print(json.dumps(data, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
