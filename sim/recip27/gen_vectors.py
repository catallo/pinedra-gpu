#!/usr/bin/env python3
"""Vectors for recip27: w' (U1.26, 27 bits) -> k, r from the model (SPEC §9.7.1)."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.interp import reciprocal   # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)
ws = [0, 1, 2, 3, (1 << 26), (1 << 26) + 1, (1 << 27) - 1, (1 << 27) - 2, 1 << 13, (1 << 26) | (255 << 18)]
ws += [rnd.randrange(1, 1 << 27) for _ in range(count)]
ws += [rnd.randrange(1, 1 << rnd.randrange(1, 27)) for _ in range(count // 4)]   # small values, large k
with open(out, "w") as f:
    for w in ws:
        kr = reciprocal(w)
        if kr is None:
            f.write("%07x 0 0 1\n" % w)
        else:
            f.write("%07x %x %07x 0\n" % (w, kr[0], kr[1]))
print("%d vectors -> %s" % (len(ws), out))
