"""Observe legitimate single-index and two-index views through the same static callback.

The native SDK declares one additional unique key after a normal four-row
checkpoint. No pending WAL. The assertion on unavailable is intentionally
strict. A future expansion of supported views needs a distinct review.
"""
import argparse
import ctypes as C
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

from check_first_order_indexes import create, read_keys, SIGNED, PAIR
from check_managed_read_authority import (BUILDS, HEAD, HERE, build, inventory, seed,
                                          separate, source_units)
from check_mixed_order_recovery import MANIFEST, WAL
from check_order_line_receipts import sha
from owned_project_state import snapshot


ROWS = ((301, 1200), (302, 0), (303, -120), (304, 705))
FILTER = "owned secondary metadata:"
OPEN, ACCESS = 0x20, 0x01  # Linux IN_OPEN and IN_ACCESS


def exact_index_files(project, epoch, count):
    manifest = json.loads((project / MANIFEST).read_bytes())
    assert manifest["epoch"] == epoch
    assert not (project / WAL).exists()
    meta = json.loads((project / manifest["meta_path"]).read_bytes())
    assert meta["epoch"] == epoch and len(meta["indexes"]) == count
    result = {}
    for index in meta["indexes"]:
        leaf = project / index["path"]
        assert leaf.parent == project and not leaf.is_symlink() and leaf.is_file()
        assert sha(leaf) == index["sha256"]
        result[leaf] = index["sha256"]
    assert len(result) == count
    return result


@contextmanager
def no_index_open(artifacts):
    # Observe only the enumerated synthetic files, for one child lifetime.
    # The parent does no hashing, native work or project reads in this window.
    libc = C.CDLL(None, use_errno=True)
    init, add = libc.inotify_init1, libc.inotify_add_watch
    init.argtypes, init.restype = [C.c_int], C.c_int
    add.argtypes, add.restype = [C.c_int, C.c_char_p, C.c_uint32], C.c_int
    fd = init(os.O_CLOEXEC | os.O_NONBLOCK)
    if fd < 0:
        raise OSError(C.get_errno(), "index access observation unavailable")
    try:
        fds = {add(fd, os.fsencode(path), OPEN | ACCESS) for path in artifacts}
        assert len(fds) == len(artifacts) and min(fds) >= 0
        yield
        try:
            events = os.read(fd, 4096)
        except BlockingIOError:
            pass
        else:
            raise AssertionError(("unexpected index event", len(events)))
        # Separate positive control, never in the managed command window.
        for path, digest in artifacts.items():
            assert sha(path) == digest
        observed = {watch: 0 for watch in fds}
        for watch, flags, _, n in struct.iter_unpack("iIII", os.read(fd, 4096)):
            assert watch in observed and not n
            observed[watch] |= flags
        assert all((flags & (OPEN | ACCESS)) == (OPEN | ACCESS) for flags in observed.values())
    finally:
        os.close(fd)


def command(exe, area, project, epoch, current, miss, artifacts):
    owner = os.open(project, os.O_PATH | os.O_DIRECTORY)
    try:
        case = dict(root=str(project), fd=owner, epoch=epoch, current=current, miss=miss)
        before = snapshot(area)
        with no_index_open(artifacts):
            result = subprocess.run([exe], pass_fds=(owner,), input=json.dumps(case).encode(),
                                    env={"SA_DB_READ_CONTRACT": "owned-secondary-v1"},
                                    cwd=area / "caller", capture_output=True, timeout=20)
        assert snapshot(area) == before
    finally:
        os.close(owner)
    assert result.returncode == 0 and b"All 1 tests passed." in result.stderr, result.stderr.decode()
    assert any(FILTER.encode() in line and line.endswith(b"...OK") for line in result.stderr.splitlines())
    if current and epoch == 4:
        assert not result.stdout
        return "CurrentSnapshotUnavailable"
    rows = [] if miss else [[-120]]
    expected = dict(view="current-locked" if current else "checkpointed-manifest",
                    wal_tip="read" if current else "not-read", epoch=epoch, columns=["TOTAL"], rows=rows)
    assert json.loads(result.stdout) == expected
    return rows


def compare(exe, lib, area, project, epoch, additions):
    before = snapshot(area)
    native = separate(read_keys, lib, project, ROWS, epoch, additions)
    artifacts = exact_index_files(project, epoch, 1 + len(additions))
    managed = {}
    for current in (False, True):
        managed["current" if current else "checkpointed"] = {
            str(999 if miss else 303): command(exe, area, project, epoch, current, miss, artifacts)
            for miss in (False, True)}
    assert separate(read_keys, lib, project, ROWS, epoch, additions) == native
    assert snapshot(area) == before
    return dict(native=native, managed=managed, index_objects=len(artifacts))


def exercise(exe, lib, area, case, key):
    project = area / "owned-secondary-authority"
    project.mkdir(parents=True)
    (area / "caller").mkdir()
    separate(seed, lib, project)
    base = compare(exe, lib, area, project, 3, ())
    rc, slot = separate(create, lib, project, case, (4, 2, 3, 0))
    assert (rc, slot) == (0, (4, 2, 4, 0))
    after = compare(exe, lib, area, project, 4, (key,))
    assert base["native"]["original"]["sha256"] == after["native"]["original"]["sha256"]
    return dict(base=base, index_receipt=slot, with_secondary=after)


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("requires Linux, normal durability and assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for item in ("lib", "sci", "work"):
        parser.add_argument(item, type=Path)
    args = parser.parse_args()
    lib, sci, parent = (path.resolve(strict=True) for path in (args.lib, args.sci, args.work))
    pins = inventory(lib, sci)
    with tempfile.TemporaryDirectory(prefix="owned-secondary-read-", dir=parent) as folder:
        work = Path(folder)
        source_units(work, sci, "init")
        unit = "managed_secondary_authority.zig"
        shutil.copyfile(HERE / unit, work / unit)
        results = []
        for mode in BUILDS:
            exe = build(work, mode, "secondary", FILTER)
            results.append({name: exercise(exe, lib, work / mode / name, name, key)
                            for name, key in [("signed", SIGNED), ("pair", PAIR)]})
        assert results[0] == results[1]
        print(json.dumps(dict(scope="static DB descriptor + SCI runtime broker; no formal loading",
                              pins=pins, builds=BUILDS, formal_calls=0, per_build=results[0],
                              per_build_counts=dict(commands=16, exact_reads=12, unavailable=4,
                                                    index_open_or_access_events=0,
                                                    index_file_positive_controls=24)),
                         sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
