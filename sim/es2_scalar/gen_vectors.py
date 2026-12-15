"""Random tests for rtl/es2/sh_scalar.sv: gen_vectors.py COUNT SEED FILE. Prints the largest error of each function."""

import math
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2 import f24, scalar

EDGE = [0, 0x800000, 0x3F0000, 0xBF0000, 0x400000, 0x410000, 0x7FFFFF]
EXACT = (lambda x: 1 / x, lambda x: 1 / math.sqrt(abs(x)), lambda x: 2**x, lambda x: math.log2(abs(x)))
R = random.Random(int(sys.argv[2]))
worst = [0] * 4

with open(sys.argv[3], "w") as out:
    for n in range(int(sys.argv[1])):
        op, sat = n & 3, R.random() < 0.1
        if n % 7 == 0:
            x = R.getrandbits(24)
        elif n % 101 == 0:
            x = R.choice(EDGE)
        else:
            x = R.getrandbits(1) << 23 | R.randint(50, 75) << 16 | R.getrandbits(16)
        r = scalar.scalar(op, x)
        if f24.dec(x) and r >> 16 & 127 and r & 0x7FFFFF != f24.MAX:
            want = EXACT[op](f24.dec(x))
            # log2: the absolute error where the result is under 1
            size = max(abs(want), 1) if op == scalar.LOG2 else abs(want)
            worst[op] = max(worst[op], abs(f24.dec(r) - want) / size)
        if sat:
            r = 0 if r >> 23 else f24.ONE if r >> 16 >= f24.BIAS else r
        out.write("%014x\n" % (op << 52 | int(sat) << 48 | x << 24 | r))
names = ("1/x", "1/sqrt", "2^x", "log2")
print("largest error: " + ", ".join("%s 2^%.1f" % (k, math.log2(e)) for k, e in zip(names, worst)))
