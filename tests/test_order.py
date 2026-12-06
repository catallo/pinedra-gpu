"""Ordered translucency by the host and window-space vertices (SPEC 4.6, 4.7, D45; driver model):
the order to the bit, its groups, cuts, limits and budget, and the driver's collection, flushes,
window origins, BGRA colors and the minimum area; window-space triangles with corners outside the
guard band cut at it (D47), plain and ordered. tools/ordtest.sh checks the C driver against it."""

import math
import struct

from pinedra import Gpu, Memory
from pinedra.commands import PACKET_WORDS
from pinedra.host import pack_vertex
from pinedra.gl import Driver
from pinedra.gl import order as ORD
from pinedra.gl.glconst import *   # noqa: F401,F403

FB, VR, TH, FENCE = 0x100000, (0x200000, 4 << 20), (0x600000, 8 << 20), 0x1000
r32 = ORD.r32
SHALLOW, DEEP, CUTS = 1.25, r32(1.05), 32.0


def corner(x, y, k, rgba=(255, 255, 255, 255), z=0.5, st=(0.0, 0.0)):
    return (r32(x), r32(y), r32(z), r32(k), r32(k)) + tuple(rgba) + (255, r32(st[0]), r32(st[1]), 0.0, 0.0)


def tri(a, b, c, state=0):
    return ((a, b, c), state)


def flat(x0, y0, x1, y1, k, k2=None):
    """A shallow triangle over the box, keys k (and k2 at its third corner)."""
    return tri(corner(x0, y0, k), corner(x1, y0, k), corner(x1, y1, k if k2 is None else k2))


def order(tris, trace=None, shallow=SHALLOW, deep=DEEP, cuts=CUTS, parts=1024.0):
    return ORD.order(tris, lambda i: False, shallow, deep, cuts, trace, parts_floor=parts)


def keys_of(drawn):
    return sorted({c[ORD.K] for cs, _ in drawn for c in cs})


# ---------------------------------------------------------------- the order


def test_order_value_and_stable_sort():
    """Order values (kmin + kmax) * 0.5 in binary32, drawn ascending; equal ones in the drawn order."""
    tris = [flat(0, 0, 1, 1, 0.5), flat(0, 0, 1, 1, 0.25), flat(2, 2, 3, 3, 0.5), flat(0, 0, 1, 1, 0.37, 0.38)]
    drawn = order(tris)
    assert [cs for cs, _ in drawn] == [tris[1][0], tris[3][0], tris[0][0], tris[2][0]]


def test_unusable_keys_draw_first_and_are_neither():
    """A key not greater than 0, not less than 10^30 or NaN: order value 0, not shallow, not deep."""
    for bad in (0.0, -1.0, math.nan, 1e30, 3e30):
        tris = [flat(0, 0, 10, 10, 0.5), tri(corner(0, 0, 0.9), corner(10, 0, bad), corner(0, 10, 0.1))]
        ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
        assert ov[1] == 0.0 and info[1] is None and not shal[1] and not dee[1], bad
        drawn = order(tris)
        assert drawn[0][0] == tris[1][0] and len(drawn) == 2, bad
    assert ORD.usable(r32(9.999999e29)) and not ORD.usable(r32(1e30))


def test_groups_join_at_the_limits():
    """A shallow triangle joins the group made last when its kmin <= the group's kmin x 1.001 and
    |kmax - the group's kmax| <= kmax x 0.001 (binary32 products), else it starts a new group."""
    lim = r32(0.5 * ORD.C1001)
    above = struct.unpack("<f", struct.pack("<I", struct.unpack("<I", struct.pack("<f", lim))[0] + 1))[0]
    for k, joined in ((lim, True), (above, False)):
        tris = [flat(0, 0, 10, 10, 0.5, 0.6), flat(50, 50, 60, 60, k, 0.6)]
        ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
        groups = ORD.make_groups(info, shal)
        assert len(groups) == (1 if joined else 2), k
        if joined:
            assert groups[0][:2] == [0.5, r32(0.6)] and groups[0][2:] == [0.0, 0.0, 60.0, 60.0]
    # kmax too far apart: groups of their own, though kmin is close
    tris = [flat(0, 0, 10, 10, 0.5, 0.5), flat(0, 0, 10, 10, 0.5, r32(0.5 * 1.0011))]
    ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
    assert len(ORD.make_groups(info, shal)) == 2
    # the group's kmax grows, and the next is measured against it
    tris = [flat(0, 0, 1, 1, 0.5, 0.5), flat(0, 0, 1, 1, 0.5, r32(0.5004)), flat(0, 0, 1, 1, 0.5, r32(0.5008))]
    ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
    groups = ORD.make_groups(info, shal)
    assert len(groups) == 1 and groups[0][1] == r32(0.5008)


def test_shallow_and_deep_thresholds():
    """Shallow when kmax <= kmin x 1.25, deep when kmax > kmin x 1.05; both at once possible."""
    tris = [flat(0, 0, 1, 1, 0.4, 0.5), flat(0, 0, 1, 1, 0.4, r32(0.4 * 1.25) + 1e-7),
            flat(0, 0, 1, 1, 0.4, r32(0.4 * r32(1.05))), flat(0, 0, 1, 1, 0.4, 0.43)]
    ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
    assert shal == [True, False, True, True] and dee == [True, True, False, True]


def test_cuts_of_a_deep_triangle():
    """The groups whose kmin lies above kmin / shallow and below kmax and whose box meets the
    triangle's give their kmin and kmax where strictly inside; sorted; parts by the cuts."""
    groups_tris = [flat(0, 0, 100, 100, 0.3), flat(0, 0, 100, 100, 0.5, 0.55), flat(200, 200, 300, 300, 0.6),
                   flat(0, 0, 100, 100, 0.7), flat(0, 0, 100, 100, 0.15)]
    deep = tri(corner(10, 10, 0.2), corner(90, 20, 0.9), corner(20, 90, 0.2))
    tris = groups_tris + [deep]
    ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
    groups = ORD.make_groups(info, shal)
    taken, kept = ORD.deep_cuts(info[5], groups, SHALLOW, 2 * len(tris) - 1)
    # 0.15 is not above 0.2 / 1.25 = 0.16; 0.6's box is apart; 0.7 lies inside
    assert kept == [r32(0.3), r32(0.5), r32(0.55), r32(0.7)]
    trace = {}
    drawn = order(tris, trace)
    assert trace["cut"] == {5: (9,)}             # m = 4 cuts: 2m + 1 = 9 triangles
    assert len(drawn) == 5 + 9
    assert set(keys_of(drawn)) >= set(kept)


