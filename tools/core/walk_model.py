#!/usr/bin/env python3
"""The tile walker's quads for a captured frame (doc/BUDGET.md, "The boxes, and the clears again").

    walk_model.py DIR

DIR holds a frame as gen_trace_ring.py, pndreplay --capture and the driver's PND_CAPTURE write it
(ring.txt, mem.txt). Per draw: the tile records (a triangle is binned to every tile its bounding
box touches), the covered quads, the empty quads left of the triangle in the rows it covers (a row
starts at the box's or the tile's left edge and ends with the triangle), and the rows of the box
the triangle misses (one quad each: change B). Coverage is by pixel centres (no multisample) and
nothing is rejected by depth, so the covered quads are an upper bound; the records are the
simulation's without its clears' (one a tile each), the empty quads its count less the walker's
depth rejects, within a few percent."""
import sys, struct, math, collections
D = sys.argv[1] if len(sys.argv) > 1 else sys.exit(__doc__)
mem = {}
for l in open(D + "/mem.txt"):
    a, v = l.split()
    mem[int(a, 16) * 8] = int(v, 16)
def rd(addr, n):
    out = bytearray()
    a = addr & ~7
    while a < addr + n:
        out += struct.pack("<Q", mem.get(a, 0))
        a += 8
    o = addr - (addr & ~7)
    return bytes(out[o:o + n])
w = [int(l, 16) for l in open(D + "/ring.txt")]
SIZES = {1: 2, 2: 4, 3: 1, 4: 1, 5: 3, 6: 9, 7: 4}
W, H = 640, 480                             # the frame's last SET_FB gives the size (below)
_i = 0
while _i < len(w):
    if w[_i] >> 24 == 7:
        W, H = w[_i + 2] & 0xFFFF, w[_i + 2] >> 16
    _i += SIZES.get(w[_i] >> 24, 1)

def walk(p, sc):
    """one triangle: (records, covered quads, empties left of it, rows outside, rows after its end)"""
    (x0, y0), (x1, y1), (x2, y2) = p
    area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
    if area == 0:
        return (0, 0, 0, 0)
    if area < 0:
        x1, y1, x2, y2 = x2, y2, x1, y1
    bx0 = max(int(math.floor(min(x0, x1, x2))), sc[0], 0); by0 = max(int(math.floor(min(y0, y1, y2))), sc[1], 0)
    bx1 = min(int(math.ceil(max(x0, x1, x2) + 1 / 256)), sc[2], W); by1 = min(int(math.ceil(max(y0, y1, y2) + 1 / 256)), sc[3], H)
    if bx1 <= bx0 or by1 <= by0:
        return (0, 0, 0, 0)
    E = ((x0, y0, x1, y1), (x1, y1, x2, y2), (x2, y2, x0, y0))
    def inside(px, py):
        for (ax, ay, bx, by) in E:
            if (bx - ax) * (py - ay) - (by - ay) * (px - ax) < 0:
                return False
        return True
    rec = cov = left = out = 0
    for ty in range(by0 // 32, (by1 - 1) // 32 + 1):
        for tx in range(bx0 // 32, (bx1 - 1) // 32 + 1):
            rec += 1
            qx0 = max(bx0, tx * 32) & ~1; qx1 = min(bx1, tx * 32 + 32)
            qy0 = max(by0, ty * 32) & ~1; qy1 = min(by1, ty * 32 + 32)
            for qy in range(qy0, qy1, 2):
                first = last = None
                for qx in range(qx0, qx1, 2):
                    c = False
                    for (dx, dy) in ((0.5, 0.5), (1.5, 0.5), (0.5, 1.5), (1.5, 1.5)):
                        px, py = qx + dx, qy + dy
                        if px < bx0 or px >= bx1 or py < by0 or py >= by1:
                            continue
                        if inside(px, py):
                            c = True; break
                    if c:
                        if first is None:
                            first = qx
                        last = qx
                if first is None:
                    out += 1
                else:
                    left += (first - qx0) // 2
                    cov += (last - first) // 2 + 1
    return (rec, cov, left, out)

def frame():
    i = 0; nd = 0; reg = {0: 0, 1: 0xFFFFFFFF}
    while i < len(w):
        op = w[i] >> 24
        n = SIZES.get(op, 1)
        if op == 1:
            reg[w[i] & 0xFF] = w[i + 1]
        elif op == 2:
            fmt = (w[i] >> 16) & 0xFF; flags = w[i] & 0xFFFF; base, count, ibase = w[i + 1], w[i + 2], w[i + 3]
            stride = 40 if fmt == 1 else 32
            idx = list(struct.unpack("<%dH" % count, rd(ibase, 2 * count))) if ibase else list(range(count))
            vs = {}
            for k in set(idx):
                x, y = struct.unpack("<ii", rd(base + k * stride, 8))
                vs[k] = (x / 256.0, y / 256.0)
            sc = (reg[0] & 0xFFFF, reg[0] >> 16, reg[1] & 0xFFFF, reg[1] >> 16)
            tris = [[vs[idx[t]], vs[idx[t + 1]], vs[idx[t + 2]]] for t in range(0, count - 2, 3)]
            yield nd, fmt, flags, dict(reg), sc, tris
            nd += 1
        i += n

if __name__ == "__main__":
    tot = [0, 0, 0, 0]; per = []
    for nd, fmt, flags, reg, sc, tris in frame():
        s = [0, 0, 0, 0]
        for p in tris:
            r = walk(p, sc)
            for k in range(4):
                s[k] += r[k]
        per.append((nd, fmt, flags, len(tris), s, reg.get(2, 0)))
        for k in range(4):
            tot[k] += s[k]
    print("records %d, covered quads %d, empty left of the triangle %d, rows outside %d (one quad each): empty %d" % (
        tot[0], tot[1], tot[2], tot[3], tot[2] + tot[3]))
    print("the draws with the most empty quads:")
    for nd, fmt, flags, nt, s, cull in sorted(per, key=lambda r: -(r[4][2] + r[4][3]))[:16]:
        print("  draw %3d fmt %d flags %x cull %x: %4d tris, records %5d, covered %6d, left %6d, rows outside %6d" % (nd, fmt, flags, cull, nt, s[0], s[1], s[2], s[3]))
    by = collections.Counter()
    for nd, fmt, flags, nt, s, cull in per:
        k = "fmt %d flags %x%s" % (fmt, flags, " (two triangles)" if nt == 2 else "")
        by[k, "tris"] += nt; by[k, "rec"] += s[0]; by[k, "cov"] += s[1]; by[k, "left"] += s[2]; by[k, "out"] += s[3]
    for k in sorted(set(a for a, b in by)):
        print("  %-28s tris %5d records %5d covered %6d left %6d rows outside %6d" % (k, by[k, "tris"], by[k, "rec"], by[k, "cov"], by[k, "left"], by[k, "out"]))
