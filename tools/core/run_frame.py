#!/usr/bin/env python3
"""Render a golden scene on the MiSTer with the bring-up core and compare it with the model.

    run_frame.py SCENE [--host mister-fpga] [--frame N] [--out DIR]

Builds the scene's binned frame as an image at the device addresses of
doc/CORE.md §5, copies it and tools/core/mister_mem.py to the MiSTer, loads
it into DDR, rings the doorbell, waits for the fence, dumps the framebuffer
and compares it word for word with the model's render (PNG of both and of the
difference in --out). The Pinedra core must be loaded on the MiSTer.
"""
import argparse
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))
from scene_image import scene_frame               # noqa: E402
from pinedra.image import write_png               # noqa: E402

FB = 0x30000000
CTRL = 0x31000000
DESC = 0x31000100
FENCE = 0x31000140
HEAP = 0x34000000


def sh(host, cmd):
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", host, cmd], capture_output=True, text=True)
    out = (r.stdout + r.stderr).strip()
    out = "\n".join(l for l in out.splitlines() if "post-quantum" not in l and "store now" not in l and "openssh.com/pq" not in l)
    if r.returncode != 0:
        raise SystemExit("remote command failed (%d): %s\n%s" % (r.returncode, cmd, out))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("scene")
    ap.add_argument("--host", default="mister-fpga")
    ap.add_argument("--frame", type=int, default=None, help="frame number (default: time based)")
    ap.add_argument("--out", default=".")
    a = ap.parse_args()
    import time
    frame = a.frame if a.frame is not None else int(time.time()) & 0x7FFFFFFF
    fence_val = (frame * 2654435761) & 0xFFFFFFFF or 1
    words, exp, fb, refs, tiles = scene_frame(a.scene, DESC, HEAP, FENCE, fb_base=FB, frame=frame, fence_value=fence_val)
    # blob: runs of consecutive words
    blob = bytearray()
    addrs = sorted(words)
    i = 0
    while i < len(addrs):
        j = i
        while j + 1 < len(addrs) and addrs[j + 1] == addrs[j] + 1:
            j += 1
        data = b"".join(struct.pack("<Q", words[addrs[k]]) for k in range(i, j + 1))
        blob += struct.pack("<II", addrs[i] * 8, len(data)) + data
        i = j + 1
    os.makedirs(a.out, exist_ok=True)
    bpath = os.path.join(a.out, a.scene + ".blob")
    open(bpath, "wb").write(blob)
    print("%s: %dx%d, %d tiles, %d record references, image %d bytes" % (a.scene, fb.width, fb.height, tiles, refs, len(blob)))
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", bpath, os.path.join(HERE, "mister_mem.py"), "%s:/tmp/" % a.host], check=True)
    print(sh(a.host, "python3 /tmp/mister_mem.py status"))
    print(sh(a.host, "python3 /tmp/mister_mem.py load /tmp/%s.blob" % a.scene))
    print(sh(a.host, "python3 /tmp/mister_mem.py ring 0x%x %d" % (DESC, frame)))
    print(sh(a.host, "python3 /tmp/mister_mem.py wait 0x%x 0x%x 5" % (FENCE, fence_val)))
    print(sh(a.host, "python3 /tmp/mister_mem.py status"))
    print(sh(a.host, "python3 /tmp/mister_mem.py dump 0x%x %d %d %d /tmp/%s.raw" % (FB, fb.width, fb.height, fb.stride, a.scene)))
    rpath = os.path.join(a.out, a.scene + ".raw")
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", "%s:/tmp/%s.raw" % (a.host, a.scene), rpath], check=True)
    raw = open(rpath, "rb").read()
    got = {}
    for y in range(fb.height):
        for x in range(0, fb.width, 2):
            got[(FB + y * fb.stride + 4 * x) // 8] = struct.unpack_from("<Q", raw, 4 * (y * fb.width + x))[0]
    bad = sum(1 for ad, w in exp if got.get(ad) != w)
    # pictures
    def rows_of(words_at):
        rows = []
        for y in range(fb.height):
            r = []
            for x in range(0, fb.width, 2):
                w = words_at((FB + y * fb.stride + 4 * x) // 8)
                r += [w & 0xFFFFFFFF, w >> 32]
            rows.append(r)
        return rows
    ed = dict(exp)
    write_png(os.path.join(a.out, a.scene + "_device.png"), rows_of(lambda ad: got.get(ad, 0)))
    write_png(os.path.join(a.out, a.scene + "_model.png"), rows_of(lambda ad: ed[ad]))
    print("%d of %d framebuffer words differ from the model" % (bad, len(exp)))
    sys.exit(0 if bad == 0 else 1)


if __name__ == "__main__":
    main()