def test_cuts_limit_2n_minus_1():
    """At most 2n - 1 cuts are taken, the first ones in the groups' order (a set of n triangles
    brings at most 2(n - 1): the deep triangle's own group gives none)."""
    groups = [[r32(0.2 + 0.05 * i), r32(0.22 + 0.05 * i), 0.0, 0.0, 100.0, 100.0] for i in range(10)]
    info = (r32(0.19), r32(0.9), 10.0, 10.0, 90.0, 90.0)
    taken, kept = ORD.deep_cuts(info, groups, SHALLOW, 5)
    assert taken == [groups[0][0], groups[0][1], groups[1][0], groups[1][1], groups[2][0]]
    taken, kept = ORD.deep_cuts(info, groups, SHALLOW, 100)
    assert len(taken) == 20
    # from a real set of n: n - 1 groups, each with two keys inside: 2n - 2 come up
    n = 6
    tris = [flat(0, 0, 100, 100, r32(0.2 + 0.1 * i), r32(0.24 + 0.1 * i)) for i in range(n - 1)]
    tris.append(tri(corner(10, 10, 0.19), corner(90, 20, 0.9), corner(20, 90, 0.19)))
    ov, info, shal, dee = ORD.classify(tris, SHALLOW, DEEP)
    taken, kept = ORD.deep_cuts(info[n - 1], ORD.make_groups(info, shal), SHALLOW, 2 * n - 1)
    assert len(taken) == 2 * n - 2 and len(kept) == 2 * n - 2


def test_thinning_by_1001():
    """A cut not greater than the last one kept x 1.001 (binary32) is dropped."""
    lim = r32(0.5 * ORD.C1001)
    up = struct.unpack("<f", struct.pack("<I", struct.unpack("<I", struct.pack("<f", lim))[0] + 1))[0]
    for second, kept_n in ((lim, 1), (up, 2), (r32(0.5 * 1.0005), 1)):
        groups = [[r32(0.5), r32(0.5), 0.0, 0.0, 10.0, 10.0], [second, second, 0.0, 0.0, 10.0, 10.0]]
        taken, kept = ORD.deep_cuts((r32(0.45), r32(0.9), 0.0, 0.0, 10.0, 10.0), groups, SHALLOW, 9)
        assert len(taken) == 2 and len(kept) == kept_n, second


def test_cuts_parameter_and_budget():
    """GL_ORDER_CUTS_PND: a triangle with more cuts stays whole (0: none cut). The parts' budget,
    the limit L the larger of GL_ORDER_PARTS_PND and n / 2 + 256 (D48): cut while parts + 2m + 1
    <= L, the later triangles that fit still cut (here with GL_ORDER_PARTS_PND 0, n / 2 + 256)."""
    groups_tris = [flat(0, 0, 100, 100, r32(0.25 + 0.05 * i)) for i in range(4)]
    deep = tri(corner(10, 10, 0.2), corner(90, 20, 0.9), corner(20, 90, 0.2))
    trace = {}
    order(groups_tris + [deep], trace, cuts=3.0)
    assert trace["cut"] == {}                    # four cuts, three allowed
    order(groups_tris + [deep], trace, cuts=4.0)
    assert trace["cut"] == {4: (9,)}
    order(groups_tris + [deep], trace, cuts=0.0)
    assert trace["cut"] == {}
    # the budget at its edge: 2 groups, so m = 2 and 5 parts a deep triangle; n = 67 gives
    # n + 512 = 579: 57 triangles cut (285 parts), the 58th would need 2 (285 + 5) = 580
    g2 = [flat(0, 0, 100, 100, 0.3), flat(0, 0, 100, 100, 0.3), flat(0, 0, 100, 100, 0.5), flat(0, 0, 100, 100, 0.5)]
    deeps = [tri(corner(10 + i * 0.25, 10, 0.2), corner(90, 20, 0.9), corner(20, 90, 0.2)) for i in range(63)]
    trace = {}
    drawn = order(g2 + deeps, trace, parts=0.0)
    assert len(trace["cut"]) == 57 and trace["parts"] == 285
    assert len(drawn) == 4 + 6 + 285
    # a triangle that does not fit is left whole, a later one with fewer cuts is still cut: five
    # groups (0.25 to 0.4 and 0.8) cut the big ones into 11 parts each, the small one at 0.8 into 3;
    # n = 35, n + 512 = 547: 24 big ones (264 parts), then 2 (264 + 11) = 550 does not fit, but the
    # small one's 2 (264 + 3) = 534 does
    g = [flat(0, 0, 100, 100, r32(0.25 + 0.05 * i)) for i in range(4)]
    near = [flat(0, 0, 100, 100, 0.8), flat(0, 0, 100, 100, 0.8)]
    big = [tri(corner(10, 10, 0.2), corner(90, 20, 0.9), corner(20, 90, 0.2)) for _ in range(28)]
    small = [tri(corner(10, 10, 0.7), corner(90, 20, 0.95), corner(20, 90, 0.7))]
    tris = g + near + big + small
    trace = {}
    order(tris, trace, parts=0.0)
    assert sorted(trace["cut"]) == list(range(6, 30)) + [34]
    assert trace["parts"] == 24 * 11 + 3


def test_parts_parameter():
    """GL_ORDER_PARTS_PND (D48): the budget's limit is the larger of it and n / 2 + 256, so a small
    set cuts all its deep triangles up to it (default 1024); a value below n / 2 + 256, 0 or a NaN
    leaves n / 2 + 256; a fraction counts as the real number it is (cut while parts + 2m + 1 <= L,
    go on while parts < L)."""
    g2 = [flat(0, 0, 100, 100, 0.3), flat(0, 0, 100, 100, 0.3), flat(0, 0, 100, 100, 0.5), flat(0, 0, 100, 100, 0.5)]
    deeps = [tri(corner(10 + i * 0.25, 10, 0.2), corner(90, 20, 0.9), corner(20, 90, 0.2)) for i in range(63)]
    for parts, cut in ((1024.0, 63), (0.0, 57), (float("nan"), 57), (100.0, 57), (300.0, 60), (300.5, 60),
                       (304.0, 60), (305.0, 61)):
        trace = {}
        order(g2 + deeps, trace, parts=parts)
        assert len(trace["cut"]) == cut and trace["parts"] == 5 * cut, (parts, len(trace["cut"]))
    # the default, and the parameter through the driver
    drv, _ = make()
    assert drv.order_parts == 1024.0
    drv.glOrderParameterfPND(GL_ORDER_PARTS_PND, 300.25)
    assert drv.order_parts == r32(300.25)


