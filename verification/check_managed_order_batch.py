"""Called by check_managed_unique_order_cli.py --atomic-batch. Ordinary local business orders only."""
import concurrent.futures
import contextlib
import ctypes as C
from pathlib import Path
import sqlite3
import tempfile
from check_cross_process_order_snapshots import Native, Snapshot

def verify_batch(*,t,host,work,library,previous,catalog,flags,run,grants,refused,observed,native,ctl):
    with tempfile.TemporaryDirectory(prefix="atomic-managed-orders-",dir=work) as area,contextlib.ExitStack() as stack:
        root=Path(area)/"product";root.mkdir()
        (root/(t+".sadb-schema")).write_text("#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
        read,write=catalog()
        built=run(root,["create",t+".sadb-schema","--unique-u64=ID",*flags(read),*flags(write,"write"),*flags(write,"create")])
        assert built.returncode==0 and "publication: confirmed" in built.stdout,(built.stdout,built.stderr)
        oracle=sqlite3.connect(Path(area)/"reference.sqlite",isolation_level=None)
        assert oracle.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower()=="wal"
        oracle.execute("PRAGMA synchronous=FULL");assert oracle.execute("PRAGMA synchronous").fetchone()[0]==2
        oracle.execute("CREATE TABLE orders(id INTEGER PRIMARY KEY,cents INTEGER NOT NULL)")
        def ref(pairs,success):
            oracle.execute("BEGIN IMMEDIATE")
            try:oracle.executemany("INSERT INTO orders VALUES (?,?)",pairs)
            except sqlite3.IntegrityError:
                oracle.execute("ROLLBACK");assert not success
            else:
                assert success;oracle.execute("COMMIT")
        def submit(pairs,permission,binary=host):
            bind=[]
            for key,amount in pairs:bind+=["--bind-i64="+str(amount),"--bind-i64="+str(key)]
            return run(root,["insert-batch",t,"INSERT INTO Orders_2026(CENTS,ID) VALUES (?1,?2)",
                             "--rows="+str(len(pairs)),*bind,"--require-unique-u64=ID",*permission],binary)
        def ack(answer,count,rows,epoch):
            assert answer.returncode==0 and not answer.stderr and answer.stdout==f"publication: confirmed\ninserted: {count}\nrows: {rows}\nepoch: {epoch}\n",answer
        rd,wr,keys=grants(root);assert len(keys)==1
        initial=[(8001,-71),(8002,42)]
        for missing in flags([t+".wal",t+".epoch"],"create"):
            refused(root,lambda:submit(initial,[v for v in wr if v!=missing]),"access denied")
        if previous:
            refused(root,lambda:submit(initial,wr,previous),"does not support an object-bound atomic order batch")
        reader=Native(library,root);handle=stack.enter_context(reader.reader())
        def held():
            s=Snapshot();assert reader.meta(handle,C.byref(s))==0;return s.rows,s.epoch
        assert held()==(0,1)
        ack(submit(initial,wr),2,2,2);ref(initial,True)
        wal=root/(t+".wal");first_bytes=wal.stat().st_size
        assert first_bytes==134 and ctl(root)[0]["epoch"]==1
        assert observed(root,8001,rd,1,current=False)==[] and held()==(0,1)
        for key,amount in initial:assert observed(root,key,rd,2)==[(key,amount)]
        duplicate=[(8100,99),(8100,32)];prior=[(8101,4),(8002,-42)]
        for pairs,sentinel in [(duplicate,8100),(prior,8101)]:
            refused(root,lambda pairs=pairs:submit(pairs,wr),"whole batch was not published")
            ref(pairs,False);assert observed(root,sentinel,rd,2)==[]
        refused(root,lambda:submit([(8102,1),(-1,35)],wr),"unsupported managed insert")
        assert observed(root,8102,rd,2)==[]
        options=[[(9000,-55),(9001,101)],[(9000,65),(9002,-102)]]
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:results=list(pool.map(lambda pairs:submit(pairs,wr),options))
        winners=[i for i,r in enumerate(results) if r.returncode==0];assert len(winners)==1
        w=winners[0];loss=1-w;ack(results[w],2,4,3);ref(options[w],True);ref(options[loss],False)
        denied=results[loss];assert denied.returncode==1 and not denied.stdout and "was not published" in denied.stderr
        for key,amount in options[w]:assert observed(root,key,rd,3)==[(key,amount)]
        assert observed(root,options[loss][1][0],rd,3)==[] and held()==(0,1)
        stack.close()
        def entire(epoch):
            result=native(root,"read")
            assert result["epoch"]==epoch and sorted(map(tuple,result["rows"]))==oracle.execute("SELECT id,cents FROM orders ORDER BY id").fetchall()
            return len(result["rows"])
        assert entire(3)==4 and ctl(root)[0]["epoch"]==3
        rd,wr,keys=grants(root);assert len(keys)>=2
        persisted=[(8201,-51),(8001,10)]
        refused(root,lambda:submit(persisted,wr),"whole batch was not published");ref(persisted,False)
        assert observed(root,8201,rd,3)==[]
        final=[(20000+i,i*15-909) for i in range(64)]
        for missing in keys:
            refused(root,lambda missing=missing:submit(final,[v for v in wr if v!=missing]),"access denied")
        ack(submit(final,wr),64,68,4);ref(final,True)
        last_bytes=wal.stat().st_size
        assert last_bytes==2490 and ctl(root)[0]["epoch"]==3
        assert observed(root,20063,rd,4)==[final[-1]] and observed(root,8001,rd,4)==[initial[0]]
        assert entire(4)==68
        oracle.close()
        return {"sqlite_oracle":sqlite3.sqlite_version,"reference":"WAL/FULL, one explicit transaction per submission",
            "held_rows_epoch":[0,1],"confirmed_epochs":[2,3,4],"confirmed_batch_rows":[2,2,64],
            "whole_batch_refusals":["duplicate within proposal","already committed pending WAL","checkpointed key","last binding out of unsigned range"],
            "overlapping_batches_confirmed":1,"losing_only_row_absent":True,"previous_host_refused":bool(previous),
            "missing_index_or_key_leaf_unchanged":len(keys),"single_two_row_wal_bytes":first_bytes,"single_64row_wal_bytes":last_bytes,
            "final_complete_rows":68,"final_epoch":4,"cross_table":False,"actual_io_fault":False,"hardware_power_loss_test":False,"timing_claim":False}
