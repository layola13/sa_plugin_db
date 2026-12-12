"""Linux installed DB: ordinary, self-owned WAL models across managed and native writers."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_writer_recovery import COUNT, TABLE, TX_BYTES, digest, orders, run, wave
from owned_project_state import snapshot


def request(host, home, root, key, amount=None, *, omit_reads=()):
    mf = json.loads((root / (TABLE + ".manifest")).read_bytes())
    meta = json.loads((root / mf["meta_path"]).read_bytes())
    e = mf["epoch"]
    reads = [TABLE + x for x in (".manifest", f".meta.{e}", ".meta", f".meta.{e+1}",
                                 f".tx.{e+1}.pending", f".tx.{e+1}.commit", ".write.lock", ".wal", ".epoch")]
    reads.extend(ix["path"] for ix in meta["indexes"])
    reads.extend(f["path"] for seg in meta["segments"] for f in seg["files"])
    writes = [TABLE + x for x in (".write.lock", ".wal", ".epoch")]
    if amount is None:
        cmd = [str(host), "db", "select", TABLE, "--current", "SELECT ID,CENTS FROM Orders_2026 WHERE ID=?1",
               f"--bind-i64={key}"]
    else:
        cmd = [str(host), "db", "insert", TABLE, "INSERT INTO Orders_2026(CENTS,ID) VALUES (?1,?2)",
               f"--bind-i64={amount}", f"--bind-i64={key}", "--require-unique-u64=ID",
               *["--allow-write=$PROJECT/" + x for x in writes]]
    assert set(omit_reads) <= set(reads)
    cmd.extend("--allow-read=$PROJECT/" + x for x in reads if x not in omit_reads)
    env = {**os.environ, "SA_PLUGIN_DEV": "1", "SA_PLUGINS_HOME": str(home),
           "SA_PLUGINS_PATH": str(home / "installed/db/current")}
    return subprocess.run(cmd, cwd=root, env=env, text=True, capture_output=True, timeout=25)


def verify(host, home, lib, area):
    source = area / "source"
    source.mkdir()
    init = [sys.executable, str(Path(__file__).with_name("check_unique_order_ack.py")),
            str(lib), str(source), "--role", "init"]
    assert json.loads(subprocess.check_output(init, timeout=30)) == {"epoch": 1}
    replies = wave(lib, source, (1, 2))
    assert [(r["rows"], r["epoch"]) for r in replies] == [(COUNT, 2), (COUNT * 2, 3)]
    confirmed = [pair for r in replies for pair in orders(r["batch"])]
    wal = TABLE + ".wal"
    prefix = (source / wal).read_bytes()
    assert len(prefix) == 2 * TX_BYTES
    template = area / "normal"
    shutil.copytree(source, template)
    assert run(lib, template, "commit", 3) == {"batch": 3, "rows": 3 * COUNT, "epoch": 4}
    whole = (template / wal).read_bytes()
    assert whole.startswith(prefix) and len(whole) == 3 * TX_BYTES
    model = whole[len(prefix):]
    original = snapshot(source)
    cases = []
    for n in [0, 2, 29, 44, 67, TX_BYTES - 29, TX_BYTES - 1, TX_BYTES]:
        project = area / f"model-{n}"
        shutil.copytree(source, project)
        with (project / wal).open("ab") as f:
            f.write(model[:n])
            f.flush()
            os.fsync(f.fileno())
        assert all((project / (TABLE + x)).is_file() for x in [".wal", ".epoch", ".write.lock"])
        partial = 0 < n < TX_BYTES
        before = snapshot(project)
        first = request(host, home, project, 5001, -731)
        expected = list(confirmed)
        epoch = 3
        if partial:
            # An append-only caller has no authority to repair or rewrite the catalog.
            assert first.returncode == 1 and not first.stdout, (n, first)
            assert "managed write was not published: WAL commit boundary not confirmed" in first.stderr
            assert "do not blindly retry" in first.stderr and "check DB command arguments" not in first.stderr
            assert before == snapshot(project)
            unknown = request(host, home, project, 3001)
            assert unknown.returncode == 1 and not unknown.stdout
            assert "current managed read unavailable" in unknown.stderr
            assert "not permission to resubmit" in unknown.stderr
            assert before == snapshot(project)
            # A new, independent transaction recovers the valid prefix first.
            ack = run(lib, project, "commit", 4)
            assert ack == {"batch": 4, "rows": 3 * COUNT, "epoch": 4}
            expected.extend(orders(4))
            epoch += 1
            result = request(host, home, project, 5002, 415)
            expected.append((5002, 415))
        else:
            if n == TX_BYTES:
                expected.extend(orders(3))
                epoch += 1
            result = first
            expected.append((5001, -731))
        epoch += 1
        assert result.returncode == 0 and not result.stderr, (n, result)
        assert result.stdout == f"publication: confirmed\nrows: {len(expected)}\nepoch: {epoch}\n"
        # Before any native reader can fold the log, reconcile the ordinary
        # existing, in-doubt, refused and successor keys via managed --current.
        current = snapshot(project)
        for key in (1001, 2001, 3001, 4001, 5001, 5002):
            answer = request(host, home, project, key)
            assert answer.returncode == 0 and not answer.stderr, (n, answer)
            view = json.loads(answer.stdout)
            assert (view["view"], view["epoch"], view["wal_tip"]) == ("current-locked", epoch, "read")
            assert view["rows"] == [list(pair) for pair in expected if pair[0] == key], (n, key, view)
            assert snapshot(project) == current
        state = {"rows": len(expected), "epoch": epoch, "sha256": digest(expected)}
        for _ in range(2):
            assert run(lib, project, "read") == state
        cases.append({"model_bytes": n, "refused_unchanged_before_native_recovery": partial, **state})
    assert snapshot(source) == original
    return {"host_sha256": hashlib.sha256(host.read_bytes()).hexdigest(),
            "db_sha256": hashlib.sha256(lib.read_bytes()).hexdigest(),
            "confirmed_native_receipts": replies, "cases": cases, "incomplete_refused_unchanged": 6,
            "distinct_wal_diagnostic": True, "no_create_or_delete_requested": True, "managed_successful_writes": 8,
            "current_key_reads_each": 6, "unavailable_current_reads": 6, "fresh_reads_each": 2, "owned_fixture_only": True, "real_media_or_power_failure": False}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, assertions and ordinary durability")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("host", "home", "work"):
        parser.add_argument(name, type=Path)
    p = parser.parse_args()
    host, home = p.host.resolve(strict=True), p.home.resolve(strict=True)
    lib = (home / "installed/db/current/libdb.so").resolve(strict=True)
    p.work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=p.work.resolve(), prefix="owned-managed-recovery-") as d:
        print(json.dumps(verify(host, home, lib, Path(d)), sort_keys=True))


if __name__ == "__main__":
    main()
