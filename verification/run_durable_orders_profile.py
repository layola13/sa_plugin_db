"""Balanced native per-row API comparison. Every store is owned disposable test data."""
import argparse
import csv
import hashlib
import itertools
import json
import math
import os
from pathlib import Path
import platform
import statistics
import struct
import subprocess
import tempfile

p=argparse.ArgumentParser()
for key in ("driver","baseline","candidate","scratch","output"):p.add_argument(key,type=Path)
p.add_argument("--quick",action="store_true",help="one canary per arm; not a timed acceptance result")
a=p.parse_args()
if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("durable mode and assertions required")
for name in ("driver","baseline","candidate"):setattr(a,name,getattr(a,name).resolve(strict=True))
a.scratch.mkdir(parents=True,exist_ok=True);a.output.mkdir(parents=True,exist_ok=True)
for f in ("raw.csv","arms.csv","summary.json"):
    if (a.output/f).exists():raise SystemExit(f"refusing to overwrite an earlier run: {f}")
def sha(f):
    with f.open("rb") as stream:
        return hashlib.file_digest(stream,"sha256").hexdigest()
def run(cmd):
    return subprocess.run([str(x) for x in cmd],check=True,timeout=120,stdout=subprocess.PIPE,text=True).stdout.strip()
def wal_rows(path):
    """Hash complete on-disk ordinary row records before the first fresh reader; txids intentionally excluded."""
    if not path.exists():return (0,0,"")
    data=path.read_bytes();i=count=0;h=hashlib.sha256()
    while i < len(data):
        assert len(data)-i>=12
        n=struct.unpack_from("<I",data,i)[0];end=i+12+n
        assert n>0 and end<=len(data)
        if data[i+4]==2:
            row=data[i+4:i+4+n]
            assert n==26 and row[1]==1
            ix,key,cents=struct.unpack_from("<QQq",row,2)
            assert key==ix+1 and cents==(key*31)%10013-5000
            h.update(data[i:end]);count+=1
        i=end
    return (len(data),count,h.hexdigest() if count else "")
