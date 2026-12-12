#!/usr/bin/env python3
"""Ordinary scoped CSV imports into an expressly owned table; no user data."""
import argparse,hashlib,json,os,sqlite3,subprocess,sys,tempfile
from pathlib import Path
from owned_project_state import snapshot
from check_retained_statement_abi import run_current
T="Orders_2026"
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def grants(suffixes,op="read"):return ["--allow-"+op+"=$PROJECT/"+name for name in suffixes]
def leaves(suffixes):return [T+s for s in suffixes]
def main():
    p=argparse.ArgumentParser()
    for n in ("host","home","previous_home","work"):p.add_argument(n,type=Path)
    a=p.parse_args();h,home,old,w=[getattr(a,n).resolve(strict=True) for n in ("host","home","previous_home","work")]
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("requires normal Linux durability")
    def run(root,args,plugin_home=home):
        env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(plugin_home),"SA_PLUGINS_PATH":str(plugin_home/"installed/db/current")}
        return subprocess.run([str(h),"db",*args],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=30)
    with tempfile.TemporaryDirectory(prefix="owned-managed-csv-",dir=w) as work:
        root=Path(work)/"store";root.mkdir()
        (root/(T+".sadb-schema")).write_text("#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
        c_read=leaves([".sadb-schema",".meta",".wal",".epoch",".meta.2",".tx.1.pending",".tx.1.commit",".tx.2.pending",".tx.2.commit"])
        c_write=leaves([".write.lock",".sai",".meta.0",".idx.u64.0.1.dat",".meta.1",".manifest"])
        created=run(root,["create",T+".sadb-schema","--unique-u64=ID",*grants(c_read),*grants(c_write,"write"),*grants(c_write,"create")])
        assert created.returncode==0 and "publication: confirmed" in created.stdout,(created.stdout,created.stderr)
        # This fresh fixture has one known index. No granting paths from an imported CSV.
        catalog=leaves([".manifest",".meta.1",".meta",".meta.2",".tx.2.pending",".tx.2.commit",".write.lock",".wal",".epoch",".idx.u64.0.1.dat"])
        grant=grants(catalog)+grants(leaves([".write.lock",".wal",".epoch"]),"write")+grants(leaves([".wal",".epoch"]),"create")+grants(["book-1.csv"])
        def write(data):
            (root/"book-1.csv").write_bytes(data)
        def submit(perms=grant,provider=home):
            return run(root,["ingest",T,"book-1.csv","--managed-csv","--require-unique-u64=ID",*perms],provider)
        def no_effect(action,reason):
            before=snapshot(root);r=action()
            assert r.returncode!=0 and not r.stdout.strip() and snapshot(root)==before,(reason,r.returncode,r.stdout,r.stderr)
            text=r.stderr.splitlines()[0]
            expected={"previous package has no opt-in":"unexpected DB argument","source not granted":"access denied",
                      "WAL output not granted":"access denied","new WAL not granted":"access denied","new signal not granted":"access denied","existing business ID":"whole batch was not published",
                      "65-row request":"atomic import limit","large valid source":"atomic import limit"}[reason]
            assert expected in text,(reason,text)
            return text
        def ack(cmd,n,total,epoch):
            assert cmd.returncode==0 and cmd.stdout.splitlines()==["publication: confirmed","inserted: "+str(n),"rows: "+str(total),"epoch: "+str(epoch)],(cmd.stdout,cmd.stderr)
        def allrows(pairs,epoch):
            for k,v in pairs:
                observed=run_current(h,home,root,k)
                assert observed["epoch"]==epoch and observed["rows"]==[[k,v]],(k,observed)
        first=[(7101,-23),(7102,48),(7103,-5)]
        write(b'"CENTS","ID"\r\n-23,7101\r\n48,7102\r\n"-5","7103"\r\n')
        previous=no_effect(lambda:submit(provider=old),"previous package has no opt-in")
        no_src=no_effect(lambda:submit([v for v in grant if v!="--allow-read=$PROJECT/book-1.csv"]),"source not granted")
        no_wal=no_effect(lambda:submit([v for v in grant if v!="--allow-write=$PROJECT/"+T+".wal"]),"WAL output not granted")
        no_create={}
        for ext,reason in [(".wal","new WAL not granted"),(".epoch","new signal not granted")]:
            missing="--allow-create=$PROJECT/"+T+ext
            no_create[ext]=no_effect(lambda:submit([v for v in grant if v!=missing]),reason)
        answer=submit();ack(answer,3,3,2);allrows(first,2)
        with sqlite3.connect(Path(work)/"reference.sqlite",isolation_level=None) as q:
            assert q.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower()=="wal"
            q.execute("PRAGMA synchronous=FULL"); assert q.execute("PRAGMA synchronous").fetchone()[0]==2
            q.execute("CREATE TABLE ord(id INTEGER PRIMARY KEY,cents INTEGER NOT NULL)")
            def record(pairs,ok=True):
                q.execute("BEGIN IMMEDIATE")
                try:q.executemany("INSERT INTO ord VALUES (?,?)",pairs)
                except sqlite3.IntegrityError:q.execute("ROLLBACK");assert not ok
                else:q.execute("COMMIT");assert ok
            record(first)
            # Ordinary duplicate business key rolls back the other valid row in the same batch.
            write(b"ID,CENTS\n7104,19\n7102,-9\n");duplicate=no_effect(submit,"existing business ID")
            record([(7104,19),(7102,-9)],False)
            assert not run_current(h,home,root,7104)["rows"]
            # Normal 65-row work is unavailable, never split into multiple transactions.
            extra=[(7200+i,i-39) for i in range(65)]
            def content(pairs):return ("ID,CENTS\n"+"".join(f"{k},{v}\n" for k,v in pairs)).encode()
            write(content(extra));over=no_effect(submit,"65-row request")
            assert not run_current(h,home,root,7200)["rows"]
            # Valid, large input with normal blank lines: limit before a retry buffer/commit.
            write(content(extra[:2])+b"\n"*32768);byte_limit=no_effect(submit,"large valid source")
            write(content(extra[:64]));ack(submit(),64,67,3);record(extra[:64]);allrows(extra[:64],3)
            write(b"ID,CENTS\n7500,-125\n");ack(submit(),1,68,4);record([(7500,-125)])
            expected=q.execute("SELECT id,cents FROM ord ORDER BY id").fetchall()
            assert len(expected)==68;allrows(expected,4)
        print(json.dumps({"source":"normal private CSV","host":sha(h),"installed":sha(home/"installed/db/current/libdb.so"),
                          "previous_installed":sha(old/"installed/db/current/libdb.so"),"previous_not_supported":previous,
                          "no_side_effects":{"missing_input_grant":no_src,"missing_output_grant":no_wal,"missing_creation_grants":no_create,"duplicate_key":duplicate,"over_batch_limit":over,"over_byte_limit":byte_limit},
                          "batch_receipts":[[3,3,2],[64,67,3],[1,68,4]],"fresh_final_verified_rows":68,
                          "oracle":"SQLite "+sqlite3.sqlite_version+" WAL/FULL in a separate synthetic file; one transaction per accepted input",
                          "hardware_power_loss":False},sort_keys=True))
if __name__=="__main__":main()
