#!/usr/bin/env python3
"""Vectors for tb_setup_fp: per triangle the IN-bank image (original vertex
order, swap flag), the program variant and the expected record words 1, 2 and
9.. (doc/CORE.md §3.2) from the reference model.

    gen.py count seed
"""
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "setup"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "rtl", "setup"))
import vectors as V          # noqa: E402
import setup_ucode as U      # noqa: E402

M64 = (1 << 64) - 1


def f32bits(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def main():
    count, seed = int(sys.argv[1]), int(sys.argv[2])
    rng = V.rngs(seed)
    n = 0
    with open("vectors.txt", "w") as f:
        while n < count:
            tri = V.random_triangle(rng)
            rec, words = V.model_setup(tri)
            if rec is None:
                continue
            inb, swapped = V.in_bank(tri, rec, pre_swap=True)
            off = tri["regs"][0x04] != 0 or tri["regs"][0x05] != 0
            var = U.variant_index(0 in rec.tex, 1 in rec.tex, off)
            nw = 9 + 3 * (7 + 2 * len(rec.tex))
            exp = [(1, (words[1] & M64) & ~0xFFFFFF), (2, words[2] & M64)] + \
                  [(k, words[k] & M64) for k in range(9, nw)]
            f.write("T %d %d %d %d\n" % (var, int(swapped), len(inb), len(exp)))
            for a in sorted(inb):
                f.write("%02x %08x\n" % (a, f32bits(inb[a])))
            for k, w in exp:
                f.write("%02x %016x\n" % (k, w))
            n += 1
        f.write("E 0 0 0 0\n")
    print("%d triangles" % n)


if __name__ == "__main__":
    main()
