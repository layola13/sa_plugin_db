"""One normal serial handoff, or cancel before staging, on private fixtures.

Only this driver changes a selector. The Zig process opens its selected pair
and either emits both complete native images or an existing original receipt.
No product paths, per-table commits, background writer or durability claim.
"""
import json
from pathlib import Path
from struct import iter_unpack
import subprocess
import tempfile

from check_native_order_input import (BOOKS, ROLES, SPACE, args_for, digest, encode, ledger,
                                      make_pair, proposal, snapshot, write)


def call(exe, area, **env):
    before = snapshot(area)
    result = subprocess.run([str(exe)], cwd=area, env=env, capture_output=True, timeout=30)
    output = result.stderr.decode()
    assert result.returncode == 0 and "native order input:" in output and "All 1 tests passed." in output, output
    assert before == snapshot(area)
    return json.loads(result.stdout) if result.stdout else None


def selected(exe, area):
    # Each new process reads the only selector itself. No head or history
    # digest is supplied by the caller for selected reads.
    return call(exe, area, SA_DB_TEST_INPUT_MODE="handoff")


def descriptor(area, slot, pin, records):
    root = area / slot / SPACE
    history = dict(tag="private_order_receipts_v1", selected_sha=list(pin), records=records)
    anchor = write(root, "history", encode(history))["sha256"]
    return dict(tag="private_order_selector_v1", slot=slot, selected_sha=list(pin),
                history_sha=list(bytes.fromhex(anchor)))


def initialize(area, book):
    root = area / "first" / SPACE
    root.mkdir(parents=True)
    start = make_pair(root / "seed", book, 0, None)
    manifest, pin = make_pair(root, book, 1, start[1])
    receipt = dict(proposal(book, *start), database_sha=list(digest(f"{SPACE}/{book}".encode())),
                   selected_sha=list(pin), generation=1)
    current = descriptor(area, "first", pin, [receipt])
    write(area, "selected", encode(current))
    return manifest, pin, receipt


def stage_member(old, new, role, native):
    """Write the actual native column and index bytes, never regenerated rows."""
    src = json.loads((old / f"{role}.meta.fixture").read_bytes())
    schema = (old / f"{role}.schema.fixture").read_bytes()
    assert write(new, role + ".schema", schema)["sha256"] == src["schema_hash"]
    rows = native["rows"]
    labels = ("id", "total") if role == "orders" else ("id", "line", "cents")
    assert len(native["columns"]) == len(labels)
    files = []
    for suffix, column in zip(labels, native["columns"]):
        raw = bytes(column["bytes"])
        assert len(raw) == rows * 8
        files.append(write(new, f"{role}.{suffix}", raw))
    index = bytes(native["index"])
    assert len(index) == rows * len(labels) * 8
    src["indexes"][0].update(write(new, role + ".index", index))
    src.update(row_count=rows, epoch=src["epoch"] + 1, segments=[dict(id=0, rows=rows, files=files)])
    meta = write(new, role + ".meta", encode(src))
    return dict(epoch=src["epoch"], rows=rows, schema_sha=src["schema_hash"], meta_sha=meta["sha256"])


def physical_rows(root):
    def values(leaf):
        return [v for (v,) in iter_unpack("<q", (root / f"{leaf}.fixture").read_bytes())]
    return (list(zip(values("orders.id"), values("orders.total"))),
            list(zip(values("details.id"), values("details.line"), values("details.cents"))))


