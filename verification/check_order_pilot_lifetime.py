"""Two independent, simultaneously live read processes; close in either order.

Consume previously verified workspace results only. No transferred handles,
in-place update, sandbox change, retained disk version or new storage code.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import tempfile

from check_native_order_pilot import encode
from check_order_pilot_authority import checked, observe, once, output
from check_order_pilot_observer import BOOK, expected, installed_fixture, sources
from check_order_pilot_selection import LOCK
from check_order_pilot_writers import finish, make_inputs, point, session
from owned_project_state import snapshot


def exercise(memory, writer, reader, area, variant, close_old_first):
    sources(area, None)
    owner, base, options = make_inputs(memory, area / "caller", *BOOK, "conflict")
    # Both alternatives use the same order, request and amount. Each
    # disposable book accepts one legitimate attribution and only one.
    candidate, final = options[variant]
    first, second = expected(owner, base), expected(owner, base, final)
    for leaf, content in first[2].items():
        (area / "owned" / leaf).write_bytes(content)
    (area / "owned" / LOCK).write_bytes(b"")
    with observe(reader, area, "stage") as child:
        assert output(child, stage=True) == b"staged"
    plugin, code = installed_fixture(area)
    # Check the ordinary loader independently; do not enable a fallback.
    assert once(reader, area, step="formal") == b"formal_unavailable"
    before = snapshot(area)
    with observe(reader, area, "hold", "prior_only") as old:
        point(old, b"held")
        assert snapshot(area) == before
        with session(writer, area, owner, candidate) as publisher:
            point(publisher, b"prepared")
            assert finish(publisher, b"c") == {"published": encode(final).decode()}
        settled = snapshot(area)
        with observe(reader, area, "hold") as new:
            point(new, b"held")
            assert snapshot(area) == settled
            assert old.poll() is None and new.poll() is None
            # A new reader using only the old seven rights cannot even
            # reach "held". No selector proof or missing paired index
            # likewise cannot produce a consumable response.
            for omitted in ("prior_only", "selector", "origin", "last_index"):
                assert once(reader, area, omit=omitted, step="hold") == b"caller_refused"
            assert old.poll() is None and new.poll() is None
            left, right = ((old, first), (new, second))
            if not close_old_first:
                left, right = right, left
            assert checked(output(left[0], start=b"v"), left[1], "held")
            assert left[0].poll() == 0 and right[0].poll() is None
            assert snapshot(area) == settled
            assert checked(once(reader, area), second)
            assert right[0].poll() is None
            assert checked(output(right[0], start=b"v"), right[1], "held")
            assert snapshot(area) == settled
    assert checked(once(reader, area), second)
    assert snapshot(area) == settled
    return dict(variant=variant, closed_first="old" if close_old_first else "new",
                old_seal=bytes(first[0]).hex(), new_seal=bytes(second[0]).hex(),
                origin_receipt=sha256(encode(base["first"]["record"])).hexdigest(),
                new_receipt=sha256(encode(final["current"]["record"])).hexdigest(),
                plugin_sha256=plugin, readelf_text_sha256=code, simultaneous=2,
                formal_unavailable=1, hold_refused=4, held_verified=2, independent_current=2)


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("memory", "writer", "reader", "work"):
        parser.add_argument(name, type=Path)
    memory, writer, reader, work = (p.resolve(strict=True) for p in vars(parser.parse_args()).values())
    with tempfile.TemporaryDirectory(dir=work, prefix="lifetime-") as trial:
        cases = [exercise(memory, writer, reader, Path(trial) / f"book{v}-{n}", v, old_first)
                 for v in (0, 1) for n, old_first in enumerate((True, False))]
    for key in ("old_seal", "origin_receipt", "readelf_text_sha256"):
        assert len({c[key] for c in cases}) == 1
    # Vary release order independently of the amounts attributed to each line.
    for key in ("new_seal", "new_receipt"):
        assert cases[0][key] == cases[1][key] != cases[2][key] == cases[3][key]
    print(json.dumps(cases, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
