#!/usr/bin/env python3
"""walk_model.py's counts for a captured frame as it is and with its large triangles cut in the
driver's place (doc/BUDGET.md, "The boxes, and the clears again": no cut pays).

    walk_split.py DIR

The cuts are made in screen space, the new vertices on the 1/256 pixel grid: level or upright
through the middle vertex (two triangles, no slanting inner edge with the level one), or at the
three edges' midpoints (four of half the size)."""
import os, sys, math
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import walk_model as M

def snap(v):
    return (round(v[0] * 256) / 256.0, round(v[1] * 256) / 256.0)
def mid(a, b, t=0.5):
    return snap((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1])))
def bbox_px(p):
    return (max(q[0] for q in p) - min(q[0] for q in p)) * (max(q[1] for q in p) - min(q[1] for q in p))

def s_none(p, n):
    return [p]
def s_hsplit(p, n):
    """a horizontal cut through the middle vertex: two pieces sharing a horizontal edge"""
    if bbox_px(p) < n:
        return [p]
    t, m, b = sorted(p, key=lambda q: q[1])
    if b[1] - t[1] < 1 or m[1] - t[1] < 2 or b[1] - m[1] < 2:
        return [p]
    s = mid(t, b, (m[1] - t[1]) / (b[1] - t[1]))
    return [[t, m, s], [m, s, b]]
def s_vsplit(p, n):
    """a vertical cut through the middle vertex (by x)"""
    if bbox_px(p) < n:
        return [p]
    l, m, r = sorted(p, key=lambda q: q[0])
    if r[0] - l[0] < 1 or m[0] - l[0] < 2 or r[0] - m[0] < 2:
        return [p]
    s = mid(l, r, (m[0] - l[0]) / (r[0] - l[0]))
    return [[l, m, s], [m, s, r]]
def s_best_hv(p, n):
    """whichever of the two cuts gives the smaller sum of boxes, if smaller than the triangle's"""
    if bbox_px(p) < n:
        return [p]
    best = [p]; bb = bbox_px(p)
    for f in (s_hsplit, s_vsplit):
        q = f(p, 0)
        s = sum(bbox_px(t) for t in q)
        if s < bb * 0.9:
            best, bb = q, s
    return best
def s_four(p, n):
    """the three edge midpoints: four triangles of half the size"""
    if bbox_px(p) < n:
        return [p]
    a, b, c = p
    ab, bc, ca = mid(a, b), mid(b, c), mid(c, a)
    return [[a, ab, ca], [ab, b, bc], [ca, bc, c], [ab, bc, ca]]
def run(name, f, n, only=None):
    tot = [0, 0, 0, 0]; nt = 0
    for nd, fmt, flags, reg, sc, tris in M.frame():
        for p in tris:
            ps = f(p, n) if (only is None or only(nd, fmt, flags, tris)) else [p]
            for q in ps:
                r = M.walk(q, sc); nt += 1
                for k in range(4):
                    tot[k] += r[k]
    print("%-44s tris %5d records %5d covered %6d left %6d rows outside %6d empty %6d" % (name, nt, tot[0], tot[1], tot[2], tot[3], tot[2] + tot[3]))
    return tot

run("as captured", s_none, 0)
for n in (4096, 16384):
    run("level cut at the middle vertex, box > %d" % n, s_hsplit, n)
    run("upright cut at the middle vertex, box > %d" % n, s_vsplit, n)
    run("the better of the two, box > %d" % n, s_best_hv, n)
    run("four of half the size, box > %d" % n, s_four, n)
pairs = lambda nd, fmt, flags, tris: len(tris) == 2
run("pairs of triangles only: the better cut, > 4096", s_best_hv, 4096, pairs)
run("pairs of triangles only: four of half, > 4096", s_four, 4096, pairs)
