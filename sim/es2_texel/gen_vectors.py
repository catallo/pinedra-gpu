"""Tests for the texel units of rtl/es2: gen_vectors.py COUNT SEED FILE

A line: a texture, a quad's coordinates, what the model makes of them, and the texels of one of its pixels."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2.state import FMT_BPP, FMT_RGBA8888_ROWS, WRAP_CLAMP, TextureDescriptor
from pinedra.es2.texture import (
    level_base,
    level_dims,
    lod_lambda,
    rho_lambda,
    sample_level,
    select_levels,
    taps,
    texel_coords,
)

R = random.Random(int(sys.argv[2]))
TOP = (1 << 31) - 1


class Recorder:
    """A memory that notes the addresses read"""

    def __init__(self):
        self.read = []

    def read32(self, a):
        self.read.append(a)
        return 0

    read16 = read8 = read32


def texture():
    fmt = R.choice([f for f in FMT_BPP if f != FMT_RGBA8888_ROWS] + [FMT_RGBA8888_ROWS] * 3)
    d = dict(base=R.randrange(1 << 25) << 6, fmt=fmt, min_filter=R.randrange(6), mag_filter=R.randrange(2))
    d["lod_bias"] = R.choice([0, 0, R.randrange(-2048, 2048), R.randrange(-32768, 32768)])
    kind = R.random()
    if kind < 0.35:  # any sides
        d["width"], d["height"] = (R.choice([R.randrange(1, 4097), R.randrange(1, 70)]) for _ in range(2))
        if d["width"] & d["width"] - 1 or d["height"] & d["height"] - 1:
            return TextureDescriptor(wrap_s=WRAP_CLAMP, wrap_t=WRAP_CLAMP, **d)
    lw = R.randrange(13)
    cube = kind > 0.85
    lh = lw if cube else R.randrange(13)
    d["width"], d["height"] = 1 << lw, 1 << lh
    levels = 1 if fmt == FMT_RGBA8888_ROWS else R.choice([max(lw, lh) + 1, R.randrange(1, max(lw, lh) + 2)])
    return TextureDescriptor(wrap_s=R.randrange(3), wrap_t=R.randrange(3), levels=levels, cube=cube, **d)


def coordinate(size):
    k = R.random()
    if k < 0.04:
        return R.choice([TOP, -TOP, 0, -1, 1 << 18, (1 << 18) - 1])
    if k < 0.10:
        return R.randrange(-TOP, TOP + 1)
    if k < 0.35:  # at or next to the edge between two texels, and half a texel from it
        return (R.randrange(-size, 4 * size) << 17) // size + R.randrange(-3, 4)
    return R.randrange(-(1 << 18), 1 << 19)


def step():
    n = R.choice([0, 1, 1 << 8, 1 << 14, 1 << R.randrange(31)])
    return R.randrange(-n, n + 1)


def clamp(x):
    return max(-TOP, min(TOP, x))


class Line:
    def __init__(self):
        self.word = self.bits = 0

    def put(self, bits, *values):
        for v in values:
            self.word = self.word << bits | v & (1 << bits) - 1
            self.bits += bits


with open(sys.argv[3], "w") as out:
    for _ in range(int(sys.argv[1])):
        d = texture()
        line = Line()
        if R.random() < 0.1:  # a quad on a cube map's edge: its largest step as s of pixel 1
            big = R.randrange(1 << R.randrange(1, 33))
            st = [(0, 0), (big, 0), (0, 0)]
            uv = [texel_coords(d, *x) for x in st]
            lam = rho_lambda(d, big * d.width >> 2)
        else:
            s, t = coordinate(d.width), coordinate(d.height)
            st = [(s, t)] + [(clamp(s + step()), clamp(t + step())) for _ in range(2)]
            uv = [texel_coords(d, *x) for x in st]
            lam = lod_lambda(d, uv + [None])
        bias = R.choice([0, 0, R.randrange(-600, 600), R.randrange(-(1 << 21), 1 << 21)])
        own = max(-32768, min(32512, lam + bias))
        l0, l1, f, linear = select_levels(d, own)
        # the texels of pixel 0 at a level of its own choice, so that all levels and filters are covered
        level, filt, face = R.choice([l0, R.randrange(d.levels)]), R.randrange(2), R.randrange(6) if d.cube else 0
        mem = Recorder()
        sample_level(mem, d, level, *uv[0], filt, face)
        rows = d.fmt == FMT_RGBA8888_ROWS
        base = level_base(d, level, face)
        if rows:  # the cache wants the parity of a texel's row in bit 0
            per_row = (level_dims(d, level)[0] + 15) // 16
            mem.read = [a | (a - base) // 64 // per_row & 1 for a in mem.read]
        mem.read += [0] * (4 - len(mem.read))
        _, _, fu, fv = taps(d, level, *uv[0], filt)
        ws, wt = (WRAP_CLAMP, WRAP_CLAMP) if d.cube else (d.wrap_s, d.wrap_t)
        line.put(12, d.width - 1, d.height - 1)
        line.put(16, d.lod_bias)
        line.put(4, d.min_filter << 1 | d.mag_filter, d.levels - 1)
        line.put(2, 3 if rows else {32: 0, 16: 1, 8: 2}[FMT_BPP[d.fmt]], ws, wt)
        line.put(33, *(c for x in st for c in x))
        line.put(43, *(c for x in uv for c in x))
        line.put(16, lam)
        line.put(22, bias)
        line.put(4, l0, l1)
        line.put(8, f, linear)
        line.put(4, level, filt)
        line.put(26, base >> 6)
        line.put(32, *mem.read)
        line.put(8, fu, fv)
        assert line.bits == 750, line.bits
        out.write("%0188x\n" % line.word)
