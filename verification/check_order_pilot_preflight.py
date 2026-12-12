"""Two-layer SCI grant checks, for owned disposable order fixtures only.

The Python owner prepares a complete current set in a fresh test namespace.
The Zig verifier has no storage mutator. No configured or default DB or
installed manifest is involved. These are test labels and synthetic payloads,
not a storage format or a transaction.
"""
from collections import Counter
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile

from check_order_pair_namespace import BOOKS, args_for, expected
from owned_project_state import snapshot

MARKER = "private-order-pilot.identity"
SELECTOR = "pilot.selected"
LOCK = "pilot.write.lock"
ROLES = ("orders", "details", "orders.index", "details.index", "receipt")
CURRENT = (MARKER, SELECTOR, *(f"pilot.g1.{role}" for role in ROLES))
FUTURE = tuple(f"pilot.g2.{role}" for role in ROLES)
LAYERS = ("caller", "policy")


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def matrix(intent):
    # Independent owner oracle grouped by operation, not the Zig plan order.
    assert intent in ("read", "advance")
    rights = {"read": CURRENT}
    if intent == "advance":
        rights["read"] += (LOCK, *FUTURE)
        rights.update(write=(SELECTOR, LOCK, *FUTURE),
                      create=(SELECTOR, *FUTURE), delete=(SELECTOR,))
    plan = [dict(op=op, leaf=name) for op, leaves in rights.items() for name in leaves]
    counts = Counter(grant["op"] for grant in plan)
    assert counts == ({"read": 7} if intent == "read" else
                      {"read": 13, "write": 7, "create": 6, "delete": 1})
    assert len(set((g["leaf"], g["op"]) for g in plan)) == len(plan)
    return plan


def populate(root, book):
    token = sha256(f"order-preflight/{book}".encode()).digest()
    rows = expected(book, 1)
    images = {role: encode(data) for role, data in rows.items()}
    images["orders.index"] = encode(sorted([r["id"], i] for i, r in enumerate(rows["orders"])))
    images["details.index"] = encode(sorted([r["id"], r["number"], i]
                                            for i, r in enumerate(rows["details"])))
    images["receipt"] = encode(dict(book=book, generation=1, request=f"first-{book}",
                                    payloads={k: sha256(v).hexdigest() for k, v in images.items()}))
    files = {MARKER: f"private-order-pilot.v1\n{token.hex()}\n".encode(),
             SELECTOR: encode(dict(generation=1, receipt=sha256(images["receipt"]).hexdigest())),
             LOCK: b"", "private-order-pilot.ready": f"ready.v1\n{token.hex()}\n".encode()}
    for name, data in images.items():
        files[f"pilot.g1.{name}"] = data
    for name, data in files.items():
        (root / name).write_bytes(data)
    digest = sha256()
    for name in CURRENT:
        digest.update(name.encode() + b"\0" + sha256(files[name]).digest())
    return token, digest.hexdigest()


def verify(exe, area, setup, digest, intent):
    plan = matrix(intent)
    omissions = [(layer, grant) for layer in LAYERS for grant in plan]
    cases = [(None, None), *omissions]
    results = []
    for layer, missing in cases:
        rights = {side: [g for g in plan if side != layer or g != missing] for side in LAYERS}
        if missing is None:
            want = dict(checked=dict(intent=intent, each_layer=len(plan),
                                     objects_read=len(CURRENT), digest=digest))
        else:
            assert len(rights[layer]) == len(plan) - 1
            want = dict(denied=dict(layer=layer, grant=missing))
        before = snapshot(area)
        result = subprocess.run([str(exe)], cwd=area / "caller", pass_fds=(setup["fd"],),
                                env=dict(SA_DB_PILOT_TEST="preflight-v1"), capture_output=True,
                                input=encode(dict(**setup, intent=intent, **rights)))
        assert before == snapshot(area), (intent, layer, missing)
        assert result.returncode == 0 and b"All 1 tests passed." in result.stderr, result.stderr.decode()
        got = json.loads(result.stdout)
        assert got == want, (intent, layer, missing, got, want)
        results.append(got)
    return dict(intent=intent, rights_per_layer=len(plan), complete=results[0]["checked"],
                omitted_each_layer=len(omissions) // 2, unchanged=len(cases),
                all_results_sha256=sha256(encode(results)).hexdigest())


def run(exe, area, book):
    root = area / "owned"
    root.mkdir(parents=True)
    cwd = area / "caller"
    cwd.mkdir()
    (cwd / "control.txt").write_text("unrelated caller\n")
    token, digest = populate(root, book)
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        setup = dict(kind="owned_order_preflight_v1", label=str(root), fd=fd, owner=list(token))
        checks = [verify(exe, area, setup, digest, intent) for intent in ("read", "advance")]
        assert os.path.samestat(os.fstat(fd), root.stat())
    finally:
        os.close(fd)
    assert all(not (root / leaf).exists() for leaf in FUTURE)
    return dict(book=book, checks=checks)


def main():
    exe, parent = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=parent, prefix="owned-preflight-") as work:
        cases = [run(exe, Path(work) / book, book) for book in BOOKS]
    assert len({c["checks"][0]["complete"]["digest"] for c in cases}) == 2
    unchanged = sum(v["unchanged"] for c in cases for v in c["checks"])
    assert unchanged == 140
    print(json.dumps(dict(cases=cases, product_broker=False, full_snapshot_unchanged=unchanged,
                          complete=4, missing_grant_denials=unchanged - 4,
                          layers=LAYERS, rights={i: matrix(i) for i in ("read", "advance")}),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