def test_cut_vertex_arithmetic():
    """An edge cut from the end of the smaller key, in binary64 with each result rounded to
    binary32, t and s = t kb / c not (D48): the window values, the attributes; colors rounded
    halves up."""
    a = corner(10.25, 20.5, 0.25, rgba=(0, 100, 200, 255), st=(0.0, 1.0))
    b = corner(90.75, 70.125, 0.75, rgba=(255, 50, 0, 128), st=(2.0, 0.5))
    c = r32(0.4)
    v = ORD.cut_edge(b, a, c)                    # the same vertex either way round
    assert v == ORD.cut_edge(a, b, c)
    t = (c - 0.25) / (0.75 - 0.25)
    s = t * 0.75 / c
    assert v[ORD.X] == r32(a[ORD.X] + t * (b[ORD.X] - a[ORD.X]))
    assert v[ORD.Y] == r32(a[ORD.Y] + t * (b[ORD.Y] - a[ORD.Y]))
    assert v[ORD.W] == r32(a[ORD.W] + t * (b[ORD.W] - a[ORD.W])) and v[ORD.K] == c
    assert v[ORD.R] == math.floor(0 * (1 - s) + 255 * s + 0.5)
    assert v[ORD.S0] == r32(0.0 * (1.0 - s) + 2.0 * s)
    # perspective-correct where the key is 1/w: s is the weight of b in the attribute's mean
    assert abs(s - (t * 0.75) / ((1 - t) * 0.25 + t * 0.75)) < 1e-6
    # a t rounded to binary32 first would move x here (driver 0.5.44 to 0.5.46)
    a = corner(2.544586181640625, 0.0, 0.29391491413116455)
    b = corner(54.1412467956543, 0.0, 0.676240861415863)
    c = r32(0.39331987500190735)
    t = (c - a[ORD.K]) / (b[ORD.K] - a[ORD.K])
    v = ORD.cut_edge(a, b, c)
    assert v[ORD.X] == r32(a[ORD.X] + t * (b[ORD.X] - a[ORD.X])) != r32(a[ORD.X] + r32(t) * (b[ORD.X] - a[ORD.X]))


def test_parts_keep_their_place_and_winding():
    """A cut triangle's parts take its place among equal order values, in the order made, each
    winding as the triangle; flat-shaded corners keep their colors."""
    g = [flat(0, 0, 100, 100, 0.5)]
    red = (255, 0, 0, 255)
    deep = tri(corner(10, 10, 0.3, red), corner(90, 20, 0.9, red), corner(20, 90, 0.3, red), state=7)
    drawn = order(g + [deep])
    parts = [(cs, st) for cs, st in drawn if st == 7]
    assert len(parts) == 3
    for cs, _ in parts:
        (x0, y0), (x1, y1), (x2, y2) = [(c[ORD.X], c[ORD.Y]) for c in cs]
        assert (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0) > 0
        assert all(c[ORD.R:ORD.A + 1] == red for c in cs)


# ---------------------------------------------------------------- the driver


def make(width=64, height=48):
    mem = Memory(16 << 20)
    gpu = Gpu(mem)
    drv = Driver(gpu, width, height, FB, VR, TH, FENCE, msaa=False)
    return drv, mem


def packets(drv):
    w = drv.cw.words
    out, i = [], 0
    while i < len(w):
        n = PACKET_WORDS[w[i] >> 24]
        out.append(w[i:i + n])
        i += n
    return out


def ops(drv):
    return [p[0] >> 24 for p in packets(drv)]


def window_tri(drv, pts, colors=None):
    drv.glBegin(GL_TRIANGLES)
    for i, (x, y, z, w) in enumerate(pts):
        if colors:
            drv.glColor4ub(*colors[i])
        drv.glVertex4f(x, y, z, w)
    drv.glEnd()


def unpack(v):
    x, y, zf, rhw, col, s, t = struct.unpack("<iiIfIff", v[:28])
    return x / 256.0, y / 256.0, zf & 0xFFFFFF, rhw, col


def test_window_vertices_both_origins():
    """Window-space x, y, z, rhw drawn as given: y from the bottom (GL_LOWER_LEFT) or the top."""
    for origin, expect_y in ((GL_LOWER_LEFT, 48 - 10.25), (GL_UPPER_LEFT, 10.25)):
        drv, _ = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        drv.glWindowOriginPND(origin)
        window_tri(drv, [(5.5, 10.25, 0.25, 0.5), (40.0, 10.25, 0.5, 0.125), (5.5, 40.0, 1.0, 1.0)])
        x, y, z, rhw, _ = unpack(drv.pending[0])
        assert (x, y, z, rhw) == (5.5, expect_y, round(0.25 * 16777215), 0.5), origin
        assert len(drv.pending) == 3


def test_window_vertices_dropped():
    """A corner with rhw not in (0, 10^30) or a coordinate not finite drops its triangle, and so
    does one outside the guard band beyond 2^127 from the origin or with an rhw below 2^-126
    (D47); one outside the band within them has its triangle cut at the band; the scissor is not
    cut to the viewport."""
    for bad in ((5.0, 5.0, 0.5, 0.0), (5.0, 5.0, 0.5, 1e30), (5.0, math.nan, 0.5, 0.5), (5.0, 5.0, math.inf, 0.5),
                (math.inf, 5.0, 0.5, 0.5), (2e38, 5.0, 0.5, 0.5), (5.0, -1.8e38, 0.5, 0.5), (9000.0, 5.0, 0.5, 1e-39),
                (9000.0, 5.0, 0.5, 0.0), (9000.0, 5.0, math.nan, 0.5)):
        drv, _ = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        window_tri(drv, [bad, (40.0, 10.0, 0.5, 0.5), (5.0, 40.0, 0.5, 0.5)])
        assert not drv.pending, bad
    for far in ((9000.0, 5.0, 0.5, 0.5), (5.0, -8192.0, 0.5, 0.5), (1e38, 5.0, 0.5, 0.5), (8191.999, 5.0, 0.5, 0.5),
                (5.0, 9000.0, 0.5, 2.0 ** -126)):
        drv, _ = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        window_tri(drv, [far, (40.0, 10.0, 0.5, 0.5), (5.0, 40.0, 0.5, 0.5)])
        assert drv.pending and all(abs(unpack(v)[0]) <= 8000.0 and abs(unpack(v)[1]) <= 8000.0 for v in drv.pending), far
    # a corner in the band with a subnormal rhw: drawn as before
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    window_tri(drv, [(5.0, 5.0, 0.5, 1e-39), (40.0, 10.0, 0.5, 0.5), (5.0, 40.0, 0.5, 0.5)])
    assert len(drv.pending) == 3
    drv, _ = make()
    drv.glViewport(10, 10, 20, 20)
    cut = drv.regs_shadow[0], drv.regs_shadow[1]
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    assert (drv.regs_shadow[0], drv.regs_shadow[1]) == (0, (48 << 16) | 64) != cut
    drv.glDisable(GL_WINDOW_VERTICES_PND)
    assert (drv.regs_shadow[0], drv.regs_shadow[1]) == cut


