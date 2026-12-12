"""Check normal creator and concurrent retry acknowledgements on one selection.

A trusted owner performs the usual directory sync and records its own
confirmation. Cooperative handoffs only; the same writer holds its lock
until all three observation phases have finished. No product database.
"""
import json
from pathlib import Path
import tempfile

from check_order_directory import trial
from check_order_store_requests import BOOKS, CALLS, args_for, call, digest, encode, ledger, projection


def exercise(exe, area, book):
    events = []

    def observe(phase, history, submit):
        receipt = history[-1]
        generation = receipt["generation"]
        order = CALLS[book][generation - 1]
        raw = call(exe, area, SA_DB_TEST_INPUT_MODE="store-current")
        assert raw == projection(book, dict(generation=generation, previous=history,
                                            selected_sha=receipt["selected_sha"]), rows_for=ledger)
        # This physical inspection is not the confirmation-aware receipt API.
        acknowledged = phase == "recorded"
        retry = "original" if acknowledged else "unconfirmed"
        query = "confirmed" if acknowledged else "unconfirmed"
        same = dict(order, lines=order["lines"][::-1])
        assert submit(exe, area, same, retry, receipt) == []
        assert submit(exe, area, order["request"], query, receipt, query=True) == []
        assert submit(exe, area, CALLS[book][0]["request"], "historical", history[0], query=True) == []
        if generation == 2:
            # Same ordinary third request succeeds later, not in the
            # active writer's critical section. No receipt exists for it.
            later = CALLS[book][2]
            assert submit(exe, area, later["request"], "not_selected", query=True) == []
            assert submit(exe, area, later, "busy") == []
            other = "not_selected/busy"
        else:
            # The earlier confirmed receipt must stay usable while a
            # different request is selected, even before its root sync.
            old = CALLS[book][1]
            assert submit(exe, area, old["request"], "confirmed", history[1], query=True) == []
            assert submit(exe, area, old, "original", history[1]) == []
            other = "confirmed/original"
        events.append(dict(generation=generation, phase=phase, same_retry=retry, same_query=query,
                           preexisting="historical", other=other, view=digest(encode(raw)).hex(),
                           receipt=digest(encode(receipt)).hex() if acknowledged else None))

    sync, ordinary = trial(exe, area, book, observe=observe)
    assert [e["phase"] for e in events] == ["visible", "synced", "recorded"] * 2
    for n, stage in enumerate(sync["stages"]):
        group = events[3*n:3*n+3]
        assert {e["view"] for e in group} == {ordinary["view_sha256"][n+1]}
        assert [e["receipt"] for e in group] == [None, None, stage["original_receipt_sha256"]]
    return dict(book=book, intervals=events), sync, ordinary


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="ordinary-cutoff-", dir=work) as folder:
        runs = [exercise(exe, Path(folder) / book, book) for book in BOOKS]
    for index, name, pin in (
        (1, "order-directory", "09483579c48845e62901db1338c568c88569727fa8fdf076b992890c12986444"),
        (2, "order-store-requests", "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980"),
    ):
        raw = (Path(__file__).parent / "evidence" / (name + ".json")).read_bytes()
        assert digest(raw).hex() == pin
        assert [row[index] for row in runs] == json.loads(raw)["books"]
    print(json.dumps(dict(books=[x[0] for x in runs], owner_record="volatile independent test ledger",
                          product_receipt=False, unchanged_during_each_barrier=True,
                          interruption_or_power_test=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
