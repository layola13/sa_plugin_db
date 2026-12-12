"""Typed decision boundary; normal, marked, owned three-slot orders only.

Hold a genuine seed cutoff before the second generation is selected. A later
unrelated request has room to publish but cannot advance on that cutoff.
"""
from contextlib import ExitStack
import json
from pathlib import Path
import tempfile

from check_order_directory import Ledger, hold, submitter
from check_order_store_requests import BOOKS, CALLS, args_for, attempt, digest, encode, exercise, request, snapshot


def check(exe, area, book):
    live, prior = Ledger(), Ledger()
    events, held_events = [], []
    submit = submitter(live, events)
    held = submitter(prior, held_events)
    checks = []

    def witnessed(binary, folder, order, status, expected=None):
        if status == "published" and expected["generation"] == 2:
            # The original seed exists before either new decision. Hold
            # its real root identity, not a synthetic "confirmed" flag.
            assert not live.confirmed and live.seed["generation"] == 1
            with ExitStack() as stack:
                prior.bind(hold(stack, folder / "owned-order-publisher.v1"), live.seed)
            assert prior.root_id == live.root_id
        if status == "published" and expected["generation"] == 3:
            assert len(events) == 1 and not prior.confirmed
            earlier = CALLS[book][1]
            second = live.confirmed[earlier["request"]]
            assert second["generation"] == 2
            before = snapshot(folder)
            # Files-only matching reports selected bytes, never an original ACK.
            assert attempt(binary, folder, earlier, "chosen", second) == []
            assert held(binary, folder, earlier, "unconfirmed", second) == []
            assert held(binary, folder, earlier["request"], "unconfirmed", second, query=True) == []
            changed = request(earlier["request"], earlier["order"], earlier["total"] + 1, -1)
            assert changed["total"] == earlier["total"] and changed != earlier
            assert held(binary, folder, changed, "conflict") == []
            assert snapshot(folder) == before
            # A real new order, on a free writer and one free slot.
            assert held(binary, folder, order, "unconfirmed", blocked_by=[prior.seed, second]) == []
            assert snapshot(folder) == before and not held_events and not prior.confirmed
            assert submit(binary, folder, earlier, "original", second) == []
            assert submit(binary, folder, earlier["request"], "confirmed", second, query=True) == []
            assert snapshot(folder) == before
            checks.append(dict(request=second["request"]["number"], record_sha256=digest(encode(second)).hex(),
                               files_only="chosen", seed_cutoff="unconfirmed", changed_detail="conflict",
                               fresh_query="confirmed", fresh_retry="original", new_id_on_cutoff="unconfirmed",
                               unchanged_before_owner_advance=True))
        # Normal separate operation with the active complete ledger.
        return submit(binary, folder, order, status, expected)

    baseline = exercise(exe, area, book, submit=witnessed, preseed_status="historical", retry_status="original")
    assert len(checks) == 1 and [e["generation"] for e in events] == [2, 3]
    assert live.root_id == prior.root_id and len(live.confirmed) == 2 and not prior.confirmed
    assert [row["original_receipt_sha256"] for row in events] == baseline["receipt_sha256"][1:]
    return dict(book=book, evidence=checks[0], final_generation=3,
                unique_new_selections=len(events), final_view_sha256=baseline["view_sha256"][-1]), baseline


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="private-typed-order-", dir=work) as folder:
        runs = [check(exe, Path(folder) / book, book) for book in BOOKS]
    expected = Path(__file__).parent / "evidence" / "order-store-requests.json"
    assert digest(expected.read_bytes()).hex() == "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980"
    assert [row[1] for row in runs] == json.loads(expected.read_bytes())["books"]
    print(json.dumps(dict(books=[row[0] for row in runs], owner_confirmed_initial_replies=4,
                          client_evidence_used=False, product_route=False, hardware_durability=False),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
