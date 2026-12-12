"""Ordinary directory syncs by the existing synthetic-fixture owner only.

The owner already opens and examines the whole disposable book. No directory
FD, name, scanning capability or new policy is supplied to the Zig writer.
The two anonymous pipes are trusted test sequencing, not product authority.
"""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import select
import stat
import subprocess
import tempfile

from check_order_store_requests import BOOKS, SPACE, args_for, digest, encode, exercise, snapshot


def identity(fd):
    st = os.fstat(fd)
    assert stat.S_ISDIR(st.st_mode) and not os.get_inheritable(fd)
    return dict(major=os.major(st.st_dev), minor=os.minor(st.st_dev), inode=st.st_ino)


def hold(stack, name, parent=None):
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent)
    stack.callback(os.close, fd)
    st = os.stat(name, dir_fd=parent, follow_symlinks=False)
    assert os.path.samestat(st, os.fstat(fd))
    return fd


def read(parent, name):
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent), "rb") as f:
        assert stat.S_ISREG(os.fstat(f.fileno()).st_mode)
        result = f.read(8193)
    assert len(result) <= 8192
    return result


def event(writer, phase, root):
    raw = writer.stdout.readline(2048)
    assert raw.endswith(b"\n"), (phase, raw)
    data = json.loads(raw)
    assert data.pop("phase") == phase and data.pop("root") == identity(root)
    return data


def advance(writer, code):
    # No success response has been emitted while the native writer waits.
    assert not select.select([writer.stdout], [], [], 0)[0]
    assert writer.stdin.write(code) == 1


def confirmed(stack, writer, root, path, before, receipt):
    generation = receipt["generation"]
    assert generation in (2, 3)
    # These names are chosen by the owner from the expected generation,
    # never taken from an external path or a native process message.
    slot = "next" if generation == 2 else "third"
    record = event(writer, "staged", root)
    slots = hold(stack, slot, root)
    space = hold(stack, SPACE, slots)
    objects = {k: hold(stack, k, space) for k in ("seed", "first", "second")[:generation]}
    objects.update(space=space, slot=slots, root=root)
    if generation == 2:
        assert record.pop("second") is None
    assert len({os.fstat(fd).st_ino for fd in objects.values()}) == len(objects)
    for name, fd in objects.items():
        if name != "root":
            assert record.pop(name) == identity(fd)
    pending = read(root, "pending.fixture")
    selector = json.loads(pending)
    history = read(space, "history.fixture")
    assert selector["slot"] == slot and selector["selected_sha"] == receipt["selected_sha"]
    assert selector["history_sha"] == list(digest(history))
    assert json.loads(history)["records"][-1] == receipt
    checksum = digest(pending).hex()
    files = 12 * generation + 14
    assert record == dict(files=files, selector=checksum)
    staged = snapshot(path)
    assert staged["selected.fixture"] == before["selected.fixture"]
    assert sum(key.startswith(slot + "/") and value[-1] is not None
               for key, value in staged.items()) + 1 == files
    # Leaves have already been synced and closed. Keep each verified FD
    # open, including the original root, through the publication receipt.
    for fd in objects.values():
        os.fsync(fd)
    assert snapshot(path) == staged
    advance(writer, b"s")
    assert event(writer, "selected", root) == dict(selector=checksum)
    selected = snapshot(path)
    assert "pending.fixture" not in selected
    assert selected["selected.fixture"][:2] == staged["pending.fixture"][:2]
    assert read(root, "selected.fixture") == pending
    assert all(selected[k] == v for k, v in staged.items()
               if k not in (".", "selected.fixture", "pending.fixture"))
    os.fsync(root)
    assert snapshot(path) == selected
    advance(writer, b"d")
    return selected, dict(generation=generation, synced_closed_files=files,
                          directory_sync_order=[*objects, "root_after_rename"],
                          selector_sha256=checksum, original_receipt_sha256=digest(encode(receipt)).hex())


def trial(exe, area, book):
    events = []

    def submit(binary, cwd, data, status, expected=None):
        path = cwd / "owned-order-publisher.v1"
        before = snapshot(path)
        with ExitStack() as held:
            root = hold(held, path)
            assert read(root, "test-only.fixture") == b"private signed order test only\n"
            env = {"SA_DB_TEST_INPUT_MODE": "store-confirmed", "SA_DB_TEST_ORDER_CALL": encode(data).decode()}
            with subprocess.Popen([binary], cwd=cwd, env=env, close_fds=True, bufsize=0,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as writer:
                assert event(writer, "attached", root) == {}
                assert snapshot(path) == before
                advance(writer, b"a")
                state = before
                if status == "published":
                    state, report = confirmed(held, writer, root, path, before, expected)
                    events.append(report)
                output, errors = writer.communicate()
                assert writer.returncode == 0 and b"All 1 tests passed." in errors, errors
            assert snapshot(path) == state
            assert os.path.samestat(path.stat(), os.fstat(root))
        line, *rest = output.splitlines()
        label, _, reply = line.partition(b" ")
        assert label.decode() == status and (json.loads(reply) if reply else None) == expected
        return [json.loads(raw) for raw in rest]

    book_report = exercise(exe, area, book, submit=submit)
    assert [row["generation"] for row in events] == [2, 3]
    assert [row["original_receipt_sha256"] for row in events] == book_report["receipt_sha256"][1:]
    return dict(book=book, stages=events), book_report


def main():
    if not __debug__:
        raise SystemExit("requires ordinary assertions")
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(prefix="owned-directory-order-", dir=work) as folder:
        results = [trial(exe, Path(folder) / name, name) for name in BOOKS]
    reference = Path(__file__).parent / "evidence" / "order-store-requests.json"
    raw = reference.read_bytes()
    assert digest(raw).hex() == "f3ba037594766418a19f784ebb7aec780e9301c2d13377081a0334f24c104980"
    assert [x[1] for x in results] == json.loads(raw)["books"]
    print(json.dumps(dict(books=[x[0] for x in results], ordinary_reference_sha256=digest(raw).hex(),
                          writer_directory_handles="path-only", sync_owner="trusted synthetic fixture only",
                          product_receipt=False, interruption_or_power_test=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
