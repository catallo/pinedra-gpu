"""Ordered translucency by the host (SPEC 4.6, D45): the order in which the driver draws a set of
triangles collected while GL_ORDERED_TRANSLUCENCY_PND is on, defined to the bit. The C driver's
gl_order.c is the same algorithm in the same arithmetic.

A corner is a tuple of CORNER values: window x, y (the framebuffer's, y counted down from the top
row), window z, rhw (as the vertex is drawn), the key, the color's four bytes and the fog byte, and
the texture coordinates of both stages as drawn. Everything but the bytes is binary32.
"""

import bisect
import math
import struct

X, Y, Z, W, K, R, G, B, A, FOG, S0, T0, S1, T1 = range(14)
CORNER = 14

_F = struct.Struct("<f")


def r32(x):
    """x rounded to binary32 as IEEE 754 does (nearest even, subnormals kept, NaN kept, too large
    for binary32: an infinity). The C driver's (float) conversion."""
    try:
        return _F.unpack(_F.pack(x))[0]
    except OverflowError:
        return math.copysign(math.inf, x)


def fdiv(a, b):
    """a / b in IEEE 754's binary64 (Python raises at a zero divisor)."""
    if b == 0.0:
        if a == 0.0 or a != a:
            return math.nan
        return math.inf if (a > 0) == (math.copysign(1.0, b) > 0) else -math.inf
    return a / b


C1001 = r32(1.001)
C0001 = r32(0.001)
KEY_LIMIT = 1e30


def usable(k):
    """SPEC 4.6 step 1: greater than 0 and less than 10^30, no NaN."""
    return 0.0 < k < KEY_LIMIT


def cut_edge(p, q, c):
    """The vertex where the edge from p to q meets key c (SPEC 4.6 step 4): from the end of the
    smaller key (at equal keys the smaller window x, then y), in binary64, each result rounded to
    binary32; t and s are not rounded (D48)."""
    if p[K] < q[K] or (p[K] == q[K] and (p[X] < q[X] or (p[X] == q[X] and p[Y] < q[Y]))):
        a, b = p, q
    else:
        a, b = q, p
    ka, kb = a[K], b[K]
    t = (c - ka) / (kb - ka)
    s = t * kb / c
    out = [0.0] * CORNER
    for j in (X, Y, Z, W):
        out[j] = r32(a[j] + t * (b[j] - a[j]))
    out[K] = c
    for j in (R, G, B, A, FOG):
        v = math.floor(a[j] * (1.0 - s) + b[j] * s + 0.5)
        out[j] = 0 if v < 0 else 255 if v > 255 else v
    for j in (S0, T0, S1, T1):
        out[j] = r32(a[j] * (1.0 - s) + b[j] * s)
    return tuple(out)


def split(poly, c):
    """A polygon split at key c into the part with keys <= c and the part with keys >= c, the
    corners in their order; a corner at c goes to both, an edge that crosses c gives both its
    vertex there."""
    below, above = [], []
    m = len(poly)
    for j in range(m):
        p, q = poly[j], poly[(j + 1) % m]
        kp, kq = p[K], q[K]
        if kp <= c:
            below.append(p)
        if kp >= c:
            above.append(p)
        if (kp < c < kq) or (kq < c < kp):
            v = cut_edge(p, q, c)
            below.append(v)
            above.append(v)
    return below, above


def key_range(corners):
    kmin = kmax = corners[0][K]
    for c in corners[1:]:
        if c[K] < kmin:
            kmin = c[K]
        if c[K] > kmax:
            kmax = c[K]
    return kmin, kmax


def cut_triangle(corners, cuts):
    """The parts of a triangle cut at the ascending keys CUTS: (order value, three corners) for
    each triangle of each part's fan, in the order they were made."""
    poly = list(corners)
    polys = []
    for c in cuts:
        below, above = split(poly, c)
        if len(below) >= 3:
            polys.append(below)
        poly = above
    if len(poly) >= 3:
        polys.append(poly)
    out = []
    for p in polys:
        kmin, kmax = key_range(p)
        ov = r32(r32(kmin + kmax) * 0.5)
        for j in range(1, len(p) - 1):
            out.append((ov, (p[0], p[j], p[j + 1])))
    return out


