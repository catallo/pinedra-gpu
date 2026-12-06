"""Reciprocal unit (SPEC §9.7.1, appendix C).

`recip(m)` takes a normalized U1.26 mantissa m in [2**26, 2**27) and returns
r ~= 2**52 / m as U1.26 in (2**25, 2**26].  The algorithm is the
specification: a 256-entry table seeds two Newton-Raphson steps with the
exact truncations written here.  Widths are 27 bits (SPEC D17) so that every
product is one 27x27 DSP block.
"""


def make_table():
    """RECIP_TABLE[i] = RNE(65536 / (1 + (i + 0.5) / 256)), 17-bit entries."""
    table = []
    for i in range(256):
        # exact rational: 65536 * 512 / (512 + 2*i + 1)
        num = 65536 * 512
        den = 512 + 2 * i + 1
        q, r = divmod(num, den)
        # round to nearest, ties to even (ties cannot occur: den is odd)
        if 2 * r > den:
            q += 1
        table.append(q)
    return table


RECIP_TABLE = make_table()


def recip(m):
    assert (1 << 26) <= m < (1 << 27), "m must be normalized U1.26"
    idx = (m >> 18) & 0xFF
    r0 = RECIP_TABLE[idx]                       # U1.16
    e = (m * r0) >> 16                           # U2.26 ~ 1.0
    r1 = (r0 * ((1 << 27) - e)) >> 16            # U1.26
    e2 = (m * r1) >> 26                          # U2.26
    r = (r1 * ((1 << 27) - e2)) >> 26            # U1.26
    if r > (1 << 27) - 1:
        r = (1 << 27) - 1
    return r


def exact_recip(m):
    """Reference: floor(2**52 / m)."""
    return (1 << 52) // m


def max_error_bits(samples=None):
    """Return the worst |recip(m) - 2**52/m| in units of 2**-26 over samples."""
    worst = 0
    if samples is None:
        samples = []
        for idx in range(256):
            for j in (0, 1, 1000, 4000, 8191, 8192, 12345):
                samples.append((1 << 26) | (idx << 18) | (j << 2))
        samples.append((1 << 27) - 1)
        samples.append(1 << 26)
    for m in samples:
        err = abs(recip(m) - exact_recip(m))
        if err > worst:
            worst = err
    return worst


if __name__ == "__main__":
    t = RECIP_TABLE
    print("RECIP_TABLE[0] =", t[0], " RECIP_TABLE[255] =", t[255])
    print("max error over sample set (units of 2^-26):", max_error_bits())
