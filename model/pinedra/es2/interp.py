"""Attribute interpolation and perspective division (SPEC §9.6, §9.7)."""

from . import f24
from ..interp import deltas, eval_t, eval_w, eval_z, reciprocal


def to_f24(m, e, neg=False):
    """m * 2^e, m a whole number, with the mantissa rounded to 17 bits, half up.

    A varying of 1.0 must come out as 1.0: shaders compare and convert it."""
    if m == 0:
        return 0
    n = m.bit_length()
    r = (m << 18 >> n) + 1 >> 1
    x = n - 1 + e + f24.BIAS + (r >> 17)
    if x <= 0:
        return 0
    return neg << 23 | (f24.MAX if x > 127 else x << 16 | r & 0xFFFF)


def quotient(a_mant, kr, e_s, e_w):
    """A varying as an f24 (ES2 §4): the product of mantissa and reciprocal of SPEC §9.7.2, without its S16.16 step"""
    if kr is None:
        return 0
    k, r = kr
    return to_f24(abs(a_mant) * r, k - 52 + e_s - e_w, a_mant < 0)


def depth(rec, px, py):
    return eval_z(rec, *deltas(rec, (px << 8) + 128, (py << 8) + 128))


def varyings(rec, px, py, coord, face, window=0):
    """The registers a pixel starts with. coord, face: gl_FragCoord and gl_FrontFacing follow the varyings.

    window: where the target lies in the whole picture."""
    dx, dy = deltas(rec, (px << 8) + 128, (py << 8) + 128)
    w = eval_w(rec, dx, dy)
    kr = reciprocal(w)
    out = [
        [f24.enc(c) if isinstance(c, float) else quotient(eval_t(c[0], dx, dy), kr, c[1], rec.ew) for c in v]
        for v in rec.var
    ]
    if coord:
        z = eval_z(rec, dx, dy)
        out.append(
            [
                to_f24(2 * (px + (window & 0xFFFF)) + 1, -1),
                to_f24(2 * (py + (window >> 16)) + 1, -1),
                to_f24(z, -24),
                to_f24(w, rec.ew - 26),
            ]
        )
    if face:
        out.append([f24.ONE if rec.front else 0x800000 | f24.ONE, 0, 0, f24.ONE])
    return out
