"""Attribute interpolation and perspective division (SPEC §9.6, §9.7)."""

from .fixed import sat_s, sat_u, floor_div_pow2
from .recip import recip
from .setup import FRAC_Z, FRAC_A


def deltas(rec, x256, y256):
    """dx, dy in 1/16 px from the reference point for a position in 1/256 px."""
    return (x256 - rec.rx) >> 4, (y256 - rec.ry) >> 4


def eval_z(rec, dx, dy):
    p = rec.z.eval(dx, dy)
    return sat_u((p + (1 << (FRAC_Z - 1))) >> FRAC_Z, 24)


# The planes carry 31 fraction bits (FRAC_W, FRAC_T); the mantissas handed to
# the perspective division keep the top 27 of them (SPEC D17: 26 fraction
# bits, one 27x27 DSP block per product).
MANT_DROP = 5


def eval_w(rec, dx, dy):
    """U1.26 mantissa of 1/w (27 bits)."""
    return sat_u(rec.w.eval(dx, dy) >> MANT_DROP, 27)


def eval_t(plane, dx, dy):
    """S1.26 mantissa of an attribute: SATS_28, i.e. the magnitude fits 27 bits
    (a single unsigned 27 x 27 product in hardware)."""
    v = plane.eval(dx, dy) >> MANT_DROP
    lim = (1 << 27) - 1
    return -lim if v < -lim else lim if v > lim else v


def reciprocal(w_mant):
    """(k, r) for a U1.26 mantissa: r = recip(w_mant << k) (§9.7.1); None if w' == 0."""
    if w_mant == 0:
        return None
    k = 27 - w_mant.bit_length()
    return k, recip(w_mant << k)


def perspective_divide(a_mant, kr, e_s, e_w):
    """Texture coordinate in S16.16 from a T mantissa and the pixel's (k, r) (§9.7.2).

    Sign-magnitude: the magnitude product is truncated, then the sign applied,
    which is what an unsigned 27x27 multiplier followed by a negate does."""
    if kr is None:
        return 0
    k, r = kr
    prod = abs(a_mant) * r                 # U2.52
    sh = k - 36 + e_s - e_w
    q = floor_div_pow2(prod, sh)
    return sat_s(-q if a_mant < 0 else q, 32)


def perspective_divide_c(c_mant, kr, e_c, e_w):
    """UNORM8 value from a C mantissa and the pixel's (k, r) (§9.7.3); negative mantissas give 0."""
    if kr is None or c_mant <= 0:
        return 0
    k, r = kr
    prod = c_mant * r                      # U2.52
    sh = k - 52 + e_c - e_w
    return sat_u((floor_div_pow2(prod, sh + 1) + 1) >> 1, 8)


def color_a(plane, dx, dy):
    """Class A: the UNORM8 color itself, rounded half up (§9.6, D28); no division."""
    return sat_u((plane.eval(dx, dy) + (1 << (FRAC_A - 1))) >> FRAC_A, 8)


def pixel_attributes(rec, px, py):
    """Interpolate everything evaluated at the pixel center (§9.6, §9.7)."""
    dx, dy = deltas(rec, (px << 8) + 128, (py << 8) + 128)
    w = eval_w(rec, dx, dy)
    kr = reciprocal(w)
    color = tuple(color_a(pl, dx, dy) for pl, _ in rec.color)
    fog = perspective_divide_c(eval_t(rec.fog[0], dx, dy), kr, rec.fog[1], rec.ew)
    tex = {}
    for stage, (ps, pt, es, et) in rec.tex.items():
        s = perspective_divide(eval_t(ps, dx, dy), kr, es, rec.ew)
        t = perspective_divide(eval_t(pt, dx, dy), kr, et, rec.ew)
        tex[stage] = (s, t)
    return color, fog, tex


def sample_depths(rec, px, py, offsets):
    out = []
    for ox, oy in offsets:
        dx, dy = deltas(rec, (px << 8) + ox, (py << 8) + oy)
        out.append(eval_z(rec, dx, dy))
    return out
