#!/usr/bin/env python3
"""Microcode for the profile's triangle setup (SPEC_ES2 §4, setup_prog.sv): setup_prog.py [FOLDER] writes setup_prog.hex.

The operations are those of SPEC §9.3.5 to §9.3.7, on one multiplier, one adder and one auxiliary unit, with the
timing of rtl/setup/setup_ucode.py. The GL core has a program per combination of textures. Here a triangle has 0 to 32
components of varyings, so the program is a loop instead: round after round of II = 11 clocks starts one component,
and an operation that comes s rounds later in its component carries s as its stage. It runs if a component began s rounds
before. Component 0 is Z, whose exponent is 0 and whose corners are not multiplied (by 1), component 1 is 1/w: a varying
that is 1 at the three corners. The loop never ends, and a triangle's components follow at once on those of the one
before, so a triangle takes 11 clocks for each and the multiplier has no free clock.

With the polygon offset Z needs its slopes first. Such a triangle waits until the unit is empty. Its Z is not a
component: the operations are placed, as fixed ones, where the first rounds leave the units free; those rounds are
written out, and the loop follows. The next triangle may follow on that one's components as on any other's.

The differences of the corners' places come from setup_int.

Registers. Banks M and A have 64 each. A value of the loop has four of them, so that four components in flight keep
theirs, or eight if it is read later than that: bits [5:2] name the value, the round in which the component began takes
the place of bits [1:0], and bit 0 says that its bit 2 goes to bit 2. Fixed values take the rest."""

import os
import random
import sys

LW_MUL, LW_ADD, LW_AUX, LQ = 8, 10, 5, 3  # issue to register; quantizer (setup_ucode.py)
LE_AUX, LR_E = 4, 3  # E written after the last of a group; read by a scaling
II = 11
FIXED = 15  # stage of an operation outside the loop
START = 88  # with the polygon offset; the loop is at 0
TAGS = 11  # stages for which setup_prog.sv keeps the components

BANK_IN, BANK_M, BANK_A, BANK_VAR = range(4)
REL = 1 << 6
# bank IN: {vertex, component} and, from 96, {vertex, field} and constants
IN_P, IN_Q, IN_Z, IN_RHW = range(4)
IN_D = 108  # Q1 - Q0, Q2 - Q0, P1 - P0, P2 - P0
IN_INV, IN_POF, IN_POU, IN_ONE, IN_SIXTEEN = range(112, 117)
D = [(BANK_IN, IN_D + k) for k in range(4)]
BANKS = ("mul",), ("add", "scale", "vmax")  # what is written to M, to A
X_FIRST, X_ACC, X_LAST_E, X_LAST_V, X_SCALE = range(1, 6)

FIELDS = [
    ("mv", 1), ("ma", 9), ("mb", 9), ("md", 6), ("mw", 1), ("mq", 1), ("mj", 2), ("ms", 4),
    ("av", 1), ("asub", 1), ("aa", 9), ("ab", 9), ("ad", 6), ("aw", 1), ("aq", 1), ("aj", 2), ("as", 4),
    ("xo", 3), ("xa", 9), ("xd", 6), ("xw", 1), ("xs", 4),
    ("rnd", 1),  # last instruction of a round
    ("jmp", 1),  # the instruction after the next one is the loop's first
]
WIDTH = sum(w for _, w in FIELDS)


def vin(v, field):
    return 96 + 4 * v + field


class Op:
    def __init__(self, kind, args, sub=False, quant=None, after=None):
        self.kind, self.args, self.sub, self.quant, self.after = kind, args, sub, quant, after
        self.t = self.reg = None
        self.reads = []  # operations that read the result

    def wedge(self):
        return self.t + {"mul": LW_MUL, "add": LW_ADD, "scale": LW_AUX, "vmax": LW_AUX + 1}[self.kind]


class Graph:
    def __init__(self):
        self.ops = []

    def op(self, *a, **k):
        o = Op(*a, **k)
        self.ops.append(o)
        for j, x in enumerate(o.args):
            if isinstance(x, Op):
                x.reads.append((o, j if o.kind in ("emax", "vmax") else 0))
        return o

    def mul(self, a, b, quant=None):
        return self.op("mul", (a, b), quant=quant)

    def add(self, a, b, quant=None):
        return self.op("add", (a, b), quant=quant)

    def sub(self, a, b, quant=None):
        return self.op("add", (a, b), sub=True, quant=quant)

    def plane(self, u, d, quant=True):
        """SPEC §9.3.5 in its order. d: the differences dq1, dq2, dp1, dp2"""
        dq1, dq2, dp1, dp2 = d
        inv, p0, q0 = (BANK_IN, IN_INV), (BANK_IN, vin(0, IN_P)), (BANK_IN, vin(0, IN_Q))
        du1, du2 = self.sub(u[1], u[0]), self.sub(u[2], u[0])
        c1 = self.mul(self.sub(self.mul(du1, dq2), self.mul(du2, dq1)), inv, 1 if quant else None)
        c2 = self.mul(self.sub(self.mul(du2, dp1), self.mul(du1, dp2)), inv, 2 if quant else None)
        if quant:
            self.sub(u[0], self.add(self.mul(c1, p0), self.mul(c2, q0)), 0)
        return c1, c2


