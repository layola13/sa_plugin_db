"""Exercise the actual SELECT reader + SCI broker as source units, not the loader.

The verified SDK makes a fresh ordinary two-segment order table. The separate
reader test is statically compiled with both source trees. No install,
manifest editing, dynamic plugin invocation, current working DB or grant
defaults are involved. Only the side losing a single read right varies.
"""
import argparse
from hashlib import sha1, sha256
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from check_managed_dispatch import inventory as sdk_groups
from check_order_line_receipts import BATCHES, HEAD, Table, separate
from check_order_release import REPO, inventory, output, units
from owned_project_state import snapshot

HERE = Path(__file__).resolve().parent
FIXED = (".manifest", ".meta.3", ".col0.0.dat", ".col1.0.dat", ".col0.1.dat", ".col1.1.dat")
GUARDS = (".meta", ".meta.4", ".tx.4.pending", ".tx.4.commit", ".wal")
TIP = (*GUARDS, ".write.lock")
KEYS = (301, 303, 399)
SIDES = ("caller", "policy")
FILTER = "owned current read authority:"
BUILDS = ("Debug", "ReleaseSafe")


def surfaces(lib, work):
    # Reuse the complete route enumeration and name reconciliation. Do not
    # invoke the installation/CLI paths in the older verification drivers.
    result = units(work)
    groups = sdk_groups(REPO, lib)
    assert groups == dict(native_root=75, native_handle=221, native_held_owner=10,
                          conversion_or_owned_buffer=14, process_setting=1)
    entry = (REPO / "src/plugin.zig").read_text()
    commands = re.findall(r'^\s*"db ([a-z-]+) <[^"]+",\s*$', entry, re.M)
    assert commands == ["init", "create", "ingest", "insert", "insert-batch", "select", "row", "status"]
    api = (REPO / "src/plugin_api.zig").read_text()
    # Direct call sites, not every legacy name still present in the enum.
    ops = set(re.findall(r'@intFromEnum\(BrokerOp\.(\w+)\)', api))
    numbers = dict(re.findall(r'^\s*(project_\w+) = (\d+),', api, re.M))
    actual = {name: int(numbers[name]) for name in ops}
    assert sorted(actual.values()) == [7, 11, 15, 16, 17, 18, 19, 20]
    policy = json.loads((REPO / "sap.json").read_bytes())["permissions"]
    ops = ("read", "write", "create", "delete")
    assert policy["fs"] == [dict(op=op, path="$PROJECT/**") for op in ops]
    return dict(result, families=commands, db_call_sites=actual, sdk_classification=groups,
                declared_project_ceiling=ops, harness_policy="exact read leaves only")


def sources(repo, destination):
    # A test root must span two Zig source modules. Only copy tracked sources
    # whose Git identities match the trees checked by inventory(). No patch.
    for line in output("git", "ls-tree", "-r", "HEAD", "--", "src", cwd=repo).splitlines():
        meta, name = line.split("\t", 1)
        mode, kind, oid = meta.split()
        if mode == "120000":  # no links in the isolated compilation root
            continue
        assert kind == "blob" and mode in ("100644", "100755")
        assert not (repo / name).is_symlink()
        payload = (repo / name).read_bytes()
        assert sha1(f"blob {len(payload)}\0".encode() + payload).hexdigest() == oid
        target = destination / Path(name).relative_to("src")
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_bytes(payload)


def source_units(work, sci, name):
    assert name in ("read", "init")
    sources(REPO, work / "db")
    sources(sci, work / "sci")
    for path in ("managed_authority_fixture.zig", f"managed_{name}_authority.zig"):
        shutil.copyfile(HERE / path, work / path)


def build(work, mode, name="read", test_filter=FILTER):
    exe = work / f"{name}-{mode}"
    cmd = ["zig", "test", "-O", mode, "--cache-dir", work / "zig-cache",
           "--dep", "sio", "--dep", "plugin_api", f"-Mroot=managed_{name}_authority.zig",
           "-Msio=sci/sa_io.zig", "-Mplugin_api=db/plugin_api.zig",
           "-lc", "--test-filter", test_filter, "--test-no-exec", f"-femit-bin={exe}"]
    subprocess.run(cmd, cwd=work, check=True, timeout=360)
    return exe


