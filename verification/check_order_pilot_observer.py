"""Exercise one read-only command from a test-only workspace declaration.

The source project, workspace staging, identities and synthetic orders are
all owned by this run. No ambient plugin home or development flag. Never
install this command in the product, or supply a user database as input.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from check_native_order_pilot import encode
from check_order_pilot_selection import G1, G2, LOCK, MARKER, SELECTOR
from check_order_pilot_writers import finish, make_inputs, point, session
from owned_project_state import snapshot

HERE = Path(__file__).resolve().parent
COMMAND = "order-view-fixture"
LEAVES = (MARKER, SELECTOR, *G1, *G2)
BOOK = ("morning", (9573777015, 12, 20005), (1229, 47, 99071), 0)


def expected(owner, base, final=None):
    # All bytes and pins come from the independent native+Python order
    # oracle, computed BEFORE the publisher runs. Never trust a listing
    # or learn the expected identity from the files under observation.
    view = final or base
    def group(item):
        return [*map(bytes, item["images"]), encode(item["current"])]

    records = {
        MARKER: f"private-order-flat.v1\n{bytes(owner).hex()}\n".encode(),
        SELECTOR: encode(view["selection"]),
        **dict(zip(G1, group(base), strict=True)),
    }
    if final:
        records.update(zip(G2, group(final), strict=True))
    pin = sha256(b"owned-observer.v1\0")
    for name, data in records.items():
        pin.update(name.encode() + b"\0" + sha256(data).digest())
    reply = dict(selection=list(records[SELECTOR]), first=list(map(list, group(base))),
                 second=list(map(list, group(final))) if final else None)
    return list(pin.digest()), reply, records


def sources(area, omit):
    root = area / "owned"
    root.mkdir(parents=True)
    for name in ("caller", "home", "plugins", "scratch"):
        (area / name).mkdir()
    source = area / "owned/observe_fixture"
    (source / "src").mkdir(parents=True)
    for path in ("build.zig", "src/plugin.zig"):
        shutil.copyfile(HERE / "observe_fixture" / path, source / path)
    shutil.copyfile(HERE.parent / "src/plugin_api.zig", source / "src/plugin_api.zig")
    permissions = [dict(op="read", path="$PROJECT/" + name) for name in LEAVES if name != omit]
    manifest = {
        "schema": "sa.plugin/1", "name": COMMAND, "version": "0.1.0",
        "abi": {"plugin": 1}, "commands": [COMMAND],
        "artifacts": {"linux-x86_64": {"path": "zig-out/lib/libownedobserver.so"}},
        "permissions": {"fs": permissions, "net": [], "env": [],
                        "process": {"spawn": False, "exec": []}},
        "dependencies": {},
    }
    (source / "sap.json").write_bytes(encode(manifest))
    (root / "sa.mod").write_text("require_plugin ./observe_fixture @0.1.0 abi 1\n")


def dispatch(binary, area, owner, step, pin=None, omit="none"):
    before = None if step == "stage" else snapshot(area)
    root = area / "owned"
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        setup = dict(kind="owned_observer_v1", fd=fd, label=str(root), owner=owner,
                     step=step, omit=omit, pin=pin)
        env = dict(PATH=os.environ["PATH"], HOME=str(area / "home"),
                   TMPDIR=str(area / "scratch"), SA_PLUGINS_HOME=str(area / "plugins"),
                   SA_DB_PILOT_TEST="workspace-observer-v1",
                   SA_DB_PILOT_SETUP=encode(setup).decode())
        if "ZIG_GLOBAL_CACHE_DIR" in os.environ:
            env["ZIG_GLOBAL_CACHE_DIR"] = os.environ["ZIG_GLOBAL_CACHE_DIR"]
        run = subprocess.run([str(binary)], pass_fds=(fd,), cwd=area / "caller",
                             env=env, capture_output=True)
        assert os.path.samestat(os.fstat(fd), root.stat())
        assert run.returncode == 0 and b"All 1 tests passed." in run.stderr, run.stderr.decode()
        if before is not None:
            assert b" staged from " not in run.stderr
            assert before == snapshot(area)
        else:
            assert b" staged from " in run.stderr
        return run.stdout
    finally:
        os.close(fd)


def installed_fixture(area):
    package = area / "owned/.sa-cache/workspace-plugins/installed" / COMMAND / "current"
    source = area / "owned/observe_fixture"
    assert (source / "sap.json").read_bytes() == (package / "sap.json").read_bytes()
    perms = (package / "permissions.lock").read_text().splitlines()
    assert {"workspace_declared=true", "confirmed=true", "dev_install=false",
            "sandbox_enforced=false", "artifact_scan=dynamic-imports"} <= set(perms)
    so = (package / "libownedobserver.so").read_bytes()
    assert so == (source / "zig-out/lib/libownedobserver.so").read_bytes()
    fingerprint = sha256(so).hexdigest()
    assert "sha256=" + fingerprint in (package / "sap.lock").read_text().splitlines()
    text = subprocess.check_output(["readelf", "-x", ".text", str(package / "libownedobserver.so")],
                                   env={"PATH": os.environ["PATH"], "LC_ALL": "C"})
    assert b"0x" in text
    return fingerprint, sha256(text).hexdigest()


def exercise(memory, writer, reader, area, omitted):
    sources(area, omitted)
    root = area / "owned"
    owner, base, options = make_inputs(memory, area / "caller", *BOOK, "conflict")
    candidate, final = options[0]
    old_pin, old_reply, old = expected(owner, base)
    pin, reply, current = expected(owner, base, final)
    # A second normal quote has the same totals and request number, but
    # a different attribution. It is never written to this workspace.
    other_pin, _, _ = expected(owner, base, options[1][1])
    assert len(old) == 7 and len(current) == 12 and old_pin != pin and other_pin != pin
    # Workspace setup finishes before the first read interval. It neither
    # provisions actual orders nor edits any formal installation.
    for name, content in old.items():
        (root / name).write_bytes(content)
    (root / LOCK).write_bytes(b"")
    assert dispatch(reader, area, owner, "stage") == b"staged"
    binary, code = installed_fixture(area)
    assert dispatch(reader, area, owner, "formal") == b"formal_unavailable"
    result = dict(omitted=omitted, plugin_sha256=binary, readelf_text_sha256=code,
                  formal_unavailable=1,
                  view_sha256=bytes(pin).hex(), old_sha256=bytes(old_pin).hex())
    if not omitted:
        got = dispatch(reader, area, owner, "first", old_pin)
        assert json.loads(got) == old_reply
        result.update(first=1)
    # An existing strictly separate owner-only publisher performs the normal
    # transition. None of its privileges are available to the reader.
    with session(writer, area, owner, candidate) as process:
        point(process, b"prepared")
        assert finish(process, b"c") == {"published": encode(final).decode()}
    assert all((root / name).read_bytes() == content for name, content in current.items())
    if omitted:
        assert dispatch(reader, area, owner, "second", pin) == b"read_refused"
        result.update(plugin_refused=1)
        return result
    for _ in range(2):
        observed = json.loads(dispatch(reader, area, owner, "second", pin))
        assert observed == reply
        assert json.loads(bytes(observed["first"][-1]))["record"] == base["first"]["record"]
        assert json.loads(bytes(observed["second"][-1]))["record"] == candidate["record"]
    for name in ("origin", "last_index", "prior_only"):
        assert dispatch(reader, area, owner, "second", pin, name) == b"read_refused"
    assert dispatch(reader, area, owner, "first", old_pin) == b"identity_unavailable"
    assert dispatch(reader, area, owner, "second") == b"identity_unavailable"
    assert dispatch(reader, area, owner, "second", other_pin) == b"identity_unavailable"
    result.update(fresh_reopens=2, caller_refused=3, unavailable=3,
                  received=[sha256(encode(item["record"])).hexdigest()
                            for item in (base["first"], final["current"])])
    return result


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("memory", "writer", "reader", "work"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    memory, writer, reader, work = (p.resolve(strict=True) for p in vars(args).values())
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-observer-") as directory:
        reports = [exercise(memory, writer, reader, Path(directory) / f"book{n}", missing)
                   for n, missing in enumerate((None, G1[-1], G2[-2]))]
    assert len({r["view_sha256"] for r in reports}) == 1
    assert len({r["readelf_text_sha256"] for r in reports}) == 1
    print(json.dumps(dict(reports=reports, product_route=False, authoritative_latest=False,
                          no_read_effects=True, plugin_mode="ReleaseFast"), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
