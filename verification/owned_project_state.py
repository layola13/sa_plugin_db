"""Ordinary, single-level, test-owned project fixtures; exclude read access times."""
import hashlib

def snapshot(root):
    out = {}
    for p in [root, *root.rglob("*")]:
        st = p.lstat()
        out[str(p.relative_to(root))] = (st.st_dev, st.st_ino, st.st_mode, st.st_nlink,
                                         st.st_mtime_ns, st.st_ctime_ns,
                                         hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None)
    return out
