#!/usr/bin/env python3
"""Write a 640 x 480 test pattern into the framebuffer the Pinedra core shows
after reset (0x3000_0000, stride 2560; doc/CORE.md §7), for checking the
analog video modes and HDMI by eye. Run it right after loading the core:
the first rendered frame replaces the framebuffer that is shown.

    test_pattern.py [--host mister-fpga]

The pattern: a one-pixel border on the outermost pixels (is anything
cropped?), corner squares red top left, green top right, blue bottom left,
white bottom right (orientation), a grey one-pixel grid every 32 pixels,
eight colour bars, and a circle that is round only with the right aspect.
"""
import argparse
import os
import struct
import subprocess
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
BASE, W, H, STRIDE = 0x30000000, 640, 480, 2560
BARS = [0xFFFFFF, 0xFFFF00, 0x00FFFF, 0x00FF00, 0xFF00FF, 0xFF0000, 0x0000FF, 0x000000]


def pixel(x, y):
    if x in (0, W - 1) or y in (0, H - 1):
        return 0xFFFFFF
    if x < 32 and y < 32:
        return 0xFF0000
    if x >= W - 32 and y < 32:
        return 0x00FF00
    if x < 32 and y >= H - 32:
        return 0x0000FF
    if x >= W - 32 and y >= H - 32:
        return 0xFFFFFF
    dx, dy = x - W // 2, y - H // 2
    if 200 * 200 - 400 <= dx * dx + dy * dy <= 200 * 200 + 400:
        return 0xFFFFFF
    if 176 <= y < 304 and 64 <= x < 576:
        return BARS[(x - 64) // 64]
    if x % 32 == 0 or y % 32 == 0:
        return 0x808080
    return 0x000000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="mister-fpga")
    a = ap.parse_args()
    data = bytearray(H * STRIDE)
    for y in range(H):
        for x in range(W):
            struct.pack_into("<I", data, y * STRIDE + 4 * x, pixel(x, y))
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "pnd_pattern.blob")
        open(path, "wb").write(struct.pack("<II", BASE, len(data)) + bytes(data))
        subprocess.run(["scp", "-q", "-o", "BatchMode=yes", path, os.path.join(HERE, "mister_mem.py"),
                        "%s:/tmp/" % a.host], check=True)
    out = subprocess.run(["ssh", "-o", "BatchMode=yes", a.host, "python3 /tmp/mister_mem.py load /tmp/pnd_pattern.blob"],
                         check=True, capture_output=True, text=True).stdout
    print(out.strip())


if __name__ == "__main__":
    main()
