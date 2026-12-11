"""Normal held-reader / independent writer boundaries; SQLite is a test-only oracle."""
import argparse
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import tempfile


def amount(key):
    return key * 10 - 900


def rows(start, end):
    return [(key, amount(key)) for key in range(start, end + 1)]


def summary(pairs):
    content = b''.join(struct.pack('<Qq', key, value) for key, value in sorted(pairs))
    return {'rows': len(pairs), 'sha256': hashlib.sha256(content).hexdigest()}


class Info(C.Structure):
    _fields_ = [(name, C.c_uint64) for name in ('rows', 'segments', 'epoch', 'locked')]


class Snapshot(C.Structure):
    _fields_ = [(name, C.c_uint64) for name in ('rows', 'columns', 'width', 'epoch')]


class Native:
    def __init__(self, so, root):
        db = C.CDLL(str(so)); u, b, h = C.c_uint64, C.c_char_p, C.c_void_p
        ptr = C.POINTER
        def api(name, *types):
            fn = getattr(db, 'sa_db_' + name); fn.argtypes = types; fn.restype = C.c_uint32
            return fn
        directory, table = os.fsencode(root), b'Orders_2026'
        self.addr = (directory, len(directory), table, len(table))
        self.open = api('open_read_table', b, u, b, u, ptr(h)); self.close = api('close_read_table', h)
        self.meta = api('snapshot_info_handle', h, ptr(Snapshot)); self.get = api('get_row_handle', h, u, h, u)
        self.find = api('find_u64_handle', h, u, u, ptr(u), ptr(u))
        self.begin = api('tx_begin', b, u, b, u, ptr(h)); self.put = api('tx_insert_row', h, b, u, ptr(Info))
        self.commit = api('tx_commit', h, ptr(Info))

    @contextlib.contextmanager
    def reader(self):
        handle = C.c_void_p(); assert self.open(*self.addr, C.byref(handle)) == 0 and handle.value
        try: yield handle
        finally: assert self.close(handle) == 0

    def result(self, handle):
        m = Snapshot(); assert self.meta(handle, C.byref(m)) == 0 and (m.width, m.columns) == (16, 2)
        assert m.rows in (256, 512)
        pairs = []
        for key in range(1, 513):
            hit, index = C.c_uint64(), C.c_uint64()
            assert self.find(handle, 0, key, C.byref(hit), C.byref(index)) == 0
            assert hit.value in (0, 1)
            if hit.value:
                assert index.value < m.rows
                buf = C.create_string_buffer(16); assert self.get(handle, index.value, buf, 16) == 0
                pair = struct.unpack('<Qq', buf.raw); assert pair == (key, amount(key)); pairs.append(pair)
        assert len(pairs) == m.rows
        return summary(pairs)

    def stage(self):
        self.tx = C.c_void_p(); self.info = Info()
        assert self.begin(*self.addr, C.byref(self.tx)) == 0 and self.tx.value
        for key, value in reversed(rows(257, 512)):
            row = struct.pack('<Qq', key, value); assert self.put(self.tx, row, len(row), C.byref(self.info)) == 0

    def finish(self):
        assert self.commit(self.tx, C.byref(self.info)) == 0
        assert (self.info.rows, self.info.epoch) == (512, 3)


class Oracle:
    def __init__(self, root):
        import sqlite3
        self.db = sqlite3.connect(root / 'reference.sqlite', isolation_level=None)
        self.db.execute('PRAGMA synchronous=FULL'); assert self.db.execute('PRAGMA synchronous').fetchone() == (2,)
        assert self.db.execute('PRAGMA journal_mode').fetchone()[0].lower() == 'wal'

    @contextlib.contextmanager
    def reader(self):
        self.db.execute('BEGIN')
        try: yield self.db
        finally: self.db.execute('ROLLBACK')

    def result(self, handle):
        pairs = list(handle.execute('SELECT id,cents FROM orders ORDER BY id')); assert pairs in (rows(1, 256), rows(1, 512))
        return summary(pairs)

    def stage(self):
        self.db.execute('BEGIN IMMEDIATE')
        self.db.executemany('INSERT INTO orders VALUES(?,?)', reversed(rows(257, 512)))

    def finish(self): self.db.execute('COMMIT')


def reply(value): print(json.dumps(value, sort_keys=True), flush=True)


def worker(engine, role, root, so):
    driver = Native(so, root) if engine == 'native' else Oracle(root)
    if role == 'writer':
        driver.stage(); reply('staged'); assert input() == 'commit'; driver.finish(); reply('committed')
    elif role == 'reader':
        with driver.reader() as h:
            reply(driver.result(h))
            for boundary in ('staged', 'acknowledged'):
                assert input() == boundary; reply(driver.result(h))
            assert input() == 'release'
        with driver.reader() as h: reply(driver.result(h))
    else:
        with driver.reader() as h: reply(driver.result(h))


