"""A yardstick for ordered translucency (SPEC 4.6, D48), for evaluation only: a set of translucent
triangles drawn as hardware that sorts each pixel's fragments does it (every pixel's fragments
blended far to near by 1/w, fragments at one 1/w in the order sent), against the same triangles
drawn in a given order (the driver's order, a program's own). Nothing here is the GPU's arithmetic:
both pictures come from this module's own rasterizer, so their differences are the order's alone.

A triangle is (corners, tag): three corners (x, y, rhw, u, v), x and y on the surface (y down), rhw
its 1/w, u and v a texture coordinate; tag picks its color pattern (a state class). A fragment is a
pixel whose centre lies inside the triangle (edges shared by two triangles give it to one: the
top-left rule); its rhw is the plane through the corners' (x, y, rhw), its u and v
perspective-correct. Its color is a smooth pattern of (u, v, tag), as a texture would give it, and
it is blended with alpha one half over black: a proxy for a program's textures and blending, which
this has not, so every fragment two orders blend differently shows (a stricter picture than a
program's own: its colors and alphas hide many).
Pure Python, row by row, so that a frame of a few million fragments takes seconds, not minutes."""

import math


def _color(u, v, tag):
    """a smooth pattern standing in for a texture: three channels of (u, v) and the tag"""
    a = tag * 0.6180339887
    return (128.0 + 100.0 * math.sin(6.283185307 * (u * 1.7 + a)),
            128.0 + 100.0 * math.sin(6.283185307 * (v * 1.3 + a * 1.9)),
            128.0 + 100.0 * math.sin(6.283185307 * ((u + v) * 0.9 + a * 3.1)))


class _Tri:
    __slots__ = ("ok", "edges", "ylo", "yhi", "pr", "pu", "pv", "tag", "seq")

    def __init__(self, corners, tag, seq):
        (x0, y0, r0, u0, v0), (x1, y1, r1, u1, v1), (x2, y2, r2, u2, v2) = corners
        self.tag, self.seq = tag, seq
        d = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
        self.ok = d != 0.0 and math.isfinite(d)
        if not self.ok:
            return
        # each edge as a x + b y + c >= 0 inside, from its endpoints sorted (the same arithmetic for
        # the two triangles sharing it), and whether it is a top or left edge (a centre on it inside)
        sgn = 1.0 if d > 0 else -1.0
        self.edges = []
        for (ax, ay), (bx, by) in (((x0, y0), (x1, y1)), ((x1, y1), (x2, y2)), ((x2, y2), (x0, y0))):
            flip = (ay, ax) > (by, bx)
            px, py, qx, qy = (bx, by, ax, ay) if flip else (ax, ay, bx, by)
            a, b = -(qy - py), (qx - px)            # e(R) has d's sign for the third corner R
            c = -(a * px + b * py)
            s = -sgn if flip else sgn
            a, b, c = a * s, b * s, c * s
            top_left = (b < 0.0) if a == 0.0 else (a > 0.0)
            self.edges.append((a, b, c, top_left))
        self.ylo, self.yhi = min(y0, y1, y2), max(y0, y1, y2)
        # planes p(x, y) = pa x + pb y + pc of rhw, u rhw and v rhw
        def plane(f0, f1, f2):
            pa = ((f1 - f0) * (y2 - y0) - (f2 - f0) * (y1 - y0)) / d
            pb = ((x1 - x0) * (f2 - f0) - (x2 - x0) * (f1 - f0)) / d
            return pa, pb, f0 - pa * x0 - pb * y0
        self.pr = plane(r0, r1, r2)
        self.pu = plane(u0 * r0, u1 * r1, u2 * r2)
        self.pv = plane(v0 * r0, v1 * r1, v2 * r2)

    def inside(self, x, y):
        for a, b, c, tl in self.edges:
            e = a * x + b * y + c
            if e < 0.0 or (e == 0.0 and not tl):
                return False
        return True

    def span(self, yc, width):
        """the pixel columns of row centre yc inside the triangle: first, last (last < first: none)"""
        lo, hi = 0.0, float(width)
        for a, b, c, tl in self.edges:
            k = b * yc + c
            if a > 0.0:
                lo = max(lo, -k / a)
            elif a < 0.0:
                hi = min(hi, -k / a)
            elif k < 0.0 or (k == 0.0 and not tl):
                return 0, -1
        first = max(0, int(math.floor(lo - 0.5)) - 1)
        last = min(width - 1, int(math.ceil(hi - 0.5)) + 1)
        while first <= last and not self.inside(first + 0.5, yc):
            first += 1
        while last >= first and not self.inside(last + 0.5, yc):
            last -= 1
        return first, last


def render(tris, width, height, per_pixel_sort, step=1):
    """TRIS: [(corners, tag)] in the order sent (or drawn); returns rows of (r, g, b) integers.
    PER_PIXEL_SORT: each pixel's fragments blended far to near by rhw, ties in the order given;
    else in the order given (as a GPU draws them). STEP: every STEP-th row and column only (a
    sample of the picture, for tests)."""
    ts = [t for t in (_Tri(c, tag, i) for i, (c, tag) in enumerate(tris)) if t.ok]
    rows = []
    for py in range(0, height, step):
        yc = py + 0.5
        frags = {}
        for t in ts:
            if yc < t.ylo or yc > t.yhi:
                continue
            first, last = t.span(yc, width)
            if last < first:
                continue
            ra, rb, rc = t.pr
            ua, ub, uc = t.pu
            va, vb, vc = t.pv
            r0, u0, v0 = rb * yc + rc, ub * yc + uc, vb * yc + vc
            for px in range(first + (-first) % step, last + 1, step):
                xc = px + 0.5
                r = ra * xc + r0
                if r != 0.0:
                    u, v = (ua * xc + u0) / r, (va * xc + v0) / r
                else:
                    u = v = 0.0
                key = (r, t.seq) if per_pixel_sort else (t.seq,)
                frags.setdefault(px, []).append((key, u, v, t.tag))
        row = [(0, 0, 0)] * ((width + step - 1) // step)
        for px, fl in frags.items():
            fl.sort(key=lambda f: f[0])
            cr = cg = cb = 0.0
            for _, u, v, tag in fl:
                r, g, b = _color(u, v, tag)
                cr, cg, cb = (cr + r) * 0.5, (cg + g) * 0.5, (cb + b) * 0.5
            row[px // step] = (int(cr + 0.5), int(cg + 0.5), int(cb + 0.5))
        rows.append(row)
    return rows


def misses(a, b, level=16):
    """pixels whose channels differ by more than LEVEL between two pictures"""
    return sum(1 for ra, rb in zip(a, b) for p, q in zip(ra, rb)
               if abs(p[0] - q[0]) > level or abs(p[1] - q[1]) > level or abs(p[2] - q[2]) > level)