def seed(lib, project):
    table = Table(lib, project, HEAD)
    table.setup()
    for n, rows in enumerate(BATCHES[HEAD], 1):
        assert table.write(rows) == dict(table=HEAD, epoch=n + 1, rows=n * 2)
    assert table.inspect(3) == [(301, 1200), (302, 0), (303, -120), (304, 705)]
    for suffix in (*FIXED, ".write.lock", ".epoch", ".idx.u64.0.3.dat"):
        assert (project / (HEAD + suffix)).is_file()
    for suffix in GUARDS:
        assert not (project / (HEAD + suffix)).exists()


def check(exe, area, scope, mode, key, omission, before):
    control = dict(scope, mode=mode, key=key, omit=omission)
    p = subprocess.run([exe], pass_fds=(scope["fd"],), input=json.dumps(control).encode(),
                       env={"SA_DB_READ_CONTRACT": "owned-order-v1"}, cwd=area / "caller",
                       capture_output=True, timeout=20)
    assert snapshot(area) == before, (mode, key, omission)
    assert p.returncode == 0 and b"All 1 tests passed." in p.stderr, p.stderr.decode()
    assert any(FILTER.encode() in line and line.endswith(b"...OK") for line in p.stderr.splitlines())
    if omission:
        assert not p.stdout, (mode, key, omission)
        return "AccessDenied"
    live = mode == "current"
    expected = dict(view="current-locked" if live else "checkpointed-manifest",
                    wal_tip="read" if live else "not-read", epoch=3, columns=["TOTAL"],
                    rows={301: [[1200]], 303: [[-120]], 399: []}[key])
    assert json.loads(p.stdout) == expected, (mode, key, p.stdout)
    return expected


def matrix(exe, area, project):
    before = snapshot(area)
    records = []
    result = {}
    fd = os.open(project, os.O_PATH | os.O_DIRECTORY)
    try:
        scope = dict(fd=fd, root=str(project))
        for mode, plan in (("current", FIXED + TIP), ("checkpointed", FIXED)):
            omitted = [dict(side=s, name=HEAD + path) for s in SIDES for path in plan]
            allowed = {}
            for key in KEYS:
                for drop in [None, *omitted]:
                    got = check(exe, area, scope, mode, key, drop, before)
                    records.append([mode, key, drop, got])
                    if drop is None:
                        allowed[key] = got["rows"]
            result[mode] = dict(required_per_layer=len(plan), rows=allowed,
                                denied_per_layer=len(plan) * len(KEYS))
    finally:
        os.close(fd)
    assert len(records) == 114 and sum(r[-1] == "AccessDenied" for r in records) == 108
    data = json.dumps(records, sort_keys=True, separators=(",", ":")).encode()
    return dict(result, per_build_cases=len(records), denials=108, exact_successes=6,
                report_sha256=sha256(data).hexdigest(), unchanged_snapshots=len(records))


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, default durability and assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("lib", "sci", "work"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    lib, sci, parent = (p.resolve(strict=True) for p in (args.lib, args.sci, args.work))
    pins = inventory(lib, sci)
    with tempfile.TemporaryDirectory(prefix="owned-read-contract-", dir=parent) as tmp:
        work = Path(tmp)
        summary = surfaces(lib, work)
        source_units(work, sci, "read")
        area = work / "owned"
        project = area / "owned-read-authority"
        project.mkdir(parents=True)
        (area / "caller").mkdir()
        separate(seed, lib, project)
        results = [matrix(build(work, mode), area, project) for mode in BUILDS]
        assert results[0] == results[1]
        print(json.dumps(dict(scope="source units only; no formal invocation", pins=pins,
                              inventory=summary, builds=BUILDS, absent_current_guards=GUARDS,
                              common=results[0]), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