def fixed_graph():
    """Z with the polygon offset"""
    g = Graph()
    z = [(BANK_IN, vin(v, IN_Z)) for v in range(3)]
    c1, c2 = g.plane(z, D, quant=False)
    m = g.mul(g.op("vmax", (c1, c2)), (BANK_IN, IN_SIXTEEN))
    o = g.add(g.mul((BANK_IN, IN_POF), m), g.mul((BANK_IN, IN_POU), (BANK_IN, IN_ONE)))
    g.plane([g.add(a, o) for a in z], D)
    return g


def loop_graph():
    """One component: times 1/w, scaled by the largest exponent, its plane"""
    g = Graph()
    sw = [g.mul((BANK_VAR, v), (BANK_IN, vin(v, IN_RHW))) for v in range(3)]
    e = g.op("emax", tuple(sw))
    g.plane([g.op("scale", (s,), after=e) for s in sw], D)
    return g


def earliest(o, known):
    """First clock at which the operands of o are there. Operations outside `known` are not waited for."""
    t = 0
    for j, x in enumerate(o.args):
        if isinstance(x, Op) and x in known:
            if x.t is None:
                return None
            t = max(t, x.wedge() + 1 - (j if o.kind in ("emax", "vmax") else 0))
    if o.after:
        if o.after.t is None:
            return None
        t = max(t, o.after.t + 2 + LE_AUX + 1 - LR_E)
    return t


def resources(o, t):
    """(unit or port, clock) pairs o takes if it issues at t"""
    if o.kind in ("mul", "add"):
        lw = LW_MUL if o.kind == "mul" else LW_ADD
        r = [(o.kind, t)]
        if o.quant is not None:
            r.append(("rec", t + lw + LQ))
        if o.kind == "add" and o.reads:
            r.append(("wa", t + lw))
        return r
    n = {"scale": 1, "vmax": 2, "emax": 3}[o.kind]
    r = [("aux", t + k) for k in range(n)]
    return r + ([("wa", t + n - 1 + LW_AUX)] if o.kind != "emax" else [])


def place(g, busy, key, rng, limit):
    """List schedule of g. busy: set of taken resources, key: clock to slot. The last issue, or None"""
    height = {}
    for o in reversed(g.ops):
        users = [c for c, _ in o.reads] + [c for c in g.ops if c.after is o]
        height[o] = {"mul": 9, "add": 11}.get(o.kind, 6) + max((height[c] for c in users if c in height), default=0)
        o.t = None
    left, known = list(g.ops), set(g.ops)
    while left:
        avail = [(o, e) for o in left for e in [earliest(o, known)] if e is not None]
        o, t = max(avail, key=lambda x: height[x[0]] + rng.random() * 12 - x[1] * 0.2)
        while any((u, key(c)) in busy for u, c in resources(o, t)):
            t += 1
            if t > limit:
                return None
        o.t = t
        busy.update((u, key(c)) for u, c in resources(o, t))
        left.remove(o)
    return max(o.t for o in g.ops)


def loop_registers(ops):
    """Four or eight registers for each value of one bank. The number used, None if a value is read too late"""
    at = 0
    for o in sorted(ops, key=lambda o: -life(o)):
        n = 4 if life(o) < 4 * II else 8
        if life(o) >= n * II:
            return None
        o.reg = at | n >> 3
        at += n
    return at


def life(o):
    return max(c.t + j for c, j in o.reads) - o.wedge()


def registers(ops, first, count):
    """Registers of fixed values in one bank. False if there are too few"""
    ends = []
    for o in sorted(ops, key=lambda o: o.wedge()):
        last = max(c.t + j for c, j in o.reads)
        for r, e in enumerate(ends):
            if e < o.wedge():
                o.reg, ends[r] = first + r, last
                break
        else:
            o.reg = first + len(ends)
            ends.append(last)
    return len(ends) <= count


