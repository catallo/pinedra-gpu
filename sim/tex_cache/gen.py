#!/usr/bin/env python3
"""Vectors for tb_tex_cache: textures in memory, pixel pairs of bilinear or
nearest footprints (model texel addressing, REPEAT wrap), expected texels.
Two phases: after phase 1 the cache is invalidated and texture 0 rewritten.

    gen.py pairs seed [stress|hits]

stress: eight 16 x 16 RGBA8888 textures 128 KB apart, so all their lines fall
into the same 16 sets (128 lines for 64 slots; 4 KB apart before core 1.4.1,
whose sets fold the line's bits 10:6 in), and pairs that often repeat recent
coordinates, so lines are asked for again while their fill is out.
hits: one 4 x 4 RGBA8888 texture (one line), so nearly every pair hits and
the queue fills when the output stops (tb +hold).
sets: one 256 x 64 RGBA8888 texture (64 blocks a row: with sets by address,
the test bench's TC_PLAIN_SETS, a block column is one set), half the pairs
with both pixels in one column and on block row edges, so a pair needs up to
four lines of one set (the most a pair can need).
rows: textures stored in rows only: 64 x 32, 1024 x 8 (64 lines a row: with sets
by address the rows j and j + 1 of a column of 16 texels share a set), 8 x 8 (narrower than
a line) and 16 x 16, beside one in blocks.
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
    (FMT_RGBA8888_ROWS, 6, 5, BASE + 0x10000),      # a framebuffer's rows (SPEC §8.2, D25)
]
BPP_CLASS = {32: 0, 16: 1, 8: 2}


def tap_class(fmt):
    return 3 if fmt == FMT_RGBA8888_ROWS else BPP_CLASS[FMT_BPP[fmt]]




def main():
    n, seed = int(sys.argv[1]), int(sys.argv[2])
    stress = len(sys.argv) > 3 and sys.argv[3] == "stress"
    if stress:
        TEX[:] = [(FMT_RGBA8888, 4, 4, BASE + 0x20000 * k) for k in range(8)]
    if len(sys.argv) > 3 and sys.argv[3] == "hits":
        TEX[:] = [(FMT_RGBA8888, 2, 2, BASE)]
    sets = len(sys.argv) > 3 and sys.argv[3] == "sets"
    if sets:
        TEX[:] = [(FMT_RGBA8888, 8, 6, BASE)]
    if len(sys.argv) > 3 and sys.argv[3] == "rows":
        TEX[:] = [(FMT_RGBA8888_ROWS, 6, 5, BASE), (FMT_RGBA8888_ROWS, 10, 3, BASE + 0x10000),
                  (FMT_RGBA8888_ROWS, 3, 3, BASE + 0x20000), (FMT_RGBA8888_ROWS, 4, 4, BASE + 0x21000),
                  (FMT_RGBA8888, 5, 5, BASE + 0x30000)]
    rng = random.Random(seed)
    recent = []
    mem = {}                                     # byte address -> byte, texture area only

    def fill(t):
        fmt, lw, lh, base = TEX[t]
        size = level_bytes(fmt, 1 << lw, 1 << lh)
        for a in range(base, base + size):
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

    def pair():
        t = rng.randrange(len(TEX))
        if stress and recent and rng.random() < 0.4:
            t = rng.choice(recent)[0]
        fmt, lw, lh, base = TEX[t]
        w, h = 1 << lw, 1 << lh
        bpp = FMT_BPP[fmt]
        taps, use = [], 0
        col = sets and rng.random() < 0.5
        ci, cj = 4 * rng.randrange(w // 4) + rng.choice((1, 3)), 4 * rng.randrange(h // 4) + 3
        for p in range(2):
            i0, j0 = rng.randrange(-2, w + 2), rng.randrange(-2, h + 2)
            if col:                              # one block column, across a block row edge
                i0, j0 = ci, (cj + 4 * p * rng.randrange(1, h // 4)) % h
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
                # rows: the row's parity in bit 0 of the offset, as tex_tap gives it
                taps.append((a, (a & 63) | (wrap(j, h, WRAP_REPEAT) & 1 if fmt == FMT_RGBA8888_ROWS else 0)))
                if linear or k == 0:
                    use |= 1 << (4 * p + k)
        out.write("P %d %02x" % (tap_class(fmt), use))
        for k, (a, off) in enumerate(taps):
            texel = sum(mem[a + b] << (8 * b) for b in range(bpp // 8))
            out.write(" %07x %02x %08x" % (a >> 6, off, texel if (use >> k) & 1 else 0))
        out.write("\n")

    dump_mem()
    for _ in range(n):
        pair()
    out.write("I\n")                             # invalidate, then texture 0 changes
    fill(0)
    dump_mem()
    for _ in range(n):
        pair()
    out.write("E\n")
    print("%d pairs in two phases" % (2 * n))


if __name__ == "__main__":
    main()
