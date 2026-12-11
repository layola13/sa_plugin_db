import os, statistics, sys, time
d = sys.argv[1]; os.makedirs(d, exist_ok=True)
for name, fn in [("fdatasync_append", os.fdatasync), ("fsync_append", os.fsync)]:
    p = os.path.join(d, name + ".bin")
    fd = os.open(p, os.O_CREAT|os.O_WRONLY|os.O_APPEND, 0o644)
    ts = []
    for i in range(100):
        t0 = time.perf_counter(); os.write(fd, b"x"*64); fn(fd); ts.append(time.perf_counter()-t0)
    os.close(fd)
    print(name, "total_s", round(sum(ts),4), "median_ms", round(statistics.median(ts)*1000,3), "max_ms", round(max(ts)*1000,3))
# futimens + fdatasync (epoch bump shape)
p = os.path.join(d, "epoch.bin"); open(p,"ab").close()
ts = []
for i in range(100):
    t0 = time.perf_counter()
    fd = os.open(p, os.O_WRONLY|os.O_CREAT, 0o644)
    ns = time.time_ns() + i
    os.utime(p, ns=(ns, ns))
    os.fdatasync(fd); os.close(fd)
    ts.append(time.perf_counter()-t0)
print("epoch_bump_shape", "total_s", round(sum(ts),4), "median_ms", round(statistics.median(ts)*1000,3))
