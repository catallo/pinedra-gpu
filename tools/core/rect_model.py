#!/usr/bin/env python3
"""What a rectangle primitive would save on a captured frame (2026-12-01, after a look at an Atomiswave
core whose renderer draws a screen-aligned sprite as one rectangle).

    rect_model.py DIR [DIR ...]

DIR holds a frame as walk_model.py reads it (ring.txt, mem.txt). Two triangles that follow each other
in a draw, share two corners and together are a rectangle with level and upright sides (four corners
on two x and two y values) are taken as one sprite. For each such pair the tile walker's work as it is
(walk_model.walk for both triangles: tile records, covered quads, empty quads left of a triangle, rows
it misses) is set against one rectangle: a record for every tile its box touches and every quad with a
covered pixel centre walked once, none empty. The quads along the diagonal, which both triangles cover
in part and so shade twice, and the empty quads on the second triangle's left are what goes. Only the
positions are read: the pairs' attributes are taken to be one plane (a sprite's affine texture
coordinates and colours), so the figures are an upper bound."""
import sys, math, importlib, os
ANY = os.environ.get("ANY") == "1"       # pairs anywhere in a draw, not only neighbours

def main():
    dirs = sys.argv[1:] or sys.exit(__doc__)
    for D in dirs:
        sys.argv = [sys.argv[0], D]
        if "walk_model" in sys.modules:
            del sys.modules["walk_model"]
        sys.path.insert(0, __file__.rsplit("/", 1)[0])
        wm = importlib.import_module("walk_model")
        report(D, wm)

def rect_walk(wm, xs, ys, sc):
    """one rectangle [x0, x1) x [y0, y1) in pixels: (records, covered quads, 0, 0)"""
    x0, x1 = min(xs), max(xs); y0, y1 = min(ys), max(ys)
    bx0 = max(int(math.floor(x0)), sc[0], 0); by0 = max(int(math.floor(y0)), sc[1], 0)
    bx1 = min(int(math.ceil(x1)), sc[2], wm.W); by1 = min(int(math.ceil(y1)), sc[3], wm.H)
    if bx1 <= bx0 or by1 <= by0:
        return (0, 0, 0, 0)
    # pixel centres inside: px + 0.5 in [x0, x1)
    cx0 = max(bx0, int(math.ceil(x0 - 0.5))); cx1 = min(bx1, int(math.ceil(x1 - 0.5)))
    cy0 = max(by0, int(math.ceil(y0 - 0.5))); cy1 = min(by1, int(math.ceil(y1 - 0.5)))
    rec = cov = 0
    for ty in range(by0 // 32, (by1 - 1) // 32 + 1):
        for tx in range(bx0 // 32, (bx1 - 1) // 32 + 1):
            rec += 1
            px0 = max(cx0, tx * 32); px1 = min(cx1, tx * 32 + 32)
            py0 = max(cy0, ty * 32); py1 = min(cy1, ty * 32 + 32)
            if px1 > px0 and py1 > py0:
                cov += ((px1 - 1) // 2 - px0 // 2 + 1) * ((py1 - 1) // 2 - py0 // 2 + 1)
    return (rec, cov, 0, 0)

def as_rect(a, b):
    """the rectangle's x and y values if triangles a and b are one level, upright rectangle, else None"""
    sa, sb = set(a), set(b)
    if len(sa) != 3 or len(sb) != 3 or len(sa & sb) != 2:
        return None
    corners = sa | sb
    xs = sorted(set(p[0] for p in corners)); ys = sorted(set(p[1] for p in corners))
    if len(corners) != 4 or len(xs) != 2 or len(ys) != 2:
        return None
    if corners != {(x, y) for x in xs for y in ys}:
        return None
    return xs, ys

def report(D, wm):
    tot = [0, 0, 0, 0]; pair_now = [0, 0, 0, 0]; pair_rect = [0, 0, 0, 0]; ntri = npair = 0
    for nd, fmt, flags, reg, sc, tris in wm.frame():
        ntri += len(tris)
        cost = [wm.walk(p, sc) for p in tris]
        for c in cost:
            for k in range(4):
                tot[k] += c[k]
        # pairs: neighbours in the draw, or with ANY=1 two triangles anywhere in the draw that share a
        # diagonal (the driver's ordered translucency sorts triangles one by one and can part a sprite's
        # two halves; an upper bound, as the triangles between them may overlap)
        used = set()
        cand = []
        if ANY:
            by_edge = {}
            for t, p in enumerate(tris):
                q = tuple(map(tuple, p))
                for e in ((q[0], q[1]), (q[1], q[2]), (q[2], q[0])):
                    by_edge.setdefault(frozenset(e), []).append(t)
            for ts in by_edge.values():
                for i in range(len(ts)):
                    for j in range(i + 1, len(ts)):
                        cand.append((ts[i], ts[j]))
        else:
            cand = [(t, t + 1) for t in range(len(tris) - 1)]
        for a, b in cand:
            if a in used or b in used:
                continue
            r = as_rect(tuple(map(tuple, tris[a])), tuple(map(tuple, tris[b])))
            if r:
                used.update((a, b))
                npair += 1
                rr = rect_walk(wm, r[0], r[1], sc)
                for k in range(4):
                    pair_now[k] += cost[a][k] + cost[b][k]
                    pair_rect[k] += rr[k]
    walked = tot[1] + tot[2] + tot[3]
    now_w = pair_now[1] + pair_now[2] + pair_now[3]; rect_w = pair_rect[1]
    print("%s: %dx%d, %d triangles, %d of them in %d rectangles (%.0f %%)" % (
        D.rstrip("/").rsplit("/", 1)[-1], wm.W, wm.H, ntri, 2 * npair, npair, 200.0 * npair / max(ntri, 1)))
    print("  frame: records %d, quads walked %d (covered %d, empty left %d, rows missed %d)" % (
        tot[0], walked, tot[1], tot[2], tot[3]))
    print("  the rectangles' pairs now: records %d, quads walked %d (covered %d, empty %d)" % (
        pair_now[0], now_w, pair_now[1], pair_now[2] + pair_now[3]))
    print("  as rectangles:            records %d, quads walked %d" % (pair_rect[0], rect_w))
    print("  saved: records %d (%.1f %% of the frame's), quads walked %d (%.1f %% of the frame's: "
          "%d shaded twice on the diagonal, %d empty)" % (
        pair_now[0] - pair_rect[0], 100.0 * (pair_now[0] - pair_rect[0]) / max(tot[0], 1),
        now_w - rect_w, 100.0 * (now_w - rect_w) / max(walked, 1),
        pair_now[1] - rect_w, pair_now[2] + pair_now[3]))

if __name__ == "__main__":
    main()
