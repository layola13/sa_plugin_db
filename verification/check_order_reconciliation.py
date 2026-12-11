"""Fresh-reader reconciliation of a normal synthetic order; no storage faults."""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
    raise SystemExit("assertions and durable storage are required")
parser = argparse.ArgumentParser()
parser.add_argument("library", type=Path)
parser.add_argument("scratch", type=Path)
parser.add_argument("--role", choices=("create", "submit", "rollback", "read"))
parser.add_argument("--order", type=int, default=62401)
parser.add_argument("--cents", type=int, default=495)
args = parser.parse_args()
lib = args.library.resolve(strict=True)
u, b, h = C.c_uint64, C.c_char_p, C.c_void_p
class Info(C.Structure):
    _fields_ = [(k, u) for k in ("rows", "segments", "epoch", "locked")]
class Snap(C.Structure):
    _fields_ = [(k, u) for k in ("rows", "columns", "width", "epoch")]
table = b"Orders_2026"
schema = b"#def MAX_ROWS = 256\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
def span(s):
    return s, len(s)
def require(rc):
    if rc: raise RuntimeError(f"sa_plugin_db status {rc}")
def run_role():
    db = C.CDLL(str(lib))
    def get(name, *types):
        f = getattr(db, "sa_db_" + name)
        f.argtypes, f.restype = types, C.c_uint32
        return f
    pair, out, info = (b, u), C.byref, Info()
    place = (*span(os.fsencode(args.scratch)), *span(table))
    if args.role == "create":
        require(get("init_schema", *pair, *pair, *pair, C.POINTER(Info))(
            *span(os.fsencode(args.scratch)), *span(table+b".sadb-schema"), *span(schema), out(info)))
        require(get("create_u64_index", *pair, *pair, u, C.c_uint32, C.POINTER(Info))(*place, 0, 1, out(info)))
        return {"initial_epoch": info.epoch}
    handle = h()
    if args.role in ("submit", "rollback"):
        require(get("tx_begin", *pair, *pair, C.POINTER(h))(*place, out(handle)))
        assert handle.value
        require(get("tx_insert_row", h, *pair, C.POINTER(Info))(
            handle, *span(struct.pack("<Qq", args.order, args.cents)), out(info)))
        if args.role == "rollback":
            require(get("tx_rollback", h)(handle))
            return {"actual_rollback": True}
        require(get("tx_commit", h, C.POINTER(Info))(handle, out(info)))
        # The engine did acknowledge. This is independent ground truth for the
        # fixture, deliberately not given to the business reconciliation reader.
        return {"actual_commit_succeeded": True, "rows": info.rows, "epoch": info.epoch}
    require(get("open_read_table", *pair, *pair, C.POINTER(h))(*place, out(handle)))
    assert handle.value
    try:
        snap, hit, idx = Snap(), u(), u()
        require(get("snapshot_info_handle", h, C.POINTER(Snap))(handle, out(snap)))
        assert (snap.columns, snap.width) == (2,16)
        require(get("find_u64_handle", h, u, u, C.POINTER(u), C.POINTER(u))(
            handle, 0, args.order, out(hit), out(idx)))
        assert hit.value in (0,1)
        state = "pending_not_found"    # No unconditional retry, even if absent.
        if hit.value:
            row = C.create_string_buffer(16)
            require(get("get_row_handle", h, u, h, u)(handle, idx.value, row, len(row)))
            identity, cents = struct.unpack("<Qq", row.raw)
            assert identity == args.order
            state = "confirmed_by_identity_and_amount" if cents == args.cents else "conflict_stop"
        return {"state": state, "rows": snap.rows, "epoch": snap.epoch}
    finally:
        require(get("close_read_table", h)(handle))

def run_parent():
    args.scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="order-reconcile-", dir=args.scratch.resolve()) as root:
        def step(role, key=62401, cents=495):
            cmd=[sys.executable, str(Path(__file__).resolve()), str(lib), root,
                 "--role", role, "--order", str(key), "--cents", str(cents)]
            return json.loads(subprocess.check_output(cmd, text=True, timeout=15))
        start = step("create")["initial_epoch"]
        submitted = step("submit")
        assert submitted == {"actual_commit_succeeded": True, "rows": 1, "epoch": start+1}
        # Inspect the ordinary successful legacy commit the engine just made.
        # No files are interrupted, removed, synthesized or rewritten here.
        stage = Path(root); epoch = submitted["epoch"]; prefix = "Orders_2026"
        current = json.loads((stage/(prefix+".manifest")).read_bytes())
        marker = json.loads((stage/f"{prefix}.tx.{epoch}.commit").read_bytes())
        metadata = (stage/f"{prefix}.meta.{epoch}").read_bytes()
        assert current["magic"] == "sa-db-table-manifest" and marker["magic"] == "sa-db-tx-commit"
        for record in (current,marker):
            assert record["table_name"] == prefix and record["epoch"] == epoch
            assert record["meta_path"] == f"{prefix}.meta.{epoch}" and record["meta_bytes"] == len(metadata)
            assert record["meta_sha256"] == hashlib.sha256(metadata).hexdigest()
        assert not (stage/f"{prefix}.tx.{epoch}.pending").exists()
        marker_witness = {"commit_marker_and_manifest_match":True,"metadata_bytes":len(metadata),
                          "pending_removed_after_confirmation":True,"epoch":epoch}
        # Model only an unavailable *application receipt*. Every process exits
        # normally; do not change the engine, force a sync error or kill a writer.
        expected = {"state":"confirmed_by_identity_and_amount", "rows":1, "epoch":start+1}
        present, repeated = step("read"), step("read")
        conflict = step("read", cents=496)
        assert present == repeated == expected
        assert conflict == {**expected, "state":"conflict_stop"}
        assert step("rollback", 62402, -300) == {"actual_rollback":True}
        absent = step("read", 62402, -300)
        assert absent == {**expected, "state":"pending_not_found"}
        assert step("read") == expected
        return {"library_sha256":hashlib.sha256(lib.read_bytes()).hexdigest(),
                "actual": submitted, "actual_successful_marker":marker_witness, "business_receipt":"deliberately_withheld_after_normal_commit",
                "fresh_reconcile":[present,repeated,conflict,absent], "final_rows":1,
                "blind_retries":0, "actual_io_error":False, "hardware_power_loss_test":False}

if __name__ == "__main__":
    print(json.dumps(run_role() if args.role else run_parent(), sort_keys=True))
