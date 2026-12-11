#!/usr/bin/env python3
"""Small-tx bench via C ABI. Usage: bench_smalltx.py <libdb.so> <workdir> <label> [ntx]
Cases: stock 0/1k/50k x unique/noidx, ntx single-row txs, split begin/insert/commit.
Preload via one batch tx (insert_rows+commit). Prints JSON lines.
Also: empty begin+commit, begin+rollback (stock0 unique), dup unique rejection.
"""
import ctypes, json, os, shutil, statistics, struct, sys, time
lib_path, workdir, label = sys.argv[1], sys.argv[2], sys.argv[3]
ntx = int(sys.argv[4]) if len(sys.argv) > 4 else 100
lib = ctypes.CDLL(lib_path)
INFO = ctypes.create_string_buffer(64)
def check(rc, what):
    if rc != 0: raise SystemExit(f"{what} rc={rc}")
SCHEMA = "#def MAX_ROWS = 1000000\n#def COL_ID_STRIDE = 8 // u64\n#def COL_VAL_STRIDE = 8 // u64\n"
def fresh(name, index=True):
    root = os.path.join(workdir, name)
    shutil.rmtree(root, ignore_errors=True); os.makedirs(root)
    check(lib.sa_db_init_schema(root.encode(), len(root), b"bench.sadb-schema", 17, SCHEMA.encode(), len(SCHEMA), INFO), "init")
    if index:
        check(lib.sa_db_create_u64_index(root.encode(), len(root), b"bench", 5, 0, 1, INFO), "index")
    return root
def rows(start, m):
    return b"".join(struct.pack("<QQ", i, i*10) for i in range(start, start+m))
def batch_preload(root, m):
    if m == 0: return 0.0
    handle = ctypes.c_void_p()
    t0 = time.perf_counter()
    check(lib.sa_db_tx_begin(root.encode(), len(root), b"bench", 5, ctypes.byref(handle)), "begin")
    data = rows(1, m)
    check(lib.sa_db_tx_insert_rows(handle, data, len(data), m, INFO), "insert_rows")
    check(lib.sa_db_tx_commit(handle, INFO), "commit")
    return time.perf_counter() - t0
def small_txs(root, start, n):
    tb = ti = tc = 0.0
    per = []
    for i in range(n):
        handle = ctypes.c_void_p()
        t0 = time.perf_counter()
        check(lib.sa_db_tx_begin(root.encode(), len(root), b"bench", 5, ctypes.byref(handle)), "begin")
        t1 = time.perf_counter()
        row = struct.pack("<QQ", start+i, (start+i)*10)
        check(lib.sa_db_tx_insert_row(handle, row, len(row), INFO), "insert_row")
        t2 = time.perf_counter()
        check(lib.sa_db_tx_commit(handle, INFO), "commit")
        t3 = time.perf_counter()
        tb += t1-t0; ti += t2-t1; tc += t3-t2; per.append(t3-t0)
    return {"begin_s": tb, "insert_s": ti, "commit_s": tc, "total_s": tb+ti+tc,
            "per_tx_ms_median": statistics.median(per)*1000, "per_tx_ms_max": max(per)*1000,
            "first10_ms": [round(x*1000,2) for x in per[:10]]}
os.makedirs(workdir, exist_ok=True)
for stock in (0, 1000, 50000):
    for idx in (True, False):
        name = f"s{stock}_{'uniq' if idx else 'noidx'}"
        root = fresh(name, idx)
        pre = batch_preload(root, stock)
        r = small_txs(root, stock+1, ntx)
        wal = os.path.join(root, "bench.wal")
        print(json.dumps({"label": label, "case": name, "stock": stock, "unique": idx, "ntx": ntx,
                          "preload_s": round(pre,4), "wal_bytes": os.path.getsize(wal) if os.path.exists(wal) else -1,
                          **{k: (round(v,4) if isinstance(v,float) else v) for k,v in r.items()}}), flush=True)
# empty tx + rollback, stock0 unique
root = fresh("empty", True)
for mode in ("commit", "rollback"):
    t0 = time.perf_counter()
    for i in range(ntx):
        handle = ctypes.c_void_p()
        check(lib.sa_db_tx_begin(root.encode(), len(root), b"bench", 5, ctypes.byref(handle)), "begin")
        if mode == "commit":
            check(lib.sa_db_tx_commit(handle, INFO), "commit")
        else:
            check(lib.sa_db_tx_rollback(handle), "rollback")
    print(json.dumps({"label": label, "case": f"empty_{mode}", "ntx": ntx, "total_s": round(time.perf_counter()-t0,4)}), flush=True)
# duplicate unique key must be rejected at commit (or insert), and not land
root = fresh("dup", True)
batch_preload(root, 10)
handle = ctypes.c_void_p()
check(lib.sa_db_tx_begin(root.encode(), len(root), b"bench", 5, ctypes.byref(handle)), "begin")
row = struct.pack("<QQ", 5, 999)
rc_ins = lib.sa_db_tx_insert_row(handle, row, len(row), INFO)
rc_com = lib.sa_db_tx_commit(handle, INFO) if rc_ins == 0 else -1
print(json.dumps({"label": label, "case": "dup_unique_existing", "rc_insert": rc_ins, "rc_commit": rc_com}), flush=True)
print("BENCH_DONE")
