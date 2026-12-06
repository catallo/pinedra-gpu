#!/usr/bin/env python3
"""Vectors for tb_tex_decode: palette, then (format, word, byte offset, expected RGBA8)."""
import os
import random
import struct
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.memory import Memory              # noqa: E402
from pinedra.texture import decode_texel       # noqa: E402

rng = random.Random(1)
mem = Memory(4096)
PAL = 2048
pal = [rng.randrange(1 << 32) for _ in range(256)]
for i, w in enumerate(pal):
    mem.write32(PAL + 4 * i, w)
with open("vectors.txt", "w") as f:
    for w in pal:
        f.write("%08x\n" % w)
    n = 0
    for fmt in range(9):
        bpp = {0: 32, 1: 16, 2: 16, 3: 16, 4: 8, 5: 8, 6: 16, 7: 8, 8: 32}[fmt]
        for _ in range(4000):
            word = rng.randrange(1 << 32)
            ofs = 0 if bpp == 32 else rng.choice((0, 2)) if bpp == 16 else rng.randrange(4)
            mem.write32(0, word)
            r, g, b, a = decode_texel(mem, fmt, ofs, PAL)
            f.write("%d %08x %d %08x\n" % (fmt, word, ofs, r | (g << 8) | (b << 16) | (a << 24)))
            n += 1
print("%d texels" % n)
