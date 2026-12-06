"""IEEE 754 binary32 arithmetic as used by triangle setup (SPEC §2, §9.3).

Rules: round-to-nearest-even, one rounding per operator, no fused
multiply-add, subnormals flushed to zero on input and output, zero results
without a sign (+0.0), NaN results +0.0.

Python floats are binary64.  For +, -, *, / with binary32 operands the
binary64 result rounded once more to binary32 equals the correctly rounded
binary32 result (the intermediate format has more than 2p+2 bits), so
`f32(a op b)` is exact binary32 semantics.
"""

import math
import struct

MIN_NORMAL = 2.0 ** -126
MAX_FINITE = struct.unpack("f", b"\xff\xff\x7f\x7f")[0]   # 3.4028234663852886e38


def f32(x):
    """Round a Python float to binary32 with FTZ.  NaN becomes +0.0, and every
    zero or subnormal result is +0.0 (zeros carry no sign, SPEC §2)."""
    if x != x:
        return 0.0
    if x == math.inf or x == -math.inf:
        return x
    try:
        r = struct.unpack("f", struct.pack("f", x))[0]
    except OverflowError:
        return math.inf if x > 0 else -math.inf
    if -MIN_NORMAL < r < MIN_NORMAL:
        return 0.0
    return r


def add(a, b):
    return f32(a + b)


def sub(a, b):
    return f32(a - b)


def mul(a, b):
    return f32(a * b)


def div(a, b):
    if b == 0.0:
        if a == 0.0:
            return 0.0
        return math.inf if (a > 0) == (math.copysign(1.0, b) > 0) else -math.inf
    return f32(a / b)


def exponent(v):
    """E such that v * 2**-E is in [0.5, 1) for positive normal v (SPEC §9.3.5)."""
    assert v > 0.0 and v != math.inf
    return math.frexp(v)[1]


def scale2(v, e):
    """Exact multiplication by 2**e (then FTZ / overflow to inf)."""
    if v == 0.0:
        return 0.0
    try:
        return f32(math.ldexp(v, e))
    except OverflowError:
        return math.inf if v > 0 else -math.inf


def is_finite(v):
    return v == v and v not in (math.inf, -math.inf)
