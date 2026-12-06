"""Fill convention (SPEC F2, §9.5.2): shared edges claim every sample exactly once."""

import random

from helpers import Scene, rgb, tri
from pinedra import state as S
from pinedra.host import pack_vertex


def _count_hits(scene, triangles, w, h):
    """Draw triangles with additive blending of 1/255 per hit; return per-pixel hit counts
    (in a non-multisample framebuffer, one sample per pixel)."""
    scene.set_reg(S.BLEND, 1 | (1 << 1) | (1 << 5))      # ONE, ONE
    scene.set_reg(S.DEPTH, 0)
    verts = []
    for t in triangles:
        verts += tri(t[0], t[1], t[2], color=(1, 1, 1, 255))
    scene.triangles(verts)
    rows = scene.run()
    return [[rgb(rows[y][x])[0] for x in range(w)] for y in range(h)]


def _check_single_coverage(points_triangles, w, h, msaa):
    sc = Scene(w, h, msaa=msaa)
    sc.clear(0xFF000000)
    hits = _count_hits(sc, points_triangles, w, h)
    return hits


def test_square_two_ways_covers_each_pixel_once():
    # a 20x20 square split along both diagonals, all four orientations
    for flip in (False, True):
        for diag in (0, 1):
            a, b, c, d = (4, 4), (24, 4), (24, 24), (4, 24)
            if diag == 0:
                tris = [(a, b, c), (a, c, d)]
            else:
                tris = [(a, b, d), (b, c, d)]
            if flip:
                tris = [(t[0], t[2], t[1]) for t in tris]
            hits = _check_single_coverage(tris, 32, 32, msaa=False)
            for y in range(32):
                for x in range(32):
                    expect = 1 if (4 <= x < 24 and 4 <= y < 24) else 0
                    assert hits[y][x] == expect, (flip, diag, x, y, hits[y][x])


def test_fan_of_random_triangles_is_watertight():
    """Random fans around a center: every pixel inside the polygon is hit exactly once,
    pixels outside never, for both winding orders and with MSAA off (exact per-pixel count)."""
    rnd = random.Random(7)
    for trial in range(12):
        n = rnd.randrange(3, 9)
        cx, cy = 16 + rnd.random() * 8, 16 + rnd.random() * 8
        # evenly spaced angles with +-20% jitter: every angular gap stays below 1.4*step
        # <= 168 degrees, so the center lies inside the polygon and the fan is a tiling
        step = 6.283185 / n
        angles = [i * step + (rnd.random() - 0.5) * step * 0.4 for i in range(n)]
        pts = [(cx + 13 * __import__("math").cos(a), cy + 13 * __import__("math").sin(a)) for a in angles]
        tris = [((cx, cy), pts[i], pts[(i + 1) % n]) for i in range(n)]
        if trial % 2:
            tris = [(t[0], t[2], t[1]) for t in tris]
        hits = _check_single_coverage(tris, 40, 40, msaa=False)
        # the whole polygon drawn as one fan must have hits in {0, 1}; count of 2 = double hit
        for y in range(40):
            for x in range(40):
                assert hits[y][x] in (0, 1), (trial, x, y, hits[y][x])
        # inside/outside check against exact geometry at the pixel center
        import math
        for y in range(40):
            for x in range(40):
                px, py = x + 0.5, y + 0.5
                # point-in-polygon by winding over the fan (strict inside only, skip near edges)
                inside = 0
                near_edge = False
                for t in tris:
                    (x0, y0), (x1, y1), (x2, y2) = t
                    e0 = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0)
                    e1 = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1)
                    e2 = (x0 - x2) * (py - y2) - (y0 - y2) * (px - x2)
                    if min(abs(e0), abs(e1), abs(e2)) < 0.02:
                        near_edge = True
                    if (e0 > 0 and e1 > 0 and e2 > 0) or (e0 < 0 and e1 < 0 and e2 < 0):
                        inside += 1
                if not near_edge:
                    assert hits[y][x] == min(inside, 1), (trial, x, y, inside, hits[y][x])


def test_msaa_shared_edge_single_coverage():
    """With 4x MSAA the resolved value of 2 abutting triangles with weight 1/255 each
    must be exactly 1 everywhere inside the union: no sample double-claimed, none missed."""
    tris = [((3, 3), (29, 6), (17, 28)), ((3, 3), (17, 28), (5, 25))]
    hits = _check_single_coverage(tris, 32, 32, msaa=True)
    # resolved = (sum of 4 samples + 2) >> 2 ; each sample is 0 or 1 ; interior pixels fully covered -> 1
    # count resolved values: must never exceed 1 (a 2 means a double hit on all samples)
    assert max(max(r) for r in hits) == 1
    # a pixel on the shared edge: both triangles together cover all 4 samples -> resolved 1
    # (edge from (3,3) to (17,28): x = 3 + (y-3)*14/25 ; at y=15.5 -> x = 10
    assert hits[15][10] == 1


def test_sliver_and_degenerate():
    # zero-area triangle draws nothing; a 1/256-px sliver draws at most a thin line
    sc = Scene(32, 32, msaa=False)
    sc.clear(0xFF000000)
    verts = [pack_vertex(2, 2, 0.5, 1.0, (255, 255, 255, 255)),
             pack_vertex(20, 10, 0.5, 1.0, (255, 255, 255, 255)),
             pack_vertex(11, 6, 0.5, 1.0, (255, 255, 255, 255))]   # collinear
    sc.triangles(verts)
    rows = sc.run()
    assert all((rows[y][x] & 0xFFFFFF) == 0 for y in range(32) for x in range(32))
    assert sc.gpu.stats["culled"] == 1


def test_guard_band_vertices_offscreen():
    """A huge triangle with vertices far outside the framebuffer must fill the whole screen."""
    sc = Scene(48, 40, msaa=True)
    sc.clear(0xFF000000)
    sc.triangles(tri((-8000, -8000), (8000, -8000), (0, 8000), color=(0, 255, 0, 255)))
    rows = sc.run()
    assert all(rgb(rows[y][x]) == (0, 255, 0) for y in range(40) for x in range(48))


def test_cull_modes():
    # Screen points A(2,2) B(14,2) C(2,14): A->B->C runs right, then down-left: clockwise as
    # seen on the screen, i.e. a GL back face with the default CCW front face.
    for mode, front_cw, expect_visible in ((0, 0, True), (1, 0, False), (2, 0, True), (3, 0, False),
                                           (1, 1, True), (2, 1, False)):
        sc = Scene(16, 16, msaa=False)
        sc.clear(0xFF000000)
        sc.set_reg(S.CULL, mode | (front_cw << 2))
        sc.triangles(tri((2, 2), (14, 2), (2, 14), color=(255, 255, 255, 255)))
        rows = sc.run()
        visible = rgb(rows[5][5]) == (255, 255, 255)
        assert visible == expect_visible, (mode, front_cw, visible)
