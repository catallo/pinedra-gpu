"""Random tests for rtl/es2/f24_lane.sv: gen_vectors.py COUNT SEED FILE"""

import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2 import f24

EDGE = [0, 0x800000, 0x3F0000, 0xBF0000, 0x7FFFFF, 0xFFFFFF, 0x010000, 0x810000, 0x00FFFF, 0x3EFFFF, 0x4F0000, 0xCE0001]
R = random.Random(int(sys.argv[2]))


def value(base=None):
    k = R.random()
    if k < 0.1:
        return R.choice(EDGE)
    if k < 0.3:
        return R.getrandbits(24)
    if base is not None and k < 0.5:
        return base ^ R.choice([0, 0x800000, 1, 0x800001, 0x10000, 0x810000])
    return R.getrandbits(1) << 23 | R.randint(52, 80) << 16 | R.getrandbits(16)


with open(sys.argv[3], "w") as out:
    for _ in range(int(sys.argv[1])):
        op, sat = R.choice([0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7]), R.random() < 0.2
        a = value()
        b = value(a)
        c = value(f24.mad(a, b, 0)) if op == 0 else value(a)  # often close to the product: cancellation
        word = op << 100 | int(sat) << 96 | a << 72 | b << 48 | c << 24 | f24.lane(op, sat, a, b, c)
        out.write("%026x\n" % word)
