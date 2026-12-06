#!/usr/bin/env python3
"""Memory image and expectations for tb_core_ring: gen.py scene"""
import sys
import ring_scene as R


def main():
    name = sys.argv[1]
    indexed = len(sys.argv) > 2 and sys.argv[2] == "indexed"
    suffix = sys.argv[3] if len(sys.argv) > 3 else ""
    words, n, exp, (fa, fv), cap = R.ring_image(name, indexed)
    with open("mem%s.txt" % suffix, "w") as f:
        for a in sorted(words):
            f.write("%07x %016x\n" % (a, words[a]))
        # control block: ring and heap configuration; tail/epoch written by the testbench
        f.write("%07x %016x\n" % ((R.CTRL + 0x20) // 8, R.RING | (R.ring_size(n) << 32)))
        f.write("%07x %016x\n" % ((R.CTRL + 0x28) // 8, R.HEAP | (R.HEAP_SIZE << 32)))
    with open("expect%s.txt" % suffix, "w") as f:
        for a, v in exp:
            f.write("%07x %016x\n" % (a, v))
    with open("ring%s.txt" % suffix, "w") as f:
        for w in R.relocate(cap["words"], R.OFF):
            f.write("%08x\n" % w)
    with open("info%s.txt" % suffix, "w") as f:
        f.write("%d %x %x\n" % (n, fa, fv))
    recs = sum(len(v) for v in cap["bins"].values())
    print("%s: %d ring words, %d image words, %d tiles, %d record references, %dx%d"
          % (name, n, len(words), len(cap["bins"]), recs, cap["fb"].width, cap["fb"].height))


if __name__ == "__main__":
    main()
