"""One go/no-go decision for the private order store and its selected test fixtures.

Inputs are a previously built, pinned release library, its SCI checkout,
and disposable local work space. No DB path, product loader or migration.
Process exit 0 applies ONLY to the opt-in memory and normal private reopen tests.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

from check_order_release import COLUMN_BASE, COLUMN_BUILD, EVIDENCE, REPO, inventory, sha


PILOT = "48dd49bdf2ea08ee18ba7068e256e16ca8c170a5f8e81a691b7c26d3298bacc1"
THREADS = "1ca4ac06483787a3771543e3c7fa4cad0ebab9cb49bef8e8afa8b4adccc92d01"
SELECTED = {
    "native-order-input": "0ee85d0d7d2bc73d834afc2b8a45d187d158b1dd558ad0f476b99ebf202c2ae1",
    "native-order-reprepare": "b6f2659cdb57d166d168e7b13ee29d64db3790dad6830edb17144106a6d480b9",
    "order-store-bridge": "6f27586a4913589649499772033d825c90c236e444229638658bfb6fbd475546",
    "order-store-requests": "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980",
    "order-directory": "09483579c48845e62901db1338c568c88569727fa8fdf076b992890c12986444",
    "order-reply-boundary": "cda742f08eb272cf8d2cc82f430e79897a528ec2f3d0dbe0b1863f07e54a9122",
    "order-owner-archive": "b8933440d4706f8ad90fea4593852e35bbc0c6f7d2e5de564db0f43079e761a7",
    "order-startup": "0508b9d6d7384fafd977020a273dcd367f78756480279a6b196a7021d15fb2ce",
    "order-delivery": "010ebf23674d9673194c6a815effcc24e20b220b5e4b3b0ea727ce102d345211",
    "order-decision": "9db0084bf533319a371ba3b11e79b1ff6d256c8138adbf3a6a0edc81245e0680",
    "order-recovery": "133f439059af725c2d7a53b1defb3488d5bdb5de4682f1ef5da8a6ceea125b25",
    "native-order-writer": "229a36476a587102edaeaee45e214ff204fcd1f46b84bfac22b091f8922e255a",
}
FIXTURES = {
    "first-native-snapshot": "80b8304726c4f10781c6059856d48a1268b03f16d4a10c9dbf6971ec7fc93fe6",
    "native-corrected-restore": "db8c7d226f36e185bfaddf9143fbe5d6fdc47b5faa6ea466d5742cdac4821cd6",
}


def report(name, binary, area):
    script = REPO / "verification" / ("check_" + name.replace("-", "_") + ".py")
    return subprocess.check_output([sys.executable, "-B", script, binary, area],
                                   cwd=REPO, timeout=300)


def check(lib, sci, area):
    artifacts = inventory(lib, sci)
    baseline = EVIDENCE / "native-order-pilot.json"
    assert sha(baseline) == "fc25edcbe4f5c179fd578ecb6ba87c2814d4f53ae1ef030514c25e46bc0b024c"
    original = json.loads(baseline.read_bytes())
    thread_baseline = EVIDENCE / "order-store-threads.json"
    assert sha(thread_baseline) == THREADS
    assert sha(EVIDENCE / "order-store-bridge.json") == SELECTED["order-store-bridge"]
    assert sha(EVIDENCE / "order-store-requests.json") == SELECTED["order-store-requests"]
    assert sha(EVIDENCE / "order-directory.json") == SELECTED["order-directory"]
    assert sha(EVIDENCE / "order-reply-boundary.json") == SELECTED["order-reply-boundary"]
    assert sha(EVIDENCE / "order-owner-archive.json") == SELECTED["order-owner-archive"]
    assert sha(EVIDENCE / "order-startup.json") == SELECTED["order-startup"]
    assert sha(EVIDENCE / "order-delivery.json") == SELECTED["order-delivery"]
    assert sha(EVIDENCE / "order-decision.json") == SELECTED["order-decision"]
    assert sha(EVIDENCE / "order-recovery.json") == SELECTED["order-recovery"]
    outputs, threaded, selected = {}, {}, {}
    for mode in ("Debug", "ReleaseSafe"):
        exe = area / ("orders-" + mode)
        cmd = ["zig", "test", "-O", mode, "--cache-dir", area / "cache",
               "--dep", "sio", "-Mroot=src/table.zig", "-Msio=" + str(sci / "src/sa_io.zig"),
               "-lc", "--test-filter"]
        unit = subprocess.run([*cmd, "native order prepare:"], cwd=REPO, text=True, timeout=600,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if unit.returncode:
            raise RuntimeError(unit.stdout)
        # A successful empty filter would not establish the candidate contract.
        assert "All 6 tests passed." in unit.stdout and all(
            any(("native order prepare: " + title) in line and line.endswith("...OK")
                for line in unit.stdout.splitlines())
            for title in ("48 schedules", "request identity", "exact schema", "complete private images",
                          "one pending decision", "reconcile retained receipts")), unit.stdout
        subprocess.run([*cmd, "native order input:", "--test-no-exec",
                        "-femit-bin=" + str(exe)], cwd=REPO, check=True, timeout=600)
        data = report("native-order-pilot", exe, area)
        outputs[mode] = sha256(data).hexdigest()
        assert outputs[mode] == PILOT, mode
        cases = json.loads(data)["cases"]
        assert cases == original["cases_per_mode"]
        counts = Counter(v for case in cases for v in case["outcomes"])
        assert counts == original["outcomes_per_mode"]
        parallel = report("order-store-threads", exe, area)
        assert parallel == thread_baseline.read_bytes(), mode
        threaded[mode] = sha256(parallel).hexdigest()
        schedules = json.loads(parallel)
        selected[mode] = {name: sha256(report(name, exe, area)).hexdigest() for name in SELECTED}
        assert selected[mode] == SELECTED, mode
    native_reports = {}
    for name, digest in FIXTURES.items():
        path = EVIDENCE / (name + ".json")
        assert sha(path) == digest, name
        # Only the exact library identity field may change. All other
        # bytes, including both complete record/index summaries, must match.
        old = path.read_bytes()
        key = "native_library_sha256" if name == "first-native-snapshot" else "library_sha256"
        assert json.loads(old)[key] == COLUMN_BASE and old.count(COLUMN_BASE.encode()) == 1
        actual = report(name, lib, area)
        assert actual == old.replace(COLUMN_BASE.encode(), COLUMN_BUILD.encode()), name
        native_reports[name] = sha256(actual).hexdigest()
    assert inventory(lib, sci) == artifacts
    return {"internal_memory_store": "GO", "release_cutover": "NO-GO",
            "artifacts": artifacts, "memory_report_sha256": outputs,
            "outcomes_per_build": dict(counts), "ordinary_native_report_sha256": native_reports,
            "two_submitters_report_sha256": threaded,
            "private_selector_orderly_reopen": "GO",
            "private_selector_typed_requests": "GO",
            "file_sync_scope": "newly staged test files only in the ordinary store-submit path",
            "private_owner_directory_confirmation": "GO",
            "private_reply_boundary": "GO",
            "private_owner_orderly_reopen": "GO",
            "private_read_only_startup": "GO",
            "private_client_delivery": "GO",
            "private_typed_owner": "GO",
            "private_one_root_recovery": "GO",
            "startup_writes_or_replays": False,
            "receipt_scope": "trusted fixture owner only; live record or explicit closed v1 cutoff",
            "directory_sync_scope": "store-confirmed only, trusted fixture owner, ordinary returns",
            "private_selector_reports_sha256": selected,
            "controlled_per_build": schedules["forced"],
            "shared_release_per_build": schedules["together"],
            "durability_tested": False, "formal_managed_reads_executed": 0}


def main():
    if not __debug__ or sys.platform != "linux" or platform.machine() != "x86_64":
        raise SystemExit("requires Linux x86-64 and ordinary assertions")
    if any(v in os.environ for v in ("SA_DB_UNSAFE_NO_SYNC", "SA_PLUGIN_DEV")):
        raise SystemExit("requires ordinary durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("lib", "sci", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    lib, sci, work = (p.resolve(strict=True) for p in (args.lib, args.sci, args.work))
    assert work.is_dir() and work not in (REPO, sci)
    with tempfile.TemporaryDirectory(prefix="private-order-store-", dir=work) as scratch:
        os.environ["TMPDIR"] = scratch
        result = check(lib, sci, Path(scratch))
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
