#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""The pictures of scenes.c from two drivers: compare.py A B [LIMIT]

For each scene, the share of pixels that differ by more than 2 and by more than 16 in a channel, and the largest
difference. A scene differs when more than 1 % of its pixels differ by more than 16. Ends with status 1 when more than
LIMIT scenes differ (default 0)."""

import glob
import os
import sys

A, B = sys.argv[1:3]
LIMIT = int(sys.argv[3]) if len(sys.argv) > 3 else 0
bad = broken = 0
names = sorted(os.path.basename(f)[:-5] for f in glob.glob(A + "/*.rgba"))
for n in names:
    a = open(os.path.join(A, n + ".rgba"), "rb").read()
    b = open(os.path.join(B, n + ".rgba"), "rb").read()
    if len(a) != len(b):
        print(f"{n:16s} sizes differ: {len(a)} and {len(b)} bytes  <--")
        bad += 1
        broken += 1
        continue
    pixels = len(a) // 4
    d = [max(abs(a[i + k] - b[i + k]) for k in range(4)) for i in range(0, len(a), 4)]
    over2 = sum(x > 2 for x in d) * 100 / pixels
    over16 = sum(x > 16 for x in d) * 100 / pixels
    differs = over16 > 1
    bad += differs
    mark = "  <--" if differs else ""
    print(f"{n:16s} over 2: {over2:6.2f} %   over 16: {over16:6.2f} %   largest {max(d):3d}{mark}")
print(f"{len(names)} scenes, {bad} differ in more than 1 % of their pixels")
sys.exit(len(names) == 0 or bad > LIMIT or broken > 0)  # a picture of another size is never allowed
