#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""overlay.c's pictures (DIR/before.rgba, DIR/after.rgba, 640 x 480 read by glReadPixels, the bottom row first):

    check_overlay.py OFF ON [DETAILED]

OFF without the overlay, ON with it, the compact panel (PND_HUD=1), DETAILED the detailed one (PND_HUD=5). The last
frame before its swap must be the same in all: the overlay's state did not stay. Without the overlay the swap changes
nothing; with it the panel at the top right darkens what is under it, and nothing else changes."""
import sys

W, H = 640, 480
U = H / 480                       # hud_core.c: everything in units of a 480th of the window's height
X0, X1, Y0 = W - (12 + 156) * U, W - 12 * U, 12 * U     # the statistics' panel (STATS_W, its 12 units from the edges)


def load(d, n):
    b = open(f"{d}/{n}.rgba", "rb").read()
    assert len(b) == W * H * 4, (d, n, len(b))
    return b


def changed(a, b):
    """the pixels that differ, as (x, y) from the top left"""
    out = []
    for i in range(0, len(a), 4):
        if a[i:i + 3] != b[i:i + 3]:
            p = i // 4
            out.append((p % W, H - 1 - p // W))
    return out


bad = 0
off, rest = sys.argv[1], sys.argv[2:]
base = load(off, "before")
if load(off, "after") != base:
    print("without the overlay: the swap changed the picture")
    bad = 1
for d, units in zip(rest, (82, 82 + 74)):
    if load(d, "before") != base:
        print(f"{d}: the frame before its swap differs from the one without the overlay: its state stayed")
        bad = 1
    px = changed(base, load(d, "after"))
    y1 = Y0 + units * U
    out = [p for p in px if not (X0 <= p[0] < X1 and Y0 <= p[1] < y1)]
    area = (X1 - X0) * (y1 - Y0)
    print(f"{d}: {len(px)} pixels changed, {len(px) / area:.0%} of the panel's, {len(out)} outside it")
    if out or len(px) < 0.9 * area:
        print(f"{d}: expected the panel's pixels changed and none outside (first outside: {out[:3]})")
        bad = 1
sys.exit(bad)
