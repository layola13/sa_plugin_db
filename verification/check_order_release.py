"""Pinned, read-only release preflight plus ordinary native DB fixtures.

No installed plugin, development loader or managed grant override. Use only a
locally built release library and a disposable work directory. An exact native
baseline with the known unavailable formal lane exits 3, never release success.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

from check_column_order_receipts import BASE as COLUMN_BASE, CANDIDATE as COLUMN_BUILD
from check_closed_order_pair import capture, restore
from check_closed_order_snapshot import closed, exact_rows, manifest, package_digest, take
from check_cross_process_order_snapshots import Native
from check_mixed_order_recovery import child, reference, scan
from check_order_line_receipts import HEAD, LINES, seed, sha
from check_writer_recovery import TABLE, orders, run
from owned_project_state import snapshot


REPO = Path(__file__).resolve().parents[1]
EVIDENCE = REPO / "verification/evidence"
BASES = {
    "order-pilot-authority": "e596851d2f67457726fafc1f4fcde370addea3999782d9138c2dcffa0d4ec6cf",
    "order-pilot-lifetime": "a0aba8a1b9860d71758812b327b1bf5b9598a67cc20bbc230d23ab75b4bd6b66",
    "closed-order-snapshot": "8cb1d2ae20f553328dca309f47a82bbe0c078a10623cff173108ab1d3763efd7",
    "closed-order-pair": "7afccce47eec27a06539c3e9202ab58a262acb0180f59f79e961b381e642544f",
}
DB_SRC_TREE = "5d636c87d2773d3f71214b4b9776c3866cbfb684"


def baseline(name):
    path = EVIDENCE / (name + ".json")
    assert sha(path) == BASES[name], ("review changed reference", name)
    return json.loads(path.read_bytes())


def output(*cmd, cwd=REPO):
    return subprocess.check_output(cmd, cwd=cwd, text=True, timeout=30).strip()


def inventory(lib, sci):
    info = baseline("order-pilot-authority")
    release, host = info["linux_x86_64"], info["host_source"]
    assert output("zig", "version") == release["zig"]
    assert output("git", "rev-parse", "HEAD:src") == DB_SRC_TREE
    assert output("git", "rev-parse", "HEAD^{tree}", cwd=sci) == host["tree"]
    for repo in (REPO, sci):
        assert not output("git", "--no-optional-locks", "status", "--porcelain", "--", "src", cwd=repo)
    for path, expected in release["unchanged_sha256"].items():
        assert sha(REPO / path) == expected, path
    # This branch changes two native implementation files. Keep both
    # builds pinned: the old artifact is reference data, never a candidate.
    assert release["library_sha256"] == COLUMN_BASE
    assert sha(lib) == COLUMN_BUILD != COLUMN_BASE, "review release artifact before loading it"
    names = {s.split()[-1] for s in output("nm", "-D", "--defined-only", lib).splitlines()}
    sai = set(re.findall(r"^@extern (sa_db_\w+)\(", (REPO / "db.sai").read_text(), re.M))
    sal = set(re.findall(r"@(sa_db_\w+)", (REPO / "db.sal").read_text()))
    assert sai == sal and len(sai) == 321
    assert names == sai | {"saasm_plugin_descriptor_v1", "saasm_plugin_descriptor_v1_fn"}
    # These are prior loader observations, NOT results of this native run.
    previous = baseline("order-pilot-lifetime")
    assert previous["host_source"]["remote"] == host["remote"]
    status = previous["formal_status"]
    assert status["ordinary_loaded"] == 0
    assert status["ordinary_loader_diagnostic"] == "SA-PLUGIN-SANDBOX-NOT-ENFORCED"
    return {"sci": host["remote"], "db_src_tree": DB_SRC_TREE, "sdk_names": len(sai),
            "library_sha256": sha(lib), "prior_formal_diagnostic": status["ordinary_loader_diagnostic"]}


def units(work):
    # No plugin dispatch. Require actual named tests, not a successful empty Zig filter.
    cases = [
        (["--dep", "managed", "-Mroot=verification/order_release_routes.zig",
          "-Mmanaged=src/managed_dispatch.zig"], ["ordinary release order command routes"]),
        (["src/prepared_select.zig"], ["owned SELECT reauthorizes", "prepare typed order query"]),
    ]
    for modules, tests in cases:
        filters = [arg for test in tests for arg in ("--test-filter", test)]
        cmd = ["zig", "test", "-O", "ReleaseSafe", "--cache-dir", work / "classification"]
        result = subprocess.run([*cmd, *filters, *modules], cwd=REPO, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
        if result.returncode:
            raise RuntimeError(result.stdout)
        for name in tests:
            assert any(name in line and line.endswith("...OK") for line in result.stdout.splitlines()), name
    return {"routes": 9, "managed_table_read_shapes": 4, "native_only_maintenance_routes": 3,
            "in_memory_select_units": 2, "formal_managed_reads_executed": 0}


def single(lib, area):
    previous = baseline("closed-order-snapshot")["common_per_run"]
    source = area / "single"
    source.mkdir()
    closed(lib, source, "init")
    receipts = [run(lib, source, "commit", n) for n in range(1, 6)]
    original = take(lib, source, [], receipts)
    for n in (1, 2):
        receipts.append(child(lib, source, "commit", n))
    corrected = take(lib, source, [1, 2], receipts)
    assert receipts == previous["receipts"]
    assert original["records"]["sha256"] != corrected["records"]["sha256"]
    before = snapshot(source)
    results = []
    for changes, saved, old in zip(([], [1, 2]), (original, corrected),
                                   previous["restore_to_distinct_fresh_roots"], strict=True):
        for key in ("records", "order_receipts", "snapshot", "package_files"):
            assert saved[key] == old[key], key
        epoch = saved["snapshot"]["epoch"]
        root = area / f"restore-{epoch}"
        relative = Path(".sa/db/snapshots") / TABLE / str(epoch)
        package = shutil.copytree(source / relative, root / relative)
        assert package_digest(package) == saved["package_sha256"]
        assert all(not f.samefile(source / relative / f.name) for f in package.iterdir())
        frozen = snapshot(package)
        assert closed(lib, root, "restore", epoch) == old["restored"]
        assert closed(lib, root, "verify") == old["restored"]
        manifest(root, epoch + 1)
        for _ in range(2):
            assert child(lib, root, "scan") == old["exact_rows_and_index"]
        rows = reference(changes)
        exact_rows(lib, root, epoch + 1, rows)
        # Keep one normal read handle while an independent application commits.
        db = Native(lib, root)
        with db.reader() as held:
            assert scan(db, held) == old["exact_rows_and_index"]
            assert run(lib, root, "commit", 6) == old["new_order_receipt"]
            assert scan(db, held) == old["exact_rows_and_index"]
            assert child(lib, root, "scan") == old["after_new_orders"]
            assert scan(db, held) == old["exact_rows_and_index"]
        assert child(lib, root, "scan") == old["after_new_orders"]
        exact_rows(lib, root, epoch + 2, [*rows, *orders(6)])
        manifest(root, epoch + 2)
        assert snapshot(package) == frozen and snapshot(source) == before
        results.append({"epochs": [epoch, epoch + 1, epoch + 2],
                        "held_rows": len(rows), "fresh_rows": old["after_new_orders"]["rows"],
                        "shared_cents": old["after_new_orders"]["shared_cents"]})
    return {"receipts_before_restore": len(receipts), "independent_reopens_per_state": 2,
            "held_after_fresh_scan": "unchanged", "source_and_packages_preserved": True,
            "cases": results, "index_probes_per_scan": previous["index_hits_and_misses_per_scan"]}


def pair(lib, area):
    previous = baseline("closed-order-pair")
    source = area / "pair"
    receipts = seed(lib, source)
    ledger, saved = capture(lib, source, receipts)
    # JSON keys are strings; the fixture uses integer order IDs in memory.
    assert json.loads(json.dumps(receipts)) == previous["source"]
    assert saved == previous["saved"]
    before = snapshot(source)
    orders_checked = []
    for n, names in enumerate(((HEAD, LINES), (LINES, HEAD))):
        seen = restore(lib, area / f"pair-{n}", source, ledger, names,
                       receipts["application_reconciliation"])
        assert json.loads(json.dumps(seen)) == previous["restores"][n]
        assert snapshot(source) == before
        orders_checked.append(names)
    return {"restores": orders_checked, "independent_reopens_per_restore": 2,
            "source_and_packages_preserved": True,
            "reconciliation": seen["application_reconciliation"], "atomic_pair_claim": False}


def main():
    if not __debug__ or sys.platform != "linux" or platform.machine() != "x86_64":
        raise SystemExit("requires Linux x86-64 with ordinary assertions")
    if any(k in os.environ for k in ("SA_DB_UNSAFE_NO_SYNC", "SA_PLUGIN_DEV")):
        raise SystemExit("requires ordinary durability; no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    for field in ("lib", "sci", "work"):
        p.add_argument(field, type=Path)
    args = p.parse_args()
    lib, sci, work = (v.resolve(strict=True) for v in (args.lib, args.sci, args.work))
    assert work.is_dir() and work not in (REPO, sci)
    os.environ["TMPDIR"] = str(work)
    artifacts = inventory(lib, sci)
    routes = units(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="closed-release-orders-") as folder:
        first = single(lib, Path(folder))
        second = pair(lib, Path(folder))
    assert inventory(lib, sci) == artifacts
    print(json.dumps({"artifacts": artifacts, "classification_and_memory_only": routes,
                      "one_table": first, "two_closed_tables": second,
                      "native_baseline": "matched", "formal_release": "blocked: no enforced loader",
                      "references_sha256": BASES}, indent=2, sort_keys=True))
    return 3


if __name__ == "__main__":
    sys.exit(main())
