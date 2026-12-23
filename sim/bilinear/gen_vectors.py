#!/usr/bin/env python3
"""Vectors for bilinear: four RGBA8 texels and U0.8 weights -> result from the
model's lerp8_bin (SPEC §9.8.3)."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.texture import lerp8_bin, three_point   # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)


def pack(c):
    return c[0] | (c[1] << 8) | (c[2] << 16) | (c[3] << 24)


def rgba():
    k = rnd.random()
    if k < 0.1:
        return (0, 0, 0, 0)
    if k < 0.2:
        return (255, 255, 255, 255)
    return tuple(rnd.randrange(256) for _ in range(4))


with open(out, "w") as f:
    for n in range(count):
        t = [rgba() for _ in range(4)]
        fu = rnd.choice([0, 255, 128, rnd.randrange(256)])
        fv = rnd.choice([0, 255, 1, rnd.randrange(256)])
        res = []
        for c in range(4):
            top = lerp8_bin(t[0][c], t[1][c], fu)
            bot = lerp8_bin(t[2][c], t[3][c], fu)
            res.append(lerp8_bin(top, bot, fv))
        # Switch every clock as well as in runs. Keep testing the original
        # bilinear result on all vectors (also the ES2 sampler).
        mode = (n & 1) if n < count // 2 else ((n // 13) & 1)
        tri = three_point(*t, fu, fv)
        f.write("%08x %08x %08x %08x %02x %02x %08x %d %08x\n" %
                (*map(pack, t), fu, fv, pack(res), mode, pack(tri if mode else res)))
print("%d vectors -> %s" % (count, out))
