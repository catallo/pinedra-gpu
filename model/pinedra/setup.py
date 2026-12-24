"""Triangle setup (SPEC §9.3).

Input: three vertices as decoded dicts (see gpu.decode_vertex), the state
snapshot and the framebuffer size.  Output: a SetupRecord with exact integer
edge functions and quantized attribute planes, or None if the triangle is
discarded.
"""

import math

from . import f32 as F
from .fixed import quantize
from .state import CULL

# Plane classes and their fraction bits (SPEC §9.3.5)
FRAC_Z = 8
FRAC_W = 31
FRAC_T = 31          # texture coordinates AND fog (class C uses the T construction)
FRAC_A = 17          # colors, screen-linear (class A, D28)
A_SLOPE_BITS = 26   # class A slopes: SAT_26, just under 256 codes per 1/16 px (§9.3.7)

SAMPLE_OFFSETS_1X = ((128, 128),)
SAMPLE_OFFSETS_2X = ((64, 64), (192, 192))      # (-4,-4), (4,4) in 1/16 px around the center (D29)


class Plane:
    __slots__ = ("c0", "c1", "c2", "f")

    def __init__(self, c0, c1, c2):
        self.c0, self.c1, self.c2 = c0, c1, c2

    def eval(self, dx, dy):
        """Exact 64-bit intermediate P = C0 + C1*dx + C2*dy (SPEC §9.6)."""
        p = self.c0 + self.c1 * dx + self.c2 * dy
        lo, hi = -(1 << 63), (1 << 63) - 1
        return lo if p < lo else hi if p > hi else p


class SetupRecord:
    __slots__ = ("er", "dedx", "dedy", "top_left", "rx", "ry", "bbox",
                 "z", "color", "fog", "w", "ew", "tex", "state", "flags")

    def __init__(self):
        self.tex = {}      # stage -> (plane_s, plane_t, E_s)


def plane_f32(u, p, q, inv_area):
    """SPEC §9.3.5, evaluated in the written order with one rounding per op."""
    du1 = F.sub(u[1], u[0])
    du2 = F.sub(u[2], u[0])
    dq1 = F.sub(q[1], q[0])
    dq2 = F.sub(q[2], q[0])
    dp1 = F.sub(p[1], p[0])
    dp2 = F.sub(p[2], p[0])
    c1 = F.mul(F.sub(F.mul(du1, dq2), F.mul(du2, dq1)), inv_area)
    c2 = F.mul(F.sub(F.mul(du2, dp1), F.mul(du1, dp2)), inv_area)
    c0 = F.sub(u[0], F.add(F.mul(c1, p[0]), F.mul(c2, q[0])))
    return c0, c1, c2


def make_plane(u, p, q, inv_area, frac):
    c0, c1, c2 = plane_f32(u, p, q, inv_area)
    p = Plane(quantize(c0, frac), quantize(c1, frac), quantize(c2, frac))
    p.f = (c0, c1, c2)  # what a record of the ES2 profile keeps
    return p


