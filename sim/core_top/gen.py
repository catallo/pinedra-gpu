#!/usr/bin/env python3
"""Device-address image of a scene for the core_top test (doc/CORE.md §5 map)."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools", "core"))
from scene_image import scene_frame               # noqa: E402
words, exp, fb, refs, tiles = scene_frame(sys.argv[1], 0x31000100, 0x34000000, 0x31000140, fb_base=0x30000000,
                                          frame=6, fence_value=0x600DF00D)
words[0x31000000 // 8] = (5 << 32) | 0x31000100          # stale doorbell: frame 5
open("mem.txt", "w").write("".join("%07x %016x\n" % (a, words[a]) for a in sorted(words)))
open("expect.txt", "w").write("".join("%07x %016x\n" % (a, w) for a, w in exp))
print("%s: %d words, %d tiles, %d references" % (sys.argv[1], len(words), tiles, refs))
