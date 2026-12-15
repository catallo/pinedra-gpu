"""Triangle setup (SPEC §9.3).

Input: three vertices as decoded dicts (see gpu.decode_vertex), the state
snapshot and the framebuffer size.  Output: a SetupRecord with exact integer
edge functions and quantized attribute planes, or None if the triangle is
discarded.
"""

import struct

from .. import f32 as F
from .state import CULL
from ..setup import FRAC_T, FRAC_W, FRAC_Z, make_plane, plane_f32


class SetupRecord:
    __slots__ = (
        "er",
        "dedx",
        "dedy",
        "top_left",
        "rx",
        "ry",
        "bbox",
        "z",
        "w",
        "ew",
        "var",
        "front",
        "state",
    )  # var: per varying, four (plane, exponent) or a constant


def setup_triangle(v, state, fb_w, fb_h, sizes):
    """v: three decoded vertices. sizes: components of each varying. Returns a SetupRecord or None."""
    x = [vi["x"] for vi in v]
    y = [vi["y"] for vi in v]

    # 9.3.1 area
    a2 = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0])
    if a2 == 0:
        return None
    gl_ccw = a2 < 0  # the cross product changes sign under the y flip: GL CCW <=> A2 < 0 here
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
    rec.front = front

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

    # varyings, all perspective-correct (ES2 §4): missing components are 0, and w is 1
    rec.var, at = [], 0
    for n in sizes:
        comps = []
        for c in range(4):
            if c >= n:
                comps.append(1.0 if c == 3 else 0.0)
                continue
            sw = [F.mul(vi["var"][at + c], vi["rhw"]) for vi in v]
            mag = max(abs(a) for a in sw)
            es = F.exponent(mag) if mag > 0.0 else 0
            comps.append((make_plane([F.scale2(a, -es) for a in sw], p, q, inv_area, FRAC_T), es))
        rec.var.append(comps)
        at += n
    return rec