def test_bgra_color_arrays():
    """glColorPointer(GL_BGRA, GL_UNSIGNED_BYTE): each color's bytes blue, green, red, alpha."""
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glEnableClientState(GL_COLOR_ARRAY)
    drv.glVertexPointer(4, GL_FLOAT, 0, struct.pack("<12f", 1, 1, 0.5, 1, 30, 1, 0.5, 1, 1, 30, 0.5, 1))
    drv.glColorPointer(GL_BGRA, GL_UNSIGNED_BYTE, 0, struct.pack("<3I", 0x80112233, 0x40445566, 0xFF778899))
    drv.glDrawArrays(GL_TRIANGLES, 0, 3)
    cols = [unpack(v)[4] for v in drv.pending]
    assert cols == [0x80332211, 0x40665544, 0xFF998877]   # packed r | g << 8 | b << 16 | a << 24


def test_minimum_area():
    """glCullMinAreaPND: a triangle whose window cross product is less than the area is not drawn,
    whatever the culling; 0 leaves the rule as before."""
    tri4 = [(10.0, 10.0, 0.5, 1.0), (12.0, 10.0, 0.5, 1.0), (10.0, 12.0, 0.5, 1.0)]      # cross product 4
    for area, drawn in ((0.0, True), (4.0, True), (4.5, False)):
        drv, _ = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        drv.glCullMinAreaPND(area)
        window_tri(drv, tri4)
        assert bool(drv.pending) == drawn, area
    # in the polygon attribute group
    drv, _ = make()
    drv.glPushAttrib(GL_POLYGON_BIT)
    drv.glCullMinAreaPND(9.0)
    drv.glPopAttrib()
    assert drv.min_area == 0.0


def test_set_drawn_at_disable_finish_read_swap_pop():
    """The set is drawn when the capability goes off (glDisable, glPopAttrib), at glFinish, at a
    read before its frame end, and at the swap; points and lines go at once."""
    def setup():
        drv, mem = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
        window_tri(drv, [(1.0, 1.0, 0.5, 0.5), (30.0, 1.0, 0.5, 0.25), (1.0, 30.0, 0.5, 0.5)])
        return drv, mem
    drv, _ = setup()
    assert not drv.pending and len(drv.oset) == 1
    drv.glBegin(GL_LINES)
    drv.glVertex4f(1.0, 1.0, 0.5, 0.5)
    drv.glVertex4f(20.0, 5.0, 0.5, 0.5)
    drv.glEnd()
    assert drv.pending and len(drv.oset) == 1    # the line at once
    for end in ("disable", "finish", "pop"):
        drv, _ = setup()
        if end == "pop":
            drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
            drv.glPushAttrib(GL_ENABLE_BIT)
            drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
            window_tri(drv, [(1.0, 1.0, 0.5, 0.5), (30.0, 1.0, 0.5, 0.25), (1.0, 30.0, 0.5, 0.5)])
            assert drv.oset
            drv.glPopAttrib()
        elif end == "disable":
            drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
        else:
            drv.glFinish()
            assert GL_ORDERED_TRANSLUCENCY_PND in drv.enabled
        if end == "pop":                          # glPopAttrib sends the batch too
            assert not drv.oset and not drv.pending and ops(drv).count(2) == 1
        else:
            assert not drv.oset and len(drv.pending) == 3, end
    # a read: the set's draw before the read's frame end
    drv, _ = setup()
    drv.glGenTextures(1, [3])
    drv.glBindTexture(GL_TEXTURE_2D, 3)
    drv.glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 0, 0, 8, 8, 0)
    o = ops(drv)
    assert 2 in o and 4 in o and o.index(2) < o.index(4), o          # DRAW before FRAME_END
    # the swap
    drv, _ = setup()
    words = []
    drv.gpu.execute = lambda w: words.extend(w)
    drv.end_frame(render=False)
    o, i = [], 0
    while i < len(words):
        o.append(words[i] >> 24)
        i += PACKET_WORDS[words[i] >> 24]
    assert o.index(2) < o.index(4)


def test_set_states_and_registers_put_back():
    """Each triangle drawn with the state it was drawn with; the registers as they were after."""
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
    drv.glEnable(GL_BLEND)
    drv.glBlendFunc(GL_ONE, GL_ONE)
    window_tri(drv, [(1.0, 1.0, 0.5, 0.25), (30.0, 1.0, 0.5, 0.25), (1.0, 30.0, 0.5, 0.25)])    # far, additive
    drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
    window_tri(drv, [(1.0, 1.0, 0.5, 0.75), (30.0, 1.0, 0.5, 0.75), (1.0, 30.0, 0.5, 0.75)])    # near
    window_tri(drv, [(1.0, 1.0, 0.5, 0.125), (30.0, 1.0, 0.5, 0.125), (1.0, 30.0, 0.5, 0.125)])  # farthest
    blend_now = drv.regs_shadow[0x09]
    drv.cw.words = []
    drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
    drv._flush_draw()
    seq = [(p[0] >> 24, p[0] & 0xFF, p[1] if len(p) > 1 else None) for p in packets(drv)]
    draws = [i for i, s in enumerate(seq) if s[0] == 2]
    blends = [(i, s[2]) for i, s in enumerate(seq) if s[0] == 1 and s[1] == 0x09]
    # the farthest first (alpha blending, the registers' state already), the additive one, the near
    # one (alpha blending again, which the registers keep after the set)
    assert len(draws) == 3 and len(blends) == 2 and blends[0][1] != blend_now and blends[1][1] == blend_now
    assert draws[0] < blends[0][0] < draws[1] < blends[1][0] < draws[2]
    assert drv.regs_shadow[0x09] == blend_now


