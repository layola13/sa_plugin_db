"""Normal durable orders. Node reference != native product. No production/migration."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from check_shipped_statement_abi import Node,check_managed,sha,sqlite_dsos
from check_cross_process_order_snapshots import Native,Info,Snapshot
from check_retained_statement_abi import common,run_current
P,N,U,I=C.c_void_p,C.c_uint64,C.c_uint32,C.c_int64
ref=C.byref
query="INSERT INTO Orders_2026(CENTS,ID) VALUES(?1,?2)"
work_ids=(62401,62402,62403,62501,62502,62503)
def native_test(so,host,home,root):
    assert not sqlite_dsos();assert check_managed(host,home,root,common)==common
    abi=Native(so,root);d=C.CDLL(str(so));stage=d.sa_db_tx_stage_bound_i64
    stage.argtypes=[P,P,N,C.POINTER(I),N,C.POINTER(N)];stage.restype=U
    rollback=d.sa_db_tx_rollback;rollback.argtypes=[P];rollback.restype=U
    def begin():
        h=P();assert abi.begin(*abi.addr,ref(h))==0 and h.value;return h
    def put(h,qty,key,count=None,text=query):
        b=text.encode();v=(I*2)(qty,key);n=N(987);rc=stage(h,b,len(b),v,2,ref(n))
        if count is None:assert rc==2 and n.value==0,(rc,n.value)
        else:assert rc==0 and n.value==count,(rc,n.value,count)
    def readall():
        data=[]
        for k in work_ids:
            p=run_current(host,home,root,k)
            assert p["view"]=="current-locked" and p["columns"]==["ID","CENTS"];data+=p["rows"]
        return sorted(data)
    def shape(h):
        m=Snapshot();assert abi.meta(h,ref(m))==0
        return [m.rows,m.epoch]
    first=sorted([[r["ID"],r["CENTS"]] for r in common])
    with abi.reader() as held:
        assert shape(held)==[3,3]
        # Bad range/table are checked before touching this live transaction.
        t=begin();put(t,-810,62501,4);put(t,44,-1)
        put(t,44,62502,text="INSERT INTO OtherOrders(CENTS,ID) VALUES(?1,?2)")
        put(t,825,62502,5)
        assert shape(held)==[3,3] and rollback(t)==0
        assert readall()==first
        t=begin();put(t,-810,62501,4);put(t,825,62502,5)
        receipt=Info();assert abi.commit(t,ref(receipt))==0
        assert [receipt.rows,receipt.epoch]==[5,4] and shape(held)==[3,3]
        confirmed=sorted(first+[[62501,-810],[62502,825]])
        assert readall()==confirmed
        # This path follows native commit-time UNIQUE enforcement. An earlier
        # provisional success is NOT a business receipt. No sibling is published.
        t=begin();put(t,-330,62503,6);put(t,100,62501,7)
        receipt=Info(9,9,9,9);assert abi.commit(t,ref(receipt))==9
        assert bytes(receipt)==bytes(C.sizeof(receipt)) and readall()==confirmed
    with abi.reader() as reopened:assert shape(reopened)==[5,4]
    assert not sqlite_dsos()
    return {"initial":first,"after_rollback":first,"final":confirmed,"held_rows_epoch":[3,3],"current_rows_epoch":[5,4],
            "native_duplicate_observed":"COMMIT returned constraint, zero receipt; no siblings published",
            "two_binding_refusals_preserved_transaction":True,"sqlite_mapped_in_native_process":False}
def reference(lib,root):
    n=Node(lib);version=n.version();p=root/"reference.db"
    with n.db(p) as d:
        n.exec(d,"PRAGMA journal_mode=WAL");n.exec(d,"PRAGMA synchronous=FULL")
        n.exec(d,"CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
        def allrows():
            with n.statement(d,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as q:return [[r["ID"],r["CENTS"]] for r in n.all(q)]
        def put(q,v,k,success=True):
            n.ok("reset",q);n.ok("bind_int",q,1,v);n.ok("bind_int",q,2,k)
            if success:n.done(q)
            else:assert n.step(q)[0]=="error"
        with n.statement(d,query) as q:
            for r in common:put(q,r["CENTS"],r["ID"])
            first=allrows();n.exec(d,"BEGIN");put(q,-810,62501);put(q,825,62502);n.exec(d,"ROLLBACK");rolled=allrows()
            n.exec(d,"BEGIN");put(q,-810,62501);put(q,825,62502);n.exec(d,"COMMIT")
            n.exec(d,"BEGIN");put(q,-330,62503);put(q,100,62501,False);n.exec(d,"ROLLBACK")
    with n.db(p) as d:
        with n.statement(d,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as q:final=[[r["ID"],r["CENTS"]] for r in n.all(q)]
    return {"initial":first,"after_rollback":rolled,"final":final,"sqlite":version,
            "node_duplicate_observed":"error at step; application explicitly rolls back group"}
def main():
    a=argparse.ArgumentParser()
    for k in ("host","home","node","workspace"):a.add_argument(k,type=Path)
    a.add_argument("--role",choices=("native","node"));a=a.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("normal Linux sync and checks required")
    h,home,node,w=[getattr(a,k).resolve(strict=True) for k in ("host","home","node","workspace")]
    so=home/"installed/db/current/libdb.so"
    if a.role:
        t=reference(node,w) if a.role=="node" else native_test(so,h,home,w)
        print(json.dumps(t,sort_keys=True));return
    with tempfile.TemporaryDirectory(dir=w,prefix="owned-native-transaction-") as root:
        vals={}
        for role in ("native","node"):
            sub=Path(root)/role;sub.mkdir()
            ans=subprocess.check_output([sys.executable,__file__,str(h),str(home),str(node),str(sub),"--role",role],text=True,timeout=60)
            vals[role]=json.loads(ans)
    for k in ("initial","after_rollback","final"):assert vals["native"][k]==vals["node"][k]
    print(json.dumps({"libdb_sha256":sha(so),"host_sha256":sha(h),"node_sha256":sha(node),"single_table_only":True,
                      "hardware_power_loss_test":False,"real_internal_staging_failure_tested":False,**vals},sort_keys=True))
if __name__=="__main__":main()
