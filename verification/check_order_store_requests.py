"""The same three private slots accept two unrelated signed business histories.

Generate only the seed and the original first selection; all later selections
are made by the existing native test publisher. No DB or caller paths in calls.
"""
import json
from pathlib import Path
import subprocess
import tempfile

from check_native_order_handoff import call, descriptor
from check_native_order_input import BOOKS, SPACE, args_for, digest, encode, make_pair, proposal, snapshot, write
from check_native_order_reprepare import compare
from check_order_store_bridge import projection


def request(number, order, *amounts):
    return dict(action="submit", request=number, order=order, total=sum(amounts),
                lines=[dict(line=i, cents=value) for i, value in enumerate(amounts, 1)][::-1])


CALLS = {
    "north": [request(32971, 7100050012, 541, -41), request(7, 12, 0), request(20409, 902, 17, -154)],
    "south": [request(7, 13, 400), request(64000000013, 82, 160, -60), request(32971, 3, -137)],
}


def ledger(book, generation):
    orders = [(1, 75), (2, -75)]
    lines = [(1, 1, 75), (2, 1, -75)]
    for c in CALLS[book][:generation]:
        orders.append((c["order"], c["total"]))
        lines += sorted((c["order"], e["line"], e["cents"]) for e in c["lines"])
    for key, value in orders:
        assert value == sum(x for k, _, x in lines if k == key)
    return orders, lines


def reference(book, directory, *, rows_for=ledger):
    directory.mkdir()
    receipts, views = [], {}
    previous = None
    for g in range(4):
        pair = make_pair(directory / str(g), book, g, previous[1] if previous else None, rows_for=rows_for)
        if g:
            number = CALLS[book][g - 1]["request"]
            decision = proposal(book, *previous, rows_for=rows_for, number=number)
            receipts.append(dict(decision, database_sha=list(digest(f"{SPACE}/{book}".encode())),
                                 generation=g, selected_sha=list(pair[1])))
            views[g] = dict(generation=g, selected_sha=list(pair[1]), previous=list(receipts))
        previous = pair
    return views


def attempt(exe, area, data, status, expected=None):
    result = subprocess.run([exe], cwd=area, timeout=30, capture_output=True, env={
        "SA_DB_TEST_INPUT_MODE": "store-submit", "SA_DB_TEST_ORDER_CALL": encode(data).decode()})
    assert result.returncode == 0 and b"All 1 tests passed." in result.stderr, result.stderr.decode()
    line, *rest = result.stdout.splitlines()
    label, _, reply = line.partition(b" ")
    assert label.decode() == status, (label, status)
    assert (json.loads(reply) if reply else None) == expected
    return [json.loads(raw) for raw in rest]


def exercise(exe, area, book, *, submit=attempt, preseed_status="chosen", retry_status="chosen", rows_for=ledger):
    root = area / "owned-order-publisher.v1"
    first = root / "first" / SPACE
    first.mkdir(parents=True)
    seed = make_pair(first / "seed", book, 0, None, rows_for=rows_for)
    _, pin = make_pair(first, book, 1, seed[1], rows_for=rows_for)
    expected = reference(book, area / "reference", rows_for=rows_for)
    write(root, "selected", encode(descriptor(root, "first", pin, expected[1]["previous"])))
    write(root, "test-only", b"private signed order test only\n")
    lock = "PrivateOrderPair.write.lock"
    (root / lock).touch(exist_ok=False)
    identity = snapshot(root)[lock]
    views, held = [], {}
    for g, slot in enumerate(("first", "next", "third"), 1):
        before = snapshot(root)
        wanted = expected[g]
        history = wanted["previous"]
        view = projection(book, wanted, rows_for=rows_for)
        submitted = CALLS[book][g-1]
        if g > 1:
            actual = submit(exe, area, submitted, "published", history[-1])
            assert actual == [views[-1], view]
            assert snapshot(root)["selected.fixture"][:2] != before["selected.fixture"][:2]
        views.append(view)
        compare(root, area / "reference", slot, wanted)
        for name, state in held.items():
            assert snapshot(root / name) == state
        held[slot] = snapshot(root / slot)
        after = snapshot(root)
        assert after[lock] == identity and "pending.fixture" not in after
        for _ in range(2):
            assert call(exe, area, SA_DB_TEST_INPUT_MODE="store-current") == view
        for original, receipt in zip(CALLS[book][:g], history, strict=True):
            retry = dict(original, lines=original["lines"][::-1])
            expected_status = preseed_status if receipt["generation"] == 1 else retry_status
            assert submit(exe, area, retry, expected_status, receipt) == []
            assert snapshot(root) == after
    last = snapshot(root)
    # Legitimate alternative line allocation with the same total and number.
    original = next(c for c in CALLS[book] if len(c["lines"]) == 2)
    changed = request(original["request"], original["order"], original["total"]+1, -1)
    assert submit(exe, area, changed, "conflict") == [] and snapshot(root) == last
    assert submit(exe, area, request(107, 400, -60), "full") == [] and snapshot(root) == last
    assert submit(exe, area, CALLS[book][0], preseed_status, history[0]) == [] and snapshot(root) == last
    assert call(exe, area, SA_DB_TEST_INPUT_MODE="store-current") == views[-1]
    return dict(book=book, requests=[r["request"]["number"] for r in history],
                orders=[r["order_id"] for r in history], line_counts=[r["lines"] for r in history],
                receipt_sha256=[digest(encode(r)).hex() for r in history],
                view_sha256=[digest(encode(v)).hex() for v in views],
                totals=[sum(v["header_cents"]) for v in views], publications=2,
                independent_reads=7, original_no_write=7, unchanged_after_conflict_and_full=True)


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="ordinary-numbered-books-", dir=work) as folder:
        results = [exercise(exe, Path(folder) / name, name) for name in BOOKS]
    a, b = results
    assert a["totals"][-1] == b["totals"][-1] == 363
    assert len(set(a["receipt_sha256"] + b["receipt_sha256"])) == 6
    print(json.dumps(dict(books=results, retained_slots=3, product_writer=False,
                          crash_or_power_loss_tested=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
