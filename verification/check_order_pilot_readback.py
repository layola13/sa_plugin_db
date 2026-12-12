"""Current seven objects via DB's read helper and SCI's real operation 7.

Explicit owned test roots only. A complete advance plan can reuse the
pre-existing lock here, but cannot authorize the prior nested writer.
No new receipt is expected; the current one must remain byte-exact.
"""
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile

from check_order_pair_namespace import BOOKS, args_for
from check_order_pilot_preflight import (FUTURE, LAYERS, LOCK, SELECTOR, encode,
                                         matrix, populate)
from owned_project_state import snapshot


# One ordinary gap at a time. Caller and plugin are never omitted together.
OMIT = {"read": [("read", "pilot.g1.details.index")],
        "advance": [("read", "pilot.g1.receipt"), ("write", LOCK),
                    ("create", "pilot.g2.orders.index"), ("write", SELECTOR),
                    ("delete", SELECTOR)]}


def invoke(exe, area, token, intent, layer=None, missing=None):
    root = area / "owned"
    plan = matrix(intent)
    assert missing is None or missing in plan
    rights = {side: [g for g in plan if side != layer or g != missing] for side in LAYERS}
    before = snapshot(area)
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        setup = dict(kind="owned_order_preflight_v1", label=str(root), fd=fd,
                     owner=list(token), intent=intent, **rights)
        child = subprocess.run([str(exe)], cwd=area / "caller", pass_fds=(fd,),
                               env=dict(SA_DB_PILOT_TEST="readback-v1"), capture_output=True,
                               input=encode(setup))
        assert os.path.samestat(os.fstat(fd), root.stat())
    finally:
        os.close(fd)
    assert before == snapshot(area), (intent, layer, missing)
    assert child.returncode == 0 and b"All 1 tests passed." in child.stderr, child.stderr.decode()
    return json.loads(child.stdout)


def run(exe, area, book):
    root = area / "owned"
    root.mkdir(parents=True)
    (area / "caller").mkdir()
    token, digest = populate(root, book)
    original = snapshot(area)
    previous = (root / "pilot.g1.receipt").read_bytes()
    selector = (root / SELECTOR).read_bytes()
    receipt = json.loads(previous)
    assert receipt["book"] == book and receipt["generation"] == 1
    assert json.loads(selector) == dict(generation=1, receipt=sha256(previous).hexdigest())
    for part, value in receipt["payloads"].items():
        assert sha256((root / f"pilot.g1.{part}").read_bytes()).hexdigest() == value
    wanted = dict(digest=digest, prior_receipt=previous.decode(), selector=selector.decode())
    # Independent processes before, during and after the lock-only check.
    first = invoke(exe, area, token, "read")
    assert first == {"observed": wanted}
    refusals = []
    for intent, omissions in OMIT.items():
        for layer in LAYERS:
            for op, leaf in omissions:
                grant = dict(op=op, leaf=leaf)
                got = invoke(exe, area, token, intent, layer, grant)
                assert got == {"denied": dict(layer=layer, grant=grant)}
                refusals.append(got["denied"])
    full = invoke(exe, area, token, "advance")
    assert full == {"publisher_unavailable": {"under_existing_lock": wanted}}
    last = invoke(exe, area, token, "read")
    assert last == first
    assert original == snapshot(area)
    assert all(not (root / name).exists() for name in FUTURE)
    return dict(book=book, current_set_sha256=digest, current_receipt_sha256=sha256(previous).hexdigest(),
                selector_sha256=sha256(selector).hexdigest(),
                read_only_reopens=2, publisher_unavailable=1, missing_rights=len(refusals),
                unchanged=len(refusals) + 3, denials_sha256=sha256(encode(refusals)).hexdigest())


def main():
    exe, parent = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=parent, prefix="owned-readback-") as work:
        cases = [run(exe, Path(work) / book, book) for book in BOOKS]
    assert len({c["current_receipt_sha256"] for c in cases}) == 2
    assert sum(c["unchanged"] for c in cases) == 30
    print(json.dumps(dict(cases=cases, omitted_per_layer=OMIT, old_receipt_only=True,
                          new_receipts=0, root_switches=0), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