def test_keys_from_arrays_lists_and_clipping():
    """Keys of the program's own from the key array, glOrderKeyfPND, a display list; a vertex made
    by clipping takes the ends' keys as a value linear on the screen."""
    drv, _ = make()
    drv.glMatrixMode(GL_PROJECTION)
    drv.glFrustum(-1, 1, -0.75, 0.75, 1, 10)
    drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glEnableClientState(GL_ORDER_KEY_ARRAY_PND)
    drv.glVertexPointer(3, GL_FLOAT, 0, struct.pack("<9f", -1, -1, -2, 1, -1, -2, 0, 1, -2))
    drv.glOrderKeyPointerPND(GL_FLOAT, 0, struct.pack("<3f", 0.25, 0.375, 0.5))
    drv.glDrawArrays(GL_TRIANGLES, 0, 3)
    assert [c[ORD.K] for c in drv.oset[-1][0]] == [0.25, 0.375, 0.5]
    drv.glNewList(1, GL_COMPILE)
    drv.glDrawArrays(GL_TRIANGLES, 0, 3)
    drv.glEndList()
    drv.glDisableClientState(GL_ORDER_KEY_ARRAY_PND)
    drv.glCallList(1)
    assert [c[ORD.K] for c in drv.oset[-1][0]] == [0.25, 0.375, 0.5]
    drv.glDrawArrays(GL_TRIANGLES, 0, 3)          # no key array, no current key: 1/w
    assert [c[ORD.K] for c in drv.oset[-1][0]] == [0.5, 0.5, 0.5]
    drv.glOrderKeyfPND(0.0625)
    drv.glDrawArrays(GL_TRIANGLES, 0, 3)          # the current key
    assert [c[ORD.K] for c in drv.oset[-1][0]] == [0.0625] * 3
    # clipping at the near plane: from (key 0.5, w 2) to (key 0.25, w -1)
    a = {"clip": [0.0, 0.0, -1.0, 2.0], "key": 0.5}
    b = {"clip": [0.0, 0.0, 2.0, -1.0], "key": 0.25}
    for v in (a, b):
        v.update(eye=[0, 0, 0, 1], col=[1, 1, 1, 1], colb=[1, 1, 1, 1], fog=255, tex=[(0, 0, 1), (0, 0, 1)])
    t = 0.25
    o = Driver._lerp_vertex(a, b, t)
    wn = 2.0 + (-1.0 - 2.0) * t
    assert o["key"] == r32(0.5 + (0.25 - 0.5) * (t * -1.0 / wn))
    a["key"] = None
    o = Driver._lerp_vertex(a, b, t)
    assert o["key"] == r32(r32(0.5) + (0.25 - r32(0.5)) * (t * -1.0 / wn))
    b["key"] = None
    assert Driver._lerp_vertex(a, b, t)["key"] is None


def test_texture_changed_while_collected_keeps_its_image():
    """A texture changed (glTexSubImage2D, glTexImage2D) after triangles of the set drew with it:
    each triangle shows the image of the time it was drawn. The set binds the older image for the
    earlier triangles, and that image's block stays as it was until the frame has been drawn."""
    drv, mem = make()
    drv.glGenTextures(1, [5])
    drv.glBindTexture(GL_TEXTURE_2D, 5)
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
    drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, bytes([10] * 64))
    drv.glEnable(GL_TEXTURE_2D)
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
    window_tri(drv, [(1.0, 1.0, 0.5, 0.75), (30.0, 1.0, 0.5, 0.75), (1.0, 30.0, 0.5, 0.75)])      # near: last
    drv.glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, bytes([200] * 16))
    window_tri(drv, [(1.0, 1.0, 0.5, 0.5), (30.0, 1.0, 0.5, 0.5), (1.0, 30.0, 0.5, 0.5)])
    drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, bytes([90] * 64))
    window_tri(drv, [(1.0, 1.0, 0.5, 0.25), (30.0, 1.0, 0.5, 0.25), (1.0, 30.0, 0.5, 0.25)])     # far: first
    descs = [st[1] for st in drv.ostates]
    assert len({id(d) for d in descs}) == 3
    blocks = [bytes(mem.data[d.base:d.base + 64]) for d in descs]
    n0 = len(packets(drv))
    drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
    # far to near, each with its image: the farthest with the image bound last (no packet), then the
    # older ones
    seq = [(p[0] >> 24, p[1]) for p in packets(drv)[n0:] if p[0] >> 24 in (2, 6)]
    assert [b for op, b in seq if op == 6] == [descs[1].base, descs[0].base]
    assert [op for op, _ in seq] == [2, 6, 2, 6] and drv._bound_desc[0] is descs[0]
    drv.end_frame(render=False)
    assert [bytes(mem.data[d.base:d.base + 64]) for d in descs] == blocks


# ------------------------------------- window-space triangles cut at the guard band (D47)


def _fb_rows(drv, origin, pts):
    """A window-space corner's x and y on the framebuffer (y down), as drawn."""
    h = drv.height
    return [(x, y if origin == GL_UPPER_LEFT else h - y) for (x, y, _, _) in pts]


def _edge_dist(p, a, b):
    """The distance of point p from the line through a and b (binary64 is enough here)."""
    (px, py), (ax, ay), (bx, by) = p, a, b
    return abs((bx - ax) * (py - ay) - (by - ay) * (px - ax)) / math.hypot(bx - ax, by - ay)


def _bary(p, tri):
    """Screen barycentric coordinates of p in the triangle (fractions, exact)."""
    from fractions import Fraction as Fr
    (x, y) = (Fr(p[0]), Fr(p[1]))
    (x0, y0), (x1, y1), (x2, y2) = [(Fr(a), Fr(b)) for a, b in tri]
    d = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
    l1 = ((x - x0) * (y2 - y0) - (x2 - x0) * (y - y0)) / d
    l2 = ((x1 - x0) * (y - y0) - (x - x0) * (y1 - y0)) / d
    return 1 - l1 - l2, l1, l2


