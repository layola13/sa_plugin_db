"""Owner-side cutoff drill for a closed, explicitly private two-slot fixture.

Nothing here accepts an external archive, opens a real database, or authorizes
an engine write to the restored copy. History completeness is an independent
fact of this single test owner, not inferred from the restored namespace.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import sys
import tempfile

from check_native_order_pilot import encode
from check_order_pilot_selection import G1, LOCK, MARKER, SELECTOR, digest
from check_order_pilot_writers import finish, make_inputs, point, session, unchanged
from owned_project_state import snapshot


BOOKS = (("morning", (9573777015, 12, 20005), (1229, 47, 99071), 0),
         ("evening", (930017, 811, 110024), (99071, 803, 1229), 100))


def fingerprint(obj):
    return sha256(encode(obj)).hexdigest()


def save(path, obj):
    with path.open("xb") as target:
        target.write(encode(obj))


def read(path):
    return json.loads(path.read_bytes())


def create_pair(area, owner, view, *, initial):
    # Called only for a fresh seed or an already approved, complete first set.
    root = area / "owned"
    area.mkdir()
    root.mkdir()
    (area / "caller").mkdir()
    (root / MARKER).write_text(f"private-order-flat.v1\n{bytes(owner).hex()}\n")
    if initial:
        (root / LOCK).write_bytes(b"")
    for name, data in zip(G1, [*map(bytes, view["images"]), encode(view["current"])], strict=True):
        (root / name).write_bytes(data)
    save(root / SELECTOR, view["selection"])


def observed(binary, area, owner, expected):
    actual = unchanged(binary, area, owner)
    assert actual == {"observed": encode(expected).decode()}
    return json.loads(actual["observed"])


def checked_first(view, owner):
    decision = view["current"]
    receipt = decision["record"]
    assert decision == view["first"] and decision["parent"] == [0] * 32
    assert receipt["database_sha"] == owner and receipt["generation"] == 1
    assert len(view["images"]) == 4
    assert decision["digests"] == [digest(bytes(data)) for data in view["images"]]
    assert view["selection"] == dict(generation=1, owner=owner, receipt_sha=digest(encode(decision)))
    return dict(owner=owner, generation=1, set_sha=fingerprint(view),
                selector_sha=fingerprint(view["selection"]), receipt_sha=fingerprint(receipt))


def restore(archive, anchor, destination):
    # Trust the owner's independent pinned record, never a hash supplied by
    # an archive alone. Only fixed fixture names, no lock or writer grants.
    view = read(archive)
    assert checked_first(view, anchor["owner"]) == anchor
    create_pair(destination, anchor["owner"], view, initial=False)
    assert not (destination / "owned" / LOCK).exists()


def reconcile(anchor, restored, journal, closed_source, attempts, request):
    # A prefix, even an intact one, is not evidence of a future absence.
    owner = anchor["owner"]
    assert checked_first(restored, owner) == anchor
    if request == restored["current"]["record"]["request"]["number"]:
        assert journal[0] == restored["current"]["record"]
        return "present_at_cutoff"
    if closed_source is None or len(journal) != 2 or attempts is None:
        return "unknown"
    # The only submission authority is this fixture's owner. Both acknowledged
    # decisions must agree with the independently read, closed source.
    assert closed_source["first"] == restored["current"]
    assert bytes(closed_source["current"]["parent"]).hex() == anchor["selector_sha"]
    assert closed_source["selection"]["owner"] == owner
    assert closed_source["selection"]["generation"] == 2
    records = [closed_source[part]["record"] for part in ("first", "current")]
    assert journal == records
    assert [r["generation"] for r in records] == [1, 2]
    assert all(r["database_sha"] == owner for r in records)
    if journal[1]["request"]["number"] == request:
        return "acknowledged_after_cutoff"
    if request in [entry["number"] for entry in attempts]:
        return "unknown"
    return "never_submitted_by_owner"


def review_only(outcomes):
    # Owner-side release policy for the entire restored set, not the engine.
    # Even a never-submitted ID cannot start a new branch of this history.
    if "unknown" in outcomes:
        return "need_complete_history"
    if "acknowledged_after_cutoff" in outcomes:
        return "reconcile_later_receipt"
    return "separate_approval_required"


def exercise(memory, binary, area, fixture):
    area.mkdir()
    source, target = area / "source", area / "restored"
    journal, archive, temp = area / "journal", area / "archive", area / "setup"
    journal.mkdir()
    temp.mkdir()
    owner, base, options = make_inputs(memory, temp, *fixture, "original")
    proposal, later = options[0]
    first, unused, second = fixture[2]
    assert len({first, unused, second}) == 3
    create_pair(source, owner, base, initial=True)
    # G1 is a preloaded fixture. Request its exact original receipt through
    # the existing writer reconciliation branch, not a fictitious G1 publish.
    candidate = dict(images=base["images"], parent=base["current"]["parent"],
                     record=base["current"]["record"])
    save(journal / "requested-original", candidate["record"]["request"])
    response = unchanged(binary, source, owner, candidate)
    assert response == {"original": encode(base).decode()}
    save(journal / "original", json.loads(response["original"])["current"]["record"])
    old = observed(binary, source, owner, base)
    save(archive, old)
    save(journal / "cutoff", checked_first(old, owner))
    save(journal / "requested-next", proposal["record"]["request"])
    old_evidence = snapshot(journal)
    with session(binary, source, owner, proposal) as writer:
        point(writer, b"prepared")
        reply = finish(writer, b"c")
    assert reply == {"published": encode(later).decode()}
    assert snapshot(journal) == old_evidence
    save(journal / "published", json.loads(reply["published"])["current"]["record"])
    settled = snapshot(source)
    closed_source = observed(binary, source, owner, later)
    records = [read(journal / name) for name in ("original", "published")]
    assert [r["request"]["number"] for r in records] == [first, second]
    attempts = [read(journal / name) for name in ("requested-original", "requested-next")]
    assert attempts == [r["request"] for r in records]
    anchor = read(journal / "cutoff")
    assert anchor["set_sha"] == fingerprint(base)
    stable = snapshot(journal)
    archive_bytes, archive_entry = archive.read_bytes(), archive.stat()
    restore(archive, anchor, target)
    fixed = snapshot(target)
    for _ in range(2):
        restored = observed(binary, target, owner, base)
        assert restored["current"]["record"] == records[0]
        assert restored["images"] != closed_source["images"]
        inputs = [first, second, unused]
        partial = [reconcile(anchor, restored, records[:1], None, None, i) for i in inputs]
        assert reconcile(anchor, restored, records, closed_source, None, unused) == "unknown"
        complete = [reconcile(anchor, restored, records, closed_source, attempts, i) for i in inputs]
        assert partial == ["present_at_cutoff", "unknown", "unknown"]
        assert complete == ["present_at_cutoff", "acknowledged_after_cutoff", "never_submitted_by_owner"]
        assert review_only(partial) == "need_complete_history"
        assert review_only(complete) == "reconcile_later_receipt"
        assert snapshot(target) == fixed
    assert snapshot(source) == settled and snapshot(journal) == stable
    assert archive.read_bytes() == archive_bytes
    assert archive.stat().st_ino == archive_entry.st_ino and archive.stat().st_ctime_ns == archive_entry.st_ctime_ns
    return {"book": fixture[0], "generation": anchor["generation"], "set_sha256": anchor["set_sha"],
            "receipt_sha256": list(map(fingerprint, records)), "request_ids": inputs,
            "with_prefix_only": partial, "with_owner_and_source": complete,
            "independent_reopens": 2, "unresolved_later_receipt": second,
            "operator_decision": review_only(complete), "destination_contains_writer_lock": False}


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("requires Linux assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("memory", "selection", "work"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    memory, binary, work = (p.resolve(strict=True) for p in (args.memory, args.selection, args.work))
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-complete-cutoff-") as folder:
        cases = [exercise(memory, binary, Path(folder) / f[0], f) for f in BOOKS]
    assert cases[0]["request_ids"][0] == cases[1]["request_ids"][1]
    assert cases[0]["set_sha256"] != cases[1]["set_sha256"]
    print(json.dumps({"cases": cases, "source_mutated_during_restore": False,
                      "writes_submitted_after_restore": 0, "scope": "private owner fixture only",
                      "original_was_preloaded": True, "durability_claim": False},
                     sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
