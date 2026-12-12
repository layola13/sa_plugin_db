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
from check_pending_order_vectors import digest, image, u64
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
    if generation >= 2:
        orders.append((306, 0))
        lines.append((306, 1, 0))
    if generation == 3:
        orders.append((307, -137))
        lines.extend([(307, 1, 17), (307, 2, -154)])
    for order, amount in orders:
        assert sum(v for k, _, v in lines if k == order) == amount
    return orders, lines


def make_pair(root, book, generation, parent, *, rows_for=ledger):
    root.mkdir(exist_ok=True)
    parts = {r: make_member(root, r, generation, rows)
             for r, rows in zip(ROLES, rows_for(book, generation))}
    manifest = dict(tag="private_order_input_v1", book=book, generation=generation,
                    parent_sha=list(parent) if parent else None, **parts)
    pin = bytes.fromhex(write(root, "pair", encode(manifest))["sha256"])
    return manifest, pin


def proposal(book, base, selected, *, rows_for=ledger, number=None):
    """Derive the original transaction and its digest from signed row differences."""
    generation = base["generation"]
    parent = digest(f"{SPACE}/{book}".encode()) + selected + u64(generation)
    successor = rows_for(book, generation + 1)
    images = []
    for role, rows in zip(ROLES, successor):
        p = base[role]
        schema = bytes.fromhex(p["schema_sha"])
        parent += u64(p["epoch"]) + u64(p["rows"]) + schema
        images.append(image(rows, schema, role == "details"))
    heads = successor[0][base["orders"]["rows"]:]
    lines = successor[1][base["details"]["rows"]:]
    [(order, total)] = heads
    assert all(o == order for o, _, _ in lines)
    content = digest(b"sa-db.order-append.v1\0" + pack("<QqQ", order, total, len(lines))
                     + b"".join(pack("<Qq", n, v) for _, n, v in sorted(lines)))
    if number is None:  # Original fixed vectors only.
        number = 8305 + generation
    decision = digest(b"sa-db.pending-order-root.v1\0" + parent + u64(generation + 1)
                      + b"".join(images) + u64(number) + content)
    return dict(request=dict(number=number, content_sha=list(content)), headers=len(heads),
                lines=len(lines), order_id=order, decision_sha=list(decision))


def read_twice(exe, area, book, generation):
    root = area / SPACE
    root.mkdir(parents=True)
    prior = None
    records = []
    for step in range(generation + 1):
        location = root if step == generation else root / ("seed" if step == 0 else "first")
        current = make_pair(location, book, step, prior[1] if prior else None)
        if prior:
            records.append(dict(proposal(book, *prior), database_sha=list(digest(f"{SPACE}/{book}".encode())),
                                selected_sha=list(current[1]), generation=step))
        prior = current
    tip, selected = prior
    history = dict(tag="private_order_receipts_v1", selected_sha=list(selected), records=records)
    anchor = write(root, "history", encode(history))["sha256"]
    pending = proposal(book, tip, selected)
    decision = bytes(pending["decision_sha"]).hex()
    before = snapshot(area)
    modes = ("complete", "current-only") if generation == 2 else ("complete",)
    for mode in modes:
        env = dict(SA_DB_TEST_INPUT_SHA256=selected.hex(), SA_DB_TEST_INPUT_MODE=mode)
        if mode == "complete":
            env.update(SA_DB_TEST_HISTORY_SHA256=anchor, SA_DB_TEST_DECISION_SHA256=decision)
        for _ in range(2):
            run = subprocess.run([str(exe)], env=env, cwd=area, capture_output=True, timeout=30)
            output = (run.stdout + run.stderr).decode()
            assert run.returncode == 0 and "native order input:" in output and "All 1 tests passed." in output, output
            assert snapshot(area) == before
    summaries = [dict(number=r["request"]["number"], generation=r["generation"], order_id=r["order_id"],
                      headers=r["headers"], lines=r["lines"], decision_sha256=bytes(r["decision_sha"]).hex())
                 for r in records]
    rows = ledger(book, generation + 1)
    return dict(book=book, input_generation=generation, input_sha256=selected.hex(), history_sha256=anchor,
                receipts=summaries, checked_absent=pending["request"]["number"],
                next_rows=[len(r) for r in rows], next_total_cents=sum(v for _, v in rows[0]),
                candidate_sha256=decision, exact_input_state_unchanged=True, complete_reads=2,
                current_only_reads=2 if generation == 2 else 0)


def main():
    exe, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="private-read-") as d:
        cases = [read_twice(exe, Path(d) / f"{b}-{g}", b, g) for b in BOOKS for g in (0, 1, 2)]
    for key in ("input_sha256", "history_sha256", "candidate_sha256"):
        assert len({case[key] for case in cases}) == 6
    for book in BOOKS:
        seed, one, two = [c for c in cases if c["book"] == book]
        assert one["receipts"][0] == two["receipts"][0]
        assert [r["decision_sha256"] for r in two["receipts"]] == [
            seed["candidate_sha256"], one["candidate_sha256"]]
        assert two["next_rows"] == [7, 12] and two["next_total_cents"] == 2068
    print(json.dumps(dict(cases=cases, private_fixture_only=True, publication=False,
                          complete_reads=sum(c["complete_reads"] for c in cases),
                          unavailable_reads=sum(c["current_only_reads"] for c in cases)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
