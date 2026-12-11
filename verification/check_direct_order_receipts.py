"""Ordinary direct row mutation receipts and independently reopened orders."""
import argparse
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

u,b,h=C.c_uint64,C.c_char_p,C.c_void_p
class Info(C.Structure):_fields_=[(v,u) for v in ('rows','segments','epoch','locked')]
class Snapshot(C.Structure):_fields_=[(v,u) for v in ('rows','columns','width','epoch')]

def driver(so,root,read=False):
    db=C.CDLL(str(so));pr=C.POINTER;at=C.byref
    def api(name,*types):
        fn=getattr(db,'sa_db_'+name);fn.argtypes=types;fn.restype=C.c_uint32;return fn
    raw,t=os.fsencode(root),b'Orders_2026';addr=(raw,len(raw),t,len(t));args=(b,u,b,u)
    if read:
        handle=h();assert api('open_read_table',*args,pr(h))(*addr,at(handle))==0 and handle.value
        try:
            meta=Snapshot();assert api('snapshot_info_handle',h,pr(Snapshot))(handle,at(meta))==0 and (meta.rows,meta.width)==(1,16)
            find=api('find_u64_handle',h,u,u,pr(u),pr(u));get=api('get_row_handle',h,u,h,u);result=[]
            for key in (301,302,303):
                hit,index=u(),u();assert find(handle,0,key,at(hit),at(index))==0 and hit.value in (0,1)
                if hit.value:
                    buf=C.create_string_buffer(16);assert get(handle,index,buf,16)==0;result.append(list(struct.unpack('<Qq',buf.raw)))
            return {'rows':result,'epoch':meta.epoch}
        finally: assert api('close_read_table',h)(handle)==0
    index=subprocess.check_output([sys.executable,str(Path(__file__).with_name('check_unique_order_ack.py')),str(so),str(root),'--role','init','--mixed'],text=True)
    epoch=json.loads(index)['epoch']; receipts=[]
    insert=api('insert_row',*args,b,u,pr(Info)); upsert=api('upsert_row_u64_key',*args,u,u,b,u,pr(u),pr(Info))
    update=api('update_row_u64_key',*args,u,u,b,u,pr(Info)); delete=api('delete_u64_key',*args,u,u,pr(Info))
    # Two unique application fields (order ID and single-use reference value).
    for op,key,value,expect_rows,flag in [('insert',301,1200,1,None),('duplicate-id',301,1300,0,None),('upsert',302,-500,2,1),
            ('duplicate-reference',303,1200,0,0),('upsert',301,1190,2,0),('update',301,1195,2,None),('delete',302,None,1,None)]:
        info=Info(17,19,23,29);count=u(31);payload=struct.pack('<Qq',key,value) if value is not None else b''
        if op in ('insert','duplicate-id'): code=insert(*addr,payload,len(payload),at(info))
        elif op in ('upsert','duplicate-reference'): code=upsert(*addr,0,key,payload,len(payload),at(count),at(info))
        elif op=='update':code=update(*addr,0,key,payload,len(payload),at(info))
        else:code=delete(*addr,0,key,at(info))
        fields=[info.rows,info.segments,info.epoch,info.locked]
        if op.startswith('duplicate'):
            assert (code,fields)==(9,[0,0,0,0]),(op,code,fields)
        else:
            epoch+=1;assert (code,info.rows,info.epoch)==(0,expect_rows,epoch),(op,code,fields,epoch)
        if flag is not None: assert count.value==flag,(op,count.value,flag)
        receipts.append({'operation':op,'status':code,'info':fields,'inserted':count.value if flag is not None else None})
    return receipts

def main():
    if not __debug__ or 'SA_DB_UNSAFE_NO_SYNC' in os.environ:raise SystemExit('normal sync and assertions required')
    p=argparse.ArgumentParser();p.add_argument('library',type=Path);p.add_argument('scratch',type=Path);p.add_argument('--read',action='store_true');a=p.parse_args()
    so=a.library.resolve(strict=True)
    if a.read: print(json.dumps(driver(so,a.scratch,True)));return
    a.scratch.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.scratch.resolve(),prefix='direct-order-receipts-') as td:
        root=Path(td);native=root/'native';native.mkdir();receipts=driver(so,native)
        contents=json.loads(subprocess.check_output([sys.executable,str(Path(__file__).resolve()),str(so),str(native),'--read'],text=True,timeout=20))
        # SQL is static, inputs are bound, and this is an independent test oracle.
        import sqlite3
        with contextlib.closing(sqlite3.connect(root/'reference.sqlite',isolation_level=None)) as ctl:
            assert ctl.execute('PRAGMA journal_mode=WAL').fetchone()[0].lower()=='wal';ctl.execute('PRAGMA synchronous=FULL');assert ctl.execute('PRAGMA synchronous').fetchone()==(2,)
            ctl.execute('CREATE TABLE orders(id INTEGER PRIMARY KEY,ref INTEGER NOT NULL UNIQUE)')
            put='INSERT INTO orders VALUES(?,?)';merge=put+' ON CONFLICT(id) DO UPDATE SET ref=excluded.ref'
            for sql,params,refused in [(put,(301,1200),False),(put,(301,1300),True),(merge,(302,-500),False),(merge,(303,1200),True),
                    (merge,(301,1190),False),('UPDATE orders SET ref=? WHERE id=?',(1195,301),False),('DELETE FROM orders WHERE id=?',(302,),False)]:
                try:ctl.execute(sql,params)
                except sqlite3.IntegrityError:assert refused
                else:assert not refused
            expected=[list(r) for r in ctl.execute('SELECT id,ref FROM orders ORDER BY id')]
        assert expected==contents['rows']==[[301,1195]]
        print(json.dumps({'native_sha256':hashlib.sha256(so.read_bytes()).hexdigest(),'native_receipts':receipts,'fresh_process':contents,'sqlite_oracle':sqlite3.sqlite_version,'hardware_power_loss_test':False},sort_keys=True))

if __name__=='__main__':main()
