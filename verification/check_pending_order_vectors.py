"""Independent canonical SHA-256 vectors for the private order preparation test."""
from hashlib import sha256
from struct import pack


def digest(data):
    return sha256(data).digest()


def u64(number):
    return pack("<Q", number)


def field(data):
    return u64(len(data)) + data


def image(rows, schema, pair):
    tag = b"sa-db.order-line-image.v1\0" if pair else b"sa-db.order-head-image.v1\0"
    columns = b"".join(field(pack(f"<{len(rows)}q", *col)) for col in zip(*rows))
    index = sorted((row[:-1], slot) for slot, row in enumerate(rows))
    keys = b"".join(pack("<QQQ" if pair else "<QQ", *key, row) for key, row in index)
    return digest(tag + schema + u64(len(rows)) + columns + field(keys))


def vectors():
    orders = [(301, 1200), (302, 0), (303, -120), (304, 705)]
    lines = [(301, 1, 1500), (301, 2, -300), (302, 1, 0), (303, 1, -120),
             (304, 2, 300), (304, 1, 400), (304, 3, 5)]
    head = digest(b"#def MAX_ROWS = 128\n#def COL_ID_STRIDE = 8 // u64\n#def COL_TOTAL_STRIDE = 8 // i64\n")
    line = digest(b"#def MAX_ROWS = 128\n#def COL_ORDERID_STRIDE = 8 // u64\n"
                  b"#def COL_LINE_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
    parent = (digest(b"ordinary order fixture") + digest(bytes([len(orders), len(lines)])) + u64(0)
              + u64(3) + u64(len(orders)) + head + u64(4) + u64(len(lines)) + line)
    result = {}
    for label, number, order, cents in (
        ("sale", 8305, 305, [500, -80]),
        ("zero", 8306, 306, [0]),
        ("split", 8305, 305, [520, -100]),
        ("renumbered", 9305, 305, [500, -80]),
    ):
        details = [(order, i, value) for i, value in enumerate(cents, 1)]
        request = digest(b"sa-db.order-append.v1\0" + pack("<QqQ", order, sum(cents), len(cents))
                         + b"".join(pack("<Qq", n, value) for _, n, value in details))
        orders_sha = image(orders + [(order, sum(cents))], head, False)
        details_sha = image(lines + details, line, True)
        decision = digest(b"sa-db.pending-order-root.v1\0" + parent + u64(1)
                          + orders_sha + details_sha + u64(number) + request)
        result[label] = dict(orders=orders_sha.hex(), details=details_sha.hex(),
                             request=request.hex(), pending=decision.hex())
    assert result["sale"]["orders"] == result["split"]["orders"]
    assert result["sale"]["details"] != result["split"]["details"]
    assert all(result["sale"][key] == result["renumbered"][key]
               for key in ("orders", "details", "request"))
    assert len({d["pending"] for d in result.values()}) == 4
    return result


if __name__ == "__main__":
    import json

    print(json.dumps(vectors(), indent=2, sort_keys=True))
