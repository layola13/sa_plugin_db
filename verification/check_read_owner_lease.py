"""Retention-only owner's lifetime on the real DB library. Never log lease secrets."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from check_cross_process_order_snapshots import Native,Snapshot
from check_current_native_overlay import objects
from check_managed_successor_order import run
from check_retained_statement_abi import common,run_current
from check_shipped_statement_abi import check_managed,sha,sqlite_dsos

class Lease(C.Structure):
    _fields_=[("generation",C.c_uint64),("proof",C.c_ubyte*16)]
ZERO=bytes(24)
def checks(host,home,root):
    assert C.sizeof(Lease)==24 and Lease.proof.offset==8
    so=home/"installed/db/current/libdb.so";assert not sqlite_dsos()
    assert check_managed(host,home,root,common)==common
    a=Native(so,root);db=C.CDLL(str(so));p=C.c_void_p
    acquire=db.sa_db_read_owner_lease_acquire;release=db.sa_db_read_owner_lease_release
    for func in (acquire,release):func.argtypes=[p,C.POINTER(Lease)];func.restype=C.c_uint32
    def opened():
        h=p();assert a.open(*a.addr,C.byref(h))==0 and h.value;return h
    def held_shape(h):
        row=Snapshot();assert a.meta(h,C.byref(row))==0;return [row.rows,row.epoch]
    def hold(h):
        token=Lease();assert acquire(h,C.byref(token))==0 and token.generation!=0;return token
    def done(h,t):
        assert release(h,C.byref(t))==0 and bytes(t)==ZERO
    first,sibling=opened(),opened()
    assert first.value!=sibling.value and held_shape(first)==[3,3]
    before=objects(root)
    absent=Lease.from_buffer_copy(b"1"*24);assert acquire(None,C.byref(absent))==1 and bytes(absent)==ZERO
    one,two,other=hold(first),hold(first),hold(sibling)
    assert len({t.generation for t in (one,two,other)})==3
    saved=bytes(one)
    assert release(sibling,C.byref(one))==1 and bytes(one)==saved
    assert a.close(first)==4 and a.close(sibling)==4 and objects(root)==before
    # A lease does not turn this view into the current state or confer writes.
    assert "publication: confirmed" in run(host,home,root,[(62941,-440)])
    current=run_current(host,home,root,62941)
    assert current["rows"]==[[62941,-440]] and current["epoch"]==4 and current["view"]=="current-locked"
    assert held_shape(first)==held_shape(sibling)==[3,3]
    later=objects(root);already_released=Lease.from_buffer_copy(bytes(one))
    done(first,one);assert release(first,C.byref(already_released))==1 and a.close(first)==4
    done(first,two);assert a.close(first)==0
    # Owner already closed; do not call ordinary database operations through
    # the old owner. Check only that its saved copy cannot consume a second lease.
    assert release(sibling,C.byref(already_released))==1 and a.close(sibling)==4
    done(sibling,other)
    # Ordinary capacity boundary: no extra reference can survive refused entry.
    all_tokens=[hold(sibling) for _ in range(256)]
    extra=Lease.from_buffer_copy(b"1"*24)
    assert acquire(sibling,C.byref(extra))==5 and bytes(extra)==ZERO
    assert len({t.generation for t in all_tokens})==256 and a.close(sibling)==4
    for t in all_tokens:done(sibling,t)
    # Two real consumers can each keep the same owner alive across calls.
    gate=threading.Barrier(3,timeout=10);finish=threading.Barrier(3,timeout=10);results=[]
    def consumer():
        token=hold(sibling);gate.wait();finish.wait();done(sibling,token);results.append(True)
    workers=[threading.Thread(target=consumer) for _ in range(2)]
    for t in workers:t.start()
    gate.wait();assert a.close(sibling)==4 and held_shape(sibling)==[3,3];finish.wait()
    for t in workers:t.join(timeout=10);assert not t.is_alive()
    assert len(results)==2 and a.close(sibling)==0
    assert objects(root)==later and not sqlite_dsos()
    return {"held_rows_epoch":[3,3],"fresh_independent_order":[62941,-440],"fresh_epoch":4,
            "two_overlapping_consumers":len(results),"capacity":256,"full_admission_output_cleared":True,
            "null_owner_output_cleared":True,"wrong_exact_owner_preserved_lease":True,
            "release_clears_consumed_token":True,"copy_cannot_double_release":True,
            "original_close_denied_until_last_release":True,"lease_operations_changed_no_project_files":True,
            "native_sqlite_mapped":False}
def main():
    args=argparse.ArgumentParser()
    for n in ("host","home","work"):args.add_argument(n,type=Path)
    args.add_argument("--sa-caller",type=Path);a=args.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("ordinary Linux durable test required")
    h,home,work=[getattr(a,k).resolve(strict=True) for k in ("host","home","work")]
    with tempfile.TemporaryDirectory(dir=work,prefix="owned-read-lease-") as w:result=checks(h,home,Path(w))
    sa=None
    if a.sa_caller:
        app=a.sa_caller.resolve(strict=True)
        with tempfile.TemporaryDirectory(dir=work,prefix="owned-sa-lease-") as w:
            proc=subprocess.run([str(app)],cwd=w,capture_output=True,text=True,timeout=20)
            assert (proc.returncode,proc.stdout,proc.stderr)==(0,"",""),proc
            sa={"sha256":sha(app),"exit":0,"process":"independent compiled SA facade"}
    print(json.dumps(dict(result,host_sha256=sha(h),installed_db_sha256=sha(home/"installed/db/current/libdb.so"),sa_caller=sa,
                          node_migrated=False,lease_proof_logged=False),sort_keys=True))
if __name__=="__main__":main()
