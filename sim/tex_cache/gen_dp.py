#!/usr/bin/env python3
"""Vectors for tb_tex_cache_dp: as gen.py's, in groups of two pairs (tex_cache_dp, the cache read
twice a clock): half A and half B, each a pair of its own texture and footprint; a group has both
halves (most), one of them, or a half without taps in use (an empty pass).

    gen_dp.py groups seed [stress|hits|sets|rows]

The modes as gen.py's. In sets the two halves often read the same block column (one set), so
many groups go into the cache as two.
"""
import os
import random
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.texture import texel_address, level_bytes, wrap          # noqa: E402
from pinedra.state import FMT_RGBA8888, FMT_RGB565, FMT_L8, FMT_RGBA8888_ROWS, FMT_BPP, WRAP_REPEAT   # noqa: E402

BASE = 0x3200_0000
TEX = [  # (fmt, log2w, log2h, base)
    (FMT_RGBA8888, 6, 6, BASE),
    (FMT_RGB565, 7, 6, BASE + 0x4000),
    (FMT_L8, 8, 7, BASE + 0x8000),
    (FMT_RGBA8888_ROWS, 6, 5, BASE + 0x10000),
]
BPP_CLASS = {32: 0, 16: 1, 8: 2}


def tap_class(fmt):
    return 3 if fmt == FMT_RGBA8888_ROWS else BPP_CLASS[FMT_BPP[fmt]]


def main():
    n, seed = int(sys.argv[1]), int(sys.argv[2])
    mode = sys.argv[3] if len(sys.argv) > 3 else ""
    if mode == "stress":
        TEX[:] = [(FMT_RGBA8888, 4, 4, BASE + 0x1000 * k) for k in range(8)]
    if mode == "hits":
        TEX[:] = [(FMT_RGBA8888, 2, 2, BASE), (FMT_RGB565, 2, 2, BASE + 0x1000)]
    if mode == "sets":
        TEX[:] = [(FMT_RGBA8888, 8, 6, BASE), (FMT_RGBA8888, 8, 6, BASE + 0x10000)]
    if mode == "rows":
        TEX[:] = [(FMT_RGBA8888_ROWS, 6, 5, BASE), (FMT_RGBA8888_ROWS, 10, 3, BASE + 0x10000),
                  (FMT_RGBA8888_ROWS, 3, 3, BASE + 0x20000), (FMT_RGBA8888_ROWS, 4, 4, BASE + 0x21000),
                  (FMT_RGBA8888, 5, 5, BASE + 0x30000)]
    stress, sets = mode == "stress", mode == "sets"
    rng = random.Random(seed)
    recent = []
    mem = {}

    def fill(t):
        fmt, lw, lh, base = TEX[t]
        for a in range(base, base + level_bytes(fmt, 1 << lw, 1 << lh)):
            mem[a] = rng.randrange(256)

    for t in range(len(TEX)):
        fill(t)
    out = open("vectors.txt", "w")

    def dump_mem():
        words = {}
        for a, b in mem.items():
            words.setdefault(a >> 3, 0)
            words[a >> 3] |= b << (8 * (a & 7))
        out.write("M %d\n" % len(words))
        for w in sorted(words):
            out.write("%07x %016x\n" % (w, words[w]))

    def pair(t=None, col=None):
        """A pair's texture class, taps in use and taps (line, offset, texel); col = (i, j) puts both
        pixels into that block column, across block row edges."""
        if t is None:
            t = rng.randrange(len(TEX))
            if stress and recent and rng.random() < 0.4:
                t = rng.choice(recent)[0]
        fmt, lw, lh, base = TEX[t]
        w, h = 1 << lw, 1 << lh
        bpp = FMT_BPP[fmt]
        taps, use = [], 0
        for p in range(2):
            i0, j0 = rng.randrange(-2, w + 2), rng.randrange(-2, h + 2)
            if col is not None:
                i0, j0 = col[0] % w, (col[1] + 4 * p * rng.randrange(1, max(2, h // 4))) % h
            if stress and rng.random() < 0.4:
                same = [r for r in recent if r[0] == t]
                if same:
                    i0, j0 = rng.choice(same)[1:]
            recent.append((t, i0, j0))
            del recent[:-12]
            linear = rng.random() < 0.8
            pts = ((i0, j0), (i0 + 1, j0), (i0, j0 + 1), (i0 + 1, j0 + 1))
            for k, (i, j) in enumerate(pts):
                a = texel_address(fmt, w, h, base, wrap(i, w, WRAP_REPEAT), wrap(j, h, WRAP_REPEAT))
                taps.append((a, (a & 63) | (wrap(j, h, WRAP_REPEAT) & 1 if fmt == FMT_RGBA8888_ROWS else 0)))
                if linear or k == 0:
                    use |= 1 << (4 * p + k)
        res = []
        for k, (a, off) in enumerate(taps):
            texel = sum(mem[a + b] << (8 * b) for b in range(bpp // 8))
            res.append((a >> 6, off, texel if (use >> k) & 1 else 0))
        return tap_class(fmt), use, res

    def group():
        r = rng.random()
        hv = 3 if r < 0.7 else 1 if r < 0.85 else 2
        col = None
        if sets and rng.random() < 0.6:          # both halves in one block column: one set
            col = (4 * rng.randrange(64) + rng.choice((1, 3)), 4 * rng.randrange(16) + 3)
        halves = []
        for h in range(2):
            if (hv >> h) & 1:
                c, u, taps = pair(t=(h % len(TEX)) if sets else None, col=col)
                if rng.random() < 0.05:          # an empty pass: a half without taps in use
                    u, taps = 0, [(l, o, 0) for (l, o, _) in taps]
            else:
                c, u, taps = 0, 0, [(0, 0, 0)] * 8
            halves.append((c, u, taps))
        out.write("G %d" % hv)
        for c, u, taps in halves:
            out.write(" %d %02x" % (c, u))
            for (l, o, t) in taps:
                out.write(" %07x %02x %08x" % (l, o, t))
        out.write("\n")

    dump_mem()
    for _ in range(n):
        group()
    out.write("I\n")
    fill(0)
    dump_mem()
    for _ in range(n):
        group()
    out.write("E\n")
    print("%d groups in two phases" % (2 * n))


if __name__ == "__main__":
    main()
