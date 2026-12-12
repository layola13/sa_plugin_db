"""Build a read-only recovery report from this invocation's synthetic books.

The setup opens only the explicit private fixture. The reporting functions
consume already captured values and never take a database path or write handle.
"""
import argparse
import json
from pathlib import Path
import sys
import tempfile

from check_order_cutoff import BOOKS, checked_first, exercise, fingerprint, read, reconcile
from check_order_cutoff_review import rows
from check_order_pilot_writers import unchanged
from owned_project_state import snapshot


def scope(anchor, restored, ledger, requests, source, intended, *, cutoff):
    # An explicit historical prefix can match without certifying the head.
    through = anchor["generation"] if cutoff else len(ledger)
    frame = dict(scope="cutoff" if cutoff else "latest", receipt_count=through,
                 write_allowed=False, automatic_retry=False)
    if not cutoff and (source is None or requests is None):
        return dict(frame, status="unverified", reason="current_source_or_requests_unavailable",
                    orders=None, signed_delta_cents=None)
    if cutoff:
        assert through == 1
        first = ledger[0]["request"]["number"]
        current = {first: intended[first]}
    else:
        assert ledger == [source[slot]["record"] for slot in ("first", "current")]
        assert requests == [r["request"] for r in ledger]
        current = rows(source, ledger)
        assert current == intended
    old = rows(restored, ledger[:1])
    changes = []
    for entry in ledger[:through]:
        request = entry["request"]["number"]
        proof = reconcile(anchor, restored, ledger[:through], source, requests, request)
        item, previous = current[request], old.get(request)
        if proof == "present_at_cutoff":
            assert previous == item
            reason, status = "receipt_and_rows_match", "matched"
        else:
            assert proof == "acknowledged_after_cutoff" and previous is None
            reason, status = proof, "stopped"
        # Null denotes a verified lack of this order in the old set. A signed
        # contribution to the total is not a claim that a zero-cent row existed.
        changes.append(dict(request=request, order_id=item["order"], status=status, reason=reason,
                            accepted_receipt_sha256=fingerprint(entry), ledger_cents=item["cents"],
                            backup_cents=None if previous is None else previous["cents"],
                            signed_delta_cents=item["cents"] if previous is None else 0,
                            line_cents=item["lines"]))
    total = sum(c["signed_delta_cents"] for c in changes)
    assert total == sum(o["cents"] for o in current.values()) - sum(o["cents"] for o in old.values())
    # A zero-sum discrepancy would still stop the review.
    stop = any(c["status"] != "matched" for c in changes)
    return dict(frame, status="stopped" if stop else "matched",
                reason="reconcile_later_receipts" if stop else "verified_to_cutoff_only",
                orders=changes, signed_delta_cents=total)


def report(binary, area, initial, intended):
    log = area / "journal"
    anchor = read(log / "cutoff")
    ledger = [read(log / key) for key in ("original", "published")]
    requests = [read(log / key) for key in ("requested-original", "requested-next")]
    assert list(map(fingerprint, ledger)) == initial["receipt_sha256"]
    assert anchor["set_sha"] == initial["set_sha256"] == fingerprint(read(area / "archive"))

    def capture(name):
        raw = unchanged(binary, area / name, anchor["owner"])
        return json.loads(raw["observed"])

    old = capture("restored")
    assert checked_first(old, anchor["owner"]) == anchor
    assert old["current"]["record"] == ledger[0]
    cutoff = scope(anchor, old, ledger, None, None, intended, cutoff=True)
    partial = scope(anchor, old, ledger, requests, None, intended, cutoff=False)
    live = capture("source")
    assert scope(anchor, old, ledger, None, live, intended, cutoff=False) == partial
    latest = scope(anchor, old, ledger, requests, live, intended, cutoff=False)
    assert [r["status"] for r in (cutoff, partial, latest)] == ["matched", "unverified", "stopped"]
    assert partial["orders"] is None and partial["signed_delta_cents"] is None
    assert latest["orders"][0] == cutoff["orders"][0]
    return dict(book=initial["book"], owner_sha256=bytes(anchor["owner"]).hex(),
                backup_set_sha256=anchor["set_sha"], accepted_ledger_sha256=fingerprint(ledger),
                cutoff_generation=anchor["generation"], confirmed_generation=live["selection"]["generation"],
                latest_selector_sha256=fingerprint(live["selection"]),
                cutoff_comparison=cutoff, missing_evidence_control=partial, current_comparison=latest)


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("requires Linux assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "selection", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    memory, binary, work = (p.resolve(strict=True) for p in (args.memory, args.selection, args.work))
    summaries = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-recovery-summary-") as folder:
        for fixture in BOOKS:
            area = Path(folder) / fixture[0]
            initial = exercise(memory, binary, area, fixture)
            # Independent expectation from the two ordinary customer orders,
            # not reconstructed from the reader, receipt or backup package.
            _, ids, numbers, offset = fixture
            intended = {
                numbers[0]: dict(order=ids[0], cents=687 + offset, lines=[850 + offset, -163]),
                numbers[2]: dict(order=ids[2], cents=-150 - offset, lines=[23, -170 - offset, -3]),
            }
            before = snapshot(area)
            item = report(binary, area, initial, intended)
            assert snapshot(area) == before
            assert report(binary, area, initial, intended) == item and snapshot(area) == before
            summaries.append(item)
    assert [s["current_comparison"]["signed_delta_cents"] for s in summaries] == [-150, -250]
    print(json.dumps(dict(schema="owned-recovery-review/1", currency_unit="cent", books=summaries,
                          status="stopped", write_allowed=False, automatic_retry=False,
                          comparison="accepted minus verified backup", scope="synthetic closed books only",
                          independent_reads_per_root=2), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
