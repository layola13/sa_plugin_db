"""Host-selected two-generation workspace check. No expected identity input.

Only the owner creates/selects synthetic rows. It keeps every expected
digest, key, receipt and group on its own side of the process boundary.
The read process receives the marked directory, scheduling mode and
a read-right omission, never a correct answer.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile

from check_native_order_pilot import encode
from check_order_pilot_observer import BOOK, expected, installed_fixture, sources
from check_order_pilot_selection import G1, G2, LOCK, MARKER, SELECTOR
from check_order_pilot_writers import finish, make_inputs, point, session
from owned_project_state import snapshot


@contextmanager
def observe(reader, area, step, omit="none"):
    root = area / "owned"
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        setup = dict(kind="owned_authority_v1", fd=fd, label=str(root), step=step, omit=omit)
        env = dict(PATH=os.environ["PATH"], HOME=str(area / "home"),
                   TMPDIR=str(area / "scratch"), SA_PLUGINS_HOME=str(area / "plugins"),
                   SA_DB_PILOT_TEST="workspace-authority-v1",
                   SA_DB_PILOT_SETUP=encode(setup).decode())
        if "ZIG_GLOBAL_CACHE_DIR" in os.environ:
            env["ZIG_GLOBAL_CACHE_DIR"] = os.environ["ZIG_GLOBAL_CACHE_DIR"]
        with subprocess.Popen([str(reader)], pass_fds=(fd,), cwd=area / "caller",
                              env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            yield proc
            assert os.path.samestat(os.fstat(fd), root.stat())
    finally:
        os.close(fd)


def output(proc, *, start=b"", stage=False):
    data, errors = proc.communicate(start)
    assert proc.returncode == 0 and b"All 1 tests passed." in errors, errors.decode()
    assert (b" staged from " in errors) == stage
    return data


def once(reader, area, omit="none", step="current"):
    before = snapshot(area)
    with observe(reader, area, step, omit) as proc:
        out = output(proc)
    assert before == snapshot(area)
    return out


def checked(out, oracle, scope="current"):
    pin, expected_packet, records = oracle
    value = json.loads(out)
    payload = json.loads(value.pop("payload"))
    selected = json.loads(records[SELECTOR])
    assert value == dict(scope=scope, generation=selected["generation"], seal=bytes(pin).hex(),
                         selector=sha256(records[SELECTOR]).hexdigest())
    # Compare actual canonical selector, prior and current receipts, both
    # physical tables and both unique indexes against a non-host oracle.
    assert payload == expected_packet
    return value["seal"]


def pair(reader, writer, area, owner, candidate, old, new, result):
    initial = snapshot(area)
    assert checked(once(reader, area), old)
    # One reader finishes validation before the change and holds the old
    # result. Another has selected, but not yet corroborated, the same view.
    with observe(reader, area, "hold", "prior_only") as held:
        point(held, b"held")
        with observe(reader, area, "confirm", "prior_only") as checking:
            point(checking, b"selected")
            assert initial == snapshot(area)
            with session(writer, area, owner, candidate) as publisher:
                point(publisher, b"prepared")
                # Five complete next-generation objects already exist.
                # They do not by themselves authorize choosing the new view.
                root = area / "owned"
                assert all((root / name).read_bytes() == new[2][name] for name in G2)
                assert (root / SELECTOR).read_bytes() == old[2][SELECTOR]
                assert checked(once(reader, area), old)
                assert finish(publisher, b"c") == {"published": encode(result).decode()}
            settled = snapshot(area)
            assert (root / SELECTOR).read_bytes() == new[2][SELECTOR]
            assert checked(once(reader, area), new)
            # Selector changed between acquisition and command validation.
            # This is not a held result; report no business data and do not
            # silently move this request forward to the new generation.
            assert output(checking, start=b"v") == b"identity_unavailable"
            assert snapshot(area) == settled
        assert checked(output(held, start=b"v"), old, "held")
        assert snapshot(area) == settled
    assert checked(once(reader, area), new)
    for omission in ("marker", "selector", "origin", "last_index", "prior_only"):
        assert once(reader, area, omission) == b"caller_refused"
    assert snapshot(area) == settled


def exercise(memory, writer, reader, area, fixture, which, missing):
    sources(area, missing)
    root = area / "owned"
    owner, base, options = make_inputs(memory, area / "caller", *fixture, "conflict")
    candidate, final = options[which]
    old = expected(owner, base)
    new = expected(owner, base, final)
    for leaf, content in old[2].items():
        (root / leaf).write_bytes(content)
    (root / LOCK).write_bytes(b"")
    with observe(reader, area, "stage") as stage:
        assert output(stage, stage=True) == b"staged"
    plugin, code = installed_fixture(area)
    assert once(reader, area, step="formal") == b"formal_unavailable"
    report = dict(book=fixture[0], omitted=missing, plugin_sha256=plugin, readelf_text_sha256=code,
                  formal_unavailable=1)
    if missing:
        with session(writer, area, owner, candidate) as publisher:
            point(publisher, b"prepared")
            assert finish(publisher, b"c") == {"published": encode(final).decode()}
        assert once(reader, area) == b"manifest_refused"
        report.update(manifest_refused=1)
    else:
        pair(reader, writer, area, owner, candidate, old, new, final)
        report.update(first=1, prepared_still_first=1, held=1, changed_before_check=1,
                      fresh_reopens=2, caller_refused=5,
                      old_sha256=bytes(old[0]).hex(), new_sha256=bytes(new[0]).hex(),
                      selected_sha256=sha256(new[2][SELECTOR]).hexdigest(),
                      receipts=[sha256(encode(d["record"])).hexdigest() for d in (base["first"], final["current"])])
    return report


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "writer", "reader", "work"):
        parser.add_argument(name, type=Path)
    memory, writer, reader, work = (p.resolve(strict=True) for p in vars(parser.parse_args()).values())
    other = ("evening", (930017, 811, 110024), (99071, 803, 1229), 100)
    cases = [(BOOK, 0, None), (other, 1, None)]
    cases += [(BOOK, 0, leaf) for leaf in (MARKER, SELECTOR, G1[-1], G2[-2])]
    with tempfile.TemporaryDirectory(dir=work, prefix="agent-selected-") as trial:
        reports = [exercise(memory, writer, reader, Path(trial) / f"case{index}", *case)
                   for index, case in enumerate(cases)]
    assert len({r["readelf_text_sha256"] for r in reports}) == 1
    assert reports[0]["new_sha256"] != reports[1]["new_sha256"]
    print(json.dumps(dict(reports=reports, external_expected_identity=False,
                          workspace_only=True, formal_available=False, durability=False),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
