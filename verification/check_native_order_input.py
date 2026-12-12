"""Read a private, fixed native order input twice, never a product DB.

Run with the filtered Zig test executable and a dedicated work directory.
Only this Python fixture generator writes its new, disposable directory.
There is no product manifest, selected-root switch, WAL, or publication.
"""
import json
from pathlib import Path
from struct import pack
import subprocess
import tempfile

from check_order_pair_namespace import BOOKS, args_for, expected
from check_pending_order_vectors import digest, image, u64, vectors
from owned_project_state import snapshot


SPACE = "private-native-order-input.v1"
ROLES = ("orders", "details")


def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def write(root, name, raw):
    leaf = name + ".fixture"
    with (root / leaf).open("xb") as f:
        f.write(raw)
    return dict(path=leaf, bytes=len(raw), sha256=digest(raw).hex())


def make_member(root, role, generation, rows):
    pair = role == "details"
    name = "OrderLines_2026" if pair else "Orders_2026"
    labels = ["ORDERID", "LINE", "CENTS"] if pair else ["ID", "TOTAL"]
    leaves = ["id", "line", "cents"] if pair else ["id", "total"]
    columns = [dict(name=k, stride=8, ty="i64" if k == labels[-1] else "u64") for k in labels]
    schema = "#def MAX_ROWS = 128\n" + "".join(
        f"#def COL_{col['name']}_STRIDE = 8 // {col['ty']}\n" for col in columns)
    definition = write(root, role + ".schema", schema.encode())
    files = []
    for leaf, values in zip(leaves, zip(*rows)):
        files.append(write(root, f"{role}.{leaf}", pack(f"<{len(rows)}q", *values)))
    slots = sorted((row[:-1], i) for i, row in enumerate(rows))
    entries = b"".join(pack("<QQQ" if pair else "<QQ", *key, i) for key, i in slots)
    index = dict(write(root, role + ".index", entries), unique=True, column_index=0,
                 kind="u64_pair" if pair else "u64", column_index2=1 if pair else None,
                 name="u64_pair_col0_col1" if pair else "u64_col0")
    epoch = (4 if pair else 3) + generation
    meta = dict(magic="sa-db-table-meta", version=1, table_name=name, epoch=epoch, locked=False,
                schema_path=name + ".sadb-schema", schema_hash=definition["sha256"], row_count=len(rows),
                max_rows=128, row_bytes=8 * len(columns), next_segment_id=1, columns=columns,
                segments=[dict(id=0, rows=len(rows), files=files)], indexes=[index])
    metadata = write(root, role + ".meta", encode(meta))
    return dict(meta_sha=metadata["sha256"], schema_sha=definition["sha256"], epoch=epoch, rows=len(rows))


def ledger(book, generation):
    data = expected(book, min(1, generation))
    orders = [(v["id"], v["cents"]) for v in data["orders"]]
    lines = [(v["id"], v["number"], v["cents"]) for v in data["details"]]
    if generation == 2:
        orders.append((306, 0))
        lines.append((306, 1, 0))
    for order, amount in orders:
        assert sum(v for k, _, v in lines if k == order) == amount
    return orders, lines


def read_twice(exe, area, book, generation):
    root = area / SPACE
    root.mkdir(parents=True)
    parts = {r: make_member(root, r, generation, rows)
             for r, rows in zip(ROLES, ledger(book, generation))}
    manifest = dict(tag="private_order_input_v1", book=book, generation=generation,
                    known_requests=[8305] if generation else [], **parts)
    pin = write(root, "pair", encode(manifest))["sha256"]
    assert len(list(root.iterdir())) == 12
    # Compute the full pending decision from the independent row oracle, not
    # from DB-produced output. Neither digest is read from a product path.
    parent = digest(f"{SPACE}/{book}".encode()) + bytes.fromhex(pin) + u64(generation)
    images = []
    for role, rows in zip(ROLES, ledger(book, generation + 1)):
        p = parts[role]
        schema = bytes.fromhex(p["schema_sha"])
        parent += u64(p["epoch"]) + u64(p["rows"]) + schema
        images.append(image(rows, schema, role == "details"))
    number = 8305 + generation
    request = bytes.fromhex(vectors()["zero" if generation else "sale"]["request"])
    decision = digest(b"sa-db.pending-order-root.v1\0" + parent + u64(generation + 1)
                      + b"".join(images) + u64(number) + request).hex()
    env = dict(SA_DB_TEST_INPUT_SHA256=pin, SA_DB_TEST_DECISION_SHA256=decision)
    before = snapshot(area)
    for _ in range(2):
        run = subprocess.run([str(exe)], env=env, cwd=area, capture_output=True, timeout=30)
        output = (run.stdout + run.stderr).decode()
        assert run.returncode == 0 and "native order input:" in output and "All 1 tests passed." in output, output
        assert snapshot(area) == before
    return dict(book=book, input_generation=generation, input_sha256=pin, observed_request=number,
                candidate_sha256=decision, exact_input_state_unchanged=True, fresh_reads=2)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="private-read-") as d:
        cases = [read_twice(exe, Path(d) / f"{b}-{g}", b, g) for b in BOOKS for g in (0, 1)]
    for key in ("input_sha256", "candidate_sha256"):
        assert len({case[key] for case in cases}) == 4
    print(json.dumps(dict(cases=cases, private_fixture_only=True, publication=False,
                          fresh_reads=sum(c["fresh_reads"] for c in cases)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
