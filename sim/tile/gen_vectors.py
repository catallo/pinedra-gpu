#!/usr/bin/env python3
"""Vectors for tile_lane from the model's write_pixel (SPEC §9.10).

One lane holds 512 samples; lane address a maps to model sample index 8*a
(pixel 2*a, sample 0 of a 4-sample tile). A random operation stream with
address locality (to provoke read-modify-write hazards) and random state
changes (slots) is applied to a model Tile; the file carries the initial
bank contents, the state writes, the operations and the final contents.

    I addr color depth stencil           initial contents (512 lines)
    S slot depth sfunc sop blend bcolor logic cmask
    O addr color z slot
    E addr color depth stencil           expected final contents (512 lines)
"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.tilebuf import Tile, write_pixel                     # noqa: E402
from pinedra.state import (StateSnapshot, RESET_VALUES, NUM_REGS, DEPTH, STENCIL_FUNC, STENCIL_OP,
                           BLEND, BLEND_COLOR, LOGIC_OP, COLOR_MASK, MULTISAMPLE, rgba_pack, rgba_unpack)   # noqa: E402

count = int(sys.argv[1]) if len(sys.argv) > 1 else 6000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"
rnd = random.Random(seed)


def rand_regs():
    regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
    d_en = rnd.random() < 0.8
    regs[DEPTH] = int(d_en) | (rnd.randrange(8) << 1) | (int(rnd.random() < 0.8) << 4)
    s_en = rnd.random() < 0.35
    regs[STENCIL_FUNC] = int(s_en) | (rnd.randrange(8) << 1) | (rnd.randrange(256) << 8) | \
        (rnd.choice([0xFF, 0xFF, rnd.randrange(256)]) << 16) | (rnd.choice([0xFF, 0xFF, rnd.randrange(256)]) << 24)
    regs[STENCIL_OP] = rnd.randrange(8) | (rnd.randrange(8) << 3) | (rnd.randrange(8) << 6)
    b_en = rnd.random() < 0.5
    regs[BLEND] = int(b_en) | (rnd.randrange(15) << 1) | (rnd.randrange(15) << 5) | (rnd.randrange(3) << 9)
    regs[BLEND_COLOR] = rnd.randrange(1 << 32)
    l_en = rnd.random() < 0.15
    regs[LOGIC_OP] = int(l_en) | (rnd.randrange(16) << 1)
    regs[COLOR_MASK] = rnd.choice([0xF, 0xF, 0xF, rnd.randrange(16)])
    regs[MULTISAMPLE] = 0
    return regs


def addr_to_pixel(a):
    p = 2 * a
    return p % 32, p // 32


tile = Tile(4)
lines = []
for a in range(512):
    color = tuple(rnd.randrange(256) for _ in range(4))
    depth = rnd.randrange(1 << 24)
    sten = rnd.randrange(256)
    idx = tile.index(*addr_to_pixel(a), 0)
    tile.color[idx] = color
    tile.depth[idx] = depth
    tile.stencil[idx] = sten
    lines.append("I %03x %08x %06x %02x" % (a, rgba_pack(*color), depth, sten))

state = None
slot = 3
recent = []
for n in range(count):
    if state is None or rnd.random() < 0.01:
        regs = rand_regs()
        state = StateSnapshot(regs, (None, None), None)
        slot = (slot + 1) & 3
        lines.append("S %d %08x %08x %08x %08x %08x %08x %x" % (
            slot, regs[DEPTH], regs[STENCIL_FUNC], regs[STENCIL_OP], regs[BLEND], regs[BLEND_COLOR],
            regs[LOGIC_OP], regs[COLOR_MASK]))
    k = rnd.random()
    if recent and k < 0.3:
        a = rnd.choice(recent[-8:])          # hazard: an address still in flight
    elif k < 0.6:
        a = rnd.randrange(64)                 # hot set
    else:
        a = rnd.randrange(512)
    recent.append(a)
    color = tuple(rnd.choice([0, 255, rnd.randrange(256)]) for _ in range(4))
    idx = tile.index(*addr_to_pixel(a), 0)
    z = rnd.choice([tile.depth[idx], rnd.randrange(1 << 24), rnd.randrange(1 << 24)])   # ties exercise EQUAL/LEQUAL
    lx, ly = addr_to_pixel(a)
    write_pixel(tile, state, lx, ly, 0b0001, color, [z, 0, 0, 0], True)
    lines.append("O %03x %08x %06x %d" % (a, rgba_pack(*color), z, slot))

for a in range(512):
    idx = tile.index(*addr_to_pixel(a), 0)
    lines.append("E %03x %08x %06x %02x" % (a, rgba_pack(*tile.color[idx]), tile.depth[idx], tile.stencil[idx]))
with open(out, "w") as f:
    f.write("\n".join(lines) + "\n")
print("%d operations -> %s" % (count, out))
