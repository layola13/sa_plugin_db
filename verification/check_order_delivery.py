"""Compare selected, owner-confirmed and independently received, in ordinary use.

Only the disposable private v1 fixtures. No production client, recovery,
network, fault, or negative delivery inference. A reply not supplied to the
read-only comparison may exist and have reached its client.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from check_order_owner_archive import reopen, write_book
from check_order_startup import separate_rows, startup
from check_order_store_requests import BOOKS, CALLS, args_for, call, digest, encode, projection, snapshot


def unpack(wire):
    assert len(wire) <= 8192 and wire.endswith(b"\n")
    label, _, raw = wire[:-1].partition(b" ")
    assert label == b"published"
    value = json.loads(raw)
    assert encode(value) == raw and value["generation"] in (2, 3)
    return value


def receive():
    # The client takes the writer's actual next line, with no read-ahead
    # into the two views for the owner. It sees no oracle or owner history.
    wire = sys.stdin.buffer.raw.readline(8193)
    unpack(wire)
    written = sys.stdout.buffer.write(wire)
    assert written == len(wire)
    sys.stdout.buffer.flush()


def prepare(exe, folder, book):
    folder.mkdir()
    client = folder / "private-client"
    client.mkdir(mode=0o700)
    slots = iter((2, 3))

    def capture(stream):
        generation = next(slots)
        path = client / f"received-{generation}.fixture"
        with path.open("xb") as logged:
            subprocess.run([sys.executable, "-B", str(Path(__file__).resolve()), "--private-receiver"],
                           stdin=stream, stdout=logged, cwd=client, check=True)
        wire = path.read_bytes()
        assert unpack(wire)["generation"] == generation
        return wire

    oracle = write_book(exe, folder, book, rows_for=separate_rows, receive=capture)
    assert list(slots) == []
    return oracle


def delivered(selected, wire):
    # Report only the client-owned bytes, never a reconstructed selection.
    if wire is None:
        return "not_supplied", None
    record = unpack(wire)
    if record["database_sha"] != selected["database_sha"]:
        return "other_book", None
    if record != selected:
        return "other_decision", None
    return "observed", wire


def check(exe, area, book, control, oracle, baseline):
    source = area / book / "source"
    before = snapshot(area)
    raw = call(exe, source, SA_DB_TEST_INPUT_MODE="store-current")
    receipts = raw["receipts"]
    assert raw == projection(book, dict(generation=3, previous=receipts,
                                        selected_sha=raw["base"]["selected_sha"]), rows_for=separate_rows)
    assert digest(encode(raw)).hex() == baseline["selected_view_sha256"] == oracle["view_sha256"][-1]
    assert [digest(encode(r)).hex() for r in receipts] == oracle["receipt_sha256"]
    assert sum(raw["header_cents"]) == sum(raw["line_cents"]) == baseline["total_cents"] == 363

    def logged(name, generation):
        return (area / name / "private-client" / f"received-{generation}.fixture").read_bytes()

    previous, latest, other = logged(book, 2), logged(book, 3), logged(control, 3)
    assert unpack(previous) == receipts[1] and unpack(latest) == receipts[2]
    assert receipts[1]["selected_sha"] != receipts[2]["selected_sha"] == raw["base"]["selected_sha"]
    assert CALLS[book][2]["total"] == CALLS[control][2]["total"] == -137
    assert unpack(other)["database_sha"] != receipts[2]["database_sha"]
    results = {}
    for case, cutoff, generation, witness, expected in (
            ("seed", 3, 1, None, "not_supplied"),
            ("earlier_received", 3, 2, previous, "observed"),
            ("received", 3, 3, latest, "observed"),
            ("no_record_supplied", 3, 3, None, "not_supplied"),
            ("other_book_equal_total", 3, 3, other, "other_book"),
            ("other_request", 3, 3, previous, "other_decision"),
            ("received_older_owner_cutoff", 2, 3, latest, "observed")):
        report, tip = startup(exe, source, reopen(area / book, book, cutoff)[0])
        assert report == baseline["reports"]["complete" if cutoff == 3 else "prior"]
        assert tip == dict(generation=3, database=report["database_sha"], selection=report["selected_sha"])
        assert not report["writes_permitted"] and not report["replay"]
        chosen = receipts[generation-1]
        row = report["rows"][generation-1]
        assert row["request"] == chosen["request"]["number"] and row["order"] == chosen["order_id"]
        reason, original = delivered(chosen, witness)
        assert reason == expected
        if expected == "observed":
            assert original is witness and unpack(original) == chosen
        else:
            assert original is None
        action = "report_only" if original is not None and report["action"] == "report_only" else "stop"
        assert snapshot(area) == before
        results[case] = dict(request=row["request"], generation=generation, cents=row["cents"],
                             owner=row["status"], client="received" if original is not None else "unknown",
                             evidence=reason, received_line_sha256=digest(original).hex() if original else None,
                             action=action)
    assert results["received_older_owner_cutoff"]["action"] == "stop"
    return dict(database_sha=report["database_sha"], current_sha=report["selected_sha"],
                selected_view_sha256=baseline["selected_view_sha256"], observations=results)


def main():
    exe, work = args_for(__doc__)
    existing = (Path(__file__).parent / "evidence" / "order-startup.json").read_bytes()
    assert digest(existing).hex() == "0508b9d6d7384fafd977020a273dcd367f78756480279a6b196a7021d15fb2ce"
    baseline = {b["book"]: b for b in json.loads(existing)["books"]}
    with tempfile.TemporaryDirectory(prefix="ordinary-client-order-", dir=work) as folder:
        area = Path(folder)
        prepared = {name: prepare(exe, area / name, name) for name in BOOKS}
        reports = {name: check(exe, area, name, other, prepared[name], baseline[name])
                   for name, other in zip(BOOKS, BOOKS[::-1], strict=True)}
    print(json.dumps(dict(books=reports, private_client_replies=4, read_only=True,
                          writes_permitted=False, replay=False, new_receipts_issued=0,
                          scope="offline delivery reconciliation after ordinary fixture setup"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("requires assertions")
    if sys.argv[1:] == ["--private-receiver"]:
        receive()
    else:
        main()
