"""Triangle-setup test vectors: raw vertex words, state and flags, with the
reference model's result (model/pinedra/setup.py, record layout of
doc/CORE.md via hwimage). Used by tests/test_setup_ucode.py (microcode
executor) and by the RTL testbench generator in this directory."""

import math
import os
import random
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))

from pinedra import f32 as F                                  # noqa: E402
from pinedra.memory import Memory                             # noqa: E402
from pinedra.gpu import decode_vertex                         # noqa: E402
from pinedra.setup import setup_triangle                      # noqa: E402
from pinedra.state import StateSnapshot, FramebufferConfig, RESET_VALUES, NUM_REGS  # noqa: E402
from pinedra.hwimage import _record_words                     # noqa: E402

FB_SIZES = ((256, 192), (640, 480), (1024, 768), (1280, 1024), (1920, 1080), (2048, 2048))


def f32bits(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def _rand_f32(rng, lo_exp, hi_exp, signed=True):
    k = rng.random()
    if k < 0.05:
        return 0.0
    m = rng.uniform(1.0, 2.0)
    v = m * 2.0 ** rng.randint(lo_exp, hi_exp)
    if signed and rng.random() < 0.5:
        v = -v
    return F.f32(v)


def random_triangle(rng):
    """Returns a dict: fmt, flags, regs (list), fb (w, h), words (3 lists of 32-bit vertex words)."""
    fbw, fbh = rng.choice(FB_SIZES)
    flags = rng.randrange(8)                      # tex0, tex1, flat
    fmt = 1 if (flags & 2) or rng.random() < 0.3 else 0
    regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
    if rng.random() < 0.3:
        x0, y0 = rng.randrange(fbw), rng.randrange(fbh)
        regs[0x00] = x0 | (y0 << 16)
        regs[0x01] = rng.randrange(x0, fbw + 64) | (rng.randrange(y0, fbh + 64) << 16)
    else:
        regs[0x01] = fbw | (fbh << 16)
    regs[0x02] = rng.randrange(8) if rng.random() < 0.4 else 0
    if rng.random() < 0.3:
        regs[0x04] = f32bits(_rand_f32(rng, -4, 4))
        regs[0x05] = f32bits(_rand_f32(rng, -2, 8))
        if rng.random() < 0.2:
            regs[0x04] = 0x80000000                 # -0.0: the path is taken, the offset is 0
    regs[0x1B] = rng.randrange(2)
    # positions in 1/256 px
    kind = rng.random()
    if kind < 0.4:                                  # small, on screen
        cx, cy = rng.uniform(0, fbw), rng.uniform(0, fbh)
        pts = [(cx + rng.uniform(-8, 8), cy + rng.uniform(-8, 8)) for _ in range(3)]
    elif kind < 0.8:                                # large, partly off screen
        pts = [(rng.uniform(-fbw / 2, fbw * 1.5), rng.uniform(-fbh / 2, fbh * 1.5)) for _ in range(3)]
    elif kind < 0.9:                                # far outside (|x| < 2^21 / 256 = 8192 px)
        pts = [(rng.uniform(-8000, 8000), rng.uniform(-8000, 8000)) for _ in range(3)]
    else:                                           # sliver
        x0, y0 = rng.uniform(0, fbw), rng.uniform(0, fbh)
        dx, dy = rng.uniform(-300, 300), rng.uniform(-300, 300)
        pts = [(x0, y0), (x0 + dx, y0 + dy), (x0 + dx * 0.5 + rng.uniform(-0.02, 0.02), y0 + dy * 0.5)]
    persp = rng.random() < 0.6
    tiny_rhw = rng.random() < 0.05
    words = []
    for (px, py) in pts:
        x = int(round(px * 256))
        y = int(round(py * 256))
        z = rng.randrange(1 << 24)
        fog = rng.choice((0, 255, rng.randrange(256)))
        if persp:
            rhw = F.f32(2.0 ** rng.uniform(-12 if tiny_rhw else -6, 3))
        else:
            rhw = 1.0
        col = [rng.choice((0, 255, rng.randrange(256))) for _ in range(4)]
        if rng.random() < 0.1:
            col = [0, 0, 0, 0]
        st = [_rand_f32(rng, -20, 12) if rng.random() < 0.8 else F.f32(rng.uniform(-4, 4)) for _ in range(4)]
        w = [x & 0xFFFFFFFF, y & 0xFFFFFFFF, z | (fog << 24), f32bits(rhw),
             col[0] | (col[1] << 8) | (col[2] << 16) | (col[3] << 24),
             f32bits(st[0]), f32bits(st[1])]
        w += [f32bits(st[2]), f32bits(st[3]), 0] if fmt == 1 else [0]
        words.append(w)
    return {"fmt": fmt, "flags": flags, "regs": regs, "fb": (fbw, fbh), "words": words}


def model_vertices(tri):
    """Decoded vertices after the flat-shading substitution (gpu.Gpu.draw)."""
    mem = Memory(256)
    verts = []
    for i, w in enumerate(tri["words"]):
        mem.write(64 * i, struct.pack("<%dI" % len(w), *w))
        verts.append(decode_vertex(mem, 64 * i, tri["fmt"]))
    if tri["flags"] & 4:
        for j in range(2):
            for key in ("r", "g", "b", "a", "fog"):
                verts[j][key] = verts[2][key]
    return verts


def model_setup(tri):
    """(SetupRecord or None, record words with state index 0 or None)."""
    verts = model_vertices(tri)
    fbw, fbh = tri["fb"]
    st = StateSnapshot(tri["regs"], [None, None], FramebufferConfig(width=fbw, height=fbh))
    tex = (bool(tri["flags"] & 1), bool(tri["flags"] & 2))
    rec = setup_triangle(verts, st, fbw, fbh, tri["flags"], tex)
    if rec is None:
        return None, None
    return rec, _record_words(rec, 0)


def in_bank(tri, rec, pre_swap=False):
    """IN-bank values as the integer front end loads them: in the SPEC's order
    after the swap of §9.3.1, or (pre_swap) in the original vertex order, which
    the hardware reads through its swap remapping. Returns the dict, or
    (dict, swapped) with pre_swap."""
    from importlib import import_module
    U = import_module("setup_ucode")
    v = model_vertices(tri)
    x = [vi["x"] for vi in v]
    y = [vi["y"] for vi in v]
    a2 = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0])
    swapped = a2 < 0
    if swapped:
        if not pre_swap:
            v = [v[0], v[2], v[1]]
        a2 = -a2
    inb = {}
    for i, vi in enumerate(v):
        b = U.IN_VSTRIDE * i
        inb[b + U.IN_P] = F.f32((vi["x"] - rec.rx) / 16.0)
        inb[b + U.IN_Q] = F.f32((vi["y"] - rec.ry) / 16.0)
        inb[b + U.IN_Z] = F.f32(float(vi["z"]))
        inb[b + U.IN_RHW] = vi["rhw"]
        for f, key in ((U.IN_R, "r"), (U.IN_G, "g"), (U.IN_B, "b"), (U.IN_A, "a"), (U.IN_FOG, "fog")):
            inb[b + f] = F.f32(float(vi[key]))
        inb[b + U.IN_S0], inb[b + U.IN_T0] = vi["s"][0], vi["t"][0]
        inb[b + U.IN_S1], inb[b + U.IN_T1] = vi["s"][1], vi["t"][1]
    inb[U.IN_INV] = F.div(1.0, F.scale2(F.f32(float(a2)), -8))

    def reg_f32(bits):
        return F.f32(struct.unpack("<f", struct.pack("<I", bits))[0])
    inb[U.IN_POF] = reg_f32(tri["regs"][0x04])
    inb[U.IN_POU] = reg_f32(tri["regs"][0x05])
    inb[U.IN_ONE] = 1.0
    inb[U.IN_SIXTEEN] = 16.0
    return (inb, swapped) if pre_swap else inb


def rngs(seed):
    return random.Random(seed)