def source(x, loop):
    if isinstance(x, Op):
        return (BANK_M if x.kind == "mul" else BANK_A) << 7 | (REL | x.reg if x in loop else x.reg)
    return x[0] << 7 | x[1]


def fields(o, loop, stage):
    reg = o.reg or 0
    a = [source(x, loop) for x in o.args]
    q, w = o.quant is not None, int(bool(o.reads))
    if o.kind == "mul":
        return [dict(mv=1, ma=a[0], mb=a[1], md=reg, mw=w, mq=int(q), mj=o.quant or 0, ms=stage)]
    if o.kind == "add":
        return [dict(av=1, asub=int(o.sub), aa=a[0], ab=a[1], ad=reg, aw=w, aq=int(q), aj=o.quant or 0, **{"as": stage})]
    ops = {"scale": [X_SCALE], "vmax": [X_FIRST, X_LAST_V], "emax": [X_FIRST, X_ACC, X_LAST_E]}[o.kind]
    return [
        dict(xo=x, xa=a[k], xd=reg, xw=int(o.kind != "emax" and k == len(ops) - 1), xs=stage) for k, x in enumerate(ops)
    ]


def build(tries=3000):
    """(instructions at their addresses, clocks from a component's start to its last word, (start, rounds, end) of the
    program with the offset)"""
    rng, best = random.Random(1), None
    for _ in range(tries):
        g = loop_graph()
        end = place(g, set(), lambda c: c % II, rng, 200)
        if end is None or best and end >= best[0]:
            continue
        if None in [loop_registers([o for o in g.ops if o.kind in kinds and o.reads]) for kinds in BANKS]:
            continue
        best = end, {i: o.t for i, o in enumerate(g.ops)}
    end, times = best
    done = None
    for start in range(200):
        for _ in range(40):
            fg, lg = fixed_graph(), loop_graph()
            for i, o in enumerate(lg.ops):
                o.t = times[i] + start
            loop = set(lg.ops)
            taken = {(u, c + II * k) for o in lg.ops for u, c in resources(o, o.t) for k in range(40)}
            last = place(fg, taken, lambda c: c, rng, start + end)
            if last is None:
                continue
            used = [loop_registers([o for o in lg.ops if o.kind in kinds and o.reads]) for kinds in BANKS]
            free = [o for o in fg.ops if o.reads]
            if all(registers([o for o in free if o.kind in k], n, 64 - n) for k, n in zip(BANKS, used)):
                done = True
                break
        if done:
            break
    assert all(o.wedge() < start + end + LW_ADD for o in fg.ops), "Z ends after a triangle without varyings"
    rounds = (last - start) // II + 1
    size = start + rounds * II
    assert START + size <= 256
    words = [{} for _ in range(size)]
    for o in fg.ops:
        for k, f in enumerate(fields(o, loop, FIXED)):
            words[o.t + k].update(f)
    body = [{} for _ in range(II)]
    for o in lg.ops:
        for k, f in enumerate(fields(o, loop, 0)):
            stage, slot = divmod(o.t - start + k, II)
            f = {n: stage if n in ("ms", "as", "xs") else v for n, v in f.items()}
            assert not body[slot].keys() & f.keys() and stage < TAGS
            body[slot].update(f)
            for r in range(stage, rounds):
                w = words[start + r * II + slot]
                assert not w.keys() & f.keys(), "a fixed operation in a place of the loop"
                w.update(f)
    for r in range(rounds):
        words[start + r * II + II - 1]["rnd"] = 1
    words[-2]["jmp"] = 1
    body[-1]["rnd"] = body[-2]["jmp"] = 1
    rom = {START + k: w for k, w in enumerate(words)}
    rom.update(enumerate(body))
    return rom, end + LW_ADD + LQ, (start, rounds, start + end + LW_ADD + LQ)


def encode(ins):
    w = at = 0
    for name, width in FIELDS:
        v = ins.get(name, 0)
        assert 0 <= v < 1 << width, (name, v)
        w |= v << at
        at += width
    return w


def main():
    folder = sys.argv[1] if len(sys.argv) > 1 else "."
    rom, latency, (start, rounds, end) = build()
    with open(os.path.join(folder, "setup_prog.hex"), "w") as f:
        f.writelines("%0*x\n" % ((WIDTH + 3) // 4, encode(rom.get(k, {}))) for k in range(256))
    print("a component every %d clocks, Z and 1/w among them, each done after %d" % (II, latency))
    print(
        "with polygon offset: loop from clock %d, %d rounds written out, %d + %d n clocks for n components"
        % (start, rounds, end, II)
    )


if __name__ == "__main__":
    main()
