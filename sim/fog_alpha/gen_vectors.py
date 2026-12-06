#!/usr/bin/env python3
"""Vectors for fog_alpha from the model's apply_fog and alpha_test."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.texenv import apply_fog, alpha_test                                  # noqa: E402
from pinedra.state import StateSnapshot, RESET_VALUES, NUM_REGS, FOG, FOG_COLOR, ALPHA_TEST, rgba_pack  # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 50000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
rnd = random.Random(seed)
with open(sys.argv[3] if len(sys.argv) > 3 else "vectors.txt", "w") as out:
    for n in range(count):
        regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
        regs[FOG] = int(rnd.random() < 0.7)
        regs[FOG_COLOR] = rnd.randrange(1 << 24)
        regs[ALPHA_TEST] = int(rnd.random() < 0.5) | (rnd.randrange(8) << 1) | (rnd.randrange(256) << 8)
        st = StateSnapshot(regs, (None, None), None)
        c = tuple(rnd.choice([0, 255, rnd.randrange(256)]) for _ in range(4))
        f = rnd.choice([0, 255, rnd.randrange(256)])
        r = apply_fog(st, c, f)
        keep = alpha_test(st, r[3])
        out.write("%08x %08x %08x %08x %02x %d %08x\n" % (regs[FOG], regs[FOG_COLOR], regs[ALPHA_TEST],
                                                      rgba_pack(*c), f, int(keep), rgba_pack(*r)))
print("%d vectors" % count)
