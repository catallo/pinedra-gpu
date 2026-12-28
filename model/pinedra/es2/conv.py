"""Conversions of rtl/sh_conv.sv, bit-exact."""


def u8_to_f24(u):
    if u == 0:
        return 0
    lz = 8 - u.bit_length()
    n = (u * 0x01010101 << lz) & 0xFFFFFFFF
    m = (n >> 15) + (n >> 14 & 1)
    return (63 - lz) << 16 if m >> 17 else (62 - lz) << 16 | m & 0xFFFF


def f24_to_u8(f):
    e = f >> 16 & 127
    x = 0 if f >> 23 or e < 47 else 0x10000 if e >= 63 else (0x10000 | f & 0xFFFF) >> (63 - e)
    return (x * 255 + 0x8000) >> 16


def f24_to_s18(f):
    e = f >> 16 & 127
    m = 0x7FFFFFFF if e >= 76 else 0 if e < 45 else (0x10000 | f & 0xFFFF) << 14 >> (75 - e)
    return -m if f >> 23 else m


def s16_to_f24(s):
    if s == 0:
        return 0
    m = abs(s)
    lz = 32 - m.bit_length()
    n = m << lz
    r = (n >> 15) + (n >> 14 & 1)
    return (s < 0) << 23 | (78 - lz + (r >> 17)) << 16 | r & 0xFFFF


def f24_to_fixed(f, frac, top):
    """f24 to a whole number of 2^-frac, a half away from zero, its size at most `top` (a vertex's x, y and z, ES2 §4.1)"""
    e = f >> 16 & 127
    s = 79 - frac - e  # the mantissa's 17 bits stand for (1 to 2) * 2^(e - 63)
    m = 0x10000 | f & 0xFFFF
    m = 0 if e == 0 or s > 17 else top if s < -24 else (m >> s - 1) + 1 >> 1 if s > 0 else m << -s
    m = min(m, top)
    return -m if f >> 23 else m


def f24_to_f32(f):
    """f24 to the bits of the same binary32"""
    e = f >> 16 & 127
    return 0 if e == 0 else (f >> 23) << 31 | e + 64 << 23 | (f & 0xFFFF) << 7
