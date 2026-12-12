"""One native test-only selector, two process submitters, ordinary handoffs.

Python only creates the new marked fixture, orders the normal API calls and
checks the result. No product DB, real caller data or durability assertions.
"""
from contextlib import contextmanager
import json
from pathlib import Path
import subprocess
import tempfile

from check_native_order_handoff import (BOOKS, SPACE, args_for, digest, initialize, ledger,
                                        physical_rows, proposal, selected, snapshot, write)


@contextmanager
def submitters(exe, area, numbers):
    processes = []
    try:
        for number in numbers:
            p = subprocess.Popen([str(exe)], cwd=area, env={"SA_DB_TEST_INPUT_MODE": f"native-{number}"},
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            processes.append(p)
            expect(p, b"prepared")
        yield processes
    finally:
        # Close all test inputs first; no process is interrupted by the driver.
        for p in processes:
            if not p.stdin.closed:
                p.stdin.close()
        for p in processes:
            p.wait()
            p.stdout.close()
            p.stderr.close()


def expect(process, message):
    line = process.stdout.readline()
    if not line:
        raise AssertionError(process.stderr.read().decode())
    assert line == message + b"\n", line


def acquire(process, message=b"owned"):
    process.stdin.write(b"g")
    process.stdin.flush()
    expect(process, message)


def finish(process, status):
    data, errors = process.communicate(b"n" if status == "cancelled" else b"c")
    assert process.returncode == 0 and b"All 1 tests passed." in errors, errors.decode()
    label, _, payload = data.strip().partition(b" ")
    assert label.decode() == status, data
    if status in ("published", "original"):
        return json.loads(payload)
    assert not payload


def verify(exe, root, book, prior, new):
    before = snapshot(root)
    old = prior[2]
    visible = json.loads((root / "selected.fixture").read_bytes())
    assert visible["slot"] == ("next" if new else "first")
    part = root / visible["slot"] / SPACE
    assert digest((part / "pair.fixture").read_bytes()) == bytes(visible["selected_sha"])
    assert digest((part / "history.fixture").read_bytes()) == bytes(visible["history_sha"])
    assert physical_rows(part) == ledger(book, 2 if new else 1)
    for _ in range(2):
        response = selected(exe, root)
        if new:
            assert response == {"previous": [old, new], "receipt": new}
        else:
            assert response["previous"] == [old] and "receipt" not in response
    assert before == snapshot(root)
    return bytes(visible["selected_sha"]).hex()


def case(exe, area, book, scenario):
    root = area / "owned-order-publisher.v1"
    prior = initialize(root, book)
    write(root, "test-only", b"private signed order test only\n")
    # Allocate the one shared lock as part of the initial control state.
    lock = "PrivateOrderPair.write.lock"
    (root / lock).touch(exist_ok=False)
    initial = snapshot(root)
    first_slot = snapshot(root / "first")
    answer = None
    outcome = {"cancel": "cancelled", "same": "original", "other": "reprepare"}[scenario]
    if scenario == "cancel":
        with submitters(exe, area, [8306]) as (owner,):
            acquire(owner)
            finish(owner, "cancelled")
        assert snapshot(root) == initial
    else:
        other = 8306 if scenario == "same" else 8307
        with submitters(exe, area, [8306, other]) as (first, second):
            # Both captured generation 1. Only the first owns the writer
            # object. Observe real contention before allowing it to commit.
            acquire(first)
            acquire(second, b"busy")
            assert snapshot(root) == initial
            answer = finish(first, "published")
            expect(second, b"owned")
            after_first = snapshot(root)
            assert after_first[lock] == initial[lock]
            assert initial["selected.fixture"][:2] != after_first["selected.fixture"][:2]
            assert "pending.fixture" not in after_first
            selected_pin = json.loads((root / "selected.fixture").read_bytes())["selected_sha"]
            assert answer == dict(proposal(book, prior[0], prior[1]), selected_sha=selected_pin,
                                  generation=2, database_sha=prior[2]["database_sha"])
            observed = finish(second, outcome)
            assert observed == (answer if scenario == "same" else None)
            assert snapshot(root) == after_first
        # A fresh post-publication submission also gets the original receipt.
        with submitters(exe, area, [8306]) as (retry,):
            acquire(retry)
            assert finish(retry, "original") == answer
        assert snapshot(root) == after_first
    assert snapshot(root / "first") == first_slot
    pin = verify(exe, root, book, prior, answer)
    return dict(book=book, scenario=scenario, outcome=outcome, observed_contention=scenario != "cancel",
                confirmed_request=answer["request"]["number"] if answer else None,
                receipt_decision_sha256=bytes(answer["decision_sha"]).hex() if answer else None,
                selected_sha256=pin, reopens=2, second_or_cancel_unchanged=True, first_input_unchanged=True)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="native-submitters-") as d:
        cases = [case(exe, Path(d) / f"{b}-{k}", b, k) for b in BOOKS for k in ("cancel", "same", "other")]
    # Compare to the earlier independent single-writer fixture, not just
    # agreement between the two submitters.
    baseline = Path(__file__).parent / "evidence/native-order-handoff.json"
    expected = json.loads(baseline.read_bytes())["cases_per_mode"]
    for c in cases:
        row = next(x for x in expected if x["book"] == c["book"] and x["cancelled"] == (c["scenario"] == "cancel"))
        assert row["selected_sha256"] == c["selected_sha256"]
        assert row["new_receipt_decision"] == c["receipt_decision_sha256"]
    print(json.dumps(dict(cases=cases, writer="private Zig test", product_writer=False, durability_proven=False),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
