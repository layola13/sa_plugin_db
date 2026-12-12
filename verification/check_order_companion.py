"""Fixed-scope wire contract, NOT a sandbox or an installed plugin.

Use locally built test-only binaries and fresh synthetic orders. A real scoped
reader is a separate test process. A subsequent pipe-only helper gets no
directory handles, paths or permission settings. It cannot attest isolation.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
from struct import pack
import subprocess
import sys
import tempfile

from check_native_order_pilot import encode, stimulus
from check_order_cutoff import BOOKS, checked_first, create_pair
from check_order_pilot_selection import G1, SELECTOR, native_image, selection
from check_order_pilot_writers import unchanged
from owned_project_state import snapshot


def exchange(helper, cwd, version, view, fixture):
    nonce = os.urandom(16)  # correlation only; not evidence of enforcement
    with subprocess.Popen([str(helper)], cwd=cwd, env={}, close_fds=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as p:
        p.stdin.write(version + nonce)
        p.stdin.flush()
        hello = p.stdout.read(24)
        if version == b"PVREAD00":
            assert hello == b"UNSUPPRT" + nonce
            out, err = p.communicate()
            assert p.returncode == 0 and b"All 1 tests passed." in err and not out
            return {"status": "unsupported", "body_bytes": 0}

        assert version == b"PVREAD01" and hello == b"OKRDONLY" + nonce
        book, ids, requests, shift = fixture
        owner = list(sha256(("paired/" + book).encode()).digest())
        anchor = checked_first(view, owner)
        record = view["current"]["record"]
        number = record["request"]["number"]
        order = record["order_id"]
        assert (number, order) == (requests[0], ids[0])
        assert [len(image) for image in view["images"]] == [16, 48, 16, 48]
        body = (bytes(owner) + bytes.fromhex(anchor["selector_sha"]) + bytes.fromhex(anchor["receipt_sha"])
                + pack("<QQ", number, order) + b"".join(map(bytes, view["images"])))
        assert len(body) == 240
        binding = sha256(nonce + body).digest()
        result, err = p.communicate(binding + body)
        assert p.returncode == 0 and b"All 1 tests passed." in err
    # Compare signed amounts with the business input, not the reply or a
    # reinterpretation of the helper's own buffers.
    cents = (850 + shift, -163)
    expected = pack("<QQqqq", requests[0], ids[0], sum(cents), *cents)
    assert result == b"VIEWONLY" + nonce + binding + expected
    return {"status": "checked", "body_bytes": len(body), "reply_bytes": len(result),
            "view_sha256": anchor["set_sha"], "request": number, "order": order,
            "cents": sum(cents), "line_cents": cents}


def trial(memory, selection_bin, helper, area, fixture):
    area.mkdir()
    book, ids, requests, shift = fixture
    data = stimulus("paired/" + book, requests, ids, shift, 0)
    owner = data["owner"]
    photos, records, _, _ = native_image(memory, area, dict(data, calls=[data["calls"][3]]))
    item, top = selection(owner, records[0], photos, [0] * 32)
    base = dict(current=item, first=item, images=list(map(list, photos)), selection=top)
    peer = area / "peer"
    peer.mkdir()
    source = area / "reader"
    create_pair(source, owner, base, initial=False)
    untouched = snapshot(area)
    denials = []
    for layer in ("caller", "policy"):
        for name in (SELECTOR, *G1):
            grant = dict(op="read", leaf=name)
            refusal = unchanged(selection_bin, source, owner, omit=(layer, grant))
            assert refusal == {"denied": dict(layer=layer, grant=grant)}
            denials.append(refusal)
    # Only this complete, independently checked snapshot enters the protocol.
    actual = unchanged(selection_bin, source, owner)
    assert actual == {"observed": encode(base).decode()}
    view = json.loads(actual["observed"])
    unsupported = exchange(helper, peer, b"PVREAD00", view, fixture)
    checked = exchange(helper, peer, b"PVREAD01", view, fixture)
    assert snapshot(area) == untouched
    return {"book": book, "denied_before_transfer": len(denials),
            "older_version": unsupported, "read_only": checked}


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("requires Linux assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("memory", "selection", "helper", "work"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    memory, selection_bin, helper, work = (p.resolve(strict=True)
                                           for p in (args.memory, args.selection, args.helper, args.work))
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-wire-only-") as folder:
        results = [trial(memory, selection_bin, helper, Path(folder) / f[0], f) for f in BOOKS]
    print(json.dumps({"cases": results, "scope": "private one-view wire only",
                      "formal_release": "blocked: no enforced launcher",
                      "plugin_loaded": False, "authentication_proven": False},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