def test_far_corners_cut_at_the_band():
    """A corner millions of pixels off and one just past the band (both origins): the triangle is
    cut at +-8000 px on the framebuffer; the corners inside are packed as they are, a new corner
    lies on the triangle's edge where it crosses the band, its rhw the triangle's (linear on the
    screen) at that point, its colors and texture coordinates perspective-correct there."""
    for origin in (GL_LOWER_LEFT, GL_UPPER_LEFT):
        for far in ((3.5e6, 30.0, 0.7, 0.002), (8200.0, 30.0, 0.7, 0.25), (20.0, -2.5e6, 0.1, 0.01),
                    (-8193.0, 20.0, 0.2, 0.5)):
            pts = [(10.0, 5.0, 0.3, 0.8), far, (30.0, 44.0, 0.6, 0.6)]
            cols = [(255, 0, 0, 255), (0, 255, 0, 255), (0, 0, 255, 255)]
            drv, _ = make()
            drv.glEnable(GL_WINDOW_VERTICES_PND)
            drv.glWindowOriginPND(origin)
            drv.glBegin(GL_TRIANGLES)
            for (x, y, z, w), c in zip(pts, cols):
                drv.glColor4ub(*c)
                drv.glTexCoord2f(x / 64.0, y / 48.0)
                drv.glVertex4f(x, y, z, w)
            drv.glEnd()
            assert drv.fstats["clipped"] == 1
            fb = _fb_rows(drv, origin, pts)
            out = [unpack(v) for v in drv.pending]
            assert len(out) % 3 == 0 and len(out) >= 3, (origin, far)
            for v, packed in zip(out, drv.pending):
                x, y, z, rhw, col = v
                assert abs(x) <= 8000.0 and abs(y) <= 8000.0
                s, t = struct.unpack("<ff", packed[20:28])
                if (x, y) in ((fb[0][0], fb[0][1]), (fb[2][0], fb[2][1])):
                    continue                    # a corner inside: as given
                # a new corner: on an edge to the far corner, at the band
                assert abs(abs(x) - 8000.0) < 1 / 256 or abs(abs(y) - 8000.0) < 1 / 256
                assert min(_edge_dist((x, y), fb[1], fb[0]), _edge_dist((x, y), fb[1], fb[2])) < 0.01
                lam = _bary((x, y), fb)
                rh = sum(float(l) * p[3] for l, p in zip(lam, pts))
                # (linear on the screen; the position packed lies within 1/512 px of the corner)
                gx = sum(float(l) * p[3] for l, p in zip(_bary((x + 1, y), fb), pts)) - rh
                gy = sum(float(l) * p[3] for l, p in zip(_bary((x, y + 1), fb), pts)) - rh
                assert abs(rhw - rh) <= 1e-6 * rh + (abs(gx) + abs(gy)) / 512, (rhw, rh)
                pw = [float(l) * p[3] / rh for l, p in zip(lam, pts)]          # perspective weights
                exp_col = [sum(pw[i] * cols[i][k] for i in range(3)) for k in range(3)]
                got = [(col >> (8 * k)) & 255 for k in range(3)]
                assert all(abs(g - e) <= 1.0 for g, e in zip(got, exp_col)), (got, exp_col)
                exp_s = sum(pw[i] * pts[i][0] / 64.0 for i in range(3))
                assert abs(s - exp_s) <= 1e-4 * max(1.0, abs(exp_s)), (s, exp_s)


def test_far_triangle_wholly_outside_and_shapes():
    """A triangle with every corner outside the band on one side draws nothing; a quad whose four
    corners lie far around the window covers it (cut into the band's square); a strip's triangles
    inside the band stay as they were."""
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    window_tri(drv, [(9000.0, 5.0, 0.5, 0.5), (9500.0, 30.0, 0.5, 0.5), (1e6, 40.0, 0.5, 0.5)])
    assert not drv.pending and drv.fstats["clipped"] == 1
    drv.glBegin(GL_QUADS)
    for (x, y) in ((-1e6, -1e6), (1e6, -1e6), (1e6, 1e6), (-1e6, 1e6)):
        drv.glVertex4f(x, y, 0.5, 0.5)
    drv.glEnd()
    xy = [unpack(v)[:2] for v in drv.pending]
    assert all(abs(x) == 8000.0 or abs(y) == 8000.0 for x, y in xy)
    assert {(-8000.0, -8000.0), (8000.0, -8000.0), (8000.0, 8000.0), (-8000.0, 8000.0)} <= set(xy)
    area = sum(abs((xy[i + 1][0] - xy[i][0]) * (xy[i + 2][1] - xy[i][1]) - (xy[i + 2][0] - xy[i][0]) * (xy[i + 1][1] - xy[i][1]))
               for i in range(0, len(xy), 3)) / 2
    assert area == 16000.0 ** 2
    # a strip: its first triangle inside the band packed as at 0.5.45, the next ones cut
    ref, _ = make()
    ref.glEnable(GL_WINDOW_VERTICES_PND)
    window_tri(ref, [(5.0, 5.0, 0.5, 0.5), (40.0, 5.0, 0.5, 0.25), (5.0, 40.0, 0.5, 0.5)])
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glBegin(GL_TRIANGLE_STRIP)
    for (x, y, w) in ((5.0, 5.0, 0.5), (40.0, 5.0, 0.25), (5.0, 40.0, 0.5), (2e6, 40.0, 0.01)):
        drv.glVertex4f(x, y, 0.5, w)
    drv.glEnd()
    assert drv.pending[:3] == ref.pending and len(drv.pending) > 3


def test_band_cut_arithmetic_of_the_set():
    """order.band_cut: corners inside the band as they are; an edge cut halfway (t = 0.5) gives
    a byte of 126.5 rounded up; x, y, z the point over W, rhw 1/W, all binary32."""
    a = corner(0.0, 20.0, 0.5, rgba=(0, 10, 20, 255))
    b = corner(16000.0, 20.0, 0.5, rgba=(253, 10, 21, 255))
    c = corner(0.0, 100.0, 0.5, rgba=(0, 10, 20, 255))
    fan = ORD.band_cut((a, b, c))
    corners = {v for t in fan for v in t}
    assert a in corners and c in corners and b not in corners
    new = [v for v in corners if v not in (a, c)]
    assert len(new) == 2
    for v in new:
        assert v[ORD.X] == 8000.0 and v[ORD.R] == 127 and v[ORD.W] == r32(0.5)
        assert v[ORD.Y] in (20.0, 60.0) and v[ORD.B] == 21          # (20.5 either way)
    # perspective: the band crossed nearer the corner of the larger rhw, in its homogeneous point
    a = corner(0.0, 0.0, 0.5, rgba=(0, 0, 0, 255), st=(0.0, 0.0))
    b = corner(32000.0, 0.0, 0.125, rgba=(255, 0, 0, 255), st=(1.0, 0.0))
    c = corner(0.0, 50.0, 0.5)
    fan = ORD.band_cut((a, b, c))
    v = [v for t in fan for v in t if v[ORD.Y] == 0.0 and v[ORD.X] == 8000.0][0]
    tt = (8000.0 * 2 - 0.0) / ((8000.0 * 2 - 0.0) - (8000.0 * 8 - 32000.0 * 8))   # dp / (dp - dq), W 2 and 8
    assert v[ORD.W] == r32(1.0 / (2 * (1.0 - tt) + 8 * tt)) and v[ORD.S0] == r32(0.0 * (1.0 - tt) + 1.0 * tt)
    assert v[ORD.R] == math.floor(0 * (1.0 - tt) + 255 * tt + 0.5)
    # rhw from 2^-126 to 1: the W differ by 2^126, an edge cut next to its near end (t rounding to
    # 1 from the far one): its W the near one's, not 0
    a = corner(16000.0, 10.0, 2.0 ** -126)
    b = corner(7999.0, 10.0, 1.0)
    c = corner(7999.0, 30.0, 1.0)
    fan = ORD.band_cut((a, b, c))
    assert fan and all(0.0 < v[ORD.W] < math.inf and abs(v[ORD.X]) <= 8000.0 for t in fan for v in t)


