"""Two normal submissions from one known base in a fresh scoped A fixture.

Each contender is a separate process using the same pre-existing lock and
the same frozen proposal throughout. There are no timed sleeps or restarts.
The test owner advances deterministic checkpoints over the process pipes.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
from struct import pack
import subprocess
import tempfile

from check_native_order_pilot import encode, stimulus
from check_order_pilot_selection import (G1, G2, LOCK, MARKER, SELECTOR, digest,
                                         native_image, rights, selection)
from owned_project_state import snapshot


def make_inputs(memory, cwd, book, ids, numbers, shift, case):
    data = stimulus("paired/" + book, numbers, ids, shift, 0)
    owner = data["owner"]
    start, left = data["calls"][3], data["calls"][9]
    other = dict(left, lines=[dict(line) for line in left["lines"][::-1]])
    if case == "conflict":
        other["lines"][0]["cents"] += 7
        other["lines"][1]["cents"] -= 7
    if case == "reprepare":
        other.update(request=numbers[1], order=ids[1])
    old, rec, _, _ = native_image(memory, cwd, dict(data, calls=[start]))
    first, selected = selection(owner, rec[0], old, [0] * 32)
    base = dict(current=first, first=first, images=list(map(list, old)), selection=selected)
    parent = digest(encode(selected))
    options = []
    for item in (left, other):
        images, records, orders, lines = native_image(memory, cwd, dict(data, calls=[start, item]))
        assert len(records) == 2 and records[0] == rec[0]
        assert sum(o[1] for o in orders) == sum(v[2] for v in lines) == 537
        decision, top = selection(owner, records[1], images, parent)
        view = dict(current=decision, first=first, images=list(map(list, images)), selection=top)
        options.append((dict(images=view["images"], parent=parent, record=records[1]), view))
    a, b = (opt[0]["record"]["request"] for opt in options)
    assert (a["number"] == b["number"]) == (case != "reprepare")
    assert (a["content_sha"] == b["content_sha"]) == (case == "original")
    assert (options[0] == options[1]) == (case == "original")
    return owner, base, options


@contextmanager
def session(binary, area, owner, candidate=None, *, pin=None, peer=False, omit=None, old_list=False):
    root = area / "owned"
    stage = f"pilot.stage.g2.r{candidate['record']['request']['number']}" if candidate else None
    plan = rights(stage)
    if pin is not None or old_list:
        assert not candidate
        plan = [row for row in plan if row["leaf"] not in G2]
        assert len(plan) == 7
    grants = {side: [g for g in plan if (side, g) != omit] for side in ("caller", "policy")}
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        message = encode(dict(kind="owned_flat_selection_v1", label=str(root), fd=fd, owner=owner,
                              contender=peer, held_parent=pin, proposal=candidate, **grants))
        assert len(message) <= 32768
        with subprocess.Popen([str(binary)], cwd=area / "caller", pass_fds=(fd,),
                              env={"SA_DB_PILOT_TEST": "owned-flat-v1"}, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            proc.stdin.write(pack("<I", len(message)) + message)
            proc.stdin.flush()
            yield proc
            assert os.path.samestat(os.fstat(fd), root.stat())
    finally:
        os.close(fd)


def finish(proc, action=b""):
    out, err = proc.communicate(action)
    assert proc.returncode == 0 and b"All 1 tests passed." in err, err.decode()
    return json.loads(out)


def unchanged(binary, area, owner, *args, **kwargs):
    before = snapshot(area)
    with session(binary, area, owner, *args, **kwargs) as proc:
        result = finish(proc)
    assert before == snapshot(area)
    return result


def point(child, marker):
    got = child.stdout.readline()
    assert got == marker + b"\n", (got, child.stderr.read())


def exercise(memory, binary, area, fixture, case, which):
    root, cwd = area / "owned", area / "caller"
    root.mkdir(parents=True)
    cwd.mkdir()
    owner, base, options = make_inputs(memory, cwd, *fixture, case)
    (root / MARKER).write_text(f"private-order-flat.v1\n{bytes(owner).hex()}\n")
    (root / LOCK).write_bytes(b"")
    (root / SELECTOR).write_bytes(encode(base["selection"]))
    for leaf, content in zip(G1, [*map(bytes, base["images"]), encode(base["current"])], strict=True):
        (root / leaf).write_bytes(content)
    initial = snapshot(area)
    accepted, final = options[which]
    contender = options[1 - which][0]
    request = accepted["record"]["request"]["number"]
    other = contender["record"]["request"]["number"]
    staged_name = f"pilot.stage.g2.r{request}"
    # Ordinary missing rights on the second proposal must be refused
    # before touching any data, including before trying to acquire the lock.
    grant = dict(op="create", leaf=f"pilot.stage.g2.r{other}")
    for layer in ("caller", "policy"):
        assert unchanged(binary, area, owner, contender, omit=(layer, grant)) == {
            "denied": dict(layer=layer, grant=grant)}
    assert unchanged(binary, area, owner) == {"observed": encode(base).decode()}
    with session(binary, area, owner, pin=accepted["parent"]) as held:
        point(held, b"held")
        assert initial == snapshot(area)
        with session(binary, area, owner, accepted) as first:
            point(first, b"prepared")
            staged = snapshot(area)
            assert set(staged) == set(initial) | {f"owned/{leaf}" for leaf in (*G2, staged_name)}
            assert all(staged[k] == val for k, val in initial.items() if k != "owned")
            assert (root / staged_name).read_bytes() == encode(final["selection"])
            with session(binary, area, owner, contender, peer=True) as second:
                point(second, b"already_locked")
                assert staged == snapshot(area)
                assert unchanged(binary, area, owner) == {"observed": encode(base).decode()}
                assert finish(first, b"c") == {"published": encode(final).decode()}
                settled = snapshot(area)
                assert set(settled) == set(staged) - {"owned/" + staged_name}
                assert all(settled[k] == v for k, v in staged.items()
                           if k not in ("owned", "owned/" + staged_name, "owned/" + SELECTOR))
                assert staged["owned/" + staged_name][:2] == settled["owned/" + SELECTOR][:2]
                assert settled["owned/" + SELECTOR][:2] != initial["owned/" + SELECTOR][:2]
                assert unchanged(binary, area, owner) == {"observed": encode(final).decode()}
                result = finish(second, b"r")
                if case == "original":
                    assert result == {"original": encode(final).decode()}
                else:
                    assert result == {"stopped": case}
                assert settled == snapshot(area)
        assert finish(held, b"v") == {"held": encode(base).decode()}
    assert unchanged(binary, area, owner, old_list=True) == {
        "denied": dict(layer="caller", grant=dict(op="read", leaf=G2[0]))}
    assert unchanged(binary, area, owner) == {"observed": encode(final).decode()}
    assert (root / G2[-1]).read_bytes() == encode(final["current"])
    assert len({base["current"]["record"]["request"]["number"], request}) == 2
    assert snapshot(area) == settled
    return dict(book=fixture[0], winner=which, accepted=request, contender=other, result=case,
                old_sha256=sha256(encode(base)).hexdigest(), new_sha256=sha256(encode(final)).hexdigest(),
                original_receipt_sha256=sha256(encode(final["current"]["record"])).hexdigest(),
                contender_content=bytes(contender["record"]["request"]["content_sha"]).hex(),
                accepted_content=bytes(accepted["record"]["request"]["content_sha"]).hex(),
                already_locked=True, held_unchanged=True, current_reopens=2,
                missing_stage_denied=2, seven_read_declined=True, switches=1)


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    args = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "binary", "work"):
        args.add_argument(name, type=Path)
    parsed = args.parse_args()
    memory, binary, work = (p.resolve(strict=True) for p in (parsed.memory, parsed.binary, parsed.work))
    books = [("morning", (9573777015, 12, 20005), (1229, 47, 99071), 0),
             ("evening", (930017, 811, 110024), (99071, 803, 1229), 100)]
    with tempfile.TemporaryDirectory(dir=work, prefix="paired-flat-trial-") as path:
        runs = [exercise(memory, binary, Path(path) / f"{b[0]}-{case}-{winner}", b, case, winner)
                for b in books for case in ("original", "conflict", "reprepare") for winner in (0, 1)]
    assert len(runs) == 12
    print(json.dumps(dict(runs=runs, concurrent_writers=2, automatic_reprepare=False,
                          product_operation=False, durability_claim=False), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