def stage(exe, area, book, packet, prior):
    manifest, parent, first = prior
    old, new = (area / slot / SPACE for slot in ("first", "next"))
    new.mkdir(parents=True)
    intent = packet["pending"]
    assert packet["previous"] == [first] and bytes(intent["parent"]["selected_sha"]) == parent
    assert intent["next_generation"] == 2
    # Retain the two already checked ancestors verbatim in the new private
    # slot. Neither the active parent nor its receipt is overwritten.
    for name, source in (("seed", old / "seed"), ("first", old)):
        target = new / name
        target.mkdir()
        for item in source.glob("*.fixture"):
            if item.name != "history.fixture":
                write(target, item.stem, item.read_bytes())
        assert len(list(target.iterdir())) == 12
    members = {r: stage_member(old, new, r, packet[r]) for r in ROLES}
    heads, details = physical_rows(new)
    assert (heads, details) == ledger(book, 2)
    tip = dict(tag="private_order_input_v1", book=book, generation=intent["next_generation"],
               parent_sha=list(parent), **members)
    pin = bytes.fromhex(write(new, "pair", encode(tip))["sha256"])
    receipt = dict(database_sha=intent["parent"]["database_sha"], selected_sha=list(pin),
                   generation=intent["next_generation"], decision_sha=intent["decision_sha"],
                   request=intent["request"], order_id=heads[-1][0],
                   headers=len(heads)-manifest["orders"]["rows"], lines=len(details)-manifest["details"]["rows"])
    assert receipt == dict(proposal(book, manifest, parent), database_sha=first["database_sha"],
                           selected_sha=list(pin), generation=2)
    proposed = descriptor(area, "next", pin, [first, receipt])
    # Independently verify the complete staged slot before making it visible.
    call(exe, area / "next", SA_DB_TEST_INPUT_MODE="complete", SA_DB_TEST_INPUT_SHA256=pin.hex(),
         SA_DB_TEST_HISTORY_SHA256=bytes(proposed["history_sha"]).hex(),
         SA_DB_TEST_DECISION_SHA256=bytes(proposal(book, tip, pin)["decision_sha"]).hex())
    write(area, "pending", encode(proposed))
    return receipt


def submit(exe, area, book, prior, cancel=False):
    packet = selected(exe, area)
    if "receipt" in packet:
        assert set(packet) == {"previous", "receipt"}
        return packet["receipt"]
    assert set(packet) == {"previous", "pending", "orders", "details"}
    assert packet["previous"] == [prior[2]] and packet["pending"]["request"]["number"] == 8306
    if cancel:
        return None
    old_selector = snapshot(area)["selected.fixture"]
    answer = stage(exe, area, book, packet, prior)
    ready = snapshot(area)
    assert ready["selected.fixture"] == old_selector
    assert selected(exe, area) == packet  # preparation is not publication
    (area / "pending.fixture").replace(area / "selected.fixture")  # only switch
    end = snapshot(area)
    assert "pending.fixture" not in end
    assert end["selected.fixture"][:2] == ready["pending.fixture"][:2]
    assert end["selected.fixture"][-1] == ready["pending.fixture"][-1]
    assert all(end[k] == v for k, v in ready.items() if k.startswith(("first/", "next/")))
    return answer


def case(exe, area, book, cancel):
    prior = initialize(area, book)
    old = snapshot(area / "first")
    before = snapshot(area)
    answer = submit(exe, area, book, prior, cancel)
    after = snapshot(area)
    if cancel:
        assert answer is None and before == after and not (area / "next").exists()
    else:
        assert answer["generation"] == 2 and answer["order_id"] == 306
        assert before["selected.fixture"][:2] != after["selected.fixture"][:2]
    for _ in range(2):
        seen = selected(exe, area)
        if cancel:
            assert seen["previous"] == [prior[2]] and "receipt" not in seen
        else:
            assert seen == {"previous": [prior[2], answer], "receipt": answer}
            # Same submit entry, not just a lookup. No new slot or decision.
            assert submit(exe, area, book, prior) == answer
        assert snapshot(area) == after
    assert snapshot(area / "first") == old
    visible = json.loads((area / "selected.fixture").read_bytes())
    assert visible["slot"] == ("first" if cancel else "next")
    rows = physical_rows(area / visible["slot"] / SPACE)
    assert rows == ledger(book, 1 if cancel else 2)
    return dict(book=book, cancelled=cancel, selector_switches=int(not cancel),
                rows=[len(part) for part in rows], total_cents=sum(v for _, v in rows[0]),
                original_receipt_generations=[1] if cancel else [1, 2],
                selected_sha256=bytes(visible["selected_sha"]).hex(),
                new_receipt_decision=bytes(answer["decision_sha"]).hex() if answer else None,
                reopens=2, same_submit_retries=0 if cancel else 2,
                old_input_unchanged=True, reads_and_retries_unchanged=True)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="private-handoff-") as d:
        cases = [case(exe, Path(d) / f"{b}-{cancel}", b, cancel) for b in BOOKS for cancel in (True, False)]
    assert len({c["selected_sha256"] for c in cases}) == 4
    print(json.dumps(dict(cases=cases, serial_private_fixture_only=True, product_writer=False,
                          durability_proven=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
