"""Normal overlapping views in the private fixture, no product storage.

Both long-lived readers use the ordinary two-step query: request headers,
then request details from the same decision. They exit normally after reply.
"""
from contextlib import contextmanager
import json
from pathlib import Path
import subprocess
import tempfile

from check_order_pair_namespace import (BOOKS, ROLES, SELECTED, SPACE, args_for, decision,
                                        expected, invoke, sha)
from owned_project_state import snapshot


def refused(exe, area, cmd, status):
    before = snapshot(area)
    assert invoke(exe, area, cmd) == {"status": status, "receipt": None}
    assert snapshot(area) == before


@contextmanager
def reader(exe, area, view):
    root = view["root"]
    old_sha = sha(area / SPACE / SELECTED)
    before = snapshot(area)
    with subprocess.Popen([str(exe), "hold"], cwd=area, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            answer = json.loads(child.stdout.readline())
            assert answer == {"generation": root["generation"], "orders": view["orders"],
                              "root_sha256": old_sha}
            assert snapshot(area) == before and child.poll() is None
            yield child
        finally:
            out, err = child.communicate(b"d")
        assert not child.returncode and not err
        assert json.loads(out) == view


def exercise(exe, area, book, roles, action):
    area.mkdir()
    root = area / SPACE
    initial = invoke(exe, area, "seed_" + book)
    original = sha(root / SELECTED)
    assert initial == {"root": decision(root, book, 0), **expected(book, 0)}
    refused(exe, area, "publish", "not-prepared")
    refused(exe, area, "cancel", "not-prepared")
    with reader(exe, area, initial) as first:
        for role in roles:
            assert invoke(exe, area, "stage_headers" if role == "orders" else "stage_details") == initial
        refused(exe, area, "publish", "not-prepared")
        assert invoke(exe, area, "prepare") == initial
        # Even a reader starting after the complete proposal sees the
        # original pair until the one writer selects it.
        with reader(exe, area, initial) as second:
            assert first.pid != second.pid
            assert first.poll() is None and second.poll() is None
            reported = invoke(exe, area, action)
            generation = int(action == "publish")
            wanted = {"root": decision(root, book, generation, original if generation else None),
                      **expected(book, generation)}
            assert reported == wanted
            unchanged = snapshot(area)
            for _ in range(2):
                assert invoke(exe, area, "read") == wanted
            after = "already-selected" if generation else "not-prepared"
            refused(exe, area, "publish", after)
            refused(exe, area, "cancel", after)
            assert first.poll() is None and second.poll() is None
            assert snapshot(area) == unchanged
        assert first.poll() is None
    assert snapshot(area) == unchanged
    return {"book": book, "first": roles[0], "outcome": action,
            "held_generations": [0, 0], "fresh_generations": [generation, generation],
            "held_counts": [len(initial["orders"]), len(initial["details"])],
            "fresh_counts": [len(reported["orders"]), len(reported["details"])]}


def main():
    exe, work = args_for(__doc__)
    cases = []
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-pair-held-") as d:
        for book in BOOKS:
            for roles in (ROLES, ROLES[::-1]):
                for action in ("cancel", "publish"):
                    cases.append(exercise(exe, Path(d) / f"books-{len(cases)}", book, roles, action))
    assert len(cases) == 8
    print(json.dumps({"cases": cases, "live_held_processes": len(cases) * 2, "fresh_processes": len(cases) * 2,
                      "explicit_refusals_without_change": len(cases) * 5,
                      "scope": "private fixture; one owner publishing or cancelling with two overlapping readers",
                      "production_engine": False, "durability_exercised": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
