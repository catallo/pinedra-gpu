"""Fixed-point helpers (SPEC §2)."""

import math


def sat_s(x, bits):
    """Saturate to a `bits`-bit two's-complement range."""
    lo = -(1 << (bits - 1))
    hi = (1 << (bits - 1)) - 1
    return lo if x < lo else hi if x > hi else x


def sat_u(x, bits):
    hi = (1 << bits) - 1
    return 0 if x < 0 else hi if x > hi else x


def quantize(c, frac_bits, bits=48):
    """SAT_bits( RNE( c * 2**frac_bits ) ) for a binary32 value c (SPEC §9.3.7).

    c * 2**F is exact in binary64 (power-of-two scaling), and Python's
    round() is round-half-to-even on the exact binary value.
    """
    if c != c:
        return 0
    if c == math.inf:
        return sat_s(1 << 62, bits)
    if c == -math.inf:
        return sat_s(-(1 << 62), bits)
    v = c * (2.0 ** frac_bits)
    if v == math.inf:
        return sat_s(1 << 62, bits)
    if v == -math.inf:
        return sat_s(-(1 << 62), bits)
    return sat_s(round(v), bits)


def clz32(x):
    """Leading zeros of a 32-bit unsigned value (32 for zero)."""
    assert 0 <= x < (1 << 32)
    return 32 - x.bit_length()


def floor_div_pow2(x, sh):
    """floor(x * 2**sh) for integer x and integer sh (either sign)."""
    if sh >= 0:
        return x << sh
    return x >> (-sh)          # Python's >> floors for negative values
