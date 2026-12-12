"""Join the native held Store and the pre-existing three-slot test publisher.

Use newly marked private fixtures only. No installed or legacy root is opened.
Each independent reader is launched without a selection digest or receipt data.
"""
import json
from pathlib import Path
import subprocess
import tempfile

from check_native_order_handoff import call, initialize
from check_native_order_input import BOOKS, args_for, digest, encode, ledger, snapshot, write
from check_native_order_pilot import HEAD, LINE, member
from check_native_order_reprepare import compare, oracle


def projection(book, view, *, rows_for=ledger):
    generation = view["generation"]
    orders, lines = rows_for(book, generation)
    receipts = view["previous"]
    base = dict(database_sha=receipts[-1]["database_sha"], selected_sha=view["selected_sha"],
                generation=generation, orders=dict(rows=len(orders), epoch=generation+3, schema_sha=list(HEAD)),
                details=dict(rows=len(lines), epoch=generation+4, schema_sha=list(LINE)))
    return dict(base=base, orders=member(orders, False), details=member(lines, True), receipts=receipts,
                header_cents=[v for _, v in orders], line_cents=[v for _, _, v in lines],
                missing_header=None, missing_line=None)


def submit(exe, area, expected, status):
    number = expected["request"]["number"]
    response = subprocess.run([exe], cwd=area, timeout=30, capture_output=True,
                              env={"SA_DB_TEST_INPUT_MODE": "store-" + str(number)})
    assert response.returncode == 0 and b"All 1 tests passed." in response.stderr, response.stderr.decode()
    first, *views = response.stdout.splitlines()
    label, _, fields = first.partition(b" ")
    assert label.decode() == status and json.loads(fields) == expected
    return [json.loads(row) for row in views]


def exercise(exe, area, book):
    root = area / "owned-order-publisher.v1"
    initial = initialize(root, book)
    write(root, "test-only", b"private signed order test only\n")
    lock = "PrivateOrderPair.write.lock"
    (root / lock).touch(exist_ok=False)
    original_lock = snapshot(root)[lock]
    reference = area / "independent"
    wanted = oracle(book, reference)
    assert initial[2] == wanted[1]["previous"][0]
    held = {}
    result = []
    for n, slot in enumerate(("first", "next", "third"), 1):
        inputs = wanted[n]
        view = projection(book, inputs)
        before = snapshot(root)
        if n != 1:
            observed = submit(exe, area, inputs["previous"][-1], "published")
            assert observed == [projection(book, wanted[n-1]), view]
        # The native publisher has closed. The externally expected history
        # and every private image are reconstructed separately from business rows.
        compare(root, reference, slot, inputs)
        current = snapshot(root)
        assert current[lock] == original_lock and "pending.fixture" not in current
        if n != 1:
            assert current["selected.fixture"][:2] != before["selected.fixture"][:2]
        for previous, contents in held.items():
            assert snapshot(root / previous) == contents
        held[slot] = snapshot(root / slot)
        for _ in range(2):
            assert call(exe, area, SA_DB_TEST_INPUT_MODE="store-current") == view
        for old in inputs["previous"]:
            assert submit(exe, area, old, "original") == []
            assert snapshot(root) == current
        assert sum(view["header_cents"]) == sum(view["line_cents"])
        result.append(dict(generation=n, header_rows=len(view["header_cents"]), line_rows=len(view["line_cents"]),
                           total_cents=sum(view["header_cents"]), selection_sha256=bytes(inputs["selected_sha"]).hex(),
                           receipt_sha256=[digest(encode(r)).hex() for r in inputs["previous"]],
                           image_and_lookup_sha256=digest(encode(view)).hex()))
    return dict(book=book, generations=result, independently_reopened=6, original_receipts_without_writes=6,
                prior_slots_retained=True, normal_publications=2)


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, parent = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="selected-order-store-", dir=parent) as folder:
        cases = [exercise(exe, Path(folder) / book, book) for book in BOOKS]
    assert len(cases) == 2 and cases[0]["book"] != cases[1]["book"]
    for a, b in zip(cases[0]["generations"], cases[1]["generations"], strict=True):
        assert a["total_cents"] == b["total_cents"] and a["image_and_lookup_sha256"] != b["image_and_lookup_sha256"]
    print(json.dumps(dict(cases=cases, scope="Verified private selector only, after orderly close.",
                          product_writer=False, durability_proven=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