def setup_triangle(v, state, fb_w, fb_h, flags, tex_enabled):
    """v: list of three decoded vertices.  Returns SetupRecord or None."""
    x = [vi["x"] for vi in v]
    y = [vi["y"] for vi in v]

    # 9.3.1 area
    a2 = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0])
    if a2 == 0:
        return None
    gl_ccw = a2 < 0          # the cross product changes sign under the y flip: GL CCW <=> A2 < 0 here
    if a2 < 0:
        v = [v[0], v[2], v[1]]
        x = [vi["x"] for vi in v]
        y = [vi["y"] for vi in v]
        a2 = -a2

    # 9.3.2 culling
    cull = state.r(CULL)
    mode = cull & 3
    front = gl_ccw != bool(cull & 4)
    if mode == 3 or (mode == 1 and not front) or (mode == 2 and front):
        return None

    # 9.3.3 bounding box and reference point
    sx0, sy0, sx1, sy1 = state.scissor
    bb_x0 = max(min(x) >> 8, sx0, 0)
    bb_y0 = max(min(y) >> 8, sy0, 0)
    bb_x1 = min(-((-(max(x) + 1)) >> 8), sx1, fb_w)
    bb_y1 = min(-((-(max(y) + 1)) >> 8), sy1, fb_h)
    if bb_x1 <= bb_x0 or bb_y1 <= bb_y0:
        return None
    rx, ry = bb_x0 << 8, bb_y0 << 8

    rec = SetupRecord()
    rec.rx, rec.ry = rx, ry
    rec.bbox = (bb_x0, bb_y0, bb_x1, bb_y1)
    rec.state = state
    rec.flags = flags

    # 9.3.4 edge coefficients
    er, dedx, dedy, top_left = [], [], [], []
    for e in range(3):
        a = (e + 1) % 3
        b = (e + 2) % 3
        dxe = x[b] - x[a]
        dye = y[b] - y[a]
        # E_e(x, y) = dxe*(y - ya) - dye*(x - xa)
        er.append(dxe * (ry - y[a]) - dye * (rx - x[a]))
        dedx.append(-dye)
        dedy.append(dxe)
        top_left.append((dye == 0 and dxe > 0) or dye < 0)
    rec.er, rec.dedx, rec.dedy, rec.top_left = er, dedx, dedy, top_left

    # 9.3.5 attribute planes
    p = [F.f32((xi - rx) / 16.0) for xi in x]
    q = [F.f32((yi - ry) / 16.0) for yi in y]
    a2f = F.scale2(F.f32(float(a2)), -8)
    inv_area = F.div(1.0, a2f)

    # Z (with optional polygon offset, 9.3.6)
    uz = [F.f32(float(vi["z"])) for vi in v]
    pof = state.r(0x04)
    pou = state.r(0x05)
    if pof != 0 or pou != 0:
        import struct
        factor = F.f32(struct.unpack("<f", struct.pack("<I", pof))[0])
        units = F.f32(struct.unpack("<f", struct.pack("<I", pou))[0])
        c0, c1, c2 = plane_f32(uz, p, q, inv_area)
        m = F.mul(max(abs(c1), abs(c2)), 16.0)
        offset = F.add(F.mul(factor, m), F.mul(units, 1.0))
        uz = [F.add(u, offset) for u in uz]
    rec.z = make_plane(uz, p, q, inv_area, FRAC_Z)

    # 1/w (class W)
    rhw = [vi["rhw"] for vi in v]
    ew = F.exponent(max(rhw))
    uw = [F.scale2(r, -ew) for r in rhw]
    rec.w = make_plane(uw, p, q, inv_area, FRAC_W)
    rec.ew = ew

    # colors (class A: the vertex values themselves, screen-linear, D28) and fog (class C:
    # perspective-correct, the same construction as T). A color keeps the (plane, exponent) shape of
    # the record, its exponent 0 and unused.
    def a_plane(values):
        u = [F.f32(float(val)) for val in values]
        c0, c1, c2 = plane_f32(u, p, q, inv_area)

        return (Plane(quantize(c0, FRAC_A), quantize(c1, FRAC_A, A_SLOPE_BITS), quantize(c2, FRAC_A, A_SLOPE_BITS)), 0)

    def c_plane(values):
        cw = [F.mul(F.f32(float(val)), vi["rhw"]) for val, vi in zip(values, v)]
        mag = max(cw)
        ec = F.exponent(mag) if mag > 0.0 else 0
        uc = [F.scale2(a, -ec) for a in cw]
        return (make_plane(uc, p, q, inv_area, FRAC_T), ec)

    rec.color = [a_plane([vi[ch] for vi in v]) for ch in ("r", "g", "b", "a")]
    rec.fog = c_plane([vi["fog"] for vi in v])

    # texture coordinates (class T)
    for stage in range(2):
        if not tex_enabled[stage]:
            continue
        planes = []
        for key in ("s", "t"):
            sw = [F.mul(vi[key][stage], vi["rhw"]) for vi in v]
            mag = max(abs(a) for a in sw)
            es = F.exponent(mag) if mag > 0.0 else 0
            us = [F.scale2(a, -es) for a in sw]
            planes.append((make_plane(us, p, q, inv_area, FRAC_T), es))
        rec.tex[stage] = (planes[0][0], planes[1][0], planes[0][1], planes[1][1])
    return rec
