#!/usr/bin/env python3
"""Vectors for f32_mul / f32_add from model/pinedra/f32.py: a b r as IEEE bit patterns."""
import math
import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra import f32 as F   # noqa: E402

op = sys.argv[1] if len(sys.argv) > 1 else "mul"
count = int(sys.argv[2]) if len(sys.argv) > 2 else 50000
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
out = sys.argv[4] if len(sys.argv) > 4 else "vectors_%s.txt" % op
rnd = random.Random(seed)


def bits(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def from_bits(u):
    return struct.unpack("<f", struct.pack("<I", u))[0]


def rand_f32():
    k = rnd.random()
    if k < 0.04:
        return rnd.choice([0.0, -0.0, math.inf, -math.inf, 1.0, -1.0, 0.5, 2.0, F.MAX_FINITE, -F.MAX_FINITE, F.MIN_NORMAL, 3.0, 65536.0])
    if k < 0.3:
        # setup-like magnitudes: screen coordinates / 16, attributes, reciprocals
        return F.f32(rnd.uniform(-5000, 5000))
    if k < 0.5:
        return F.f32(rnd.uniform(-1.0, 1.0))
    if k < 0.6:
        # random bit pattern with a normal exponent
        return from_bits((rnd.randrange(2) << 31) | (rnd.randrange(1, 255) << 23) | rnd.randrange(1 << 23))
    if k < 0.7:
        # near-cancellation pairs are produced by the caller; here: powers of two and ties
        return F.f32(math.ldexp(rnd.randrange(1, 1 << 24), rnd.randrange(-60, 60)))
    return F.f32(rnd.uniform(-1e6, 1e6) * 10 ** rnd.randrange(-6, 6))


with open(out, "w") as f:
    for n in range(count):
        a = rand_f32()
        if rnd.random() < 0.15 and op == "add":
            # near cancellation / exact cancellation / tie cases
            b = -a if rnd.random() < 0.3 else F.f32(-a * (1 + rnd.choice([0, 2 ** -24, 2 ** -23, 2 ** -12]) * rnd.choice([1, -1])))
        else:
            b = rand_f32()
        r = F.mul(a, b) if op == "mul" else F.add(a, b)
        f.write("%08x %08x %08x\n" % (bits(a), bits(b), bits(r)))
print("%d %s vectors -> %s" % (count, op, out))
