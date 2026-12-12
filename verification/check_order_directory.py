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

from check_order_store_requests import BOOKS, SPACE, args_for, digest, encode, exercise, ledger, snapshot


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


class Ledger:
    """One trusted owner per disposable root. Never inferred from a selected file."""

    def __init__(self):
        self.root_id = self.seed = None
        self.confirmed = {}

    def bind(self, root, expected):
        if self.root_id is None:
            # The driver supplies its original, independent generation-one
            # oracle before any publish. It is history, not our confirmation.
            assert expected["generation"] == 1
            self.root_id, self.seed = identity(root), expected
        assert self.root_id == identity(root)

    def pending(self, expected):
        assert self.seed["database_sha"] == expected["database_sha"]
        assert expected["generation"] == len(self.confirmed) + 2 <= 3
        number = expected["request"]["number"]
        assert number != self.seed["request"]["number"] and number not in self.confirmed
        return [self.seed, *self.confirmed.values(), expected]

    def remember(self, expected):
        self.pending(expected)
        self.confirmed[expected["request"]["number"]] = expected

    def classify(self, writer, root, expected, *, before_reply=None):
        def token(record):
            return dict(request=record["request"]["number"], generation=record["generation"],
                        receipt=digest(encode(record)).hex())

        probe = event(writer, "receipt", root)
        # While the writer is waiting. After the last approved response it
        # may legitimately start staging before the test regains control.
        if before_reply is not None:
            path, prior = before_reply
            assert snapshot(path) == prior
        # The decision depends only on the submitted proof and this owner's
        # own records. No records travel to the native process. The optional
        # business oracle below checks the probe, never supplies the answer.
        prior = self.confirmed.get(probe["request"])
        if probe == token(self.seed):
            advance(writer, b"h")
        elif prior is not None and probe == token(prior):
            advance(writer, b"c")
        else:
            advance(writer, b"u")
        if expected is not None:
            assert probe == token(expected)


def confirmed(stack, writer, root, path, before, receipt, owner, observe):
    generation = receipt["generation"]
    assert generation in (2, 3)
    expected_records = owner.pending(receipt)
    for record in expected_records[:-1]:
        owner.classify(writer, root, record, before_reply=(path, before))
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
    assert json.loads(history)["records"] == expected_records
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
    # The same writer still holds its lock and cannot respond until
    # all optional normal read/submit observations have finished.
    observe("visible", expected_records)
    assert snapshot(path) == selected
    os.fsync(root)
    observe("synced", expected_records)
    assert snapshot(path) == selected
    owner.remember(receipt)
    observe("recorded", expected_records)
    assert snapshot(path) == selected
    advance(writer, b"d")
    # An existing selected record and a completed sync barrier are not
    # enough. Compare what the independent native reopen actually found.
    owner.classify(writer, root, receipt)
    return selected, dict(generation=generation, synced_closed_files=files,
                          directory_sync_order=[*objects, "root_after_rename"],
                          selector_sha256=checksum, original_receipt_sha256=digest(encode(receipt)).hex())


def submitter(owner, events, observe=None, *, receive=None):
    def checkpoint(phase, history):
        if observe:
            observe(phase, history, submit)

    def submit(binary, cwd, data, status, expected=None, *, query=False, blocked_by=()):
        path = cwd / "owned-order-publisher.v1"
        before = snapshot(path)
        with ExitStack() as held:
            root = hold(held, path)
            assert read(root, "test-only.fixture") == b"private signed order test only\n"
            owner.bind(root, expected)
            if query:
                env = {"SA_DB_TEST_INPUT_MODE": "store-receipt", "SA_DB_TEST_ORDER_QUERY": str(data)}
            else:
                env = {"SA_DB_TEST_INPUT_MODE": "store-confirmed", "SA_DB_TEST_ORDER_CALL": encode(data).decode()}
            with subprocess.Popen([binary], cwd=cwd, env=env, close_fds=True, bufsize=0,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as writer:
                assert event(writer, "attached", root) == {}
                assert snapshot(path) == before
                advance(writer, b"a")
                state = before
                if status == "published":
                    state, report = confirmed(held, writer, root, path, before, expected, owner, checkpoint)
                    events.append(report)
                elif blocked_by:
                    assert not query and status == "unconfirmed" and expected is None
                    for record in blocked_by:
                        owner.classify(writer, root, record, before_reply=(path, before))
                elif status in ("historical", "confirmed", "original", "unconfirmed"):
                    owner.classify(writer, root, expected)
                # Optional client process reads only the real initial publication reply.
                captured = receive(writer.stdout) if receive is not None and status == "published" else b""
                output, errors = writer.communicate()
                assert writer.returncode == 0 and b"All 1 tests passed." in errors, errors
            assert snapshot(path) == state
            assert os.path.samestat(path.stat(), os.fstat(root))
        line, *rest = (captured + output).splitlines()
        label, _, reply = line.partition(b" ")
        wanted = None if status == "unconfirmed" else expected
        assert label.decode() == status and (json.loads(reply) if reply else None) == wanted
        return [json.loads(raw) for raw in rest]

    return submit


def trial(exe, area, book, *, observe=None, owner=None, rows_for=ledger, receive=None):
    events = []
    if owner is None:
        owner = Ledger()
    submit = submitter(owner, events, observe, receive=receive)
    book_report = exercise(exe, area, book, submit=submit, preseed_status="historical",
                           retry_status="original", rows_for=rows_for)
    assert len(owner.confirmed) == 2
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
