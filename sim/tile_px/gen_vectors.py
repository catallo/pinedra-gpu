#!/usr/bin/env python3
"""Vectors for tile_pixel_lane from the model's write_pixel (SPEC §9.10).

One pixel lane holds 512 pixels; lane address a is pixel (2a mod 32, 2a div 32)
of a tile (even columns). Per-sample initial colors are equal in about half
of the pixels and differ in the rest, so blended writes take both the
one-job and the split path. The operation stream has address locality (to
provoke hazards), random coverage, coverage modifiers, every test and blend
mode, and state changes.

    I addr c0 c1 c2 c3 zs0 zs1 zs2 zs3      initial pixel (zs = stencil << 24 | depth)
    S slot depth sfunc sop blend bcolor logic cmask multisample msaa balpha
    O addr color z(96-bit hex, sample k at 24k) cov slot
    E addr c0 c1 c2 c3 zs0 zs1 zs2 zs3      expected final pixel

    gen_vectors.py count seed out msaa
"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.tilebuf import Tile, write_pixel                     # noqa: E402
from pinedra.state import (StateSnapshot, RESET_VALUES, NUM_REGS, DEPTH, STENCIL_FUNC, STENCIL_OP,
                           BLEND, BLEND_ALPHA, BLEND_COLOR, LOGIC_OP, COLOR_MASK, MULTISAMPLE, rgba_pack)   # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 6000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
msaa = int(sys.argv[4]) if len(sys.argv) > 4 else 1
rnd = random.Random(seed)
S = 2 if msaa else 1                     # two samples a pixel (SPEC D29)


def rand_regs():
    regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
    regs[DEPTH] = int(rnd.random() < 0.8) | (rnd.randrange(8) << 1) | (int(rnd.random() < 0.8) << 4)
    regs[STENCIL_FUNC] = int(rnd.random() < 0.35) | (rnd.randrange(8) << 1) | (rnd.randrange(256) << 8) | \
        (rnd.choice([0xFF, 0xFF, rnd.randrange(256)]) << 16) | (rnd.choice([0xFF, 0xFF, rnd.randrange(256)]) << 24)
    regs[STENCIL_OP] = rnd.randrange(8) | (rnd.randrange(8) << 3) | (rnd.randrange(8) << 6)
    regs[BLEND] = int(rnd.random() < 0.6) | (rnd.randrange(15) << 1) | (rnd.randrange(15) << 5) | (rnd.randrange(3) << 9)
    regs[BLEND_COLOR] = rnd.randrange(1 << 32)
    # alpha's own factors and equation in half the states; the bits above bit 0 are set either way
    regs[BLEND_ALPHA] = int(rnd.random() < 0.5) | (rnd.randrange(15) << 1) | (rnd.randrange(15) << 5) | (rnd.randrange(3) << 9)
    regs[LOGIC_OP] = int(rnd.random() < 0.15) | (rnd.randrange(16) << 1)
    regs[COLOR_MASK] = rnd.choice([0xF, 0xF, 0xF, rnd.randrange(16)])
    regs[MULTISAMPLE] = 0
    if rnd.random() < 0.2:
        regs[MULTISAMPLE] = rnd.randrange(8) | (rnd.randrange(256) << 8)
    return regs


def pix(a):
    p = 2 * a
    return p % 32, p // 32


def zs(tile, idx):
    return (tile.stencil[idx] << 24) | tile.depth[idx]


def pixel_line(tag, tile, a):
    lx, ly = pix(a)
    cs, zz = [], []
    for k in range(4):
        if k < S:
            idx = tile.index(lx, ly, k)
            cs.append(rgba_pack(*tile.color[idx]))
            zz.append(zs(tile, idx))
        else:
            cs.append(0)
            zz.append(0)
    return "%s %03x %s %s" % (tag, a, " ".join("%08x" % c for c in cs), " ".join("%08x" % z for z in zz))


tile = Tile(S)
lines = []
for a in range(512):
    lx, ly = pix(a)
    same = rnd.random() < 0.5
    base = tuple(rnd.randrange(256) for _ in range(4))
    for k in range(S):
        idx = tile.index(lx, ly, k)
        tile.color[idx] = base if same else tuple(rnd.randrange(256) for _ in range(4))
        tile.depth[idx] = rnd.randrange(1 << 24)
        tile.stencil[idx] = rnd.randrange(256)
    lines.append(pixel_line("I", tile, a))

state, slot, recent = None, 3, []
for n in range(count):
    if state is None or rnd.random() < 0.01:
        regs = rand_regs()
        state = StateSnapshot(regs, (None, None), None)
        slot = (slot + 1) & 3
        lines.append("S %d %08x %08x %08x %08x %08x %08x %x %08x %d %08x" % (
            slot, regs[DEPTH], regs[STENCIL_FUNC], regs[STENCIL_OP], regs[BLEND], regs[BLEND_COLOR],
            regs[LOGIC_OP], regs[COLOR_MASK], regs[MULTISAMPLE], msaa, regs[BLEND_ALPHA]))
    k = rnd.random()
    if recent and k < 0.3:
        a = rnd.choice(recent[-8:])
    elif k < 0.6:
        a = rnd.randrange(64)
    else:
        a = rnd.randrange(512)
    recent.append(a)
    lx, ly = pix(a)
    color = tuple(rnd.choice([0, 255, rnd.randrange(256)]) for _ in range(4))
    zsv = []
    for s in range(4):
        idx = tile.index(lx, ly, s) if s < S else None
        zsv.append(rnd.choice([tile.depth[idx], rnd.randrange(1 << 24), rnd.randrange(1 << 24)]) if idx is not None
                   else rnd.randrange(1 << 24))
    cov = rnd.choice([0xF, 0xF, 0xF, rnd.randrange(16)]) if msaa else rnd.choice([1, 1, 1, 0])
    write_pixel(tile, state, lx, ly, cov, color, zsv[:S], bool(msaa))
    zhex = sum(z << (24 * s) for s, z in enumerate(zsv))
    lines.append("O %03x %08x %024x %x %d" % (a, rgba_pack(*color), zhex, cov, slot))

for a in range(512):
    lines.append(pixel_line("E", tile, a))
with open(out, "w") as f:
    f.write("\n".join(lines) + "\n")
print("%d operations (msaa %d) -> %s" % (count, msaa, out))