def exercise(engine, root, so, new_reader_first):
    root.mkdir()
    if engine == 'native':
        for phase in ('init', 'seed'):
            cmd = [sys.executable, str(Path(__file__).with_name('check_unique_order_ack.py')), str(so), str(root), '--role', phase]
            subprocess.run(cmd, stdout=subprocess.PIPE, check=True, timeout=30)
    else:
        import sqlite3
        with contextlib.closing(sqlite3.connect(root / 'reference.sqlite', isolation_level=None)) as db:
            assert db.execute('PRAGMA journal_mode=WAL').fetchone()[0].lower() == 'wal'
            db.execute('PRAGMA synchronous=FULL'); db.execute('CREATE TABLE orders(id INTEGER PRIMARY KEY,cents INTEGER NOT NULL)')
            db.execute('BEGIN IMMEDIATE'); db.executemany('INSERT INTO orders VALUES(?,?)', reversed(rows(1, 256))); db.execute('COMMIT')
    def command(role): return [sys.executable, str(Path(__file__).resolve()), str(so), str(root), '--engine', engine, '--role', role]
    def read(p):
        if not select.select([p.stdout], [], [], 20)[0]: raise TimeoutError('normal order workflow did not return its next boundary')
        return json.loads(p.stdout.readline())
    def send(p, message): p.stdin.write(message + '\n'); p.stdin.flush()
    with contextlib.ExitStack() as stack:
        def launch(role):
            p = subprocess.Popen(command(role), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            def close():
                if p.poll() is None:
                    p.stdin.close();
                    try: p.wait(timeout=3)
                    except subprocess.TimeoutExpired: p.terminate(); p.wait(timeout=5)
                p.stdout.close()
                if not p.stdin.closed: p.stdin.close()
            stack.callback(close); return p
        old, new = summary(rows(1, 256)), summary(rows(1, 512)); evidence = {}
        held = launch('reader'); evidence['held_initial'] = read(held); assert evidence['held_initial'] == old
        writer = launch('writer'); assert read(writer) == 'staged'
        send(held, 'staged'); evidence['held_while_writer_staged'] = read(held); assert evidence['held_while_writer_staged'] == old
        send(writer, 'commit'); assert read(writer) == 'committed'; assert writer.wait(timeout=10) == 0
        send(held, 'acknowledged'); evidence['held_after_writer_ack'] = read(held); assert evidence['held_after_writer_ack'] == old
        def observer_checks():
            observer = launch('observe'); evidence['fresh_after_writer_ack'] = read(observer); assert observer.wait(timeout=10) == 0
            assert evidence['fresh_after_writer_ack'] == new
        def held_reopens():
            send(held, 'release'); evidence['same_reader_process_reopened'] = read(held); assert held.wait(timeout=10) == 0
            assert evidence['same_reader_process_reopened'] == new
        # Either reader may perform the first post-commit checkpoint. Each
        # ordering uses an independently initialized private database.
        for action in ((observer_checks, held_reopens) if new_reader_first else (held_reopens, observer_checks)):
            action()
        return evidence


def main():
    if not __debug__ or 'SA_DB_UNSAFE_NO_SYNC' in os.environ: raise SystemExit('normal synchronization and assertions required')
    p = argparse.ArgumentParser(); p.add_argument('library', type=Path); p.add_argument('work', type=Path)
    p.add_argument('--engine', choices=['native', 'sqlite']); p.add_argument('--role', choices=['reader','writer','observe']); a = p.parse_args()
    so = a.library.resolve(strict=True)
    if a.role: return worker(a.engine, a.role, a.work, so)
    a.work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.work.resolve(), prefix='owned-order-snapshots-') as td:
        result = {}
        for mode, new_first in (('new_reader_first', True), ('reopen_reader_first', False)):
            own = exercise('native', Path(td) / (mode + '-native'), so, new_first)
            ref = exercise('sqlite', Path(td) / (mode + '-sqlite'), so, new_first)
            assert own == ref; result[mode] = own
        import sqlite3
        reply({'owned_order_snapshots': result, 'sqlite_oracle': sqlite3.sqlite_version, 'native_sha256': hashlib.sha256(so.read_bytes()).hexdigest(),
               'fresh_writer_and_observer_processes': True, 'hardware_power_loss_test': False})

if __name__ == '__main__': main()
