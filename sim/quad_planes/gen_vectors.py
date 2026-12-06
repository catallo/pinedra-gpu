#!/usr/bin/env python3
"""Vectors for record_prep + quad_coverage + quad_planes from the model.

Random triangles (screen positions up to the guard band, random depth, 1/w
and colors) go through the model's own setup_triangle; a random tile of the
bounding box is chosen; the expected output is every covered pixel of that
tile in walk order with its coverage, sample depths (sample_depths) and the
mantissas of the planes w, r, g, b, a, fog, s, t at the pixel center, once
per enabled texture stage (stage 0 first, once without texturing) with that
stage's s, t: the stepper's emissions.

    R e0 e1 e2 dx0 dx1 dx2 dy0 dy1 dy2 tl msaa bx0 by0 bx1 by1 qx0 qy0 qx1 qy1 n ten
      z.c0 z.c1 z.c2  then 10 x (c0 c1 c2): w r g b a fog s0 t0 s1 t1
    P x y cov z0 z1 z2 z3 pw pr pg pb pa pfog ps pt stage      (n lines)
"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra import f32 as F                                                     # noqa: E402
from pinedra.setup import setup_triangle, Plane                                   # noqa: E402
from pinedra.raster import coverage, quads_in_tile, TILE, sample_offsets          # noqa: E402
from pinedra.interp import deltas, sample_depths, eval_t, MANT_DROP, color_a     # noqa: E402
from pinedra.state import StateSnapshot, RESET_VALUES, NUM_REGS, SCISSOR_MIN, SCISSOR_MAX, FB_CONFIG  # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 300
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)
FW, FH = 1024, 768
M64 = (1 << 64) - 1


def h(v, bits=64):
    return "%x" % (v & ((1 << bits) - 1))


def m28(plane, dx, dy):
    """The stepper's output: {sign of P >> 5, magnitude of the model's SATS_28 mantissa}
    (W too: the divider zeroes a negative one)."""
    return ((1 << 27) if (plane.eval(dx, dy) >> MANT_DROP) < 0 else 0) | abs(eval_t(plane, dx, dy))




def tc():
    return F.f32(rnd.choice([rnd.uniform(-2.0, 2.0), rnd.uniform(-300.0, 300.0), rnd.uniform(-1e5, 1e5)]))


ZERO = Plane(0, 0, 0)
lines, n_rec, n_px = [], 0, 0
while n_rec < count:
    msaa = rnd.random() < 0.8
    ten = rnd.randrange(4)
    regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
    regs[SCISSOR_MIN] = 0
    regs[SCISSOR_MAX] = FW | (FH << 16)
    regs[FB_CONFIG] = int(msaa)
    st = StateSnapshot(regs, (None, None), None)
    span = rnd.choice([3, 30, 200, 900, 8000])
    cx, cy = rnd.uniform(-100, FW + 100), rnd.uniform(-100, FH + 100)
    v = []
    for _ in range(3):
        x = max(-8190.0, min(8190.0, cx + rnd.uniform(-span, span)))
        y = max(-8190.0, min(8190.0, cy + rnd.uniform(-span, span)))
        rhw = F.f32(rnd.choice([1.0, rnd.uniform(0.001, 1.0), rnd.uniform(0.5, 50.0)]))
        v.append({"x": int(round(x * 256)), "y": int(round(y * 256)), "z": rnd.randrange(1 << 24),
                  "fog": rnd.randrange(256), "rhw": rhw,
                  "r": rnd.randrange(256), "g": rnd.randrange(256), "b": rnd.randrange(256), "a": rnd.randrange(256),
                  "s": (tc(), tc()), "t": (tc(), tc())})
    rec = setup_triangle(v, st, FW, FH, 0, (bool(ten & 1), bool(ten & 2)))
    if rec is None:
        continue
    bx0, by0, bx1, by1 = rec.bbox
    tx = rnd.randrange(bx0 // TILE, (bx1 - 1) // TILE + 1)
    ty = rnd.randrange(by0 // TILE, (by1 - 1) // TILE + 1)
    quads = list(quads_in_tile(rec, tx, ty))
    if not quads:
        continue
    offs = sample_offsets(msaa)
    tex = [rec.tex[k][:2] if k in rec.tex else (ZERO, ZERO) for k in (0, 1)]
    planes = [rec.w] + [p for p, _ in rec.color] + [rec.fog[0]]
    pix = []
    for qx, qy in quads:
        for half in ((qx, qy), (qx + 1, qy)), ((qx, qy + 1), (qx + 1, qy + 1)):
            # one emission a row with both stages' coordinates (2026-11-18)
            for px, py in half:
                cov = coverage(rec, px, py, offs)
                if cov == 0:
                    continue
                dx, dy = deltas(rec, (px << 8) + 128, (py << 8) + 128)
                zs = sample_depths(rec, px, py, offs) + [0] * (4 - len(offs))
                # the colors r, g, b, a (class A, D28) leave as UNORM8 values, the rest as mantissas
                ps = [color_a(p, dx, dy) if 1 <= i <= 4 else m28(p, dx, dy)
                      for i, p in enumerate(planes + list(tex[0]) + list(tex[1]))]
                pix.append("P %x %x %x %s %s" % (px, py, cov, " ".join("%06x" % z for z in zs),
                                                 " ".join(h(p) for p in ps)))
    if not pix:
        continue
    tl = sum(int(t) << e for e, t in enumerate(rec.top_left))
    qx0, qy0 = quads[0]
    qx1, qy1 = quads[-1]
    hdr = "R %s %s %s %x %d %x %x %x %x %x %x %x %x %d %d" % (
        " ".join(h(e) for e in rec.er), " ".join(h(d, 32) for d in rec.dedx), " ".join(h(d, 32) for d in rec.dedy),
        tl, int(msaa), bx0, by0, bx1, by1, qx0, qy0, qx1, qy1, len(pix), ten)
    pl = " ".join(h(c, 48) for p in [rec.z] + planes + list(tex[0]) + list(tex[1]) for c in (p.c0, p.c1, p.c2))
    lines += [hdr + " " + pl] + pix
    n_rec += 1
    n_px += len(pix)
open(out, "w").write("\n".join(lines) + "\n")
print("%d records, %d covered pixels -> %s" % (n_rec, n_px, out))