def classify(tris, shallow, deep):
    """SPEC 4.6 step 1: for each triangle its order value and, with usable keys, (kmin, kmax, x0,
    y0, x1, y1), whether it is shallow and whether deep (None, False, False without)."""
    n = len(tris)
    ov = [0.0] * n
    info = [None] * n
    shal = [False] * n
    dee = [False] * n
    for i, (cs, _) in enumerate(tris):
        if not (usable(cs[0][K]) and usable(cs[1][K]) and usable(cs[2][K])):
            continue
        kmin, kmax = key_range(cs)
        ov[i] = r32(r32(kmin + kmax) * 0.5)
        x0 = x1 = cs[0][X]
        y0 = y1 = cs[0][Y]
        for c in cs[1:]:
            if c[X] < x0:
                x0 = c[X]
            if c[X] > x1:
                x1 = c[X]
            if c[Y] < y0:
                y0 = c[Y]
            if c[Y] > y1:
                y1 = c[Y]
        info[i] = (kmin, kmax, x0, y0, x1, y1)
        shal[i] = kmax <= r32(kmin * shallow)
        dee[i] = kmax > r32(kmin * deep)
    return ov, info, shal, dee


def make_groups(info, shal):
    """SPEC 4.6 step 2: the groups of the shallow triangles, [kmin, kmax, x0, y0, x1, y1] each, in
    the order of their kmin."""
    groups = []
    for i in sorted((i for i in range(len(info)) if shal[i]), key=lambda i: (info[i][0], info[i][1])):
        kmin, kmax, x0, y0, x1, y1 = info[i]
        if groups:
            gr = groups[-1]
            if kmin <= r32(gr[0] * C1001) and abs(r32(kmax - gr[1])) <= r32(gr[1] * C0001):
                if x0 < gr[2]:
                    gr[2] = x0
                if y0 < gr[3]:
                    gr[3] = y0
                if x1 > gr[4]:
                    gr[4] = x1
                if y1 > gr[5]:
                    gr[5] = y1
                if kmax > gr[1]:
                    gr[1] = kmax
                continue
        groups.append([kmin, kmax, x0, y0, x1, y1])
    return groups


def deep_cuts(tri_info, groups, shallow, cap):
    """SPEC 4.6 step 3 for one deep triangle (its (kmin, kmax, x0, y0, x1, y1)): the cuts its
    groups bring, at most CAP (2n - 1), the first ones; then sorted and thinned. Returns (the cuts
    taken, the cuts kept)."""
    kmin, kmax, x0, y0, x1, y1 = tri_info
    lo = r32(fdiv(kmin, shallow))
    gk = [gr[0] for gr in groups]
    j = bisect.bisect_right(gk, lo) if lo == lo else len(gk)
    cand = []
    while j < len(groups) and groups[j][0] < kmax and len(cand) < cap:
        gr = groups[j]
        j += 1
        if not (gr[2] <= x1 and x0 <= gr[4] and gr[3] <= y1 and y0 <= gr[5]):
            continue
        if kmin < gr[0]:
            cand.append(gr[0])
        if len(cand) < cap and gr[1] != gr[0] and kmin < gr[1] < kmax:
            cand.append(gr[1])
    taken = list(cand)
    cand.sort()
    kept = []
    for c in cand:
        if not kept or c > r32(kept[-1] * C1001):
            kept.append(c)
    return taken, kept


GUARD = 8000.0                  # the guard band's planes on the framebuffer, as clip coordinates are cut
_ATTRS = (R, G, B, A, FOG, S0, T0, S1, T1)


def _band_dist(k, h):
    """How far inside plane k of the guard band a homogeneous point (x W, y W, z W, W) lies:
    x >= -8000, x <= 8000, y >= -8000, y <= 8000 (driver.py's _band_dist)."""
    if k == 0:
        return h[0] + GUARD * h[3]
    if k == 1:
        return GUARD * h[3] - h[0]
    if k == 2:
        return h[1] + GUARD * h[3]
    return GUARD * h[3] - h[1]


