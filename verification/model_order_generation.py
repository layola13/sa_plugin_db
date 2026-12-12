"""Pure specification for one order and its lines, not a database test.

Enumerate ordinary complete requests and explicit cancellation. No library,
file, concurrency, synchronization, durable recovery or permission behavior
is implemented here. Each Root is an immutable view, not a pair of handles.
"""
from dataclasses import dataclass, replace
from itertools import permutations, product
import json


@dataclass(frozen=True)
class Root:
    generation: int
    headers: tuple
    lines: tuple
    decisions: tuple = ()


@dataclass(frozen=True)
class Pending:
    base: Root
    token: str
    order: int
    cents: int | None = None
    lines: tuple = ()

    def stage(self, part):
        number, amount = part
        if number is None:
            return replace(self, cents=amount)
        return replace(self, lines=self.lines + ((self.order, number, amount),))

    def finish(self, commit):
        if not commit:
            return self.base, None
        assert self.cents is not None and self.lines
        assert self.order not in dict(self.base.headers)
        assert sorted(n for _, n, _ in self.lines) == list(range(1, len(self.lines) + 1))
        assert sum(amount for _, _, amount in self.lines) == self.cents
        # The only abstract publication transition. A receipt describes
        # one root, not two independent table transitions.
        next_generation = self.base.generation + 1
        receipt = (self.token, next_generation, self.order, 1, len(self.lines))
        return Root(next_generation, self.base.headers + ((self.order, self.cents),),
                    self.base.lines + tuple(sorted(self.lines)),
                    self.base.decisions + (receipt,)), receipt


# Logical seed from check_order_line_receipts.py. Generation zero is a
# model label; source epochs 3 and 4 cannot define a shared generation.
BASE = Root(0, ((301, 1200), (302, 0), (303, -120), (304, 705)),
            ((301, 1, 1500), (301, 2, -300), (302, 1, 0), (303, 1, -120),
             (304, 1, 400), (304, 2, 300), (304, 3, 5)))
PARTS = {305: ((None, 420), (1, 500), (2, -80)), 306: ((None, 0), (1, 0))}
# Independent expected business values, not extracted from a pending image.
NEW = {305: (420, ((305, 1, 500), (305, 2, -80))), 306: (0, ((306, 1, 0),))}


def check(view, accepted):
    assert view.generation == len(accepted)
    assert view.headers == BASE.headers + tuple((k, NEW[k][0]) for k in accepted)
    assert view.lines == BASE.lines + tuple(line for k in accepted for line in NEW[k][1])
    assert view.decisions == tuple((f"sale-{k}", i, k, 1, len(NEW[k][1]))
                                   for i, k in enumerate(accepted, 1))
    assert {k for k, _, _ in view.lines} == set(dict(view.headers))
    for key, cents in view.headers:
        assert cents == sum(v for k, _, v in view.lines if k == key)


def trace(stages, outcomes):
    current, accepted, held = BASE, (), []
    for order, parts, commit in zip((305, 306), stages, outcomes, strict=True):
        check(current, accepted)
        draft = Pending(current, f"sale-{order}", order)
        # Hold a whole view before begin and after each staged component.
        # A header read now and its lines read later must agree.
        held.append((current, accepted))
        for part in parts:
            draft = draft.stage(part)
            check(current, accepted)
            held.append((current, accepted))
        old = current
        current, receipt = draft.finish(commit)
        if commit:
            accepted += (order,)
            assert receipt == (f"sale-{order}", len(accepted), order, 1, len(NEW[order][1]))
        else:
            assert receipt is None and current is old
        check(current, accepted)
        for view, at_open in held:
            check(view, at_open)
    return {"generation": current.generation, "headers": len(current.headers),
            "lines": len(current.lines), "receipts": len(current.decisions),
            "total_cents": sum(v for _, v in current.headers)}


def main():
    if not __debug__:
        raise SystemExit("requires assertions")
    results = {}
    for outcomes in product((False, True), repeat=2):
        key = "/".join("commit" if outcome else "rollback" for outcome in outcomes)
        cases = [trace(stages, outcomes) for stages in product(*(permutations(PARTS[k]) for k in (305, 306)))]
        assert len(cases) == 12 and all(result == cases[0] for result in cases)
        results[key] = {"staging_orders": len(cases), **cases[0]}
    print(json.dumps({"scope": "pure model only; not installed or durable", "outcomes": results,
                      "schedules": sum(r["staging_orders"] for r in results.values())},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
