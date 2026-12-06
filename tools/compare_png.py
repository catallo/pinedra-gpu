#!/usr/bin/env python3
"""Compare two PNGs pixel by pixel: `compare_png.py reference.png candidate.png [diff.png]`.

Prints the mean absolute channel error, the share of pixels within 4/16/48
of the reference (max channel error), and writes a diff image (error x4,
clamped) when a third path is given.  Sizes must match (apitrace snapshots
of the traced window vs. the model's frame at the same size)."""

import sys
import os

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
from pinedra.image import read_png_rgb, write_png     # noqa: E402


def main():
    ref = read_png_rgb(sys.argv[1])
    cand = read_png_rgb(sys.argv[2])
    h, w = len(ref), len(ref[0])
    assert (len(cand), len(cand[0])) == (h, w), "size mismatch %dx%d vs %dx%d" % (w, h, len(cand[0]), len(cand))
    total = 0
    n = w * h
    within = [0, 0, 0]
    diff_rows = []
    worst = (0, None)
    for y in range(h):
        row = []
        for x in range(w):
            a, b = ref[y][x], cand[y][x]
            d = [abs(a[c] - b[c]) for c in range(3)]
            m = max(d)
            total += sum(d)
            if m <= 4:
                within[0] += 1
            if m <= 16:
                within[1] += 1
            if m <= 48:
                within[2] += 1
            if m > worst[0]:
                worst = (m, (x, y, a, b))
            row.append((0xFF << 24) | (min(255, d[0] * 4) << 16) | (min(255, d[1] * 4) << 8) | min(255, d[2] * 4))
        diff_rows.append(row)
    print("mean abs channel error: %.2f" % (total / (3 * n)))
    print("pixels within 4: %.1f%%   within 16: %.1f%%   within 48: %.1f%%" % tuple(100.0 * v / n for v in within))
    print("worst pixel: max err %d at %s" % (worst[0], worst[1]))
    if len(sys.argv) > 3:
        write_png(sys.argv[3], diff_rows)


if __name__ == "__main__":
    main()
