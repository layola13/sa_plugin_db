"""Owned Linux pilot readiness check, never a real database or product root.

The parent is the trusted fixture owner. Only fresh private directories are
used. Legacy/default are ordinary declared store kinds, not SDK requests.
No capability is inferred from the marker or an environment switch.
"""
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile

from check_order_pair_namespace import args_for
from owned_project_state import snapshot


MARKER = "private-order-pilot.identity"
READY = "private-order-pilot.ready"
CASES = {"allow": "created", "not_selected": "not_enabled", "no_descriptor": "no_root",
         "no_marker_read": "no_read", "no_payload_write": "no_write",
         "no_entry_creation": "no_create", "summary_only": "no_create",
         "legacy": "unsupported_store", "default_store": "unsupported_store"}


def identity(st):
    return dict(major=os.major(st.st_dev), minor=os.minor(st.st_dev), ino=st.st_ino)


def run(exe, work, book, scenario, expected):
    # Test only one ordinary, isolated namespace at a time; CWD has no role.
    root, cwd = work / "owned", work / "caller"
    root.mkdir(parents=True)
    cwd.mkdir()
    token = sha256(f"order-ready/{book}".encode()).digest()
    (cwd / "control.txt").write_bytes(b"test process only\n")
    if scenario in ("legacy", "default_store"):
        kind = scenario
        (root / "kind.txt").write_text(kind)
    else:
        kind = "private_pilot"
        (root / MARKER).write_text(f"private-order-pilot.v1\n{token.hex()}\n")
    create = {"summary_only": "summary", "no_entry_creation": "none"}.get(scenario, "readiness")
    opt_in = {} if scenario == "not_selected" else dict(SA_DB_PILOT_TEST="owned-root-v1")
    before, original_cwd = snapshot(work), snapshot(cwd)
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        root_id = identity(os.fstat(fd))
        assert root_id == identity(root.stat())
        marker = None
        if kind == "private_pilot" and scenario != "no_marker_read":
            marker = identity(os.stat(MARKER, dir_fd=fd))
        scope = dict(fd=fd, identity=root_id, owner=list(token), read_marker=marker,
                     write_ready=scenario != "no_payload_write")
        if scenario == "no_descriptor":
            scope = None
        packet = json.dumps(dict(kind=kind, root=scope, create=create)).encode()
        result = subprocess.run([str(exe)], env=opt_in, cwd=cwd, input=packet,
                                pass_fds=(fd,) if scope else (), capture_output=True)
        assert identity(os.fstat(fd)) == root_id == identity(root.stat())
    finally:
        os.close(fd)
    assert result.returncode == 0 and b"All 1 tests passed." in result.stderr, result.stderr.decode()
    outcome = result.stdout.decode()
    assert outcome == expected, (book, scenario, outcome)
    assert original_cwd == snapshot(cwd)
    after = snapshot(work)
    if outcome == "created":
        target = f"owned/{READY}"
        assert set(after) == set(before) | {target}
        assert after["owned"][:4] == before["owned"][:4]
        assert all(before[k] == after[k] for k in before if k != "owned")
        data = (root / READY).read_bytes()
        assert data == f"ready.v1\n{token.hex()}\n".encode()
        assert (root / READY).stat().st_nlink == 1
        written = sha256(data).hexdigest()
    else:
        assert after == before
        written = None
    return dict(book=book, scenario=scenario, result=outcome, full_snapshot_unchanged=after == before,
                caller_unchanged=True, readiness_sha256=written)


def main():
    exe, parent = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=parent, prefix="native-pilot-root-") as d:
        cases = [run(exe, Path(d) / f"{book}-{scenario}", book, scenario, expected)
                 for book in ("morning", "evening") for scenario, expected in CASES.items()]
    writes = [c["readiness_sha256"] for c in cases if c["readiness_sha256"]]
    assert len(set(writes)) == len(writes) == 2
    assert sum(c["full_snapshot_unchanged"] for c in cases) == 16
    print(json.dumps(dict(cases=cases, product_broker=False, database_writes=0,
                          granted_test_leaves=len(writes), unchanged_denials=len(cases)-len(writes)),
                     sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