def _ordered_far_set(drv, origin):
    """flat quads at rhw 0.8999, 0.5 and 0.25 over the window, and deep far triangles behind and
    across them"""
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glWindowOriginPND(origin)
    drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
    for w in (0.8999, 0.5, 0.25):
        drv.glBegin(GL_QUADS)
        for (x, y) in ((2.0, 2.0), (62.0, 2.0), (62.0, 46.0), (2.0, 46.0)):
            drv.glColor4ub(200, 200, 200, 128)
            drv.glVertex4f(x, y, 0.5, w)
        drv.glEnd()
    tris = [[(5.0, 5.0, 0.9, 0.9), (3e6, 20.0, 0.1, 0.01), (10.0, 44.0, 0.9, 0.9)],     # its parts far
            [(6.0, 4.0, 0.9, 0.9), (20.0, 46.0, 0.9, 0.9), (5e6, 30.0, 0.2, 0.1)],      # its nearest part inside
            [(60.0, 40.0, 0.8, 0.9), (8300.0, -50.0, 0.2, 0.05), (30.0, 3.0, 0.5, 0.3)]]
    for t in tris:
        drv.glBegin(GL_TRIANGLES)
        for i, (x, y, z, w) in enumerate(t):
            drv.glColor4ub(255 * (i == 0), 255 * (i == 1), 255 * (i == 2), 160)
            drv.glTexCoord2f(x / 64.0, y / 48.0)
            drv.glVertex4f(x, y, z, w)
        drv.glEnd()


def test_far_triangle_in_an_ordered_set():
    """Under ordered translucency a far triangle is one triangle of the set, its corners as given
    (marked far); deep, it is cut at the depths of the flat triangles in front of it; the parts
    with a corner outside the band are cut at it as they are drawn, one inside drawn as it is.
    The packets are the set's order with each far piece cut by order.band_cut."""
    for origin in (GL_LOWER_LEFT, GL_UPPER_LEFT):
        drv, _ = make()
        _ordered_far_set(drv, origin)
        assert [far for _, _, far in drv.oset] == [False] * 6 + [True] * 3
        assert drv.oset[6][0][1][ORD.X] == r32(3e6)                  # as given
        tris = [(cs, (si, far)) for cs, si, far in drv.oset]
        trace = {}
        bounds = (0.0, 0.0, float(drv.width), float(drv.height))
        drawn = ORD.order(tris, drv._ord_nothing, drv.order_shallow, drv.order_deep, drv.order_cuts, trace,
                          bounds=bounds)
        assert set(trace["cut"]) == {6, 7, 8}, trace["cut"]
        pieces = []
        for cs, (_, far) in drawn:
            pieces += ORD.band_cut(cs) if far else [cs]
        # some parts lie inside the band, some reach out of it; parts wholly beyond an edge of the
        # surface are not drawn (D48)
        every = ORD.order(tris, drv._ord_nothing, drv.order_shallow, drv.order_deep, drv.order_cuts)
        assert len(drawn) < len(every) and all(not ORD.beyond(cs, bounds) for cs, _ in drawn)
        inside = [cs for cs, (_, far) in every if far and all(abs(c[ORD.X]) < 8000 and abs(c[ORD.Y]) < 8000 for c in cs)]
        assert inside and len(inside) < sum(1 for _, (_, far) in every if far)
        assert all(ORD.band_cut(cs) == [cs] for cs in inside)
        drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
        expect = [pack_vertex(c[0], c[1], c[2], c[3], c[5:9], c[10], c[11], fog=c[9]) for t in pieces for c in t]
        assert drv.pending == expect


def test_far_triangles_ordered_on_the_cpu_the_same():
    """A program that orders its triangles on the CPU by SPEC 4.6's rule (order.py on its own
    window values, 1/w keys) and draws the parts at once gets the triangles the driver orders and
    draws: the same parts (the driver's cut at the band then from the vertices' values, the set's
    from its binary32 values and bytes), the same picture."""
    from helpers import rgb
    pictures = []
    for cpu in (False, True):
        drv, _ = make()
        gpu = drv.gpu
        drv.glEnable(GL_BLEND)
        drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
        if not cpu:
            _ordered_far_set(drv, GL_UPPER_LEFT)
            drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
        else:
            # the same set collected by a driver, ordered here as a program would, drawn at once
            col, _ = make()
            _ordered_far_set(col, GL_UPPER_LEFT)
            tris = [(cs, (si, far)) for cs, si, far in col.oset]
            drawn = ORD.order(tris, col._ord_nothing, col.order_shallow, col.order_deep, col.order_cuts)
            drv.glEnable(GL_WINDOW_VERTICES_PND)
            drv.glWindowOriginPND(GL_UPPER_LEFT)
            drv.glBegin(GL_TRIANGLES)
            for cs, _ in drawn:
                for c in cs:
                    drv.glColor4ub(*c[ORD.R:ORD.A + 1])
                    drv.glTexCoord2f(c[ORD.S0], c[ORD.T0])
                    drv.glVertex4f(c[ORD.X], c[ORD.Y], c[ORD.Z], c[ORD.W])
            drv.glEnd()
        drv.end_frame()
        pictures.append([rgb(p) for row in gpu.read_framebuffer() for p in row])
    assert pictures[0] == pictures[1]


