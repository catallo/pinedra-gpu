#!/usr/bin/env python3
"""dump_check.py FILE ... - a second reading of what `make -C sim/own_yc dump` wrote (the
pins of the colour encoder for two frames of colour bars, a line a video clock), by another
decoder than the bench's: numpy's least squares over the file, from the formulas of
doc/FRAMEWORK_INTERFACE.md section 19 and the settings in the file's head.

For every line: the burst between START and END after the sync's end as a sine and a cosine
part of increment * line number / 2^40; this burst and the one before give the carrier's phase
(their mean is 180 degrees) and PAL's sign. For every bar of every picture line: Y from green
(composite: twice the mean less 128), U and V from the sine's and cosine's parts with the gain
the burst's height gives, and R, G, B from them, against the bar's colour. Prints the worst
difference of 255 and fails beyond 2 %."""
import math
import re
import sys

import numpy as np

BARS = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0), (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)]


def fit(v, sn, cn):
    a = np.stack([np.ones_like(sn), sn, cn], axis=1)
    return np.linalg.lstsq(a, v, rcond=None)[0]


def check(name):
    head = [l for l in open(name) if l.startswith('#')]
    text = ''.join(head)
    p0 = int(re.search(r'P0 = (\d+)', text).group(1))
    inc = int(re.search(r'increment 0x([0-9a-fA-F]+)', text).group(1), 16)
    first = int(re.search(r'START (\d+)', text).group(1))
    last = int(re.search(r'END (\d+)', text).group(1))
    cvbs, pal = bool(p0 & 2), bool(p0 & 4)
    d = np.loadtxt(name, dtype=np.int64, comments='#')
    r, g, b, hs, de = d[:, 0], d[:, 1], d[:, 2], d[:, 3], d[:, 5]
    pin = (g if cvbs else r).astype(float)
    t = np.arange(len(d), dtype=np.int64)
    ph = ((inc * t) % (1 << 40)).astype(float) * (2 * math.pi / (1 << 40))
    ends = np.flatnonzero((hs[1:] == 1) & (hs[:-1] == 0)) + 1            # the first clock after each sync
    nom = 55.0 if pal else 51.0
    prev = None
    worst, bars, lines, amps, swings = 0.0, 0, 0, [], []
    assert b.max() == 0, 'blue carries something'
    if cvbs:
        assert r.max() == 0, 'composite: red carries something'
    for k in range(len(ends) - 1):
        e, nxt = ends[k], ends[k + 1]
        pic = np.flatnonzero(de[e:nxt])
        stop = min(last - 1, pic[0] - 1) if len(pic) else last - 1
        w = slice(e + first + 1, e + stop + 1)
        _, bs, bc = fit(pin[w], np.sin(ph[w]), np.cos(ph[w]))
        if prev is None:
            prev = (bs, bc)
            continue
        ref = math.atan2(bc + prev[1], bs + prev[0])                      # the two bursts' mean: 180 degrees
        th = ref - math.pi
        swing = math.atan2(bc, bs) - ref
        swing = (swing + math.pi) % (2 * math.pi) - math.pi
        sign = -1.0 if (pal and swing > 0) else 1.0
        amp = math.hypot(bs, bc)
        prev = (bs, bc)
        lines += 1
        amps.append(amp * (2 if cvbs else 1) / nom)
        swings.append(math.degrees(swing))
        if not len(pic):
            continue
        for n, (rr, gg, bb) in enumerate(BARS):
            w = slice(e + pic[0] + 160 * n, e + pic[0] + 160 * n + 160)
            a, us, vc = fit(pin[w], np.sin(ph[w] + th), np.cos(ph[w] + th))
            y = 2 * a - 128 if cvbs else g[w].mean()
            u = us * nom / amp
            v = sign * vc * nom / amp
            red = y + v / 0.877
            blue = y + u / 0.492
            green = (y - 0.299 * red - 0.114 * blue) / 0.587
            worst = max(worst, abs(red - rr), abs(green - gg), abs(blue - bb))
            bars += 1
    sw = np.abs(np.array(swings))
    print('%s: %d lines, %d bars within %.2f of 255, k by the burst %.4f to %.4f, bursts %.2f to %.2f degrees from the mean of two'
          % (name.split('/')[-1], lines, bars, worst, min(amps), max(amps), sw.min(), sw.max()))
    return worst <= 0.02 * 255


if __name__ == '__main__':
    ok = all([check(f) for f in sys.argv[1:]])
    print('PASS' if ok else 'FAIL')
    sys.exit(0 if ok else 1)
