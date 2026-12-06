#!/usr/bin/env python3
"""A golden scene as a binned frame image (doc/CORE.md) plus its expected framebuffer.

Used by the Verilator frame test (sim/tile_renderer/gen_frame.py) and by the
device run (tools/core/run_frame.py). The scene is rendered by the model with
the capture hook; the binned frame is written as an image at the given
addresses, with the framebuffer moved to `fb_base`.
"""
import dataclasses
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, os.path.join(ROOT, "tests"))
sys.path.insert(0, os.path.join(ROOT, "tests", "scenes"))
sys.path.insert(0, os.path.join(ROOT, "model"))

import helpers                                    # noqa: E402
import scenes                                     # noqa: E402
from pinedra.hwimage import build_image           # noqa: E402


TEXTURES = 0x3200_0000          # model address 0 -> the texture heap (doc/CORE.md §5; the model memory is 4 MB)


def scene_frame(name, desc, heap, fence, fb_base=None, frame=1, fence_value=0x600DF00D):
    """Returns (words {word address: u64}, expected [(word address, u64)], fb, references, tiles).
    What the scene wrote before it ran (textures, vertices) moves into the texture heap, and the
    state snapshots point there."""
    fn = dict(scenes.SCENES)[name]
    cap = {"regions": []}
    orig_run = helpers.Scene.run
    from pinedra.memory import Memory
    orig_write = Memory.write

    def write(self, addr, blob):
        # memory the scene writes before it runs (textures, vertices): it goes into the image
        if "mem" not in cap:
            cap["regions"].append((addr, len(blob)))
        return orig_write(self, addr, blob)

    def run(self, discard=False):
        def c(bins, fb):
            cap.setdefault("bins", {k: list(v) for k, v in bins.items()})
            cap.setdefault("fb", fb)
            cap.setdefault("mem", bytes(self.mem.data))
            cap.setdefault("discard", self.gpu.discard)
        self.gpu.capture = c
        r = orig_run(self, discard)
        cap["final"] = bytes(self.mem.data)
        return r

    helpers.Scene.run = run
    Memory.write = write
    try:
        fn()
    finally:
        helpers.Scene.run = orig_run
        Memory.write = orig_write
    fb0 = cap["fb"]
    fb = fb0 if fb_base is None else dataclasses.replace(fb0, base=fb_base)
    img, used = build_image(cap["bins"], fb, heap, desc, frame=frame, fence_addr=fence, fence_value=fence_value,
                            discard=cap.get("discard", False), tex_offset=TEXTURES)
    words = {}
    for addr, n in cap["regions"]:
        for a in range(addr & ~7, addr + n, 8):
            words[(TEXTURES + a) // 8] = struct.unpack_from("<Q", cap["mem"], a)[0]
    for addr, data in img.blocks:
        for i in range(0, len(data), 8):
            words[(addr + i) // 8] = struct.unpack_from("<Q", data, i)[0]
    pre, final = cap["mem"], cap["final"]
    expected = []
    for y in range(fb.height):
        for x in range(0, fb.width, 2):
            a0 = fb0.base + y * fb0.stride + 4 * x
            a = fb.base + y * fb.stride + 4 * x
            # the framebuffer as the model had it before the frame, zeros included: tiles that
            # load read it, and DDR is never clean
            words[a // 8] = struct.unpack_from("<Q", pre, a0)[0]
            expected.append((a // 8, struct.unpack_from("<Q", final, a0)[0]))
    refs = sum(len(v) for v in cap["bins"].values())
    return words, expected, fb, refs, len(cap["bins"])
