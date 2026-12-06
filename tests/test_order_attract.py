"""SPEC 4.6 against per-pixel sorting (D48): the translucent sets of a game's attract sequence (a port
of a game written for hardware that sorts each pixel's translucent fragments, far to near by 1/w),
ordered by the model and drawn in that order, and drawn as that hardware draws them
(pinedra/gl/truth.py, a proxy picture: each state class its own color pattern, every fragment
blended at one half). The driver's order is to come at least as close to the hardware's picture as
the port's own renderer does (its order of the same frames, ordered on the CPU). The dumps are a
commercial game's data and stay out of the repository: the tests skip without them
(PND_ORDER_DUMPS, else $PND_WORK/tmp/attract-data).

att_in.pndo: the sets the port hands to the driver; att_ref.pndo: what its own renderer draws, in
order, a cut triangle as its parts. Format PNDO version 1: per frame u32 frame, u32 n, n records of
u32 class, u32 flags, 3 x {f32 x, y, z, rhw; u32 ARGB; f32 u, v}."""

import os
import struct
import unittest

from pinedra.gl import order as ORD
from pinedra.gl import truth as T
from pinedra.host import rne

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.environ.get("PND_WORK")
DUMPS = os.environ.get("PND_ORDER_DUMPS", os.path.join(WORK, "tmp", "attract-data") if WORK else "")
r32 = ORD.r32
W, H = 640, 480                         # the port's surface (window-space vertices from the upper left)
STEP = 2                                # every second row and column


def read(name):
    path = os.path.join(DUMPS, name)
    if not os.path.exists(path):
        raise unittest.SkipTest("no %s (the game's dumps are not in the repository)" % path)
    d = open(path, "rb").read()
    assert d[:4] == b"PNDO" and struct.unpack_from("<I", d, 4)[0] == 1
    off, frames = 8, {}
    while off < len(d):
        fr, n = struct.unpack_from("<II", d, off)
        off += 8
        recs = []
        for _ in range(n):
            cls, fl = struct.unpack_from("<II", d, off)
            cs = [struct.unpack_from("<ffffIff", d, off + 8 + 28 * k) for k in range(3)]
            off += 8 + 84
            recs.append((cls, fl, cs))
        frames[fr] = recs
    return frames


def corner(p):
    """a record's corner as the set keeps it: x, y, z (in 0..1), rhw, the key (the rhw), the color's
    bytes, fog 255, the first unit's coordinates"""
    x, y, z, w, argb, u, v = p
    return (x, y, min(max(z, 0.0), 1.0), w, w, (argb >> 16) & 255, (argb >> 8) & 255, argb & 255, argb >> 24, 255,
            u, v, 0.0, 0.0)


def driver_order(recs):
    """the model's order of a handed set with the driver's parameters (the port culls by itself:
    no culling state; step 3's test of no area on the 1/256 grid)"""
    tris = [(tuple(corner(p) for p in cs), cls) for cls, fl, cs in recs]

    def nothing(i):
        (x0, y0), (x1, y1), (x2, y2) = [(rne(c[ORD.X] * 256), rne(c[ORD.Y] * 256)) for c in tris[i][0]]
        return (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0) == 0
    drawn = ORD.order(tris, nothing, r32(1.25), r32(1.05), 32.0, bounds=(0.0, 0.0, float(W), float(H)))
    return [(tuple((c[ORD.X], c[ORD.Y], c[ORD.W], c[ORD.S0], c[ORD.T0]) for c in cs), cls) for cs, cls in drawn]


def as_drawn(recs):
    return [(tuple((p[0], p[1], p[3], p[5], p[6]) for p in cs), cls) for cls, fl, cs in recs]


def errors(frames):
    handed, ref = read("att_in.pndo"), read("att_ref.pndo")
    out = {}
    for fr in frames:
        truth = T.render(as_drawn(handed[fr]), W, H, True, STEP)
        ours = T.render(driver_order(handed[fr]), W, H, False, STEP)
        theirs = T.render(as_drawn(ref[fr]), W, H, False, STEP)
        out[fr] = (T.misses(ours, truth), T.misses(theirs, truth))
    return out


def test_attract_small_sets_against_per_pixel_sorting():
    """Small sets with deep triangles across others (frames 1300, 1695 to 1704: 33 to 38 triangles,
    a sky over two characters): with the parts' budget at least GL_ORDER_PARTS_PND (1024) the
    driver's order draws every pixel as per-pixel sorting does, where the budget n / 2 + 256 alone
    (driver 0.5.46) left 4 % to 26 % of the picture off; the port's own order is off in some."""
    for fr, (ours, theirs) in errors([1300, 1695, 1700, 1702, 1704]).items():
        assert ours == 0, (fr, ours, theirs)


def test_attract_large_sets_against_per_pixel_sorting():
    """Large sets (a fight's 1,000 triangles, a stage's 1,100 to 1,200 with deep ones far past the
    screen): the driver's order no farther from per-pixel sorting than the port's own."""
    for fr, (ours, theirs) in errors([2600, 4060, 8848, 8850]).items():
        assert ours <= theirs, (fr, ours, theirs)
