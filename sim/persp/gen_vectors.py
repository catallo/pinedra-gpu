#!/usr/bin/env python3
"""Vectors for persp_divide from the model (SPEC §9.6/§9.7 at 27 bits).
Line: p_w p_t[4] p_c[5] (mantissas {sign, 27-bit magnitude} of SATS_28(P >> 5), hex)
e_w e_t[4] e_c[5] (ints) -> s16[4] (32-bit hex) c8[5] (hex)."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.interp import reciprocal, perspective_divide, perspective_divide_c, MANT_DROP   # noqa: E402
from pinedra.fixed import sat_u   # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)
LIM = (1 << 27) - 1


def mant_w(p):
    return sat_u(p >> MANT_DROP, 27)


def mant_a(p):
    v = p >> MANT_DROP
    return -LIM if v < -LIM else LIM if v > LIM else v


def rand_p(kind):
    k = rnd.random()
    if kind == "w":
        if k < 0.03:
            return 0
        if k < 0.08:
            return rnd.randrange(1, 1 << 12)                       # tiny: large k
        if k < 0.13:
            return rnd.randrange(1 << 32, 1 << 40)                 # saturates
        if k < 0.16:
            return -rnd.randrange(1, 1 << 40)                      # negative: zero
        return rnd.randrange(1 << 20, 1 << 32)
    if k < 0.05:
        return rnd.choice([0, 1 << 32, -(1 << 32), (1 << 32) - 32, -((1 << 32) - 32), 32, -32])
    if k < 0.12:
        return rnd.randrange(-(1 << 40), 1 << 40)                 # may saturate
    if k < 0.2:
        return rnd.randrange(-(1 << 16), 1 << 16)                 # small values
    return rnd.randrange(-(1 << 32), 1 << 32)


def m28(p):
    """{sign, magnitude} as the stepper hands it over: the sign of P >> 5, the
    magnitude of the saturated mantissa (the divider zeroes a negative W)."""
    return "%07x" % (((1 << 27) if (p >> MANT_DROP) < 0 else 0) | abs(mant_a(p)))


with open(out, "w") as f:
    for n in range(count):
        ew = rnd.randrange(-12, 4)
        et = [rnd.randrange(-14, 8) for _ in range(4)]
        ec = [rnd.randrange(-14, 10) for _ in range(5)]
        pw = rand_p("w")
        pt = [rand_p("t") for _ in range(4)]
        pc = [rand_p("c") for _ in range(5)]
        kr = reciprocal(mant_w(pw))
        s16 = [perspective_divide(mant_a(p), kr, e, ew) for p, e in zip(pt, et)]
        c8 = [perspective_divide_c(mant_a(p), kr, e, ew) for p, e in zip(pc, ec)]
        f.write(" ".join([m28(pw)] + [m28(p) for p in pt] + [m28(p) for p in pc] +
                         [str(ew)] + [str(e) for e in et] + [str(e) for e in ec] +
                         ["%08x" % (v & 0xFFFFFFFF) for v in s16] + ["%02x" % v for v in c8]) + "\n")
print("%d vectors -> %s" % (count, out))
