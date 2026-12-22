"""Random tests for rtl/es2/f24_lane.sv: gen_vectors.py COUNT SEED FILE FILE, the second for dot products"""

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


def near(v, n):
    """v, or a value up to n steps from it"""
    return v if R.random() < 0.4 else (v & 0xFF0000) | (v + R.randint(-n, n)) & 0xFFFF


with open(sys.argv[3], "w") as out:
    for _ in range(int(sys.argv[1])):
        op, sat = R.choice([0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7]), R.random() < 0.2
        a = value()
        b = value(a)
        c = value(f24.mad(a, b, 0)) if op == 0 else value(a)  # often close to the product: cancellation
        r = f24.lane(op, sat, a, b, c)
        fr = op == 0 and R.random() < 0.5
        if fr:
            if R.random() < 0.3:  # whole numbers, halves, and a last place from them
                a, b, c = near(f24.enc(R.randint(-300, 300) / 2), 1), f24.ONE, near(f24.enc(R.randint(-300, 300) / 2), 1)
            r = f24.frac(a, b, c)
            r = f24.saturate(r) if sat else r
        word = fr << 97 | op << 100 | int(sat) << 96 | a << 72 | b << 48 | c << 24 | r
        out.write("%026x\n" % word)


with open(sys.argv[4], "w") as out:
    for _ in range(int(sys.argv[1])):
        kind, sat, dot = R.random(), R.random() < 0.1, R.random() < 0.875
        a, b = [value() for _ in range(3)], [value() for _ in range(3)]
        if kind < 0.3:  # two products that cancel, all but a few bits
            i, j = R.sample(range(3), 2)
            a[j], b[j] = near(b[i], 3) ^ 0x800000, near(a[i], 3)
        elif kind < 0.5:  # the third cancels the sum of the others
            s = f24.mad(a[0], b[0], f24.mad(a[1], b[1], 0))
            a[2], b[2] = near(s, 3) ^ 0x800000, f24.ONE
            order = R.sample(range(3), 3)
            a, b = [a[k] for k in order], [b[k] for k in order]
        elif kind < 0.6:  # few bits: exact sums and ties
            a, b = ([v & 0xFFF000 for v in w] for w in (a, b))
        elif kind < 0.7:  # the ends of the range
            e = R.choice([2, 124])
            a = [v & 0x80FFFF | e + R.randint(0, 3) << 16 for v in a]
            b = [v & 0x80FFFF | R.randint(60, 66) << 16 for v in b]
        r = f24.dot3(a, b) if dot else f24.mad(a[0], b[0], 0)
        word = 0
        for v in reversed(a):
            word = word << 24 | v
        for v in reversed(b):
            word = word << 24 | v
        out.write("%043x\n" % ((dot << 1 | sat) << 168 | word << 24 | (f24.saturate(r) if sat else r)))