def band_cut(corners):
    """A triangle of the set (or a part) from a window-space triangle with a corner outside the
    guard band, cut at the band as it is drawn (SPEC 4.7, D47), from the values the set keeps of
    its corners: their homogeneous points (x W, y W, z W, W) with W = 1/rhw of the rhw as packed, in
    binary64; the four planes in turn, as clip coordinates are cut (t = dp / (dp - dq), every value
    a (1 - t) + b t in binary64, as driver.py's _band_lerp: the point, the color and fog bytes and
    the texture coordinates as packed); a corner inside a plane kept as it is. A new corner's x, y
    and z are its point divided by its W, its rhw 1/W, each rounded to binary32 as the texture
    coordinates are, its bytes rounded to the nearest (halves up) and clamped; its key is not kept
    (the order is made). Returns the triangles of the polygon's fan, from its first corner. The C
    driver's gl_order.c, draw_band."""
    poly = []
    for c in corners:
        w = 1.0 / c[W]
        poly.append(((c[X] * w, c[Y] * w, c[Z] * w, w), [float(c[j]) for j in _ATTRS], c))
    for k in range(4):
        if not poly:
            break
        out = []
        m = len(poly)
        for i in range(m):
            p, q = poly[i], poly[(i + 1) % m]
            dp, dq = _band_dist(k, p[0]), _band_dist(k, q[0])
            if dp >= 0:
                out.append(p)
            if (dp >= 0) != (dq >= 0):
                t = dp / (dp - dq)
                u = 1.0 - t
                out.append((tuple(p[0][j] * u + q[0][j] * t for j in range(4)),
                            [p[1][j] * u + q[1][j] * t for j in range(len(_ATTRS))], None))
        poly = out
    if len(poly) < 3:
        return []
    cs = []
    for h, at, kept in poly:
        if kept is not None:
            cs.append(kept)
            continue
        w = h[3]
        c = [0.0] * CORNER
        c[X], c[Y], c[Z], c[W] = r32(h[0] / w), r32(h[1] / w), r32(h[2] / w), r32(1.0 / w)
        for j, v in zip(_ATTRS, at):
            if j in (S0, T0, S1, T1):
                c[j] = r32(v)
            else:
                b = math.floor(v + 0.5)
                c[j] = 0 if b < 0 else 255 if b > 255 else b
        cs.append(tuple(c))
    return [(cs[0], cs[i], cs[i + 1]) for i in range(1, len(cs) - 1)]


def beyond(c3, bounds):
    """SPEC 4.6 step 5 (D48): every corner of the triangle beyond one edge of BOUNDS (x0, y0, x1,
    y1, binary32: the surface's edges), x below x0, x above x1, y below y0 or y above y1; a NaN is
    beyond none. Such a triangle covers no sample (every sample lies a quarter pixel inside its
    pixel, a corner within 1/512 of where it is)."""
    x0, y0, x1, y1 = bounds
    a, b, c = c3
    return ((a[X] < x0 and b[X] < x0 and c[X] < x0) or (a[X] > x1 and b[X] > x1 and c[X] > x1)
            or (a[Y] < y0 and b[Y] < y0 and c[Y] < y0) or (a[Y] > y1 and b[Y] > y1 and c[Y] > y1))


def order(tris, nothing, shallow, deep, cuts_limit, trace=None, bounds=None, parts_floor=1024.0):
    """The drawing order of a set (SPEC 4.6, steps 1 to 5). TRIS: (corners, state) in the order
    they were drawn; NOTHING(i): triangle i draws nothing (zero area or culled by its state);
    SHALLOW, DEEP, CUTS_LIMIT, PARTS_FLOOR: the parameters as binary32; BOUNDS: the surface's edges
    (x0, y0, x1, y1), a triangle or part wholly beyond one of them not drawn (none: all drawn).
    Returns (corners, state) to draw, in order. TRACE, a dict, gets the groups and each cut
    triangle's cuts and parts (tests)."""
    n = len(tris)
    ov, info, shal, dee = classify(tris, shallow, deep)
    groups = make_groups(info, shal)
    # 3. and 4. the deep triangles' cuts, cut in the order drawn within the parts' budget: the
    # limit the larger of GL_ORDER_PARTS_PND and n / 2 + 256 (D48; binary64, exact), a triangle
    # with m cuts cut when parts + 2m + 1 <= the limit, the parts counted as the triangles of their
    # fans (those not drawn too); while the parts made are fewer than the limit
    limit = n / 2 + 256
    if parts_floor > limit:             # (not for a NaN)
        limit = parts_floor
    cap = 2 * n - 1
    parts = 0
    cut_of = {}
    for i in range(n):
        if not dee[i]:
            continue
        if parts >= limit:
            break
        if nothing(i):
            continue
        _, kept = deep_cuts(info[i], groups, shallow, cap)
        m = len(kept)
        if m == 0 or not (m <= cuts_limit):
            continue
        if parts + 2 * m + 1 > limit:
            continue
        pieces = cut_triangle(tris[i][0], kept)
        parts += len(pieces)
        cut_of[i] = pieces
    if trace is not None:
        trace["groups"] = groups
        trace["cut"] = {i: (len(p),) for i, p in cut_of.items()}
        trace["parts"] = parts
    # 5. by order value, stable: a triangle's parts in its place; those wholly beyond an edge of
    # the bounds not drawn
    items = []
    for i in range(n):
        if i in cut_of:
            for v, c3 in cut_of[i]:
                if bounds is None or not beyond(c3, bounds):
                    items.append((v, i, c3))
        elif bounds is None or not beyond(tris[i][0], bounds):
            items.append((ov[i], i, tris[i][0]))
    items.sort(key=lambda it: it[0])
    return [(c3, tris[i][1]) for _, i, c3 in items]
