"""Tests for rtl/es2/varying_div.sv: gen_vectors.py COUNT SEED FILE

A line: whether the numbers are whole ones, the mantissa of w, four of components, four exponent differences, four
results."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2.interp import quotient
from pinedra.interp import reciprocal

TOP = (1 << 27) - 1
R = random.Random(int(sys.argv[2]))


def magnitude():
    k = R.random()
    if k < 0.05:
        return R.choice([0, 1, 2, TOP, TOP - 1, 1 << 26])
    return R.getrandbits(27) >> (0 if k < 0.6 else R.randrange(27))


def signed(m, p=0.5):
    return (R.random() < p) << 27 | m


def test():
    """w, components, exponent differences"""
    w = signed(magnitude(), 0.03)
    if R.random() < 0.2:
        # a component that is 1.0 at all corners: the plane of a/w is that of 1/w, and the result must be 1.0
        return w, [w & TOP, (w & TOP) >> 1, 1 << 27 | w & TOP, 0], [0, 1, 0, 0]
    wide = R.random() < 0.3
    shifts = [R.randrange(-290, 291) if wide else R.randrange(-20, 21) for _ in range(4)]
    if R.random() < 0.2:  # near the ends of the range of an f24
        shifts = [R.choice([-64, 64]) + R.randrange(-30, 31) for _ in range(4)]
    return w, [signed(magnitude()) for _ in range(4)], shifts


with open(sys.argv[3], "w") as out:
    for _ in range(int(sys.argv[1])):
        w, comps, shifts = test()
        whole = R.random() < 0.2  # gl_FragCoord: not divided, whatever w is
        kr = (26, 1 << 26) if whole else reciprocal(0 if w >> 27 else w & TOP)
        word = whole << 28 | w
        for a in comps:
            word = word << 28 | a
        for d in shifts:
            word = word << 10 | d & 1023
        for a, d in zip(comps, shifts):
            word = word << 24 | quotient(-(a & TOP) if a >> 27 else a, kr, d, 0)
        out.write("%070x\n" % word)
