#!/usr/bin/env python3
"""Frames of a game trace as whole-core tests (tb_core_ring): command ring, memory image
and expected framebuffer in the files gen.py writes for a golden scene, and the model's
bins (bins.pickle) for check.py.

    gen_trace_ring.py TRACE FRAME[,FRAME...] [outdir] [--width 1024 --height 768] [--trace-size WxH]

The trace is replayed through the driver model with binning only. A FRAME's command words
become a ring that first restores the state the earlier frames left (SET_FB, every
register, the bound textures; a ring session starts from reset values, doc/CORE.md §6).
A fresh model GPU runs that ring on the memory as it was before the frame, for the
expected framebuffer and bins. The model's addresses move onto the device map
(doc/CORE.md §5) region by region; the texture heap goes above the bin heap, since the
driver model allocates every re-upload anew (Quake II reaches 96 MB). With several
frames, each goes to outdir/fNNNN. TRACE may be `apitrace pickle` output in a .pickle file.
"""
import argparse
import os
import pickle
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, os.path.join(ROOT, "model"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
from pinedra import Gpu, Memory                       # noqa: E402
from pinedra.commands import CommandWriter            # noqa: E402
from pinedra.gl import Driver                         # noqa: E402
from pinedra.gl.trace import pickle_stream, Replayer  # noqa: E402
import replay_trace as T                              # noqa: E402
import ring_scene as R                                # noqa: E402
from check import bin_keys                            # noqa: E402

VTX_DEV = 0x3101_0000                                 # vertex data, below the command ring
# (model base, size, device base)
REGIONS = [
    (T.FB_BASE, 8 << 20, 0x3000_0000),                # framebuffer 0
    (T.FENCE & ~0xFFF, 0x1000, R.CTRL + 0x1000),      # the fence, in the control block
    (T.VRING[0], R.RING - VTX_DEV, VTX_DEV),
    (T.THEAP[0], T.THEAP[1], 0x3500_0000),            # up to framebuffer 3 (0x3F80_0000)
]


def dev(a):
    for base, size, d in REGIONS:
        if base <= a < base + size:
            return a - base + d
    raise ValueError("model address %08x has no place on the device" % a)


def state_ring(gpu):
    """Packets that set the GPU's current state after a reset."""
    cw = CommandWriter()
    fb = gpu.fb
    cw.set_fb(fb.base, fb.width, fb.height, fb.stride)
    for i, v in enumerate(gpu.regs):
        cw.set_reg(i, v)
    for s in (0, 1):
        if gpu.tex[s] is not None:
            cw.bind_texture(s, gpu.tex[s])
    return cw.words


def write_frame(outdir, words, gpu, mem, drv, frame):
    """words: the frame's command words; gpu, mem: the model before it executes them."""
    ring = state_ring(gpu) + list(words)
    pre = bytes(mem.data)
    m = Memory(mem.size)
    m.data[:] = pre
    fresh = Gpu(m)
    cap = {}

    def capture(bins, fb):
        cap["bins"] = {k: list(v) for k, v in bins.items()}

    fresh.capture = capture
    fresh.execute(ring)
    fb, final = fresh.fb, m.data
    fa, fv = drv.fence_addr, drv.fence_value              # the frame's FENCE
    assert struct.unpack_from("<I", final, fa)[0] == fv, "the frame's fence was not written"
    assert drv.vring_ptr - T.VRING[0] <= R.RING - VTX_DEV, "vertex data do not fit below the ring"

    image = {}

    def put(lo, hi, nonzero_only=True):
        for a in range(lo & ~7, hi, 8):
            w = struct.unpack_from("<Q", pre, a)[0]
            if w or not nonzero_only:
                image[dev(a) // 8] = w

    put(T.VRING[0], drv.vring_ptr)
    put(T.THEAP[0], drv.theap_ptr)
    put(fb.base, fb.base + fb.stride * fb.height)
    dring = R.relocate(ring, dev)
    for i in range(0, len(dring), 2):
        image[(R.RING + 4 * i) // 8] = dring[i] | ((dring[i + 1] if i + 1 < len(dring) else 0) << 32)
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "mem.txt"), "w") as f:
        for a in sorted(image):
            f.write("%07x %016x\n" % (a, image[a]))
        f.write("%07x %016x\n" % ((R.CTRL + 0x20) // 8, R.RING | (R.ring_size(len(dring)) << 32)))
        f.write("%07x %016x\n" % ((R.CTRL + 0x28) // 8, R.HEAP | (R.HEAP_SIZE << 32)))
    with open(os.path.join(outdir, "expect.txt"), "w") as f:
        for y in range(fb.height):
            for x in range(0, fb.width, 2):
                a = fb.base + y * fb.stride + 4 * x
                f.write("%07x %016x\n" % (dev(a) // 8, struct.unpack_from("<Q", final, a)[0]))
    with open(os.path.join(outdir, "ring.txt"), "w") as f:
        for w in dring:
            f.write("%08x\n" % w)
    with open(os.path.join(outdir, "info.txt"), "w") as f:
        f.write("%d %x %x\n" % (len(dring), dev(fa), fv))
    with open(os.path.join(outdir, "bins.pickle"), "wb") as f:
        pickle.dump(bin_keys(cap["bins"], dev), f)
    refs = sum(len(v) for v in cap["bins"].values())
    print("frame %d: %dx%d, %d ring words (%d of them state), %d tiles with records, %d record references, "
          "%d image words, vertex data %.1f MB, texture heap %.1f MB"
          % (frame, fb.width, fb.height, len(dring), len(ring) - len(words), len(cap["bins"]), refs, len(image),
             (drv.vring_ptr - T.VRING[0]) / 1e6, (drv.theap_ptr - T.THEAP[0]) / 1e6), flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("frame")
    ap.add_argument("outdir", nargs="?", default=".")
    ap.add_argument("--width", type=int, default=1024)
    ap.add_argument("--height", type=int, default=768)
    ap.add_argument("--trace-size", default=None, help="WxH of the traced window")
    ap.add_argument("--tex16", type=int, default=0, help="mipmapped 32-bit textures stored in 16 bits: 1 where the alpha stays exact, 2 all (the C driver's PND_TEX16)")
    a = ap.parse_args()

    mem = Memory(T.THEAP[0] + T.THEAP[1])
    gpu = Gpu(mem)
    drv = Driver(gpu, a.width, a.height, T.FB_BASE, T.VRING, T.THEAP, T.FENCE, msaa=True, tex16=a.tex16)
    if a.trace_size:
        tw, th = (int(v) for v in a.trace_size.lower().split("x"))
        drv.vp_scale = (a.width / tw, a.height / th)
    rep = Replayer(drv)
    targets = sorted(int(f) for f in a.frame.split(","))
    t0 = time.time()
    frame = 0
    execute = gpu.execute

    def hooked(words):
        if frame in targets:
            outdir = a.outdir if len(targets) == 1 else os.path.join(a.outdir, "f%04d" % frame)
            write_frame(outdir, words, gpu, mem, drv, frame)
            print("frame %d written after %.0f s" % (frame, time.time() - t0), flush=True)
        return execute(words)

    gpu.execute = hooked
    for item in pickle_stream(a.trace, "apitrace"):
        if rep.feed(item, render=False):
            if frame == targets[-1]:
                break
            frame += 1


if __name__ == "__main__":
    main()
