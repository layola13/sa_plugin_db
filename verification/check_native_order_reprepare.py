"""A stale distinct order may be prepared anew, not committed twice.

Use only the marked synthetic publisher namespace. Python independently
calculates every expected image and receipt in a separate, unselected area.
All post-initialization writes to the selected store come from native tests.
"""
import json
from pathlib import Path
import subprocess
import tempfile

from check_native_order_handoff import call, initialize
from check_native_order_input import (BOOKS, SPACE, args_for, digest, encode, ledger, make_pair,
                                      proposal, snapshot, write)
from check_native_order_writer import acquire, expect, finish, submitters


def oracle(book, reference):
    """Never seed the third image or hand either writer a new selection."""
    reference.mkdir()
    records, views = [], {}
    parent = None
    for generation in range(4):
        path = reference / str(generation)
        current = make_pair(path, book, generation, parent[1] if parent else None)
        if parent:
            records.append(dict(proposal(book, *parent), generation=generation,
                                selected_sha=list(current[1]),
                                database_sha=list(digest(f"{SPACE}/{book}".encode()))))
            orders, details = ledger(book, generation)
            views[generation] = dict(generation=generation, selected_sha=list(current[1]),
                                     previous=list(records), orders=list(map(list, orders)),
                                     details=list(map(list, details)))
        parent = current
    return views


def compare(root, reference, slot, wanted):
    level = wanted["generation"]
    visible = json.loads((root / "selected.fixture").read_bytes())
    assert visible["slot"] == slot and visible["selected_sha"] == wanted["selected_sha"]
    part = root / slot / SPACE
    history = dict(tag="private_order_receipts_v1", selected_sha=wanted["selected_sha"],
                   records=wanted["previous"])
    assert (part / "history.fixture").read_bytes() == encode(history)
    assert visible["history_sha"] == list(digest(encode(history)))
    # Compare all signed column and index bytes, schemas and metadata;
    # keep the reference directory outside the publisher's namespace.
    for step in range(level + 1):
        source = reference / str(step)
        actual = part if step == level else part / ("seed", "first", "second")[step]
        assert len(list(source.glob("*.fixture"))) == 12
        for leaf in source.glob("*.fixture"):
            assert (actual / leaf.name).read_bytes() == leaf.read_bytes()


def case(exe, area, book):
    root = area / "owned-order-publisher.v1"
    prior = initialize(root, book)
    write(root, "test-only", b"private signed order test only\n")
    lock = "PrivateOrderPair.write.lock"
    (root / lock).touch(exist_ok=False)
    reference = area / "oracle"
    views = oracle(book, reference)
    one, two, three = views[3]["previous"]
    assert prior[2] == one
    old = snapshot(root / "first")
    initial = snapshot(root)
    with submitters(exe, area, [8306, 8307]) as (a, b):
        acquire(a)
        acquire(b, b"busy")
        assert snapshot(root) == initial
        assert finish(a, "published") == two
        expect(b, b"owned")
        compare(root, reference, "next", views[2])
        middle = snapshot(root)
        retained = snapshot(root / "next")
        assert middle["selected.fixture"][:2] != initial["selected.fixture"][:2]
        # B reports stale before changing anything. The 'c' in finish()
        # explicitly requests fresh preparation under that same ownership.
        b.stdin.write(b"r")
        b.stdin.flush()
        expect(b, b"reprepare")
        assert snapshot(root) == middle
        with subprocess.Popen([str(exe)], cwd=area, env={"SA_DB_TEST_INPUT_MODE": "native-held"},
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as held:
            held_bytes = held.stdout.readline()
            assert json.loads(held_bytes) == views[2]
            assert snapshot(root) == middle
            assert finish(b, "published") == three
            final = snapshot(root)
            assert final[lock] == initial[lock] and "pending.fixture" not in final
            assert final["selected.fixture"][:2] != middle["selected.fixture"][:2]
            compare(root, reference, "third", views[3])
            # No writer remains; each fresh process opens the selected root
            # without receiving any current-generation pin or receipt fields.
            for _ in range(2):
                assert call(exe, area, SA_DB_TEST_INPUT_MODE="native-selected") == views[3]
                assert snapshot(root) == final
            observed, errors = held.communicate(b"v")
            assert held.returncode == 0 and b"All 1 tests passed." in errors, errors
            assert observed == held_bytes
        assert snapshot(root) == final
    for receipt in (one, two, three):
        with submitters(exe, area, [receipt["request"]["number"]]) as (retry,):
            acquire(retry)
            assert finish(retry, "original") == receipt
        assert snapshot(root) == final
    assert snapshot(root / "first") == old and snapshot(root / "next") == retained
    assert len(views[3]["orders"]) == 7 and len(views[3]["details"]) == 12
    assert sum(v for _, v in views[3]["orders"]) == sum(v for _, _, v in views[3]["details"]) == 2068
    results = [dict(generation=r["generation"], request=r["request"]["number"],
                    decision_sha256=bytes(r["decision_sha"]).hex(), receipt_sha256=digest(encode(r)).hex(),
                    selected_sha256=bytes(r["selected_sha"]).hex()) for r in (one, two, three)]
    return dict(book=book, receipts=results, unchanged_held_generation=2, fresh_generation=3,
                independent_reopens=2, original_no_write_retries=3, stale_no_write=True,
                older_slots_unchanged=True, orders=views[3]["orders"], details=views[3]["details"],
                total_cents=2068)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="native-reprepare-") as d:
        cases = [case(exe, Path(d) / book, book) for book in BOOKS]
    evidence = Path(__file__).parent / "evidence"
    previous = json.loads((evidence / "native-order-history.json").read_bytes())["cases_per_mode"]
    for c in cases:
        for i, r in enumerate(c["receipts"]):
            prior = next(x for x in previous if x["book"] == c["book"] and x["input_generation"] == i)
            assert r["decision_sha256"] == prior["candidate_sha256"]
    print(json.dumps(dict(cases=cases, product_writer=False, durability_proven=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
