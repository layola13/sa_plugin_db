"""Managed first writes on fresh restored order roots, using declared grants only.

Restore is done by the trusted native owner. Each subsequent CLI command uses
the existing managed contract. Only ordinary snapshots from these fixtures are transferred.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

from check_closed_order_snapshot import closed, exact_rows, manifest, package_digest, sha, take
from check_managed_writer_recovery import request
from check_mixed_order_recovery import MANIFEST, TOTAL, WAL, child, narrow_read, reference
from check_writer_recovery import COUNT, TABLE, digest, orders, run
from owned_project_state import snapshot

CSV = "orders.csv"
ACTIONS = ("insert", "insert-batch", "ingest")
ROWS = {"insert": orders(6)[:1], "insert-batch": orders(6)[1:3], "ingest": orders(6)[3:6]}
KEY = "--require-unique-u64=ID"


def grants(kind, names):
    return [f"--allow-{kind}=$PROJECT/{name}" for name in names]


def proposal(action):
    if action == "ingest":
        return [action, TABLE, CSV, "--managed-csv", KEY]
    args = [action, TABLE, "INSERT INTO Orders_2026(CENTS,ID) VALUES (?1,?2)"]
    pairs = ROWS[action]
    if action == "insert-batch":
        args.append(f"--rows={len(pairs)}")
    return [*args, *(f"--bind-i64={n}" for k, v in pairs for n in (v, k)), KEY]


def verify(host, home, lib, source, area, saved, order, *, prior=False):
    source_epoch = saved["snapshot"]["epoch"]
    root = area / (("prior-" if prior else "") + order[0])
    root.mkdir()
    rel = Path(".sa/db/snapshots") / TABLE / str(source_epoch)
    package = shutil.copytree(source / rel, root / rel)
    assert package_digest(package) == saved["package_sha256"]
    package_before = snapshot(package)
    starting = source_epoch + 1
    assert closed(lib, root, "restore", source_epoch) == {**saved["snapshot"], "epoch": starting}
    active = manifest(root, starting)
    meta = json.loads(active.read_bytes())
    assert len(meta["indexes"]) == 1 and len(meta["segments"]) == 1
    index = meta["indexes"][0]["path"]
    saved_index = json.loads((package / (TABLE + ".meta")).read_bytes())["indexes"][0]
    assert index == f"{TABLE}.idx.u64.0.{source_epoch if prior else starting}.dat"
    assert meta["indexes"][0] == {**saved_index, "path": index}
    assert sha(root / index) == saved_index["sha256"] == sha(package / saved_index["path"])
    assert not (root / index).samefile(package / saved_index["path"])
    columns = [f["path"] for f in meta["segments"][0]["files"]]
    assert [c["name"] for c in meta["columns"]] == ["ID", "CENTS"]
    lock, notice = TABLE + ".write.lock", TABLE + ".epoch"
    assert (root / lock).is_file() and not (root / WAL).exists() and not (root / notice).exists()
    (root / CSV).write_text("ID,CENTS\n" + "".join(f"{k},{v}\n" for k, v in ROWS["ingest"]))
    csv_before = sha(root / CSV)
    env = {**os.environ, "SA_PLUGIN_DEV": "1", "SA_PLUGINS_HOME": str(home),
           "SA_PLUGINS_PATH": str(home / "installed/db/current")}
    refused = {}
    reads = 0

    def invoke(args, flags):
        return subprocess.run([str(host), "db", *args, *flags], env=env, cwd=root,
                              capture_output=True, text=True, timeout=25)

    def missing(args, flags, omitted):
        assert flags.count(omitted) == 1
        before = snapshot(root)
        result = invoke(args, [f for f in flags if f != omitted])
        assert result.returncode == 1 and not result.stdout and "access denied" in result.stderr.lower(), (
            args[0], omitted, result.returncode, result.stderr
        )
        assert snapshot(root) == before
        refused[args[0]] = refused.get(args[0], 0) + 1

    def readonly(args, leaves):
        nonlocal reads
        flags = grants("read", leaves)
        for flag in flags:
            missing(args, flags, flag)
        before = snapshot(root)
        result = invoke(args, flags)
        assert not result.returncode and not result.stderr and snapshot(root) == before
        reads += 1
        return result.stdout

    def point(k, epoch):
        nonlocal reads
        omitted, _ = narrow_read(root)
        before = snapshot(root)
        answer = request(host, home, root, k, omit_reads=omitted)
        assert not answer.returncode and not answer.stderr and snapshot(root) == before
        fields = json.loads(answer.stdout)
        assert (fields["epoch"], fields["view"], fields["wal_tip"]) == (epoch, "current-locked", "read")
        assert fields["rows"] == ([[k, state[k]]] if k in state else [])
        reads += 1

    state = dict(reference([1, 2]))
    assert state[5001] == 95502 and 1105 not in state and 1205 in state
    names = [MANIFEST, active.name]
    text = readonly(["status", TABLE, "--checkpointed"], names)
    assert f"row_count: {TOTAL}\n" in text and f"epoch: {starting}\n" in text
    text = readonly(["row", TABLE, "0", "--checkpointed"], names + columns)
    fields = dict(line.split(": ", 1) for line in text.strip().splitlines())
    assert int(fields["epoch"]) == starting and bytes.fromhex(fields["row_hex"]) == struct.pack(
        "<Qq", *next(iter(state.items()))
    )
    schema = TABLE + ".sadb-schema"
    assert TABLE in readonly(["init", schema, "--stdout"], [schema])
    for k in (5001, 1105, 1205, 6001):
        point(k, starting)

    common = grants("read", [*names, TABLE + ".meta", f"{TABLE}.meta.{starting + 1}",
                             f"{TABLE}.tx.{starting + 1}.pending", f"{TABLE}.tx.{starting + 1}.commit",
                             lock, WAL, notice, index, columns[0]]) + grants("write", [lock, WAL, notice])
    receipts = []
    for offset, action in enumerate(order, 1):
        args = proposal(action)
        flags = common.copy()
        mandatory = grants("read", [index, columns[0]]) + grants("write", [WAL])
        if offset == 1:
            create = grants("create", [WAL, notice])
            flags += create
            mandatory += create
        if action == "ingest":
            flags += grants("read", [CSV])
            mandatory += grants("read", [CSV])
        if prior:
            # The unmodified prior DB gets the complete ordinary declaration
            # for its own active catalog. It must issue no receipt on refusal.
            before = snapshot(root)
            answer = invoke(args, flags)
            assert answer.returncode == 1 and not answer.stdout and "unsupported managed INSERT" in answer.stderr
            assert snapshot(root) == before
            return {"action": action, "epoch": starting, "index_epoch": source_epoch,
                    "full_grants_refused_without_change": True}
        for flag in mandatory:
            missing(args, flags, flag)
        answer = invoke(args, flags)
        assert answer.returncode == 0 and not answer.stderr, (action, answer.stderr)
        receipt = dict(line.split(": ", 1) for line in answer.stdout.strip().splitlines())
        state.update(ROWS[action])
        epoch = starting + offset
        want = {"publication": "confirmed", "rows": str(len(state)), "epoch": str(epoch)}
        if action != "insert":
            want["inserted"] = str(len(ROWS[action]))
        assert receipt == want
        receipts.append({"action": action, "rows": len(state), "epoch": epoch,
                         "inserted": len(ROWS[action]), "new_file_grants": 2 if offset == 1 else 0})
        assert (root / WAL).stat().st_size > 0 and (root / notice).is_file()
        assert json.loads((root / MANIFEST).read_bytes())["epoch"] == starting
        for k, _ in ROWS[action]:
            point(k, epoch)
        for k in (5001, 1105, 1205, 17001):
            point(k, epoch)

    # No fresh native reader or maintenance ran between restore and these
    # three successful managed publications. Now check the full closed state.
    expected = {"epoch": starting + 3, "rows": len(state), "shared_cents": state[5001],
                "sha256": digest(state.items())}
    for _ in range(2):
        assert child(lib, root, "scan") == expected
    exact_rows(lib, root, starting + 3, list(state.items()))
    manifest(root, starting + 3)
    assert snapshot(package) == package_before and sha(root / CSV) == csv_before
    return {"first_managed_writer": order[0], "receipts": receipts, "managed_reads_unchanged": reads,
            "missing_grant_refusals_unchanged": refused, "restored_epoch": starting,
            "native_reopens": 2, "confirmed": expected, "snapshot_package_unchanged": True,
            "published_index_epoch": starting, "index_bytes_and_hashes_match_snapshot": True}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, ordinary sync and assertions")
    p = argparse.ArgumentParser(description=__doc__)
    for k in ("host", "home", "work"):
        p.add_argument(k, type=Path)
    p.add_argument("--previous-home", type=Path, help="optional dedicated installation of DB 025a6511")
    args = p.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    host, home = args.host.resolve(strict=True), args.home.resolve(strict=True)
    lib = home / "installed/db/current/libdb.so"
    prior_home = args.previous_home.resolve(strict=True) if args.previous_home else None
    prior_lib = prior_home / "installed/db/current/libdb.so" if prior_home else None
    with tempfile.TemporaryDirectory(dir=args.work.resolve(), prefix="owned-restored-") as folder:
        area = Path(folder)
        source = area / "source"
        source.mkdir()
        closed(lib, source, "init")
        receipts = [run(lib, source, "commit", b) for b in range(1, 6)]
        receipts += [child(lib, source, "commit", b) for b in (1, 2)]
        assert [r["epoch"] for r in receipts] == list(range(2, 9))
        assert [r["rows"] for r in receipts] == [i * COUNT for i in (1, 2, 3, 4, 5, 5, 5)]
        saved = take(lib, source, [1, 2], receipts)
        before = snapshot(source)
        previous, cases = [], []
        for i in range(len(ACTIONS)):
            order = ACTIONS[i:] + ACTIONS[:i]
            if prior_home:
                previous.append(verify(host, prior_home, prior_lib, source, area, saved, order, prior=True))
                assert snapshot(source) == before
            cases.append(verify(host, home, lib, source, area, saved, order))
            assert snapshot(source) == before
        print(json.dumps({"host_sha256": sha(host), "installed_db_sha256": sha(lib), "cases": cases,
                          "previous_db_sha256": sha(prior_lib) if prior_lib else None, "previous": previous,
                          "managed_restore": False, "single_table": True, "source_unchanged": True,
                          "physical_failure_or_power_loss": False}, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
