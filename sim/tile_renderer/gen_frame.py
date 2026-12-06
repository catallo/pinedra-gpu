#!/usr/bin/env python3
"""A golden scene as a tile-renderer test: memory image and expected framebuffer.

    gen_frame.py scene [outdir]

Writes mem.txt (word address and 64-bit value per line, word = byte address / 8),
expect.txt (expected framebuffer words) and info.txt (descriptor address,
framebuffer base, width, height, stride, record references, tiles).
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "tools", "core"))
from scene_image import scene_frame               # noqa: E402

DESC = 0x2F0000
HEAP = 0x300000


def main():
    name = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else "."
    words, exp, fb, refs, tiles = scene_frame(name, DESC, HEAP, DESC + 0x40)
    with open(os.path.join(out, "mem.txt"), "w") as f:
        for a in sorted(words):
            f.write("%07x %016x\n" % (a, words[a]))
    with open(os.path.join(out, "expect.txt"), "w") as f:
        for a, w in exp:
            f.write("%07x %016x\n" % (a, w))
    with open(os.path.join(out, "info.txt"), "w") as f:
        f.write("%x %x %d %d %d %d %d\n" % (DESC, fb.base, fb.width, fb.height, fb.stride, refs, tiles))
    print("%s: %dx%d, %d tiles with records, %d record references, %d image words"
          % (name, fb.width, fb.height, tiles, refs, len(words)))


if __name__ == "__main__":
    main()
