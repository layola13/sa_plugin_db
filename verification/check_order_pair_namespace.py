"""Normal close/reopen of an isolated two-participant verification namespace.

Never opens a product DB. The private Zig fixture takes one command and no
paths; each process starts in a newly owned work area or its own continuation.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

from owned_project_state import snapshot

SPACE = "private-order-proof.v1"
SELECTED = "selected.pair-proof"
PENDING = "candidate.pair-proof"
CANCELLED = "cancelled.pair-proof"
TAG = "order_test_only_v1"
BOOKS = ("north", "south")
ROLES = ("orders", "details")
LEAVES = {0: {"orders": "zero.headers-proof", "details": "zero.lines-proof"},
          1: {"orders": "one.headers-proof", "details": "one.lines-proof"}}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def expected(book, generation):
    # Same 4/7, 1785 cents for both ledgers. Attribution is deliberately
    # different so that neither cardinality nor total is sufficient.
    assert book in BOOKS and generation in (0, 1)
    x, y = (1200, 705) if book == "north" else (1100, 805)
    orders = [(301, x), (302, 0), (303, -120), (304, y)]
    lines = [(301, 1, x + 300), (301, 2, -300), (302, 1, 0), (303, 1, -120),
             (304, 2, 300), (304, 1, y - 305), (304, 3, 5)]
    if generation:
        orders += [(305, 420)]
        lines += [(305, 1, 500), (305, 2, -80)]
    return {"orders": [dict(id=k, cents=v) for k, v in orders],
            "details": [dict(id=k, number=n, cents=v) for k, n, v in lines]}


def part(root, book, generation, role):
    path = root / LEAVES[generation][role]
    image = json.loads(path.read_bytes())
    epoch = (3 if role == "orders" else 4) + generation
    rows = expected(book, generation)[role]
    assert image == dict(tag=TAG, book=book, generation=generation, role=role, epoch=epoch, rows=rows)
    return dict(role=role, epoch=epoch, rows=len(rows), bytes=path.stat().st_size, sha256=sha(path))


def decision(root, book, generation, parent=None):
    assert bool(parent) == bool(generation)
    receipt = dict(request=8305, generation=1, id=305, headers=1, lines=2) if generation else None
    return dict(tag=TAG, book=book, generation=generation, parent_sha256=parent,
                receipt=receipt, **{r: part(root, book, generation, r) for r in ROLES})


def invoke(exe, area, command):
    process = subprocess.run([str(exe), command], cwd=area, capture_output=True, check=True)
    assert not process.stderr
    return json.loads(process.stdout)


def check_view(exe, area, command, book, generation, parent=None):
    actual = invoke(exe, area, command)
    root = area / SPACE
    wanted = decision(root, book, generation, parent)
    assert actual == {"root": wanted, **expected(book, generation)}
    assert json.loads((root / SELECTED).read_bytes()) == wanted
    # Two independent new processes, no handles or caches from that writer.
    before = snapshot(area)
    for _ in range(2):
        assert invoke(exe, area, "read") == actual
        assert snapshot(area) == before
    return before


def case(exe, area, book, roles, action):
    area.mkdir()
    root = area / SPACE
    check_view(exe, area, "seed_" + book, book, 0)
    assert list(area.iterdir()) == [root]
    seed_files = {SELECTED, *LEAVES[0].values()}
    assert {f.name for f in root.iterdir()} == seed_files
    old = snapshot(root)
    parent = sha(root / SELECTED)
    leaves = seed_files.copy()
    for role in roles:
        check_view(exe, area, "stage_headers" if role == "orders" else "stage_details", book, 0)
        leaves.add(LEAVES[1][role])
        assert {f.name for f in root.iterdir()} == leaves
        part(root, book, 1, role)
        now = snapshot(root)
        assert all(now[p] == old[p] for p in seed_files)
    check_view(exe, area, "prepare", book, 0)
    proposed = json.loads((root / PENDING).read_bytes())
    assert proposed == decision(root, book, 1, parent)
    ready = snapshot(root)
    assert {f.name for f in root.iterdir()} == leaves | {PENDING}
    assert all(ready[p] == old[p] for p in seed_files)

    selected = int(action == "publish")
    check_view(exe, area, action, book, selected, parent if selected else None)
    end = snapshot(root)
    assert all(end[p] == ready[p] for p in leaves - {SELECTED})
    assert {f.name for f in root.iterdir()} == (leaves if selected else leaves | {CANCELLED})
    # Rename changes ctime. Check object identity and bytes independently.
    destination = SELECTED if selected else CANCELLED
    assert end[destination][:2] == ready[PENDING][:2] and end[destination][-1] == ready[PENDING][-1]
    if not selected:
        assert end[SELECTED] == old[SELECTED]
    return {"book": book, "first": roles[0], "outcome": action,
            "selected_generation": selected, "rows": [4 + selected, 7 + 2 * selected],
            "total_cents": 1785 + 420 * selected}


def args_for(doc):
    if not __debug__:
        raise SystemExit("requires assertions")
    parser = argparse.ArgumentParser(description=doc)
    parser.add_argument("binary", type=Path)
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    return args.binary.resolve(strict=True), args.work.resolve(strict=True)


def main():
    exe, work = args_for(__doc__)
    cases = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-pair-proof-") as d:
        for book in BOOKS:
            for roles in (ROLES, ROLES[::-1]):
                for action in ("cancel", "publish"):
                    cases.append(case(exe, Path(d) / f"books-{len(cases)}", book, roles, action))
    assert len(cases) == 8
    print(json.dumps({"cases": cases, "fresh_read_processes": len(cases) * 5 * 2,
                      "all_views_match_exact_signed_rows": True, "read_identity_and_bytes_unchanged": True,
                      "scope": "private fixture, serial owners and normal reopens only",
                      "product_engine": False, "durability_exercised": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
