"""Read-only operator worksheet over this run's private cutoff drill.

No imported backup, product directory or writer input. The cutoff fixture
finishes ordinary setup first. Everything checked below is then read-only.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from struct import iter_unpack, pack, unpack
import sys
import tempfile

from check_order_cutoff import BOOKS, exercise, fingerprint, read, reconcile
from check_order_pilot_writers import unchanged
from owned_project_state import snapshot


def rows(view, receipts):
    # Verify physical column-to-row attribution independently of both the
    # aggregate and the receipt's order ID. Index entries include row slots.
    n, m = len(receipts), sum(r["lines"] for r in receipts)
    orders, lines, order_index, line_index = map(bytes, view["images"])
    heads = list(zip(unpack(f"<{n}Q", orders[:8*n]), unpack(f"<{n}q", orders[8*n:]), strict=True))
    detail = list(zip(unpack(f"<{m}Q", lines[:8*m]), unpack(f"<{m}Q", lines[8*m:16*m]),
                      unpack(f"<{m}q", lines[16*m:]), strict=True))
    assert list(iter_unpack("<QQ", order_index)) == sorted((k, i) for i, (k, _) in enumerate(heads))
    assert list(iter_unpack("<QQQ", line_index)) == sorted((k, j, i) for i, (k, j, _) in enumerate(detail))
    totals = dict(heads)
    assert len(totals) == n and all(k in totals for k, _, _ in detail)
    assert set(totals) == {r["order_id"] for r in receipts}
    result = {}
    for receipt in receipts:
        key = receipt["order_id"]
        parts = sorted((i, c) for k, i, c in detail if k == key)
        assert [i for i, _ in parts] == list(range(1, receipt["lines"] + 1))
        amount = sum(c for _, c in parts)
        assert amount == totals[key] and receipt["headers"] == 1
        data = (b"sa-db.order-append.v1\0" + pack("<QqQ", key, amount, len(parts))
                + b"".join(pack("<Qq", i, c) for i, c in parts))
        request = receipt["request"]
        assert sha256(data).digest() == bytes(request["content_sha"])
        assert request["number"] not in result
        result[request["number"]] = dict(order=key, cents=amount, lines=[c for _, c in parts])
    return result


def worksheet(binary, area, prior):
    journal = area / "journal"
    anchor = read(journal / "cutoff")
    records = [read(journal / k) for k in ("original", "published")]
    attempts = [read(journal / k) for k in ("requested-original", "requested-next")]
    first, later, unused = prior["request_ids"]
    assert list(map(fingerprint, records)) == prior["receipt_sha256"]
    assert attempts == [r["request"] for r in records]
    assert [r["number"] for r in attempts] == [first, later]
    assert anchor["set_sha"] == prior["set_sha256"] == fingerprint(read(area / "archive"))

    def reopen(which):
        return json.loads(unchanged(binary, area / which, anchor["owner"])["observed"])

    restored = reopen("restored")
    assert restored == read(area / "archive")
    # Receipt in hand, but no independent current source: acknowledge that
    # evidence exists while holding reconciliation. No missing-order verdict.
    assert reconcile(anchor, restored, records, None, attempts, later) == "unknown"
    source = reopen("source")
    assert reconcile(anchor, restored, records, source, attempts, first) == "present_at_cutoff"
    assert reconcile(anchor, restored, records, source, attempts, later) == "acknowledged_after_cutoff"
    assert reconcile(anchor, restored, records, source, None, unused) == "unknown"
    assert reconcile(anchor, restored, records, source, attempts, unused) == "never_submitted_by_owner"
    old, current = rows(restored, records[:1]), rows(source, records)
    assert old == {first: current[first]} and current.keys() - old.keys() == {later}
    before = sum(o["cents"] for o in old.values())
    after = sum(o["cents"] for o in current.values())
    assert after - before == current[later]["cents"]
    return dict(book=prior["book"], source_generation=2, restore_generation=1,
                restore_cents=before, source_cents=after, acknowledged_request=later,
                receipt_sha256=fingerprint(records[1]), outside_restored_set=current[later],
                without_current_source="receipt held; coverage unknown", action="review; no replay")


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("requires Linux assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "selection", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    memory, binary, work = (p.resolve(strict=True) for p in (args.memory, args.selection, args.work))
    checks = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-review-") as folder:
        for book in BOOKS:
            area = Path(folder) / book[0]
            trial = exercise(memory, binary, area, book)
            before = snapshot(area)
            answer = worksheet(binary, area, trial)
            assert snapshot(area) == before
            assert worksheet(binary, area, trial) == answer
            assert snapshot(area) == before
            checks.append(answer)
    assert [r["source_cents"] for r in checks] == [537, 537]
    assert [r["restore_cents"] for r in checks] == [687, 787]
    assert [r["outside_restored_set"]["lines"] for r in checks] == [[23, -170, -3], [23, -270, -3]]
    print(json.dumps(dict(checks=checks, reopens_per_root=2, review_changes=0,
                          automatic_retry=False, write_release=False, scope="synthetic operator review"),
                     sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
