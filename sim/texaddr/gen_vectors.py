#!/usr/bin/env python3
"""Vectors for tex_lod and tex_tap from the model (SPEC §9.8.1, §9.8.2, §8.2).

Each line describes one quad of one texture: descriptor fields, the S32.16
texel coordinates of pixels 0, 1, 2 (the model's texel_coords of random
S16.16 coordinates), the expected lambda and level selection, and for
pixel 0 at level l0 the four taps (line, offset) and weights."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.texture import (texel_coords, lod_lambda, select_levels, level_dims, level_base,   # noqa: E402
                             texel_address, wrap)
from pinedra.state import TextureDescriptor, FMT_BPP                                               # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)
M48 = (1 << 48) - 1


def rand_desc():
    lw, lh = rnd.randrange(0, 12), rnd.randrange(0, 12)
    levels = rnd.randrange(1, max(lw, lh) + 2)
    fmt = rnd.randrange(9)
    if fmt == 8:                # RGBA8888 in rows (a framebuffer): one level
        levels = 1
    return TextureDescriptor(base=rnd.randrange(0, 1 << 26) << 6, log2w=lw, log2h=lh, levels=min(levels, 12),
                             fmt=fmt, wrap_s=rnd.randrange(3), wrap_t=rnd.randrange(3),
                             min_filter=rnd.randrange(6), mag_filter=rnd.randrange(2), palette=0,
                             lod_bias=rnd.choice([0, 0, rnd.randrange(-2048, 2048), rnd.randrange(-32768, 32768)]),
                             base_class=0)


def rand_s16():
    k = rnd.random()
    if k < 0.05:
        return rnd.choice([(1 << 31) - 1, -(1 << 31)])
    if k < 0.5:
        return rnd.randrange(-(1 << 17), 1 << 18)            # within a few repeats
    return rnd.randrange(-(1 << 31), 1 << 31)


def bpp_class(fmt):
    return 3 if fmt == 8 else {32: 0, 16: 1, 8: 2}[FMT_BPP[fmt]]


with open(out, "w") as f:
    for n in range(count):
        d = rand_desc()
        s0, t0 = rand_s16(), rand_s16()
        # neighbours: a texel-space step that spans magnification to strong minification
        step = rnd.choice([0, 1, 16, 256, 4096, 1 << 16, 1 << rnd.randrange(0, 30)])
        ds = [rnd.randrange(-step, step + 1) for _ in range(4)]
        quad = [(s0, t0), (s0 + ds[0], t0 + ds[1]), (s0 + ds[2], t0 + ds[3])]
        quad = [(max(-(1 << 31), min((1 << 31) - 1, s)), max(-(1 << 31), min((1 << 31) - 1, t))) for s, t in quad]
        uv = [texel_coords(d, s, t) for s, t in quad]
        lam = lod_lambda(d, uv + [uv[0]])
        l0, l1, fr, linear = select_levels(d, lam)
        # taps of pixel 0 at l0
        u, v = uv[0]
        ul, vl = u >> l0, v >> l0
        w, h = level_dims(d, l0)
        if linear:
            ub, vb = ul - (1 << 15), vl - (1 << 15)
            i0, j0 = ub >> 16, vb >> 16
            fu, fv = (ub >> 8) & 0xFF, (vb >> 8) & 0xFF
        else:
            i0, j0 = ul >> 16, vl >> 16
            fu = fv = 0
        base = level_base(d, l0)
        taps = []
        for (di, dj) in ((0, 0), (1, 0), (0, 1), (1, 1)):
            i = wrap(i0 + di, w, d.wrap_s)
            j = wrap(j0 + dj, h, d.wrap_t)
            a = texel_address(d.fmt, w, h, base, i, j)
            taps.append((a >> 6, (a & 63) | (j & 1 if d.fmt == 8 else 0)))     # rows: the row's parity in bit 0
        bases = [(level_base(d, l) >> 6) if l < d.levels else 0 for l in range(12)]
        f.write(" ".join(
            ["%x" % d.log2w, "%x" % d.log2h, "%x" % (d.levels - 1), "%x" % bpp_class(d.fmt), "%x" % d.wrap_s,
             "%x" % d.wrap_t, "%x" % d.min_filter, "%x" % d.mag_filter, "%04x" % (d.lod_bias & 0xFFFF)] +
            ["%012x" % (c & M48) for p in uv for c in p] +
            ["%07x" % b for b in bases] +
            ["%04x" % (lam & 0xFFFF), "%x" % l0, "%x" % l1, "%02x" % fr, "%x" % int(linear)] +
            ["%07x %02x" % t for t in taps] + ["%02x" % fu, "%02x" % fv]) + "\n")
print("%d vectors -> %s" % (count, out))
