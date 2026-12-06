#!/usr/bin/env python3
"""Generate quad-coverage test vectors from the reference model (SPEC §9.5).

Random triangles in S14.8 screen space are set up exactly as model/pinedra/setup.py
does (orientation, clamped bounding box, reference point, edge coefficients,
top-left bits); a random 32x32 tile is chosen that intersects the box; the
record's quads in that tile and their expected 16-bit masks come from
raster.coverage(), in the walker's order (walk() below: a quad outside an
edge that does not rise to the right ends its row, a row outside an edge
ends with its first quad). Every quad that covers a sample is checked to be
walked once with its mask, every other quad to cover nothing. Output: vectors.txt, read by
tb_quad_coverage.sv.

    gen_vectors.py [count] [seed] [out]
"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.raster import coverage, quads_in_tile, TILE, sample_offsets   # noqa: E402


class Rec:
    pass


def hex48(v):
    return "%012x" % (v & ((1 << 48) - 1))


def hex24(v):
    return "%06x" % (v & ((1 << 24) - 1))


def make_record(rnd, fb_w, fb_h):
    # vertices: mostly small triangles near a random spot, sometimes huge ones (guard band)
    if rnd.random() < 0.15:
        span = 8192 * 256
    else:
        span = rnd.choice([4, 32, 300, 2000]) * 256
    cx, cy = rnd.randrange(-200, fb_w + 200) * 256, rnd.randrange(-200, fb_h + 200) * 256
    x = [max(-(1 << 21), min((1 << 21) - 1, cx + rnd.randrange(-span, span + 1))) for _ in range(3)]
    y = [max(-(1 << 21), min((1 << 21) - 1, cy + rnd.randrange(-span, span + 1))) for _ in range(3)]
    a2 = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0])
    if a2 == 0:
        return None
    if a2 < 0:
        x = [x[0], x[2], x[1]]
        y = [y[0], y[2], y[1]]
    bb_x0 = max(min(x) >> 8, 0)
    bb_y0 = max(min(y) >> 8, 0)
    bb_x1 = min(-((-(max(x) + 1)) >> 8), fb_w)
    bb_y1 = min(-((-(max(y) + 1)) >> 8), fb_h)
    if bb_x1 <= bb_x0 or bb_y1 <= bb_y0:
        return None
    rec = Rec()
    rec.rx, rec.ry = bb_x0 << 8, bb_y0 << 8
    rec.bbox = (bb_x0, bb_y0, bb_x1, bb_y1)
    rec.er, rec.dedx, rec.dedy, rec.top_left = [], [], [], []
    for e in range(3):
        a, b = (e + 1) % 3, (e + 2) % 3
        dxe, dye = x[b] - x[a], y[b] - y[a]
        rec.er.append(dxe * (rec.ry - y[a]) - dye * (rec.rx - x[a]))
        rec.dedx.append(-dye)
        rec.dedy.append(dxe)
        rec.top_left.append((dye == 0 and dxe > 0) or dye < 0)
    return rec


def walk(rec, x0, y0, x1, y1, quad_mask):
    """The walker's quads of the box [x0, x1] x [y0, y1] (quad corners, inclusive), as
    rtl/raster/quad_coverage.sv emits them: (qx, qy, mask)."""
    def far(e, qx, qy):
        return (rec.er[e] + rec.dedx[e] * ((qx << 8) - rec.rx) + rec.dedy[e] * ((qy << 8) - rec.ry)
                + 512 * (max(rec.dedx[e], 0) + max(rec.dedy[e], 0)))

    def sfar(e, qy):    # the edge's largest quad value over the row
        return far(e, x1 if rec.dedx[e] > 0 else x0, qy)

    items, qy = [], y0
    while True:
        rowout = any(sfar(e, qy) < 0 for e in range(3))
        restout = any(sfar(e, qy) < 0 and rec.dedy[e] <= 0 for e in range(3))
        qx = x0
        while True:
            rej = any(far(e, qx, qy) < 0 for e in range(3))
            rend = any(far(e, qx, qy) < 0 and rec.dedx[e] <= 0 for e in range(3))
            if rowout:
                assert rej, "the first quad of a row outside an edge is not rejected"
            items.append((qx, qy, 0 if rej else quad_mask(qx, qy)))
            if rend or rowout or qx + 2 > x1:
                break
            qx += 2
        if qy + 2 > y1 or restout:
            return items
        qy += 2


def main():
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 300
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    out = sys.argv[3] if len(sys.argv) > 3 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "vectors.txt")
    rnd = random.Random(seed)
    fb_w, fb_h = 1024, 768
    lines, nrec, nquads = [], 0, 0
    while nrec < count:
        rec = make_record(rnd, fb_w, fb_h)
        if rec is None:
            continue
        bx0, by0, bx1, by1 = rec.bbox
        tx = rnd.randrange(bx0 // TILE, (bx1 - 1) // TILE + 1)
        ty = rnd.randrange(by0 // TILE, (by1 - 1) // TILE + 1)
        msaa = rnd.random() < 0.8
        offsets = sample_offsets(msaa)
        quads = list(quads_in_tile(rec, tx, ty))
        if not quads or len(quads) > 256:
            continue
        qx0, qy0 = quads[0]
        qx1, qy1 = quads[-1]
        e_org = [rec.er[e] + rec.dedx[e] * ((qx0 << 8) - rec.rx) + rec.dedy[e] * ((qy0 << 8) - rec.ry) for e in range(3)]
        assert all(-(1 << 47) <= v < (1 << 47) for v in e_org), "edge value exceeds 48 bits"
        tl = sum(int(t) << e for e, t in enumerate(rec.top_left))

        def quad_mask(qx, qy):
            m = 0
            for p, (px, py) in enumerate(((qx, qy), (qx + 1, qy), (qx, qy + 1), (qx + 1, qy + 1))):
                m |= coverage(rec, px, py, offsets) << (4 * p)
            return m
        walked = walk(rec, qx0, qy0, qx1, qy1, quad_mask)
        seen = {}
        for qx, qy, m in walked:
            if m:
                assert (qx, qy) not in seen, "a quad walked twice"
                seen[(qx, qy)] = m
        for qx, qy in quads:
            assert seen.get((qx, qy), 0) == quad_mask(qx, qy), "a covered quad missed"
        lines.append("R %s %s %s %s %s %s %s %s %s %x %d %03x %03x %03x %03x %03x %03x %03x %03x %d" % (
            hex48(e_org[0]), hex48(e_org[1]), hex48(e_org[2]),
            hex24(rec.dedx[0]), hex24(rec.dedx[1]), hex24(rec.dedx[2]),
            hex24(rec.dedy[0]), hex24(rec.dedy[1]), hex24(rec.dedy[2]),
            tl, int(msaa), qx0, qy0, qx1, qy1, bx0, by0, bx1, by1, len(walked)))
        for qx, qy, m in walked:
            lines.append("Q %03x %03x %04x" % (qx, qy, m))
        nrec += 1
        nquads += len(walked)
    with open(out, "w") as f:
        f.write("\n".join(lines) + "\n")
    covered = sum(1 for l in lines if l.startswith("Q") and l.split()[3] != "0000")
    print("%d records, %d quads (%d with coverage) -> %s" % (nrec, nquads, covered, out))


if __name__ == "__main__":
    main()
