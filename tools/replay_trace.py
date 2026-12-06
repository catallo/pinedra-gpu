#!/usr/bin/env python3
"""Replay an apitrace capture through the Pinedra driver and reference model.

  replay_trace.py game.trace --frames 0-20 [--width 320 --height 240] [--render]
                 [--png out/] [--stats stats.json]

Without --render only binning runs (fast); with --render the frames in the
range are rasterized by the reference model (slow: seconds to minutes per
frame) and written as PNG.  Statistics per frame always include triangles,
clipped triangles, draws, state packets, texture uploads, vertex bytes and
bin-list sizes.  Unsupported GL calls are listed at the end.
"""

import argparse
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "model"))

from pinedra import Gpu, Memory                       # noqa: E402
from pinedra.gl import Driver                         # noqa: E402
from pinedra.gl.trace import pickle_stream, Replayer  # noqa: E402
from pinedra.image import write_png                   # noqa: E402

FB_BASE = 0x00100000
VRING = (0x01000000, 24 << 20)
THEAP = (0x03000000, 168 << 20)        # the device's texture heap, 0x3500_0000 up to framebuffer 3
FENCE = 0x00001000


def parse_range(s):
    if "-" in s:
        a, b = s.split("-")
        return int(a), int(b)
    return int(s), int(s)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("--frames", default="0-0", help="first-last frame to process (inclusive)")
    ap.add_argument("--width", type=int, default=640)
    ap.add_argument("--height", type=int, default=480)
    ap.add_argument("--render", action="store_true")
    ap.add_argument("--no-msaa", action="store_true")
    ap.add_argument("--png", default=None, help="directory for rendered frames")
    ap.add_argument("--stats", default=None, help="write per-frame statistics as JSON")
    ap.add_argument("--apitrace", default="apitrace")
    ap.add_argument("--tex16", type=int, default=0, help="mipmapped 32-bit textures stored in 16 bits: 1 where the alpha stays exact, 2 all (the C driver's PND_TEX16)")
    ap.add_argument("--texcache", action="store_true", help="simulate texture cache candidates (statistics only, with --render)")
    ap.add_argument("--trace-size", default=None, help="WxH of the traced window; viewports and scissors are rescaled to --width/--height")
    args = ap.parse_args()
    first, last = parse_range(args.frames)

    mem = Memory(THEAP[0] + THEAP[1])
    gpu = Gpu(mem)
    if args.texcache:
        from pinedra.texcache import TexCacheStats, stat_keys
        gpu.texcache = TexCacheStats()
        for k in stat_keys():
            gpu.stats[k] = 0
    drv = Driver(gpu, args.width, args.height, FB_BASE, VRING, THEAP, FENCE, msaa=not args.no_msaa, tex16=args.tex16)
    if args.trace_size:
        tw, th = (int(v) for v in args.trace_size.lower().split("x"))
        drv.vp_scale = (args.width / tw, args.height / th)
    rep = Replayer(drv)
    if args.png:
        os.makedirs(args.png, exist_ok=True)

    t0 = time.time()
    frame = 0
    for item in pickle_stream(args.trace, args.apitrace):
        render = args.render and first <= frame <= last
        ended = rep.feed(item, render=render)
        if ended:
            st = rep.frames[-1]
            if first <= frame <= last:
                print("frame %4d  calls %6d  tris %6d (clipped %4d, gpu-culled %4d)  draws %4d  state %4d  "
                      "vtx %7d B  tex-up %3d/%7d B  tiles %3d  recs %6d  max/tile %4d  %.1fs"
                      % (frame, st["calls"], st["triangles_out"], st["clipped"], st["gpu_culled"], st["draws"],
                         st["state_packets"], st["vertices_bytes"], st["tex_uploads"], st["tex_upload_bytes"],
                         st["bins"].get("tiles", 0), st["bins"].get("records", 0), st["bins"].get("max_per_tile", 0),
                         time.time() - t0))
                if render and args.png:
                    write_png(os.path.join(args.png, "frame_%04d.png" % frame), gpu.read_framebuffer())
            frame += 1
            if frame > last:
                break
    if args.stats:
        json.dump(rep.frames, open(args.stats, "w"), indent=1)
    if drv.unsupported:
        print("unsupported / skipped calls:")
        for k, v in sorted(drv.unsupported.items(), key=lambda kv: -kv[1]):
            print("  %7d  %s" % (v, k))
    print("done: %d frames, %d calls, %.1fs" % (frame, rep.calls, time.time() - t0))


if __name__ == "__main__":
    main()
