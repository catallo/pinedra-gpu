"""24-bit float (1 sign, 7 exponent, 16 mantissa bits, bias 63), bit-exact model of rtl/f24_lane.sv.

No infinities, NaNs or subnormals: exponent 0 is zero, overflow clamps to the largest value.
The product keeps 20 bits and the aligned operand 24; bits below are dropped. The sum is rounded half up."""

MAX, ONE, BIAS = 0x7FFFFF, 0x3F0000, 63
MAD, MIN, MAXOP, SEL, SLT, SGE, FLR, MUL = range(8)


def enc(x):
    """Nearest 24-bit float to a Python float."""
    import math

    if x == 0:
        return 0
    s = 0x800000 if x < 0 else 0
    if abs(x) > 1e30:
        return s | MAX
    m, e = math.frexp(abs(x))
    m = int(m * (1 << 17) + 0.5)
    e += BIAS - 1
    if m == 1 << 17:
        m >>= 1
        e += 1
    if e <= 0:
        return 0
    if e > 127:
        return s | MAX
    return s | e << 16 | (m & 0xFFFF)


def dec(v):
    e = v >> 16 & 127
    return 0.0 if e == 0 else (-1.0 if v >> 23 else 1.0) * (1 + (v & 0xFFFF) / 65536) * 2.0 ** (e - BIAS)


def flush(v):
    return v if v >> 16 & 127 else 0


def product(a, b):
    """sign, exponent (64 more than the bias) and 20 bits of a * b. 0 has exponent 0, and no part in the sign"""
    a, b = flush(a), flush(b)
    ea, eb = a >> 16 & 127, b >> 16 & 127
    if ea == 0 or eb == 0:
        return (a ^ b) >> 23, 0, 0
    p = (0x10000 | a & 0xFFFF) * (0x10000 | b & 0xFFFF)
    top = p >> 33
    return (a ^ b) >> 23, ea + eb + 1 + top, p >> (13 + top)


def dot3(a, b):
    """a[0] * b[0] + a[1] * b[1] + a[2] * b[2], rounded once.

    The products are aligned to the largest one's exponent with 23 bits; bits below are dropped. Rounded half up if the
    sum has the first product's sign, else half down."""
    p = [product(a[k], b[k]) for k in range(3)]
    x = max(e for _, e, _ in p)
    t = sum((-1 if s != p[0][0] else 1) * ((m << 3) >> (x - e)) for s, e, m in p)
    if t == 0:
        return 0
    s = p[0][0] ^ (t < 0)
    lz = 25 - (abs(t) - (t < 0)).bit_length()
    n = (abs(t) << lz) - (t < 0)
    m = (n >> 8) + (n >> 7 & 1)
    e = x + 2 - lz - 64
    if m >> 17:
        e += 1
        m >>= 1
    if e <= 0:
        return 0
    if e > 127:
        return s << 23 | MAX
    return s << 23 | e << 16 | m & 0xFFFF


def mad(a, b, c):
    return finish(*aligned(a, b, c))


def frac(a, b, c):
    """a * b + c - floor(a * b + c), from the sum's 25 bits before it is rounded.

    A negative sum's fraction is the complement with ones from below it, 1 in the last place short of its size, so a
    tie is then rounded down (as in dot3). Below 1/4 in size it needs places the sum does not have: ones from above"""
    s, e, t = aligned(a, b, c)
    n = 150 - e  # how many of the bits are the fraction's
    low = t & (1 << max(min(n, 25), 0)) - 1
    if low == 0:
        return 0
    if not s:
        return finish(0, e, low)
    if n <= 25:
        v = ~t & (1 << n) - 1
        lz = 25 - v.bit_length()
        return rounded(0, e + 1 - lz - 64, (v + 1 << lz) - 1)
    v = (1 << 50) - 1 ^ t
    return rounded(0, 62, v << max(50 - n, 0) >> 25 & (1 << 25) - 1)


def finish(s, e, t):
    if t == 0:
        return 0
    lz = 25 - t.bit_length()
    return rounded(s, e + 1 - lz - 64, t << lz)


def rounded(s, e, n):
    m = (n >> 8) + (n >> 7 & 1)
    if m >> 17:
        e += 1
        m >>= 1
    if e <= 0:
        return 0
    if e > 127:
        return s << 23 | MAX
    return s << 23 | e << 16 | m & 0xFFFF


def aligned(a, b, c):
    """a * b + c: sign, exponent (64 more than the bias) and 25 bits, the top one a carry"""
    ea, eb, ec = (v >> 16 & 127 for v in (a, b, c))
    pz, cz = ea == 0 or eb == 0, ec == 0
    p = (0x10000 | a & 0xFFFF) * (0x10000 | b & 0xFFFF)
    top = p >> 33
    pm = (p >> (13 + top)) & 0xFFFFF
    pe = ea + eb + 1 + top  # both exponents carry 64 more than the bias
    ps, cs = (a ^ b) >> 23, c >> 23
    cm, ce = (0x10000 | c & 0xFFFF) << 3, ec + 64
    if pz and cz:
        return 0, 0, 0
    pbig = False if pz else True if cz else (pe, pm) >= (ce, cm)
    (bs, be, bm), (ss, se, sm) = ((ps, pe, pm), (cs, ce, cm))[:: 1 if pbig else -1]
    small = 0 if (pz or cz) or be - se > 23 else (sm << 4) >> (be - se)
    return bs, be, (bm << 4) - small if bs != ss else (bm << 4) + small


def lt(a, b):
    a, b = flush(a), flush(b)
    if a >> 23 != b >> 23:
        return a >> 23 == 1
    return a > b if a >> 23 else a < b


def flr(a):
    a = flush(a)
    e = a >> 16 & 127
    neg = a >> 23
    if a == 0 or e >= BIAS + 16:
        return a
    if e < BIAS:
        return 0x800000 | ONE if neg else 0
    k = BIAS + 16 - e
    frac = a & ((1 << k) - 1)
    v = a >> k << k
    return v + (1 << k) if neg and frac else v  # a carry out of the mantissa raises the exponent


def saturate(r):
    return 0 if r >> 23 else ONE if r >> 16 >= BIAS else r


def lane(op, sat, a, b, c):
    if op == MAD:
        r = mad(a, b, c)
    elif op == MUL:
        r = mad(a, b, 0)
    elif op == MIN:
        r = flush(a if lt(a, b) else b)
    elif op == MAXOP:
        r = flush(b if lt(a, b) else a)
    elif op == SEL:
        r = flush(b if flush(a) >> 23 else c)
    elif op == SLT:
        r = ONE if lt(a, b) else 0
    elif op == SGE:
        r = 0 if lt(a, b) else ONE
    else:
        r = flr(a)
    return saturate(r) if sat else r
