"""Actual static DB read commands and SCI broker on a fresh synthetic order WAL.

This is neither a plugin installation nor the formal loader. The caller and
the package policy must independently allow each selected object. Commands
must never checkpoint, including when returning the pending order.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

from check_managed_read_authority import (BUILDS, FIXED, GUARDS, HEAD, HERE, SIDES, TIP,
                                          build, inventory, seed, separate, source_units)
from check_order_column_handoff import publication
from check_writer_recovery import COUNT, TX_BYTES, orders, run
from owned_project_state import snapshot

FILTER = "owned read command:"
PLANS = dict(status=FIXED[:2], row=FIXED[:2] + FIXED[-2:], checkpointed=FIXED,
             current=FIXED + TIP)
HEADER = "view: checkpointed-manifest\nwal_tip: not-read\n"
EXPECTED = {
    "status": HEADER + "row_count: 4\nsegment_count: 2\nepoch: 3\nlocked: false\n",
    "row": HEADER + "epoch: 3\nrow_index: 2\nrow_hex: " + struct.pack("<Qq", 303, -120).hex() + "\n",
    "checkpointed": dict(view="checkpointed-manifest", wal_tip="not-read",
                         epoch=3, columns=["TOTAL"], rows=[]),
    "current": dict(view="current-locked", wal_tip="read",
                    epoch=4, columns=["TOTAL"], rows=[[-501]]),
}


def check(exe, area, scope, route, omission, before):
    control = dict(scope, mode=route, omit=omission)
    p = subprocess.run([exe], pass_fds=(scope["fd"],), input=json.dumps(control).encode(),
                       env={"SA_DB_READ_CONTRACT": "owned-command-v1"}, cwd=area / "caller",
                       capture_output=True, timeout=20)
    assert snapshot(area) == before, (route, omission)
    assert p.returncode == 0 and b"All 1 tests passed." in p.stderr, (route, omission, p.stderr.decode())
    assert any(FILTER.encode() in line and line.endswith(b"...OK") for line in p.stderr.splitlines())
    if omission:
        assert not p.stdout
        return "denied"
    actual = p.stdout.decode() if route in ("status", "row") else json.loads(p.stdout)
    assert actual == EXPECTED[route], (route, actual)
    return actual


def matrix(exe, area, project, before):
    observations = []
    owner = os.open(project, os.O_PATH | os.O_DIRECTORY)
    try:
        scope = dict(fd=owner, root=str(project))
        for route, plan in PLANS.items():
            omissions = [dict(side=side, name=HEAD + leaf) for side in SIDES for leaf in plan]
            for drop in [None, *omissions]:
                result = check(exe, area, scope, route, drop, before)
                observations.append((route, drop, result))
    finally:
        os.close(owner)
    assert len(observations) == 52 and sum(v == "denied" for _, _, v in observations) == 48
    encoded = json.dumps(observations, sort_keys=True, separators=(",", ":")).encode()
    return dict(expected=EXPECTED, exact_successes=4, refused=48,
                checked_snapshots=len(observations), digest=sha256(encoded).hexdigest())


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("requires Linux, assertions, default durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("lib", "sci", "work"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    lib, sci, parent = (p.resolve(strict=True) for p in (args.lib, args.sci, args.work))
    pins = inventory(lib, sci)
    with tempfile.TemporaryDirectory(prefix="owned-command-contract-", dir=parent) as temp:
        work = Path(temp)
        source_units(work, sci, "init")
        unit = "managed_command_authority.zig"
        shutil.copyfile(HERE / unit, work / unit)
        area = work / "owned"
        project = area / "owned-command-authority"
        project.mkdir(parents=True)
        (area / "caller").mkdir()
        separate(seed, lib, project)
        receipt = run(lib, project, "commit", 5)
        assert receipt == dict(batch=5, epoch=4, rows=4 + COUNT)
        assert orders(5)[0] == (5001, -501)
        assert publication(project) == (3, TX_BYTES)
        assert all(not (project / (HEAD + suffix)).exists() for suffix in GUARDS if suffix != ".wal")
        state = snapshot(area)
        results = [matrix(build(work, mode, "command", FILTER), area, project, state)
                   for mode in BUILDS]
        assert results[0] == results[1] and publication(project) == (3, TX_BYTES)
        print(json.dumps(dict(scope="static DB callback and SCI broker only; no formal loading",
                              formal_calls=0, builds=BUILDS, pins=pins, common=results[0],
                              native_receipt=receipt, wal_bytes=TX_BYTES, grant_sources=SIDES,
                              required_per_source={k: len(v) for k, v in PLANS.items()}),
                         sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
