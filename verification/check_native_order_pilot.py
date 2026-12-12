"""Explicit native pilot in memory only. No storage root or filename input.

Feed two different ordinary signed-order streams to an unchanged binary.
The oracle generates all rows, canonical identities, complete decisions and
full receipts independently. Nothing in the response is fed to a later call.
"""
import json
from pathlib import Path
from struct import pack
import subprocess
import tempfile

from check_order_pair_namespace import args_for
from check_pending_order_vectors import digest, image, u64
from owned_project_state import snapshot


HEAD = digest(b"#def MAX_ROWS = 128\n#def COL_ID_STRIDE = 8 // u64\n#def COL_TOTAL_STRIDE = 8 // i64\n")
LINE = digest(b"#def MAX_ROWS = 128\n#def COL_ORDERID_STRIDE = 8 // u64\n"
              b"#def COL_LINE_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()


def stimulus(book, requests, ids, shift, padding):
    def order(n, k, amounts):
        return dict(request=n, order=k, total=sum(amounts), action="submit",
                    lines=[dict(line=i, cents=x) for i, x in enumerate(amounts, 1)][::-1])

    a, b, c = requests
    first = order(a, ids[0], [850 + shift, -163])
    zero = order(b, ids[1], [0])
    correction = order(c, ids[2], [23, -170 - shift, -3] + [0] * padding)
    same = dict(first, lines=first["lines"][::-1])
    changed = order(a, ids[0], [880 + shift, -193])
    extra = order(a + 17, ids[2] + 1, [32])
    calls = [dict(first, action=k) for k in ("cancel", "unavailable", "uncertain")]
    calls += [first, same, changed, dict(first, request=c + 8), zero,
              dict(correction, action="cancel"), correction, extra,
              dict(correction, lines=correction["lines"][::-1]), zero, first,
              dict(first, action="unavailable"), dict(first, action="uncertain"), changed]
    return dict(tag="private_order_memory_v1", owner=list(digest(book.encode())),
                missing_order=ids[2] + 2, calls=calls)


def member(rows, pair):
    columns = [dict(bytes=list(pack(f"<{len(rows)}q", *values))) for values in zip(*rows)]
    sorted_keys = sorted((row[:-1], i) for i, row in enumerate(rows))
    keys = b"".join(pack("<QQQ" if pair else "<QQ", *key, i) for key, i in sorted_keys)
    return dict(columns=columns, index=list(keys))


def expected(data):
    owner = bytes(data["owner"])
    selected = digest(b"private-order-memory.empty\0" + owner)
    orders, lines, steps, receipts = [], [], [], {}
    for call in data["calls"]:
        number, key = call["request"], call["order"]
        rows = sorted((key, v["line"], v["cents"]) for v in call["lines"])
        assert [n for _, n, _ in rows] == list(range(1, len(rows) + 1))
        total = sum(v for _, _, v in rows)
        assert total == call["total"]
        content = digest(b"sa-db.order-append.v1\0" + pack("<QqQ", key, total, len(rows))
                         + b"".join(pack("<Qq", n, v) for _, n, v in rows))
        req = dict(number=number, content_sha=list(content))
        receipt = None
        if call["action"] in ("unavailable", "uncertain"):
            outcome = call["action"]
        elif number in receipts:
            if req == receipts[number]["request"]:
                outcome, receipt = "original", receipts[number]
            else:
                outcome = "conflict"
        elif key in {k for k, _ in orders}:
            outcome = "constraint"
        elif call["action"] == "cancel":
            outcome = "cancelled"
        elif len(receipts) == 3:
            outcome = "full"
        else:
            assert call["action"] == "submit"
            g = len(receipts)
            parent = (owner + selected + u64(g) + u64(3 + g) + u64(len(orders)) + HEAD
                      + u64(4 + g) + u64(len(lines)) + LINE)
            orders.append((key, total))
            lines.extend(rows)
            decision = digest(b"sa-db.pending-order-root.v1\0" + parent + u64(g + 1)
                              + image(orders, HEAD, False) + image(lines, LINE, True) + u64(number) + content)
            selected = digest(b"private-order-memory.selected\0" + decision)
            receipt = dict(request=req, order_id=key, headers=1, lines=len(rows), generation=g + 1,
                           database_sha=list(owner), decision_sha=list(decision), selected_sha=list(selected))
            outcome, receipts[number] = "accepted", receipt
        steps.append(dict(generation=len(receipts), selected=list(selected),
                          answer=dict(status=outcome, receipt=receipt)))
    return dict(steps=steps, receipts=list(receipts.values()), orders=member(orders, False),
                details=member(lines, True)), orders, lines


def check(exe, work, data):
    payload = encode(data)
    expected_result, orders, lines = expected(data)
    initial = snapshot(work)
    result = subprocess.run([str(exe)], cwd=work, capture_output=True,
                            env={"SA_DB_TEST_INPUT_MODE": "pilot-memory",
                                 "SA_DB_TEST_MEMORY_REQUESTS": payload.decode()})
    assert result.returncode == 0 and b"All 1 tests passed." in result.stderr, result.stderr.decode()
    assert snapshot(work) == initial
    actual = json.loads(result.stdout)
    assert actual == expected_result
    statuses = [step["answer"]["status"] for step in actual["steps"]]
    assert statuses == ["cancelled", "unavailable", "uncertain", "accepted", "original", "conflict",
                        "constraint", "accepted", "cancelled", "accepted", "full", "original",
                        "original", "original", "unavailable", "uncertain", "conflict"]
    assert sum(v for _, v in orders) == sum(v for _, _, v in lines) == 537
    assert [k for k, _ in orders] != sorted(k for k, _ in orders)
    return dict(input_sha256=digest(payload).hex(), result_sha256=digest(encode(actual)).hex(),
                outcomes=statuses, rows=[len(orders), len(lines)], total_cents=537,
                order_ids=[k for k, _ in orders], work_unchanged=True,
                request_ids=[r["request"]["number"] for r in actual["receipts"]],
                receipt_sha256=[digest(encode(r)).hex() for r in actual["receipts"]],
                selected_sha256=[bytes(r["selected_sha"]).hex() for r in actual["receipts"]])


def main():
    exe, parent = args_for(__doc__)
    inputs = [stimulus("morning", (1229, 47, 99071), (9573777015, 12, 20005), 0, 0),
              stimulus("evening", (47, 1229, 803), (930017, 811, 110024), 100, 61)]
    with tempfile.TemporaryDirectory(dir=parent, prefix="private-memory-order-") as directory:
        work = Path(directory)
        initial = snapshot(work)
        skip = subprocess.run([str(exe)], cwd=work, env={}, capture_output=True)
        assert skip.returncode == 0 and b"1 skipped" in skip.stderr and not skip.stdout
        assert snapshot(work) == initial
        results = [check(exe, work, data) for data in inputs]
        assert snapshot(work) == initial
    assert len({v for case in results for v in case["receipt_sha256"]}) == 6
    assert results[0]["request_ids"][:2] == results[1]["request_ids"][1::-1]
    print(json.dumps(dict(cases=results, explicit_opt_in=True, memory_only=True,
                          product_writer=False, durability_proven=False), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
