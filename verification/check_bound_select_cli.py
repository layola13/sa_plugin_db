"""Object-authorized bound SELECT through the installed CLI; SQLite is a test oracle only."""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import struct
import subprocess
import sys
import tempfile

if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
    raise SystemExit("normal durability and enabled comparisons required")
p=argparse.ArgumentParser()
for label in ("sa","plugins","libdb","work"): p.add_argument(label,type=Path)
a=p.parse_args(); sa,home,lib,work=(v.resolve(strict=True) for v in (a.sa,a.plugins,a.libdb,a.work))
def sha(f):
    with f.open("rb") as stream: return hashlib.file_digest(stream,"sha256").hexdigest()
assert sha(home/"installed/db/current/libdb.so")==sha(lib)
env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
cases=[]
with tempfile.TemporaryDirectory(dir=work,prefix="bound-sql-orders-") as wd:
    root=Path(wd); name="Orders_2026"
    def ordinary(role,order=62401,cents=495):
        return json.loads(subprocess.check_output([sys.executable,str(Path(__file__).with_name("check_order_reconciliation.py")),
            str(lib),str(root),"--role",role,"--order",str(order),"--cents",str(cents)],text=True,timeout=20))
    def ctl():
        m=json.loads((root/(name+".manifest")).read_bytes()); meta=json.loads((root/m["meta_path"]).read_bytes())
        assert m["epoch"]==meta["epoch"]
        return m,meta
    def objects():
        return {q.name:sha(q) for q in root.iterdir() if q.is_file()}
    def query(label,statement,bound,permitted,reference=None,err=None):
        before=objects()
        arg="--bind-null" if bound is None else "--bind-i64="+str(bound)
        command=[str(sa),"db","select",name,"--checkpointed",statement,arg,*["--allow-read=$PROJECT/"+q for q in dict.fromkeys(permitted)]]
        answer=subprocess.run(command,cwd=root,env=env,capture_output=True,text=True,timeout=20)
        assert objects()==before,(label,"query changed project")
        if err:
            assert answer.returncode==1 and answer.stdout=="" and err in answer.stderr.lower(),(label,answer)
        else:
            assert answer.returncode==0 and answer.stderr=="",(label,answer)
            actual=json.loads(answer.stdout); m,_=ctl(); c=reference.execute(statement,(bound,))
            assert set(actual)=={"view","wal_tip","epoch","columns","rows"}
            assert (actual["view"],actual["wal_tip"],actual["epoch"])==("checkpointed-manifest","not-read",m["epoch"])
            assert actual["columns"]==[col[0] for col in c.description],(label,actual,c.description)
            # No ORDER BY is part of this frontier; check multiplicities, not an implicit ordering.
            assert sorted(map(tuple,actual["rows"]))==sorted(c.fetchall()),(label,actual)
        cases.append(label)
    db=sqlite3.connect(":memory:"); db.execute("CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
    def base_phase(phase):
        return json.loads(subprocess.check_output([sys.executable,str(Path(__file__).with_name("check_unique_order_ack.py")),
                         str(lib),str(root),"--role",phase],text=True,timeout=20))
    assert base_phase("init")["epoch"]==1
    q="SELECT cents,ID FROM Orders_2026 WHERE CENTS=?"; one="SELECT ID FROM orders_2026 WHERE id = ?1;"
    m,meta=ctl(); heads=[name+".manifest",m["meta_path"]]
    query("empty authorized view",q,42,heads,db)
    assert base_phase("seed")["receipt"][0]==256 and base_phase("read")["rows"]==256
    db.executemany("INSERT INTO Orders_2026 VALUES (?,?)",[(i,i*10-900) for i in range(1,257)])
    seed=[(1001,-12),(1002,42),(1003,-12),(1004,0),(1005,2**63-1),(1006,-2**63)]
    for identity,amount in seed:
        ordinary("submit",identity,amount); db.execute("INSERT INTO Orders_2026 VALUES (?,?)",(identity,amount))
    m,meta=ctl();heads=[name+".manifest",m["meta_path"]]
    ids=[s["files"][0]["path"] for s in meta["segments"]];amounts=[s["files"][1]["path"] for s in meta["segments"]]
    assert 256+len(seed)==meta["row_count"] and len(meta["segments"])>=2
    full=heads+ids+amounts
    query("duplicate values, two projections",q,-12,full,db)
    query("highest signed integer",q,2**63-1,full,db)
    query("lowest signed integer",q,-2**63,full,db)
    query("NULL equality is no match",q,None,full,db)
    query("no matching amount",q,9,full,db)
    query("case insensitive physical names, only id granted",one,1003,heads+ids,db)
    query("projection duplicates preserved","SELECT ID, id FROM Orders_2026 WHERE ID=?",1004,heads+ids,db)
    query("required amount object not granted in last segment",q,-12,[v for v in full if v!=amounts[-1]],err="access denied")
    query("NULL binding does not grant access",q,None,heads+ids,err="access denied")
    query("referenced ordinary column not in schema","SELECT CITY FROM Orders_2026 WHERE ID=?",1,full,err="unsupported checkpointed select")
    query("different ordinary logical table not this authority","SELECT ID FROM Invoices WHERE ID=?",1,full,err="unsupported checkpointed select")
    query("unsupported count is diagnosed","SELECT count(ID) FROM Orders_2026 WHERE CENTS=?",1,full,err="unsupported checkpointed select")
    # Trusted fixture writer appends a normal native batch to WAL. The read
    # contract is the last manifest, not latest SQLite or a write-on-read flush.
    dyn=C.CDLL(str(lib)); u,p,h=C.c_uint64,C.c_char_p,C.c_void_p
    class Info(C.Structure):_fields_=[(k,u) for k in ("rows","segments","epoch","locked")]
    def fn(n,*types):
        f=getattr(dyn,"sa_db_"+n);f.argtypes=types;f.restype=C.c_uint32;return f
    rootbytes=os.fsencode(root); nam=name.encode(); handle=h();info=Info()
    assert fn("tx_begin",p,u,p,u,C.POINTER(h))(rootbytes,len(rootbytes),nam,len(nam),C.byref(handle))==0
    data=b"".join(struct.pack("<Qq",k,k*10-900) for k in range(2001,2257))
    assert fn("tx_insert_rows",h,p,u,u,C.POINTER(Info))(handle,data,len(data),256,C.byref(info))==0
    assert fn("tx_commit",h,C.POINTER(Info))(handle,C.byref(info))==0 and info.rows==meta["row_count"]+256
    assert ctl()[0]["epoch"]==m["epoch"] and (root/(name+".wal")).stat().st_size>0
    query("pending WAL not read or mutated",one,2001,heads+ids,db)
    db.close()
print(json.dumps({"cases":cases,"count":len(cases),"sqlite_oracle":sqlite3.sqlite_version,"host_sha256":sha(sa),
    "installed_sha256":sha(lib),"latest_wal_view":False,"workflows_migrated":0},sort_keys=True))
