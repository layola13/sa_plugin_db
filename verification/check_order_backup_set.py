"""Membership contract for two complete, trusted, test-only backup sets.

Only the paired private Zig fixture is opened. No external archives, product
format, SDK or migration. The owner chooses an intact catalog and two intact
members; rejected choices must not create a destination.
"""
from hashlib import sha256
from itertools import product
import json
from pathlib import Path
import tempfile

from check_order_pair_namespace import (BOOKS, LEAVES, ROLES, SELECTED, SPACE, args_for,
                                        decision, expected, invoke, sha)
from owned_project_state import snapshot


def digest(data):
    return sha256(data).hexdigest()


def encode(obj):
    return json.dumps(obj, separators=(",", ":"), sort_keys=True).encode()


def create(path, data):
    with path.open("xb") as target:
        target.write(data)


def descriptor(root_bytes):
    root = json.loads(root_bytes)
    return {"version": "private-order-pair-set-v1", "book": root["book"],
            "root_sha256": digest(root_bytes), "generation": root["generation"],
            "orders": root["orders"], "details": root["details"]}


def make_set(exe, book, source, archive):
    source.mkdir()
    invoke(exe, source, "seed_" + book)
    base = sha(source / SPACE / SELECTED)
    for command in ("stage_headers", "stage_details", "prepare"):
        invoke(exe, source, command)
    view = invoke(exe, source, "publish")
    owner = source / SPACE
    assert view == {"root": decision(owner, book, 1, base), **expected(book, 1)}
    original = snapshot(owner)
    root_bytes = (owner / SELECTED).read_bytes()
    desc = descriptor(root_bytes)
    # A deterministic identity for this selected content, not a signature
    # and not a unique identifier for repeated copies of the same content.
    set_id = digest(encode(desc))
    archive.mkdir()
    create(archive / "catalog", encode({"set_id": set_id, "descriptor": desc}))
    create(archive / "decision", root_bytes)
    for role in ROLES:
        member = archive / role
        member.mkdir()
        data = (owner / LEAVES[1][role]).read_bytes()
        assert (len(data), digest(data)) == (desc[role]["bytes"], desc[role]["sha256"])
        create(member / "record", encode({"set_id": set_id, "part": desc[role]}))
        create(member / "image", data)
    assert snapshot(owner) == original
    return view


class DifferentSet(Exception):
    pass


def select(catalog, orders, details):
    """No destination exists at this point. The choice is all or nothing."""
    root_bytes = (catalog / "decision").read_bytes()
    descriptor_from_root = descriptor(root_bytes)
    set_id = digest(encode(descriptor_from_root))
    manifest = json.loads((catalog / "catalog").read_bytes())
    if manifest != {"set_id": set_id, "descriptor": descriptor_from_root}:
        raise DifferentSet
    if descriptor_from_root["generation"] != 1:
        raise DifferentSet
    images = {}
    for role, member in (("orders", orders), ("details", details)):
        part = descriptor_from_root[role]
        record = json.loads((member / "record").read_bytes())
        if record != {"set_id": set_id, "part": part} or part["role"] != role:
            raise DifferentSet
        data = (member / "image").read_bytes()
        if len(data) != part["bytes"] or digest(data) != part["sha256"]:
            raise DifferentSet
        images[role] = data
    return images, root_bytes


def restore(catalog, orders, details, destination):
    # Materialize exactly the bytes that passed preflight, never re-read
    # a participant after validating it. All names are fixture constants.
    images, root_bytes = select(catalog, orders, details)
    destination.mkdir()
    area = destination / SPACE
    area.mkdir()
    for role in ROLES:
        create(area / LEAVES[1][role], images[role])
    create(area / SELECTED, root_bytes)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-set-contract-") as folder:
        area = Path(folder)
        shelves = {b: area / ("set-" + b) for b in BOOKS}
        sources = {b: area / ("source-" + b) for b in BOOKS}
        views = {b: make_set(exe, b, sources[b], shelves[b]) for b in BOOKS}
        summary = {}
        for book, view in views.items():
            hdr, lines = view["orders"], view["details"]
            assert (len(hdr), len(lines), sum(o["cents"] for o in hdr)) == (5, 9, 2205)
            assert sum(item["cents"] for item in lines) == 2205
            catalog = json.loads((shelves[book] / "catalog").read_bytes())
            summary[book] = {"set_id": catalog["set_id"], "headers": len(hdr), "lines": len(lines),
                             "per_order_cents": {str(o["id"]): o["cents"] for o in hdr},
                             "grand_total_cents": 2205, "generation": view["root"]["generation"],
                             "parts": {role: view["root"][role] for role in ROLES}}
        north, south = (summary[b] for b in BOOKS)
        assert north["set_id"] != south["set_id"] and north["per_order_cents"] != south["per_order_cents"]
        for role in ROLES:
            a, b = (record["parts"][role] for record in (north, south))
            assert (a["epoch"], a["rows"], a["bytes"]) == (b["epoch"], b["rows"], b["bytes"])
            assert a["sha256"] != b["sha256"]

        immutable = {p: snapshot(p) for p in (*sources.values(), *shelves.values())}
        choices = []
        for book, header_book, detail_book in product(BOOKS, repeat=3):
            target = area / f"empty-{len(choices)}"
            assert not target.exists()
            before = snapshot(area)
            try:
                restore(shelves[book], shelves[header_book] / "orders",
                        shelves[detail_book] / "details", target)
            except DifferentSet:
                assert not (book == header_book == detail_book)
                assert not target.exists() and snapshot(area) == before
                result = "mixed-members" if header_book != detail_book else "other-catalog"
            else:
                assert book == header_book == detail_book
                intact = snapshot(target)
                for _ in range(2):
                    assert invoke(exe, target, "read") == views[book]
                    assert snapshot(target) == intact
                result = "matched"
            assert all(snapshot(path) == state for path, state in immutable.items())
            choices.append({"catalog": book, "orders": header_book, "details": detail_book, "result": result})
        counts = {k: sum(x["result"] == k for x in choices) for k in ("matched", "mixed-members", "other-catalog")}
        assert counts == {"matched": 2, "mixed-members": 4, "other-catalog": 2}
        print(json.dumps({"scope": "owner-created private set membership; no product restore or live backup",
                          "sets": summary, "choices": choices, "counts": counts, "independent_reopens_per_match": 2,
                          "rejected_destinations_created": 0, "sources_and_sets_unchanged": True,
                          "production_engine": False, "durability_exercised": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
