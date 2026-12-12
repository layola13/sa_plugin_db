"""Two confirmed sales, or one and a cancelled draft, in a private namespace.

The total is intentionally identical in both outcomes. Check each row, line,
ID, selected root and original receipt; no product DB or external input.
"""
from collections import Counter
import json
from pathlib import Path
import tempfile

from check_order_held_pair import reader
from check_order_pair_namespace import (BOOKS, CANCELLED, LEAVES, PENDING, SELECTED, SPACE, TAG,
                                        args_for, decision, expected, invoke, sha)
from check_order_request_receipt import call, empty, unchanged
from owned_project_state import snapshot

SALE = (305, 420, 500, -80)
ZERO = (306, 0, 0)
FIRST = "first.pair-proof"
SECOND = {"orders": "two.headers-proof", "details": "two.lines-proof"}


def second_view(root, book, parent, number):
    rows = expected(book, 1)
    rows["orders"].append({"id": 306, "cents": 0})
    rows["details"].append({"id": 306, "number": 1, "cents": 0})
    receipt = dict(request=number, generation=2, id=306, headers=1, lines=1)
    proposal = dict(tag=TAG, book=book, generation=2, parent_sha256=parent, receipt=receipt)
    for role, leaf in SECOND.items():
        path = root / leaf
        epoch = 5 if role == "orders" else 6
        assert json.loads(path.read_bytes()) == dict(tag=TAG, book=book, generation=2,
                                                     role=role, epoch=epoch, rows=rows[role])
        proposal[role] = dict(role=role, epoch=epoch, rows=len(rows[role]),
                              bytes=path.stat().st_size, sha256=sha(path))
    return {"root": proposal, **rows}


def confirmed(view):
    return {"status": "confirmed", "receipt": view["root"]["receipt"]}


def run(exe, area, book, first, second, commit, counts):
    area.mkdir()
    root = area / SPACE
    initial = invoke(exe, area, "seed_" + book)
    assert initial == {"root": decision(root, book, 0), **expected(book, 0)}
    first_parent = sha(root / SELECTED)
    absent = empty("no-selected-receipt")
    conflict = empty("request-conflict")
    other = 8407
    with reader(exe, area, initial) as old:
        for command in ("stage_headers", "stage_details"):
            assert invoke(exe, area, command) == initial
        assert call(exe, area, "prepare", first) == initial
        one = {"root": decision(root, book, 1, first_parent), **expected(book, 1)}
        one["root"]["receipt"]["request"] = first
        receipt_one = call(exe, area, "confirm", first, *SALE)
        assert receipt_one == confirmed(one)
        first_bytes = (root / SELECTED).read_bytes()
        assert json.loads(first_bytes) == one["root"]
        parent = sha(root / SELECTED)
        unchanged(exe, area, one, "read")
        unchanged(exe, area, receipt_one, "lookup", first)
        unchanged(exe, area, conflict, "prepare_next", first)
        with reader(exe, area, one) as held:
            assert old.pid != held.pid
            before = snapshot(root)
            assert call(exe, area, "prepare_next", second) == one
            ready = snapshot(root)
            assert all(ready[k] == v for k, v in before.items() if k != ".")
            assert (root / FIRST).read_bytes() == first_bytes
            two = second_view(root, book, parent, second)
            assert json.loads((root / PENDING).read_bytes()) == two["root"]
            unchanged(exe, area, one, "read")
            unchanged(exe, area, absent, "lookup", second)
            unchanged(exe, area, receipt_one, "confirm", first, *SALE)
            unchanged(exe, area, conflict, "confirm", first, *ZERO)
            unchanged(exe, area, empty("slot-used"), "prepare_next", other)
            for number, sale in ((second, SALE), (second, (306, 0, 120, -120)), (other, ZERO)):
                unchanged(exe, area, empty("different-proposal"), "confirm", number, *sale)
            assert snapshot(root) == ready
            if commit:
                receipt_two = call(exe, area, "confirm", second, *ZERO)
                assert receipt_two == confirmed(two)
                expected_view = two
            else:
                assert invoke(exe, area, "cancel") == one
                receipt_two, expected_view = absent, one
            end = snapshot(root)
            assert PENDING not in end
            target = SELECTED if commit else CANCELLED
            assert end[target][:2] == ready[PENDING][:2] and end[target][-1] == ready[PENDING][-1]
            if not commit:
                assert ready[SELECTED] == end[SELECTED]
            assert json.loads((root / SELECTED).read_bytes()) == expected_view["root"]
            for k in (FIRST, *LEAVES[0].values(), *LEAVES[1].values(), *SECOND.values()):
                assert end[k] == ready[k]

            # Each pass runs each operation in a separate, newly opened process.
            for _ in range(2):
                unchanged(exe, area, expected_view, "read")
                unchanged(exe, area, receipt_one, "lookup", first)
                unchanged(exe, area, receipt_two, "lookup", second)
                unchanged(exe, area, absent, "lookup", other)
                unchanged(exe, area, receipt_one, "confirm", first, *SALE)
                unchanged(exe, area, conflict, "confirm", first, 305, 420, 520, -100)
                unchanged(exe, area, conflict, "confirm", first, *ZERO)
                if commit:
                    unchanged(exe, area, receipt_two, "confirm", second, *ZERO)
                    unchanged(exe, area, conflict, "confirm", second, *SALE)
                    unchanged(exe, area, conflict, "confirm", second, 306, 0, 120, -120)
                else:
                    unchanged(exe, area, empty("capacity-reached"), "confirm", second, *ZERO)
                    unchanged(exe, area, empty("slot-used"), "prepare_next", second)
                unchanged(exe, area, empty("capacity-reached"), "confirm", other, 307, 90, 90)
                counts["fresh_complete_views"] += 1
                counts["original_receipt_lookups"] += 1
                counts["confirmed_replays_without_write"] += 1 + int(commit)
            assert old.poll() is None and held.poll() is None
        assert old.poll() is None
    assert snapshot(root) == end
    counts["held_readers"] += 2
    header_total = sum(h["cents"] for h in expected_view["orders"])
    assert header_total == sum(l["cents"] for l in expected_view["details"]) == 2205
    return {"book": book, "second_action": "commit" if commit else "rollback",
            "first": receipt_one["receipt"], "second_request": second, "second": receipt_two["receipt"],
            "visible_generation": expected_view["root"]["generation"],
            "rows": [len(expected_view[k]) for k in ("orders", "details")], "cents": header_total}


def main():
    exe, work = args_for(__doc__)
    counts = Counter()
    cases = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-serial-sales-") as d:
        for book in BOOKS:
            for first, second in ((8305, 8306), (8306, 8305)):
                for commit in (False, True):
                    cases.append(run(exe, Path(d) / f"books-{len(cases)}", book, first, second, commit, counts))
    assert len(cases) == 8
    assert counts == dict(fresh_complete_views=16, held_readers=16,
                          original_receipt_lookups=16, confirmed_replays_without_write=24)
    print(json.dumps({"scope": "two serial slots, immutable sales, private namespace",
                      "cases": cases, **counts, "production_engine": False,
                      "durability_exercised": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
