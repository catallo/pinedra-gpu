#!/usr/bin/env python3
"""Vectors for tb_texenv: random fixed-mode and COMBINE configurations and colors,
expected results from model/pinedra/texenv.py.   gen.py count seed"""
import os
import random
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.texenv import texenv_fixed, texenv_combine     # noqa: E402

n, seed = int(sys.argv[1]), int(sys.argv[2])
rng = random.Random(seed)


def col():
    k = rng.random()
    if k < 0.1:
        return tuple(rng.choice((0, 255)) for _ in range(4))
    if k < 0.2:
        return tuple(rng.choice((0, 1, 127, 128, 129, 254, 255)) for _ in range(4))
    return tuple(rng.randrange(256) for _ in range(4))


def pack(c):
    return c[0] | (c[1] << 8) | (c[2] << 16) | (c[3] << 24)


def creg():
    return (rng.randrange(8) | (rng.randrange(3) << 4) | (rng.randrange(4) << 8) | (rng.randrange(4) << 10) |
            (rng.randrange(4) << 12) | (rng.randrange(4) << 16) | (rng.randrange(4) << 18) | (rng.randrange(4) << 20))


with open("vectors.txt", "w") as f:
    for _ in range(n):
        ct, cc, cf, cp = col(), col(), col(), col()
        mode = rng.randrange(6)
        cls = rng.randrange(5)
        rr, ra = creg(), creg()
        if mode == 5:
            exp = texenv_combine(rr, ra, ct, cc, cf, cp)
        else:
            exp = texenv_fixed(mode, cls, cp, ct, cc)
        f.write("%d %d %06x %06x %08x %08x %08x %08x %08x\n" % (mode, cls, rr, ra, pack(ct), pack(cc), pack(cf),
                                                               pack(cp), pack(exp)))
print("%d vectors" % n)
