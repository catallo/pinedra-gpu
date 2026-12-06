#!/usr/bin/env python3
"""Frames of a game trace as tile-renderer tests: memory image and expected framebuffer,
in the files gen_frame.py writes for a golden scene.

    gen_trace_frame.py TRACE FRAME[,FRAME...] [--width 1024 --height 768] [--trace-size 640x480] [outdir]

The trace is replayed through the driver model with binning only, up to the last FRAME;
each FRAME is binned, captured (bins, framebuffer, memory) and rendered by the reference
model for the expected framebuffer. The image holds the frame's bins (doc/CORE.md) and the
texture heap the driver has filled. With several frames, each goes to outdir/fNNNN. TRACE
may be `apitrace pickle` output saved to a .pickle file. Rendering a 1024 x 768 frame in
the model takes minutes.
"""
import argparse
import os
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, os.path.join(ROOT, "model"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
from pinedra import Gpu, Memory                       # noqa: E402
from pinedra.gl import Driver                         # noqa: E402
from pinedra.gl.trace import pickle_stream, Replayer  # noqa: E402
from pinedra.hwimage import build_image               # noqa: E402
import replay_trace as R                              # noqa: E402

DESC = 0x0FFF0000                                     # above the model's texture heap
HEAP = 0x10000000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("frame")
    ap.add_argument("outdir", nargs="?", default=".")
    ap.add_argument("--width", type=int, default=1024)
    ap.add_argument("--height", type=int, default=768)
    ap.add_argument("--trace-size", default=None, help="WxH of the traced window")
    a = ap.parse_args()

    mem = Memory(R.THEAP[0] + R.THEAP[1])
    gpu = Gpu(mem)
    drv = Driver(gpu, a.width, a.height, R.FB_BASE, R.VRING, R.THEAP, R.FENCE, msaa=True)
    if a.trace_size:
        tw, th = (int(v) for v in a.trace_size.lower().split("x"))
        drv.vp_scale = (a.width / tw, a.height / th)
    rep = Replayer(drv)
    targets = sorted(int(f) for f in a.frame.split(","))
    cap = {}

    def capture(bins, fb):
        cap["bins"] = {k: list(v) for k, v in bins.items()}
        cap["fb"] = fb
        cap["discard"] = gpu.discard
        cap["pre"] = bytes(mem.data)

    t0 = time.time()
    frame = 0
    for item in pickle_stream(a.trace, "apitrace"):
        if frame in targets:
            gpu.capture = capture
        if rep.feed(item, render=(frame in targets)):
            if frame in targets:
                gpu.capture = None
                print("frame %d captured and rendered after %.0f s" % (frame, time.time() - t0))
                outdir = a.outdir if len(targets) == 1 else os.path.join(a.outdir, "f%04d" % frame)
                os.makedirs(outdir, exist_ok=True)
                write_frame(a, cap, mem, drv, frame, outdir)
                if frame == targets[-1]:
                    break
            frame += 1


def write_frame(a, cap, mem, drv, frame, outdir):
    fb = cap["fb"]
    img, used = build_image(cap["bins"], fb, HEAP, DESC, frame=1, fence_addr=DESC + 0x40, fence_value=0x600DF00D,
                            discard=cap["discard"])
    pre, final = cap["pre"], bytes(mem.data)
    words = {}
    # the texture heap as the driver filled it
    for addr in range(R.THEAP[0], drv.theap_ptr, 8):
        w = struct.unpack_from("<Q", pre, addr)[0]
        if w:
            words[addr // 8] = w
    for addr, data in img.blocks:
        for i in range(0, len(data), 8):
            words[(addr + i) // 8] = struct.unpack_from("<Q", data, i)[0]
    expected = []
    for y in range(fb.height):
        for x in range(0, fb.width, 2):
            ad = fb.base + y * fb.stride + 4 * x
            w0 = struct.unpack_from("<Q", pre, ad)[0]
            if w0:
                words[ad // 8] = w0
            expected.append((ad // 8, struct.unpack_from("<Q", final, ad)[0]))
    refs = sum(len(v) for v in cap["bins"].values())
    with open(os.path.join(outdir, "mem.txt"), "w") as f:
        for ad in sorted(words):
            f.write("%07x %016x\n" % (ad, words[ad]))
    with open(os.path.join(outdir, "expect.txt"), "w") as f:
        for ad, w in expected:
            f.write("%07x %016x\n" % (ad, w))
    with open(os.path.join(outdir, "info.txt"), "w") as f:
        f.write("%x %x %d %d %d %d %d\n" % (DESC, fb.base, fb.width, fb.height, fb.stride, refs, len(cap["bins"])))
    print("%s frame %d: %dx%d, %d tiles with records, %d record references, discard %d, %d image words, "
          "texture heap %.1f MB" % (os.path.basename(a.trace), frame, fb.width, fb.height, len(cap["bins"]), refs,
                                     cap["discard"], len(words), (drv.theap_ptr - R.THEAP[0]) / 1e6))


if __name__ == "__main__":
    main()
