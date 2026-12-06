#!/usr/bin/env python3
"""Vectors for tb_setup_unit: triangles as vertex words with their draw
context, and the reference model's record (doc/CORE.md §3.2) or a discard.

    gen.py count seed
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "setup"))
import vectors as V          # noqa: E402

M64 = (1 << 64) - 1


def main():
    count, seed = int(sys.argv[1]), int(sys.argv[2])
    rng = V.rngs(seed)
    kept = 0
    with open("vectors.txt", "w") as f:
        for i in range(count):
            tri = V.random_triangle(rng)
            state = rng.randrange(1 << 16)
            rec, _ = V.model_setup(tri)
            r = tri["regs"]
            words = sum(tri["words"], [])
            f.write("T %d %d %x %x %d %x %x %x %x %x %d\n" % (
                tri["flags"], tri["fmt"], r[0], r[1], r[2] & 7, r[4], r[5], tri["fb"][0], tri["fb"][1], state,
                len(words)))
            for w in words:
                f.write("%08x\n" % w)
            if rec is None:
                f.write("D 0\n")
            else:
                from pinedra.hwimage import _record_words
                rw = _record_words(rec, state)
                n = 9 + 3 * (7 + 2 * len(rec.tex))
                f.write("R %d\n" % n)
                for k in range(n):
                    f.write("%016x\n" % (rw[k] & M64))
                kept += 1
        f.write("E 0 0 0 0 0 0 0 0 0 0 0\n")
    print("%d triangles, %d records" % (count, kept))


if __name__ == "__main__":
    main()
