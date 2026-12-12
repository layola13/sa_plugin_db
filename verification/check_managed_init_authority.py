"""Static DB init ABI with the two existing SCI permission sources.

Unit test only; no plugin installation, loading, development flag, formal
invocation or system database. All targets are in a new disposable directory.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from check_managed_read_authority import BUILDS, SIDES, build, inventory, source_units
from check_project_schema_cli import IFACE, SCHEMA
from owned_project_state import snapshot

FILTER = "owned interface grants:"
NAME = "Orders_2026"
OPS = dict(stream=("read",), create=("read", "write", "create"),
           replace=("read", "write", "create", "delete"))


def run(exe, area):
    project = area / "owned-init-authority"
    project.mkdir(parents=True)
    schema = project / (NAME + ".sadb-schema")
    dest = project / (NAME + ".sai")
    schema.write_bytes(SCHEMA)
    before_schema = IFACE
    after_schema = IFACE.replace(b"MAX_ROWS = 8", b"MAX_ROWS = 16")
    assert before_schema != after_schema
    owner = os.open(project, os.O_PATH | os.O_DIRECTORY)
    records = []

    def exercise(mode, expected):
        omissions = [dict(side=side, op=op) for side in SIDES for op in OPS[mode]]
        for omission in [*omissions, None]:
            case = dict(fd=owner, root=str(project), mode=mode, omit=omission)
            state = snapshot(area)
            p = subprocess.run([exe], input=json.dumps(case).encode(), pass_fds=(owner,),
                               env={"SA_DB_READ_CONTRACT": "owned-init-v1"}, cwd=project,
                               capture_output=True, timeout=20)
            after = snapshot(area)
            assert p.returncode == 0 and b"All 1 tests passed." in p.stderr, p.stderr.decode()
            assert any(FILTER.encode() in line and line.endswith(b"...OK") for line in p.stderr.splitlines())
            if omission is not None:
                # Unit also checks the ABI status, diagnostic, exit 1 and
                # zero bytes reaching its normal output stream.
                assert state == after and not p.stdout, (mode, omission)
                outcome = "denied"
            elif mode == "stream":
                assert state == after and p.stdout == expected
                outcome = sha256(p.stdout).hexdigest()
            else:
                assert p.stdout == (dest.name + "\n").encode()
                assert dest.read_bytes() == expected and dest.stat().st_mode & 0o777 == 0o600
                assert set(project.iterdir()) == {schema, dest}
                # Only the authorized interface and its direct parent may change.
                parent = project.name
                leaf = str(dest.relative_to(area))
                assert (leaf in state) == (mode == "replace")
                assert state[parent][:4] == after[parent][:4]
                assert all(after[p] == old for p, old in state.items() if p not in (parent, leaf))
                assert set(after) == set(state) | {leaf}
                outcome = sha256(expected).hexdigest()
            records.append((mode, omission, outcome))

    try:
        exercise("stream", before_schema)
        assert not dest.exists()
        exercise("create", before_schema)
        with dest.open("rb") as held:
            old = os.fstat(held.fileno())
            # Separate ordinary owner action, not an effect of a denied command.
            schema.write_bytes(SCHEMA.replace(b"MAX_ROWS = 8", b"MAX_ROWS = 16"))
            exercise("stream", after_schema)
            assert dest.read_bytes() == before_schema
            exercise("replace", after_schema)
            assert held.read() == before_schema and dest.read_bytes() == after_schema
            assert (old.st_dev, old.st_ino) != (dest.stat().st_dev, dest.stat().st_ino)
    finally:
        os.close(owner)
    assert len(records) == 22 and sum(r[-1] == "denied" for r in records) == 18
    data = json.dumps(records, sort_keys=True, separators=(",", ":")).encode()
    return dict(cases=22, allowed=dict(stream=2, create=1, replace=1),
                omitted_per_policy_source=dict(stream=2, create=3, replace=4),
                denied=18, zero_change_checks=20, held_prior_object=True,
                prior_sha256=sha256(before_schema).hexdigest(),
                replacement_sha256=sha256(after_schema).hexdigest(),
                cases_sha256=sha256(data).hexdigest())


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, ordinary durability and assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("lib", "sci", "work"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    lib, sci, parent = (p.resolve(strict=True) for p in (args.lib, args.sci, args.work))
    pins = inventory(lib, sci)
    with tempfile.TemporaryDirectory(prefix="init-grants-", dir=parent) as tmp:
        work = Path(tmp)
        source_units(work, sci, "init")
        results = [run(build(work, mode, "init", FILTER), work / mode) for mode in BUILDS]
        assert results[0] == results[1]
        print(json.dumps(dict(scope="static command descriptor plus runtime broker; not installed",
                              formal_calls=0, actual_grant_sources=SIDES, required=OPS,
                              pins=pins, builds=BUILDS, common=results[0]), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
