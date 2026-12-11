"""Four ordinary independent read handles opened by a fresh, shared process."""
import argparse
import concurrent.futures
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import threading

p=argparse.ArgumentParser();p.add_argument('library',type=Path);p.add_argument('scratch',type=Path);a=p.parse_args()
if not __debug__ or 'SA_DB_UNSAFE_NO_SYNC' in os.environ:raise SystemExit('normal durability required')
lib=a.library.resolve(strict=True);a.scratch.mkdir(parents=True,exist_ok=True)
with tempfile.TemporaryDirectory(dir=a.scratch.resolve(),prefix='first-readers-') as td:
    # Separate initialization process leaves this process's handle registry cold.
    for phase in ('init','seed','read'):
        run=[sys.executable,str(Path(__file__).with_name('check_unique_order_ack.py')),str(lib),td,'--role',phase]
        subprocess.run(run,check=True,stdout=subprocess.PIPE,timeout=20)
    dynamic=C.CDLL(str(lib));u,b,h=C.c_uint64,C.c_char_p,C.c_void_p;pr=C.POINTER;at=C.byref
    class Snap(C.Structure):_fields_=[(n,u) for n in ('rows','columns','width','epoch')]
    def api(name,*types):
        f=getattr(dynamic,'sa_db_'+name);f.argtypes=types;f.restype=C.c_uint32;return f
    op=api('open_read_table',b,u,b,u,pr(h));close=api('close_read_table',h);meta=api('snapshot_info_handle',h,pr(Snap))
    find=api('find_u64_handle',h,u,u,pr(u),pr(u));get=api('get_row_handle',h,u,h,u)
    first=threading.Barrier(4,timeout=15);held=threading.Barrier(4,timeout=15)
    def reader(i):
        path,table=os.fsencode(td),b'Orders_2026';handle=h();first.wait()
        assert op(path,len(path),table,len(table),at(handle))==0 and handle.value
        try:
            held.wait();s=Snap();assert meta(handle,at(s))==0 and (s.rows,s.columns,s.width,s.epoch)==(256,2,16,2)
            digest=hashlib.sha256()
            for key in range(1,257):
                hit,idx=u(),u();assert find(handle,0,key,at(hit),at(idx))==0 and hit.value==1 and idx.value<s.rows
                value=C.create_string_buffer(16);assert get(handle,idx,value,16)==0
                assert struct.unpack('<Qq',value.raw)==(key,key*10-900);digest.update(value.raw)
            return s.rows,s.epoch,digest.hexdigest()
        finally: assert close(handle)==0
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:result=list(pool.map(reader,range(4)))
    expect=hashlib.sha256(b''.join(struct.pack('<Qq',k,k*10-900) for k in range(1,257))).hexdigest()
    assert result==[(256,2,expect)]*4
    print(json.dumps({'native_sha256':hashlib.sha256(lib.read_bytes()).hexdigest(),'first_readers':4,'independent_handles_closed':4,'verified_id_and_amount_rows':1024,'epoch':2,'logical_rows_sha256':expect,'race_detector_used':False},sort_keys=True))