def test_far_keys_and_minimum_area():
    """Keys of the program's own stay with a far triangle's corners in the set; the minimum area
    is taken on the triangle as given (cross products about 5.7 and 11.4 against 6), plain and
    ordered, not on the part inside the band."""
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
    drv.glBegin(GL_TRIANGLES)
    for k, p in ((0.7, (5.0, 5.0, 0.5, 0.9)), (0.01, (2e6, 20.0, 0.5, 0.05)), (0.6, (10.0, 40.0, 0.5, 0.9))):
        drv.glOrderKeyfPND(k)
        drv.glVertex4f(*p)
    drv.glEnd()
    assert [c[ORD.K] for c in drv.oset[-1][0]] == [r32(0.7), r32(0.01), r32(0.6)] and drv.oset[-1][2]
    for ordered in (False, True):
        drv, _ = make()
        drv.glEnable(GL_WINDOW_VERTICES_PND)
        if ordered:
            drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
        drv.glCullMinAreaPND(6.0)
        y1, y2 = r32(10.000002), r32(20.000004)
        window_tri(drv, [(10.0, 10.0, 0.5, 0.5), (3e6, 12.0, 0.5, 0.5), (10.0, y1, 0.5, 0.5)])
        assert not drv.pending and not drv.oset
        window_tri(drv, [(10.0, 20.0, 0.5, 0.5), (3e6, 22.0, 0.5, 0.5), (10.0, y2, 0.5, 0.5)])
        if ordered:
            assert len(drv.oset) == 1
            drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
        assert drv.pending


def test_far_points_and_lines_not_drawn():
    """A point or a segment with a vertex outside the band is not drawn (as before)."""
    drv, _ = make()
    drv.glEnable(GL_WINDOW_VERTICES_PND)
    drv.glBegin(GL_POINTS)
    drv.glVertex4f(9000.0, 5.0, 0.5, 0.5)
    drv.glEnd()
    drv.glBegin(GL_LINES)
    drv.glVertex4f(5.0, 5.0, 0.5, 0.5)
    drv.glVertex4f(2e6, 5.0, 0.5, 0.5)
    drv.glEnd()
    assert not drv.pending


def _picture(drv):
    from helpers import rgb
    drv.end_frame()
    return [rgb(p) for row in drv.gpu.read_framebuffer() for p in row]


def test_far_triangle_picture():
    """The picture: a triangle with a corner millions of pixels off (both origins, plain and
    ordered) covers exactly the pixels whose centres lie in the triangle as given (but those within
    1/50 pixel of an edge); the cut's fan, interpolated perspective-correct from its corners as
    packed, has the triangle's colors there within 0.6 of a level (the bytes' rounding); and the
    GPU draws the picture it draws of the same triangle from clip coordinates (cut at the band by
    the clipping; its interpolation across triangles 8000 pixels wide is that far off the ideal,
    up to 26 levels here, both ways alike)."""
    from fractions import Fraction as Fr
    pts = [(4.0, 3.0, 0.5, 0.9), (2.5e6, 1.2e6, 0.5, 0.004), (7.0, 45.0, 0.5, 0.6)]
    cols = [(255, 0, 0), (0, 255, 0), (0, 0, 255)]
    for origin in (GL_LOWER_LEFT, GL_UPPER_LEFT):
        # the same triangle from clip coordinates (identity matrices, the viewport the window)
        ref, _ = make()
        ref.glClearColor(0.0, 0.0, 0.0, 0.0)
        ref.glClear(GL_COLOR_BUFFER_BIT)
        ref.glBegin(GL_TRIANGLES)
        for (x, y, z, r), c in zip(pts, cols):
            w = 1.0 / r
            yg = y if origin == GL_LOWER_LEFT else ref.height - y
            ref.glColor4ub(*c, 255)
            ref.glVertex4f((2 * x / ref.width - 1) * w, (2 * yg / ref.height - 1) * w, 0.0, w)
        ref.glEnd()
        clip_pic = _picture(ref)
        for ordered in (False, True):
            drv, _ = make()
            drv.glClearColor(0.0, 0.0, 0.0, 0.0)
            drv.glClear(GL_COLOR_BUFFER_BIT)
            drv.glEnable(GL_WINDOW_VERTICES_PND)
            drv.glWindowOriginPND(origin)
            if ordered:
                drv.glEnable(GL_ORDERED_TRANSLUCENCY_PND)
            drv.glBegin(GL_TRIANGLES)
            for (x, y, z, w), c in zip(pts, cols):
                drv.glColor4ub(*c, 255)
                drv.glVertex4f(x, y, z, w)
            drv.glEnd()
            if ordered:
                drv.glDisable(GL_ORDERED_TRANSLUCENCY_PND)
            vs = [unpack(v) for v in drv.pending]
            fan = [vs[i:i + 3] for i in range(0, len(vs), 3)]
            pic = _picture(drv)
            fb = _fb_rows(drv, origin, pts)
            edges = [(fb[i], fb[(i + 1) % 3]) for i in range(3)]
            inside_n = 0
            for py in range(drv.height):
                for px in range(drv.width):
                    c = (px + 0.5, py + 0.5)
                    lam = _bary(c, fb)
                    inside = all(l >= 0 for l in lam)
                    if min(_edge_dist(c, a, b) for a, b in edges) < 0.02:
                        continue
                    got = pic[py * drv.width + px]
                    assert (got != (0, 0, 0)) == inside, (origin, ordered, px, py, got)
                    if not inside:
                        continue
                    inside_n += 1
                    wsum = sum(l * Fr(p[3]) for l, p in zip(lam, pts))
                    exp = [float(sum(l * Fr(p[3]) * col[k] for l, p, col in zip(lam, pts, cols)) / wsum) for k in range(3)]
                    for t in fan:                       # the fan's triangle the centre lies in
                        lt = _bary(c, [(v[0], v[1]) for v in t])
                        if all(l >= 0 for l in lt):
                            ws = sum(l * Fr(v[3]) for l, v in zip(lt, t))
                            fc = [float(sum(l * Fr(v[3]) * ((v[4] >> (8 * k)) & 255) for l, v in zip(lt, t)) / ws)
                                  for k in range(3)]
                            assert all(abs(f - e) <= 0.6 for f, e in zip(fc, exp)), (px, py, fc, exp)
                            break
                    else:
                        assert False, (px, py)
            assert inside_n > 300
            assert pic == clip_pic, (origin, ordered)
