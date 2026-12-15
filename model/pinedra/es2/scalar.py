"""Scalar functions, bit-exact model of rtl/sh_scalar.sv: 0 1/x, 1 1/sqrt|x|, 2 2^x, 3 log2|x|.

One table of 4 x 256 line segments: 22-bit start value (20 fraction bits) and 16-bit slope (10 more).
To write the table as a file for $readmemh, from the folder model: python3 -m pinedra.es2.scalar FILE"""

import math
import sys
from .f24 import MAX, ONE

RCP, RSQ, EXP2, LOG2 = range(4)


def _f(op, i, n):
    if op == RCP:
        return 2 / (1 + i / 256)
    if op == RSQ:
        return (
            2 / math.sqrt((1 + (i % 128 + n) / 128) * (2 if i >= 128 else 1))
            if n
            else 2 / math.sqrt((1 + i % 128 / 128) * (2 if i >= 128 else 1))
        )
    if op == EXP2:
        return 2 ** (i / 256)
    return math.log2(1 + i / 256)


TAB = []
for _op in range(4):
    for _i in range(256):
        y0 = _f(_op, _i, 0)
        y1 = _f(_op, _i, 1) if _op == RSQ else _f(_op, _i + 1, 0)
        units = 512 if _op == RSQ else 256
        TAB.append((round(y0 * 2**20), round(abs(y1 - y0) * 2**30 / units)))
assert all(b < 1 << 22 and s < 1 << 16 for b, s in TAB)


def scalar(op, x):
    e, m, s = x >> 16 & 127, x & 0xFFFF, x >> 23
    if e == 0:
        return {RCP: MAX, RSQ: MAX, EXP2: ONE, LOG2: 0x800000 | MAX}[op]
    E = e - 63
    sign = 0
    if op == RCP:
        idx, rem, sc, sign = m >> 8, m & 255, -E - 1, s
    elif op == RSQ:
        odd = E & 1
        idx, rem, sc = odd << 7 | m >> 9, m & 511, -((E - odd) >> 1) - 1
    elif op == EXP2:
        if e >= 70:
            return 0 if s else MAX
        mag = ((0x10000 | m) << 6) >> (69 - e)
        fix = -mag if s else mag
        idx, rem, sc = fix >> 8 & 255, fix & 255, fix >> 16
    else:
        idx, rem, sc = m >> 8, m & 255, 0
    base, slope = TAB[op << 8 | idx]
    d = slope * rem >> 10
    y = base - d if op < 2 else base + d
    if op == LOG2:
        y += E << 20
        if y < 0:
            sign, y = 1, -y
        if y == 0:
            return 0
    lz = 28 - y.bit_length()
    n = y << lz
    r = (n >> 11) + (n >> 10 & 1)
    e = 63 + 7 - lz + sc
    if r >> 17:
        e += 1
        r = 0x10000
    if e <= 0:
        return 0
    if e > 127:
        return sign << 23 | MAX
    return sign << 23 | e << 16 | r & 0xFFFF


if __name__ == '__main__':
    open(sys.argv[1], 'w').writelines('%010x\n' % (b << 16 | s) for b, s in TAB)
