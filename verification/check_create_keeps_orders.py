"""Normal cooperative creators preserve an established synthetic orders table."""
import argparse
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def create(so, root, same):
    u, buf = C.c_uint64, C.c_char_p
    class Info(C.Structure):
        _fields_ = [(v, u) for v in ('rows','segments','epoch','locked')]
    init = C.CDLL(str(so)).sa_db_init_schema
    init.argtypes = [buf,u,buf,u,buf,u,C.POINTER(Info)]; init.restype = C.c_uint32
    schema = (b'#def MAX_ROWS = 4096\n' if same else b'#def MAX_ROWS = 1024\n') + b'#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n'
    name = b'Orders_2026.sadb-schema'; directory = os.fsencode(root)
    info = Info(17,19,23,29)
    answer = init(directory,len(directory),name,len(name),schema,len(schema),C.byref(info))
    return {'status':answer,'receipt':[info.rows,info.segments,info.epoch,info.locked]}


def regular_files(root):
    return sorted((p.name,hashlib.sha256(p.read_bytes()).hexdigest()) for p in root.iterdir() if p.is_file())


def main():
    if not __debug__ or 'SA_DB_UNSAFE_NO_SYNC' in os.environ or sys.platform != 'linux':
        raise SystemExit('requires Linux, normal durability, and assertions')
    p = argparse.ArgumentParser(); p.add_argument('lib',type=Path); p.add_argument('scratch',type=Path)
    p.add_argument('--mode',choices=('same','different','race')); a = p.parse_args(); so = a.lib.resolve(strict=True)
    if a.mode:
        if a.mode == 'race': print('ready',flush=True); assert input() == 'go'
        print(json.dumps(create(so,a.scratch,a.mode!='different')),flush=True); return
    a.scratch.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.scratch.resolve(),prefix='create-orders-') as td:
        base = Path(td); main_db = base/'database'; main_db.mkdir()
        def step(root,role):
            cmd = [sys.executable,str(Path(__file__).with_name('check_unique_order_ack.py')),str(so),str(root),'--role',role]
            return json.loads(subprocess.check_output(cmd,text=True,timeout=15))
        def cmd(root,mode): return [sys.executable,str(Path(__file__).resolve()),str(so),str(root),'--mode',mode]
        assert step(main_db,'init')['epoch'] == 1; assert step(main_db,'seed')['receipt'][0] == 256
        wal = main_db/'Orders_2026.wal'; assert wal.stat().st_size > 0
        refused = {'status':11,'receipt':[0,0,0,0]}; results = {}
        for state in ('committed_wal','checkpointed'):
            previous = regular_files(main_db)
            for mode in ('same','different'):
                result = json.loads(subprocess.check_output(cmd(main_db,mode),text=True,timeout=15))
                assert result == refused and regular_files(main_db) == previous,(state,mode,result)
                results[state+':'+mode] = result
            assert step(main_db,'read') == {'rows':256,'epoch':2}; assert wal.stat().st_size == 0
        fresh = base/'new-table'; fresh.mkdir()
        with contextlib.ExitStack() as stack:
            children = [stack.enter_context(subprocess.Popen(cmd(fresh,'race'),stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)) for _ in range(2)]
            for child in children: assert child.stdout.readline().strip() == 'ready'
            for child in children: child.stdin.write('go\n'); child.stdin.flush()
            responses = [json.loads(child.communicate(timeout=15)[0]) for child in children]
            assert all(child.returncode == 0 for child in children)
            assert sorted(x['status'] for x in responses) == [0,11] and refused in responses
        # The winner provided an ordinary epoch-zero table to a separate process;
        # it can be used directly via the unmodified ABI, not just a marker.
        status = C.CDLL(str(so)).sa_db_open_read_table; u,b,h = C.c_uint64,C.c_char_p,C.c_void_p
        status.argtypes = [b,u,b,u,C.POINTER(h)]; status.restype=C.c_uint32
        handle=h(); root,name=os.fsencode(fresh),b'Orders_2026'; assert status(root,len(root),name,len(name),C.byref(handle)) == 0 and handle.value
        close=C.CDLL(str(so)).sa_db_close_read_table; close.argtypes=[h];close.restype=C.c_uint32; assert close(handle) == 0
        print(json.dumps({'native_sha256':hashlib.sha256(so.read_bytes()).hexdigest(),'normal_refusals':results,'after_fresh_reopen':{'epoch':2,'rows':256},
            'racing_creators':sorted(x['status'] for x in responses),'existing_file_names_and_content_unchanged':True,'hardware_power_loss_test':False},sort_keys=True))

if __name__ == '__main__': main()
