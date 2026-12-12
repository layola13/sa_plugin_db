"""Run only the published synthetic books through the standalone verifier.

The fixture builder uses the native library. The CLI sees only closed package
copies and owner sidecars, and neither receives nor loads the database library.
"""
import argparse
from collections import Counter
from itertools import product
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_native_pair_preflight import BOOKS, HEAD, LIB, LINES, TABLES, directory, save, sha
from owned_project_state import snapshot

COMMAND = Path(__file__).resolve().with_name("verify_native_order_packages.py")


def check(area, pins, catalog, header, items, log, omit=None, catalog_choice=None, cutoff_choice=None):
    record = area / ((catalog_choice or catalog) + ".set")
    args = [sys.executable, "-I", "-S", "-B", COMMAND, "--catalog", record,
            "--orders", directory(area / header, HEAD), "--details", directory(area / items, LINES)]
    if log:
        args.extend(["--receipts", area / (log + ".receipts")])
    if omit != "catalog":
        args.extend(["--set-sha256", pins[catalog][0]])
    if omit != "ledger":
        args.extend(["--cutoff-sha256", pins[cutoff_choice or catalog][1]])
    result = subprocess.run(args, cwd=area, capture_output=True, timeout=15)
    if not log or omit:
        want = (3, "unverified", "missing-owner-evidence")
    elif catalog_choice and catalog_choice != catalog:
        want = (4, "stopped", "different-catalog")
    elif log != (cutoff_choice or catalog):
        want = (4, "stopped", "different-receipts")
    elif log != catalog:
        want = (4, "stopped", "anchors-disagree")
    elif header != catalog or items != catalog:
        want = (4, "stopped", "not-one-anchored-set")
    else:
        want = (0, "matched", "historical-bytes-only")
    code, status, reason = want
    assert not result.stderr and result.returncode == code, (result.returncode, want)
    assert json.loads(result.stdout) == dict(status=status, reason=reason,
        files_checked=19 if status == "matched" else None, restore_performed=False,
        activation_allowed=False, replay_allowed=False)
    return reason


def exercise(so, area):
    owner, offline = area / "owner", area / "offline"
    owner.mkdir()
    offline.mkdir()
    pins = {}
    for book in BOOKS:
        source = save(so, owner, book)
        pins[book] = (source.set_id, source.ledger_id)
        shutil.copyfile(source.record, offline / (book + ".set"))
        shutil.copyfile(source.ledger, offline / (book + ".receipts"))
        for name in TABLES:
            shutil.copytree(directory(source.source, name), directory(offline / book, name))
    before = snapshot(area)
    counts = Counter()

    def verify(*args, **kwargs):
        counts[check(offline, pins, *args, **kwargs)] += 1
        assert snapshot(area) == before

    for selection in product(BOOKS, BOOKS, BOOKS, (*BOOKS, None)):
        verify(*selection)
    for book, other in (BOOKS, BOOKS[::-1]):
        verify(book, book, book, book, omit="catalog")
        verify(book, book, book, book, omit="ledger")
        verify(book, book, book, book, catalog_choice=other)
        verify(book, book, book, other, cutoff_choice=other)
    assert counts == {"historical-bytes-only": 2, "missing-owner-evidence": 12,
                      "different-catalog": 2, "different-receipts": 8, "anchors-disagree": 2, "not-one-anchored-set": 6}
    return dict(command_sha256=sha(COMMAND), setup_library_sha256=sha(so), invocations=sum(counts.values()),
                outcomes=counts, matched_files_per_set=19, source_and_offline_snapshots_unchanged=True,
                restores=0, replays=0, switches=0, scope="owner-controlled synthetic offline package identity")


def main():
    if not __debug__ or sys.platform != "linux" or os.uname().machine != "x86_64":
        raise SystemExit("requires Linux x86-64 with assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    args = p.parse_args()
    so, work = (path.resolve(strict=True) for path in (args.library, args.work))
    assert sha(so) == LIB
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-native-cli-") as folder:
        print(json.dumps(exercise(so, Path(folder)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
