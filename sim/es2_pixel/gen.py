"""Pixels for tb_es2_pixel.sv: gen.py COUNT SEED

in.hex: states and pixels, a line each; init.hex: both tiles before them, 1024 entries of {used, stencil, depth, colour};
out.hex: the second tile afterwards. The lane works on every other column, so an entry is a pixel of its own here."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.tilebuf import Tile, write_pixel  # noqa: E402

R = random.Random(int(sys.argv[2]))
START = [(0x11223344, 0x00FFFFFF), (0x55667788, 0x40800000)]  # colour and {stencil, depth} of an entry never written
ORDER = [S.DEPTH, S.STENCIL_FUNC_BACK, S.STENCIL_OP_BACK, S.STENCIL_FUNC, S.STENCIL_OP, S.BLEND, S.BLEND_ALPHA, S.BLEND_COLOR, S.COLOR_MASK]


def byte():
    return R.choice([0, 1, 127, 128, 254, 255, R.randrange(256), R.randrange(256)])


def colour():
    return sum(byte() << 8 * k for k in range(4))


def depth():
    return R.choice([0x800000, 0x7FFFFF, 0x800001, 0, 0xFFFFFF, R.getrandbits(24)])


def state():
    regs = [S.RESET_VALUES.get(i, 0) for i in range(S.NUM_REGS)]
    f = lambda: R.getrandbits(32) & ~1 | (R.random() < 0.7)
    values = [R.getrandbits(5), f(), R.getrandbits(9), f(), R.getrandbits(9), 0, 0, colour(), R.choice([15, 15, R.randrange(16)])]
    if R.random() < 0.8:
        values[5] = S.blend_word(R.randrange(15), R.randrange(15), R.randrange(4))
        values[6] = S.blend_word(R.randrange(15), R.randrange(15), R.randrange(4)) & ~(R.random() < 0.4)
    for k, v in zip(ORDER, values):
        regs[k] = v
    return S.StateSnapshot(regs, [None] * 8, None), values


unpack = lambda w: tuple(w >> 8 * k & 255 for k in range(4))
tile, init = Tile(), []
for b in range(2):
    for k in range(512):
        c, z = (colour(), byte() << 24 | depth()) if R.random() < 0.8 else (None, None)
        init.append("%017x\n" % (0 if c is None else 1 << 64 | z << 32 | c))
        c, z = START[b] if c is None else (c, z)
        if b:
            tile.color[k], tile.depth[k], tile.stencil[k] = unpack(c), z & 0xFFFFFF, z >> 24
open("init.hex", "w").writelines(init)
slots = [None] * 4
with open("in.hex", "w") as f:
    for n in range(int(sys.argv[1])):
        if n < 4 or R.random() < 0.03:
            s = n if n < 4 else R.randrange(4)
            slots[s], values = state()
            f.write("1%01x" % s + "".join("%08x" % v for v in reversed(values)) + "\n")
        at = R.randrange(512) if R.random() < 0.6 else R.randrange(4)  # often a pixel that is still in flight
        s, c, z, front = R.randrange(min(n + 1, 4)), colour(), depth(), R.randrange(2)
        write_pixel(tile, slots[s], at, unpack(c), z, front)
        f.write("%074x\n" % (s << 67 | front << 66 | at << 56 | z << 32 | c))
with open("out.hex", "w") as f:
    for k in range(512):
        f.write("%016x\n" % (tile.stencil[k] << 56 | tile.depth[k] << 32 | sum(v << 8 * i for i, v in enumerate(tile.color[k]))))
