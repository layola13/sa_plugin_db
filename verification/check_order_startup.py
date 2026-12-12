"""Read-only native startup reconciliation, with no receipt or replay.

Use only freshly owned v1 roots. Both writers and original owners have
closed before any startup. The test owner opens one explicit independent
cutoff or reports no coverage. It never promotes a DB row to an ACK.
"""
from contextlib import ExitStack
import json
from pathlib import Path
import subprocess
import tempfile

from check_order_directory import advance, event, hold, identity, read
from check_order_owner_archive import independently, reopen
from check_order_store_requests import BOOKS, CALLS, SPACE, args_for, call, digest, encode, ledger, projection, snapshot


def separate_rows(book, generation):
    # Keep the published north oracle exact. Only the two zero-net starting
    # records change in south, so not one business key is common to the books.
    headers, lines = ledger(book, generation)
    if book == "south":
        headers[:2] = [(51, 265), (52, -265)]
        lines[:2] = [(51, 1, 265), (52, 1, -265)]
    return headers, lines


def startup(exe, source, proof):
    root = source / "owned-order-publisher.v1"
    with ExitStack() as held:
        fd = hold(held, root)
        assert read(fd, "test-only.fixture") == b"private signed order test only\n"
        with subprocess.Popen([exe], cwd=source, env={"SA_DB_TEST_INPUT_MODE": "store-startup"},
                              close_fds=True, bufsize=0, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as actor:
            assert event(actor, "attached", fd) == {}
            advance(actor, b"a")
            tip = event(actor, "coverage", fd)
            available = proof is not None and proof.root_id == identity(fd) and (
                bytes(proof.seed["database_sha"]).hex() == tip["database"])
            if available:
                advance(actor, str(1 + len(proof.confirmed)).encode())
                assert tip["generation"] == 3
                for _ in range(3):
                    proof.classify(actor, fd, None)
            else:
                advance(actor, b"u")
            response, err = actor.communicate()
            assert actor.returncode == 0 and b"All 1 tests passed." in err, err
    return json.loads(response), tip


def expected(book, tip, cutoff):
    summary = dict(action="stop", state="unavailable", writes_permitted=False, replay=False,
                   database_sha=None, selected_sha=None, generation=None, covered_through=None,
                   unconfirmed_cents=None, rows=[])
    if cutoff is None:
        return summary
    gap = 0
    for generation, c in enumerate(CALLS[book], 1):
        status = "historical" if generation == 1 else "confirmed"
        if generation > cutoff:
            gap += c["total"]
            status = "visible_unconfirmed"
        summary["rows"].append(dict(generation=generation, request=c["request"], order=c["order"],
                                    cents=c["total"], lines=len(c["lines"]), status=status))
    summary.update(database_sha=tip["database"], selected_sha=tip["selection"], generation=3,
                   covered_through=cutoff, state="visible_unconfirmed", unconfirmed_cents=gap)
    if cutoff == 3:
        summary.update(state="reconciled", action="report_only")
    return summary


def check(exe, area, book, control, receipt_report):
    source = area / book / "source"
    snapshot_before = snapshot(area)
    raw = call(exe, source, SA_DB_TEST_INPUT_MODE="store-current")
    assert digest(encode(raw)).hex() == receipt_report["view_sha256"][-1]
    assert raw == projection(book, dict(generation=3, previous=raw["receipts"],
                                        selected_sha=raw["base"]["selected_sha"]), rows_for=separate_rows)
    assert [digest(encode(r)).hex() for r in raw["receipts"]] == receipt_report["receipt_sha256"]
    assert sum(raw["header_cents"]) == sum(raw["line_cents"]) == 363
    tip = dict(database=digest(f"{SPACE}/{book}".encode()).hex(), generation=3,
               selection=bytes(raw["base"]["selected_sha"]).hex())
    results = {}
    for key, evidence, cutoff in (("prior", book, 2), ("complete", book, 3),
                                  ("no_cutoff", None, None), ("other_book", control, 3)):
        proof = None if evidence is None else reopen(area / evidence, evidence, cutoff)[0]
        if evidence == control:
            assert bytes(proof.seed["database_sha"]).hex() != tip["database"]
        result, seen = startup(exe, source, proof)
        assert seen == tip
        assert result == expected(book, tip, cutoff if evidence == book else None)
        assert snapshot(area) == snapshot_before
        results[key] = result
    assert results["prior"]["unconfirmed_cents"] == -137
    assert results["complete"]["unconfirmed_cents"] == 0
    assert results["no_cutoff"] == results["other_book"]
    return dict(book=book, total_cents=363, selected_view_sha256=digest(encode(raw)).hex(), reports=results)


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, work = args_for(__doc__)
    ref = (Path(__file__).parent / "evidence" / "order-store-requests.json").read_bytes()
    assert digest(ref).hex() == "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980"
    left, right = BOOKS
    assert {k for k, _ in separate_rows(left, 3)[0]}.isdisjoint(k for k, _ in separate_rows(right, 3)[0])
    with tempfile.TemporaryDirectory(prefix="ordinary-startup-", dir=work) as folder:
        area = Path(folder)
        written = {}
        for book in BOOKS:
            (area / book).mkdir()
            written[book] = independently(exe, area / book, book, None, rows_for=separate_rows)
        assert written[left] == json.loads(ref)["books"][0]
        assert written[right]["totals"] == [400, 500, 363]
        a = check(exe, area, left, right, written[left])
        b = check(exe, area, right, left, written[right])
        for attr in ("database_sha", "selected_sha"):
            assert a["reports"]["complete"][attr] != b["reports"]["complete"][attr]
    print(json.dumps(dict(books=[a, b], views_changed=False, replays=0, new_receipts=0,
                          test_only=True), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
