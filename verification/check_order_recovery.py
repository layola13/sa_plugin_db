"""Normal closed private books through the trusted one-root recovery adapter.

The writer fixtures are unchanged. After their orderly close, the reader
gets only one path-only database descriptor and, optionally, two retained
read-only evidence files. No owner exchange, default path, or retry.
"""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import tempfile

from check_order_directory import identity
from check_order_owner_archive import ARCHIVE, FILES, independently, reopen
from check_order_startup import separate_rows
from check_order_store_requests import BOOKS, args_for, digest, encode, projection, snapshot


def inspect(exe, area, folder, sealed):
    root = folder / "source/owned-order-publisher.v1"
    before = snapshot(area)
    with ExitStack() as holders:
        db = os.open(root, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        holders.callback(os.close, db)
        env = dict(SA_DB_TEST_INPUT_MODE="store-inspect-root", SA_DB_TEST_SELECTED_FD=str(db))
        fds = [db]
        if sealed is not None:
            authority, kind, through, same_root = sealed
            ledger, rows, sha = reopen(authority, kind, through)
            assert (identity(db) == ledger.root_id) == same_root
            assert len(rows) == through
            for label, name in (("BOUND", "root.fixture"), ("CONFIRMED", FILES[through])):
                file = holders.enter_context((authority / ARCHIVE / name).open("rb"))
                raw = file.read()
                if label == "BOUND":
                    assert json.loads(raw) == ledger.root_id
                else:
                    assert digest(raw).hex() == sha
                file.seek(0)
                fds.append(file.fileno())
                env[f"SA_DB_TEST_{label}_FD"] = str(file.fileno())
        proc = subprocess.run([exe], stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
                              cwd=area / "reader", env=env, pass_fds=fds)
    assert before == snapshot(area)
    assert proc.returncode == 0 and b"native order input:" in proc.stderr, proc.stderr.decode()
    assert b"All 1 tests passed." in proc.stderr
    assert len(proc.stdout.splitlines()) == 1
    return json.loads(proc.stdout)


def check(exe, area, book, other, prior):
    folder = area / book
    receipt_owner, rows, archive = reopen(folder, book, 3)
    # The entire legitimate confirmation history matches at a different
    # root. The data equality alone cannot grant this root an ACK.
    twin = area / f"second-{book}"
    alternate, same_rows, duplicate = reopen(twin, book, 3)
    assert receipt_owner.root_id != alternate.root_id and same_rows == rows and archive == duplicate
    expected = projection(book, dict(generation=3, previous=rows, selected_sha=rows[-1]["selected_sha"]),
                          rows_for=separate_rows)
    assert digest(encode(expected)).hex() == prior["selected_view_sha256"]
    assert sum(expected["header_cents"]) == sum(expected["line_cents"]) == 363
    scenarios = {
        "no_cutoff": None,
        "prior": (folder, book, 2, True),
        "complete": (folder, book, 3, True),
        "other_book": (area / other, other, 3, False),
        "same_book_different_directory": (twin, book, 3, False),
    }
    out = {}
    for name, evidence in scenarios.items():
        a = inspect(exe, area, folder, evidence)
        b = inspect(exe, area, folder, evidence)
        report = prior["reports"]["no_cutoff" if name == "same_book_different_directory" else name]
        assert a == b == dict(current=expected, owner_evidence=report)
        assert not report["writes_permitted"] and not report["replay"]
        out[name] = [report["action"], report["state"], report["covered_through"], report["unconfirmed_cents"]]
    assert out["prior"] == ["stop", "visible_unconfirmed", 2, -137]
    assert out["complete"] == ["report_only", "reconciled", 3, 0]
    for name in ("no_cutoff", "other_book", "same_book_different_directory"):
        assert out[name] == ["stop", "unavailable", None, None]
    return dict(book=book, selected_sha=bytes(rows[-1]["selected_sha"]).hex(),
                complete_view_sha256=prior["selected_view_sha256"],
                independent_reads=2 * len(scenarios), same_content_distinct_root=True, cases=out)


def main():
    exe, work = args_for(__doc__)
    old = (Path(__file__).parent / "evidence/order-startup.json").read_bytes()
    assert digest(old).hex() == "0508b9d6d7384fafd977020a273dcd367f78756480279a6b196a7021d15fb2ce"
    reports = {entry["book"]: entry for entry in json.loads(old)["books"]}
    left, right = BOOKS
    with tempfile.TemporaryDirectory(prefix="private-recovery-", dir=work) as tmp:
        area = Path(tmp)
        (area / "reader").mkdir()
        for book in BOOKS:
            for path in (area / book, area / f"second-{book}"):
                path.mkdir()
                independently(exe, path, book, None, rows_for=separate_rows)
        initial = snapshot(area)
        results = [check(exe, area, a, b, reports[a]) for a, b in ((left, right), (right, left))]
        assert initial == snapshot(area)
    print(json.dumps(dict(books=results, phases=["action", "state", "covered_through", "unconfirmed_cents"],
                          reads=20, owner_exchanges_during_reads=0, reader_changes=0, new_receipts=0,
                          production=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