def nearest(xs,q):return sorted(xs)[math.ceil(q*len(xs))-1]
shapes=[("small",96,1),("medium",32,32),("bulk",1,8192)]
if a.quick:shapes=[("canary",1,512)]
names=("base","candidate","sqlite")
versions={"base":a.baseline,"candidate":a.candidate,"sqlite":a.baseline}
perms=list(itertools.permutations(names))
aff=sorted(os.sched_getaffinity(0));cpu=aff[len(aff)//2];os.sched_setaffinity(0,{cpu})
arms=[];samples=[];hashes={};wals={};first_load=os.getloadavg()
try:
    for si,(shape,txs,width) in enumerate(shapes):
        for r in range(1 if a.quick else len(perms)):
            for pos,arm in enumerate(perms[(r+si)%len(perms)],1):
                with tempfile.TemporaryDirectory(prefix="durable-orders-",dir=a.scratch.resolve()) as d:
                    which="sqlite" if arm=="sqlite" else "plugin"
                    cmd=[a.driver,"write",which,versions[arm],d,txs,width]
                    l0=os.getloadavg()[0];raw=run(cmd).splitlines()
                    meta=raw[0].split(",");assert meta[0]=="META" and len(meta)==4
                    times=[]
                    for k,line in enumerate(raw[1:],1):
                        f=line.split(",");assert f[0]=="T" and int(f[1])==k
                        z=tuple(map(int,f[2:]));assert len(z)==3 and min(z)>0
                        times.append(z)
                        samples.append(dict(shape=shape,round=r+1,position=pos,arm=arm,tx=k,rows=width,
                                            begin_ns=z[0],stage_ns=z[1],commit_ns=z[2],total_ns=sum(z)))
                    assert len(times)==txs
                    wal,nrows,frame_sha=wal_rows(Path(d)/"Orders_2026.wal") if which=="plugin" else (0,0,"")
                    # Reopen with the opposite actual engine binary before it can checkpoint.
                    verifier={"base":"candidate","candidate":"base","sqlite":"sqlite"}[arm]
                    cmd[1]="verify";cmd[3]=versions[verifier]
                    v=run(cmd).split(",");assert v[0]=="V" and int(v[1])==txs*width and len(v[2])==16
                    hashes.setdefault(shape,v[2]);assert hashes[shape]==v[2]
                    if width>=512 and which=="plugin":
                        assert nrows==txs*width,(arm,nrows,txs*width,wal)
                        wals.setdefault(shape,frame_sha);assert wals[shape]==frame_sha
                    totals=list(map(sum,times));sums=list(map(sum,zip(*times)))
                    arms.append(dict(shape=shape,round=r+1,position=pos,arm=arm,txs=txs,width=width,
                            wall_ns=int(meta[2]),cpu_ns=int(meta[1]),version=meta[3],begin_ns=sums[0],
                            stage_ns=sums[1],commit_ns=sums[2],p50_tx_ns=statistics.median(totals),
                            p99_tx_ns=nearest(totals,.99) if txs>=96 else "",reader=verifier,
                            checked_rows=txs*width,row_hash=v[2],wal_bytes_before_read=wal,wal_rows=nrows,
                            wal_row_frames_sha256=frame_sha,load1_before=l0))
        print("completed",shape,"qualified arms",sum(x["shape"]==shape for x in arms),flush=True)
finally:
    os.sched_setaffinity(0,aff)
    for name,rows in (("raw.csv",samples),("arms.csv",arms)):
        if rows:
            with (a.output/name).open("x",newline="") as f:
                writer=csv.DictWriter(f,fieldnames=list(rows[0]),lineterminator="\n");writer.writeheader();writer.writerows(rows)
summary={"canary_only":a.quick,"platform":platform.system()+" "+platform.machine(),"kernel":platform.release(),
         "filesystem":run(["stat","-f","-c","%T",a.scratch]),"driver_sha256":sha(a.driver),
         "baseline_sha256":sha(a.baseline),"candidate_sha256":sha(a.candidate),"cpu":cpu,
         "available_process_cpus":aff,"load_before":first_load,"load_after":os.getloadavg(),
         "schedule":"all six permutations, sequential fresh fixture each arm, one process CPU",
         "raw_api_times":"monotonic nanoseconds excluding setup and fresh cross-version validation",
         "rows_checked":sum(x["checked_rows"] for x in arms),"arms":len(arms),"shapes":{}}
for shape,n,w in shapes:
    groups={arm:[x for x in arms if x["shape"]==shape and x["arm"]==arm] for arm in names}
    result={}
    for arm,g in groups.items():
        median=lambda key:statistics.median(x[key] for x in g)
        result[arm]={"rounds":len(g),"txs_per_arm":n,"rows_per_tx":w,"median_transaction_us":median("wall_ns")/(n*1000),
           "median_stage_ns_per_row":median("stage_ns")/(n*w),"median_commit_us_per_tx":median("commit_ns")/(n*1000),
           "median_begin_us_per_tx":median("begin_ns")/(n*1000),"median_cpu_ns_per_row":median("cpu_ns")/(n*w),
           "median_per_arm_p99_tx_us":median("p99_tx_ns")/1000 if n>=96 else None}
    for left,right in (("base","candidate"),("candidate","sqlite")):
        key=left+"_over_"+right
        result[key]={}
        for field in ("wall_ns","stage_ns","begin_ns","commit_ns"):
            ratios=[x[field]/y[field] for x,y in zip(groups[left],groups[right],strict=True)]
            result[key][field]={"median":statistics.median(ratios),"min":min(ratios),"max":max(ratios)}
    summary["shapes"][shape]=result
summary["sqlite_version"]=next(x["version"] for x in arms if x["arm"]=="sqlite")
(a.output/"summary.json").write_text(json.dumps(summary,indent=2,sort_keys=True)+"\n")
print(json.dumps({k:summary[k] for k in ("arms","rows_checked","sqlite_version","cpu","filesystem")}),flush=True)
