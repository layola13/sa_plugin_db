"""One selected order receipt in an isolated fixture, not a durable ledger.

Normal commands only. Each command runs in a new process. Request numbers
are scoped to their book, and confirmed rows are immutable in this prototype.
"""
import json
from pathlib import Path
import subprocess
import tempfile

from check_order_pair_namespace import (BOOKS, PENDING, SELECTED, SPACE, args_for,
                                        decision, expected, invoke, sha)
from owned_project_state import snapshot


def call(exe, area, *args):
    process = subprocess.run([str(exe), *map(str, args)], cwd=area, check=True, capture_output=True)
    assert not process.stderr
    return json.loads(process.stdout)


def unchanged(exe, area, wanted, *args):
    before = snapshot(area)
    assert call(exe, area, *args) == wanted
    assert snapshot(area) == before


def empty(status):
    return {"status": status, "receipt": None}


def run(exe, area, book, number, other, selected):
    area.mkdir()
    original = invoke(exe, area, "seed_" + book)
    root = area / SPACE
    parent = sha(root / SELECTED)
    assert original == {"root": decision(root, book, 0), **expected(book, 0)}
    absent = empty("no-selected-receipt")
    sale = (305, 420, 500, -80)
    split = (305, 420, 520, -100)  # same order, total and line count, different allocation
    zero = (306, 0, 0)  # another valid order
    unchanged(exe, area, absent, "lookup", number)
    unchanged(exe, area, empty("not-prepared"), "confirm", number, *sale)
    for command in ("stage_details", "stage_headers"):
        assert invoke(exe, area, command) == original
        unchanged(exe, area, absent, "lookup", number)
    assert call(exe, area, "prepare", number) == original
    # The proposed record is not a receipt on the selected root.
    next_root = decision(root, book, 1, parent)
    next_root["receipt"]["request"] = number
    assert json.loads((root / PENDING).read_bytes()) == next_root
    unchanged(exe, area, absent, "lookup", number)
    unchanged(exe, area, absent, "lookup", other)
    for request, content in ((number, split), (other, sale), (other, zero)):
        unchanged(exe, area, empty("different-proposal"), "confirm", request, *content)

    if not selected:
        assert invoke(exe, area, "cancel") == original
        unchanged(exe, area, absent, "lookup", number)
        unchanged(exe, area, empty("not-prepared"), "confirm", number, *sale)
        unchanged(exe, area, original, "read")
        return {"book": book, "id": number, "action": "cancel", "receipt": None, "rows": [4, 7]}

    expected_result = {"status": "confirmed", "receipt": next_root["receipt"]}
    proposed_sha = sha(root / PENDING)
    confirmed = call(exe, area, "confirm", number, *sale)
    assert confirmed == expected_result and sha(root / SELECTED) == proposed_sha
    complete = {"root": next_root, **expected(book, 1)}
    for _ in range(2):
        unchanged(exe, area, confirmed, "lookup", number)
        unchanged(exe, area, confirmed, "confirm", number, *sale)
        unchanged(exe, area, complete, "read")
    for content in (split, zero):
        unchanged(exe, area, empty("request-conflict"), "confirm", number, *content)
    # Neither a new ID with identical content nor a different business
    # request may borrow the original receipt. No second slot exists.
    unchanged(exe, area, absent, "lookup", other)
    for content in (sale, zero):
        unchanged(exe, area, empty("capacity-reached"), "confirm", other, *content)
    unchanged(exe, area, confirmed, "lookup", number)
    unchanged(exe, area, complete, "read")
    return {"book": book, "id": number, "action": "select", "receipt": confirmed["receipt"], "rows": [5, 9]}


def main():
    exe, work = args_for(__doc__)
    cases = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-receipts-") as folder:
        for book in BOOKS:
            for number, other in ((8305, 8306), (8306, 8305)):
                for selected in (False, True):
                    cases.append(run(exe, Path(folder) / f"books-{len(cases)}", book, number, other, selected))
    assert len(cases) == 8 and sum(c["receipt"] is not None for c in cases) == 4
    print(json.dumps({"scope": "one selected immutable sale per private namespace; serial writer only",
                      "cases": cases, "original_receipts": 4, "identical_confirmations_without_rewrite": 8,
                      "same_id_conflict_without_receipt": 8, "other_id_capacity_refusals": 8,
                      "cancelled_without_receipt": 4, "lookup_changes_files": False,
                      "production_engine": False, "durability_exercised": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
