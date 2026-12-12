"""One owned flat-pair selector trial. No real databases or installed writer.

The first executable is the existing in-memory native pilot; the second is
a verification-only scoped publisher. The owner checks the real native results
against an independent order oracle before supplying the candidate and again
after each reopen. No client passes a file path or directory to a product API.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
from struct import pack
import subprocess
import tempfile

from check_native_order_pilot import encode, expected, stimulus
from owned_project_state import snapshot

MARKER = "private-order-flat.identity"
SELECTOR = "pilot.selected"
LOCK = "pilot.write.lock"
PARTS = ("orders", "details", "orders.index", "details.index", "receipt")
G1 = tuple("pilot.g1." + role for role in PARTS)
G2 = tuple("pilot.g2." + role for role in PARTS)
LAYERS = ("caller", "policy")


def digest(data):
    return list(sha256(data).digest())


def rights(stage):
    grants = {"read": (MARKER, SELECTOR, *G1, *G2)}
    if stage is not None:
        grants["read"] += (LOCK, stage)
        grants.update(write=(LOCK, SELECTOR, *G2, stage), create=(*G2, stage, SELECTOR),
                      delete=(stage, SELECTOR))
    plan = [dict(op=op, leaf=name) for op, names in grants.items() for name in names]
    assert len({(e["op"], e["leaf"]) for e in plan}) == len(plan) == (31 if stage else 12)
    return plan


def native_image(binary, cwd, packet):
    oracle, orders, lines = expected(packet)
    before = snapshot(cwd)
    child = subprocess.run([str(binary)], cwd=cwd, capture_output=True,
                           env={"SA_DB_TEST_INPUT_MODE": "pilot-memory",
                                "SA_DB_TEST_MEMORY_REQUESTS": encode(packet).decode()})
    assert child.returncode == 0 and b"All 1 tests passed." in child.stderr, child.stderr.decode()
    assert before == snapshot(cwd)
    result = json.loads(child.stdout)
    assert result == oracle
    assert sum(o[1] for o in orders) == sum(row[2] for row in lines)
    # Compare physical columns and both native unique indexes, not JSON row counts.
    images = [b"".join(bytes(c["bytes"]) for c in result[table]["columns"])
              for table in ("orders", "details")]
    images += [bytes(result[table]["index"]) for table in ("orders", "details")]
    return images, result["receipts"], orders, lines


def selection(owner, record, images, parent):
    entry = dict(digests=[digest(data) for data in images], parent=parent, record=record)
    selector = dict(generation=record["generation"], owner=owner, receipt_sha=digest(encode(entry)))
    return entry, selector


def run(memory, binary, area, book, requests, ids, shift):
    root, cwd = area / "owned", area / "caller"
    root.mkdir(parents=True)
    cwd.mkdir()
    data = stimulus("flat/" + book, requests, ids, shift, 0)
    owner = data["owner"]
    first, second = data["calls"][3], data["calls"][9]
    assert all(c["action"] == "submit" for c in (first, second))
    old, records, _, _ = native_image(memory, cwd, dict(data, calls=[first]))
    new, history, orders, lines = native_image(memory, cwd, dict(data, calls=[first, second]))
    assert len(history) == 2 and history[:1] == records
    assert sum(o[1] for o in orders) == 537
    before, selected = selection(owner, records[0], old, [0] * 32)
    after, chosen = selection(owner, history[1], new, digest(encode(selected)))
    previous = dict(current=before, first=before, images=list(map(list, old)), selection=selected)
    next_view = dict(current=after, first=before, images=list(map(list, new)), selection=chosen)
    stage = f"pilot.stage.g2.r{second['request']}"
    proposal = dict(images=next_view["images"], parent=after["parent"], record=history[1])
    (root / MARKER).write_text(f"private-order-flat.v1\n{bytes(owner).hex()}\n")
    (root / LOCK).write_bytes(b"")
    (root / SELECTOR).write_bytes(encode(selected))
    for leaf, image in zip(G1, [*old, encode(before)], strict=True):
        (root / leaf).write_bytes(image)
    initial = snapshot(area)

    def invoke(write=False, omit=None, restricted=False, publish=False):
        plan = rights(stage if write else None)
        grants = {layer: [entry for entry in plan if (layer, entry) != omit] for layer in LAYERS}
        if restricted:
            leaves = {stage} if write else set(G2)
            grants = {layer: [e for e in plan if e["leaf"] not in leaves] for layer in LAYERS}
            assert len(grants["caller"]) == (27 if write else 7)
        state = snapshot(area)
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            msg = encode(dict(kind="owned_flat_selection_v1", label=str(root), fd=fd, owner=owner,
                              proposal=proposal if write else None, **grants))
            assert len(msg) <= 32768
            frame = pack("<I", len(msg)) + msg
            with subprocess.Popen([str(binary)], cwd=cwd, env={"SA_DB_PILOT_TEST": "owned-flat-v1"},
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  pass_fds=(fd,)) as child:
                if publish:
                    assert write and not restricted and omit is None
                    child.stdin.write(frame)
                    child.stdin.flush()
                    ready = child.stdout.readline()
                    assert ready == b"prepared\n", (ready, child.stderr.read())
                    try:
                        # All candidate objects exist, but another process must
                        # see precisely the complete old generation.
                        staged = snapshot(area)
                        assert set(staged) - set(initial) == {f"owned/{k}" for k in (*G2, stage)}
                        assert all(staged[k] == v for k, v in initial.items() if k != "owned")
                        assert (root / stage).read_bytes() == encode(chosen)
                        for leaf, content in zip(G2, [*new, encode(after)], strict=True):
                            assert (root / leaf).read_bytes() == content
                        assert invoke() == {"observed": encode(previous).decode()}
                    finally:
                        # Normal confirmation, never stop a process mid-transaction.
                        stdout, stderr = child.communicate(b"c")
                else:
                    stdout, stderr = child.communicate(frame)
                assert child.returncode == 0 and b"All 1 tests passed." in stderr, stderr.decode()
            assert os.path.samestat(os.fstat(fd), root.stat())
        finally:
            os.close(fd)
        final = snapshot(area)
        if not publish:
            assert final == state
        else:
            # The chosen directory entry is exactly the verified staging
            # object, not an in-place edit. A rename may change ctime.
            old_stage, now = staged["owned/" + stage], final["owned/" + SELECTOR]
            assert now[:5] == old_stage[:5] and now[-1] == old_stage[-1]
            assert now[:2] != initial["owned/" + SELECTOR][:2]
            assert set(final) == set(staged) - {"owned/" + stage}
            assert all(v == staged[k] for k, v in final.items() if k not in ("owned", "owned/" + SELECTOR))
        return json.loads(stdout)

    assert invoke() == {"observed": encode(previous).decode()}
    denials = []
    for write in (False, True):
        for layer in LAYERS:
            for entry in rights(stage if write else None):
                result = invoke(write=write, omit=(layer, entry))
                assert result == dict(denied=dict(layer=layer, grant=entry))
                denials.append(result)
    # A preflight v1 list does not authorize this trial's staging leaf.
    assert invoke(write=True, restricted=True) == dict(denied=dict(layer="caller",
                                                                   grant=dict(op="read", leaf=stage)))
    assert initial == snapshot(area)
    assert invoke(write=True, publish=True) == {"published": encode(next_view).decode()}
    committed = snapshot(area)
    assert invoke(restricted=True) == dict(denied=dict(layer="caller",
                                                      grant=dict(op="read", leaf=G2[0])))
    assert invoke() == {"observed": encode(next_view).decode()}
    assert invoke(write=True) == {"original": encode(next_view).decode()}
    assert invoke() == {"observed": encode(next_view).decode()}
    assert committed == snapshot(area)
    return dict(book=book, request_ids=[s["request"]["number"] for s in history],
                exact_missing_denials=len(denials), denials_sha256=sha256(encode(denials)).hexdigest(),
                prior_lists_declined=[27, 7], current_reopens=2, no_write_replays=1,
                new_selector_is_staged_inode=True, old_during_stage=True,
                before_sha256=sha256(encode(previous)).hexdigest(),
                after_sha256=sha256(encode(next_view)).hexdigest(),
                receipt_sha256=[sha256(encode(r)).hexdigest() for r in history],
                orders=orders, details=lines)


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    args = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "binary", "work"):
        args.add_argument(name, type=Path)
    parsed = args.parse_args()
    memory, binary, work = (p.resolve(strict=True) for p in (parsed.memory, parsed.binary, parsed.work))
    ledgers = [("morning", (1229, 47, 99071), (9573777015, 12, 20005), 0),
               ("evening", (99071, 803, 1229), (930017, 811, 110024), 100)]
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-flat-selection-") as path:
        cases = [run(memory, binary, Path(path) / row[0], *row) for row in ledgers]
    assert all(c["exact_missing_denials"] == 86 for c in cases)
    assert len({v for c in cases for v in c["receipt_sha256"]}) == 4
    print(json.dumps(dict(cases=cases, switches=len(cases), product_operation=False,
                          hardware_recovery=False), sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
