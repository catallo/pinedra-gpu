"""Texture requests for rtl/es2/texel_unit.sv: gen.py QUADS SEED

mem.hex: {word address, 64 bits} of the textures; desc.hex: words 0, 1 and 2 of 32 descriptors; in.hex: two rows a quad;
out.hex: the texels of each row."""

import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests"))
from es2_helpers import random_texture  # noqa: E402
from pinedra.es2 import f24  # noqa: E402
from pinedra.es2.texture import sample_quad  # noqa: E402

R = random.Random(int(sys.argv[2]))
BASE, SIZE = 0x100000, 1 << 24


class Mem:
    def __init__(self):
        self.data = bytearray(R.randbytes(SIZE))
        self.seen = set()

    def _read(self, a, code, n):
        self.seen.add((a - BASE) >> 3)
        return struct.unpack_from(code, self.data, a - BASE)[0]

    read32 = lambda s, a: s._read(a, "<I", 4)
    read16 = lambda s, a: s._read(a, "<H", 2)
    read8 = lambda s, a: s._read(a, "<B", 1)


def results(d):
    """Four pixels' results: near each other, as a quad's are, on a level that the texture has, or nearly"""
    side = max(d.width, d.height)
    step = 2.0 ** R.uniform(-2, side.bit_length() + 1) / side
    if d.cube:
        size = 2.0 ** R.randrange(-4, 4)
        c = [R.uniform(-1, 1) * size for _ in range(3)]
        if R.random() < 0.3:
            c[R.randrange(3)] = c[R.randrange(3)]
        step *= size
        q = [[x + R.uniform(-step, step) for x in c] for _ in range(4)]
    else:
        c = [R.uniform(-3, 3), R.uniform(-3, 3), 0.0]
        if R.random() < 0.3:  # exactly on texels and between them
            c = [round(c[0] * 2 * d.width) / (2 * d.width), round(c[1] * 2 * d.height) / (2 * d.height), 0.0]
        j = lambda: R.choice([-1, 0, 0.5, 1, R.uniform(-1, 1)]) * step
        dx, dy = (j(), j()), (j(), j())
        q = [[c[0] + (k & 1) * dx[0] + (k >> 1) * dy[0], c[1] + (k & 1) * dx[1] + (k >> 1) * dy[1], 0.0] for k in range(4)]
    b = R.uniform(-3, 3)
    q = [[f24.enc(x) for x in p] + [f24.enc(b + R.choice([0, 0, R.uniform(-1, 1)]))] for p in q]
    if R.random() < 0.02:
        q[R.randrange(4)] = [R.getrandbits(24) for _ in range(4)]
    if R.random() < 0.02:  # all alike, also at 0: a cube map's direction has no largest coordinate then
        q = [R.choice([[0, 0, 0, 0], q[0], [0x3F0000] * 4])] * 4
    return q


mem = Mem()
# one after another: the cache keeps a line in the order of its texture's format, so no two may share one
desc, used = [], 0
for k in range(32):
    d, size = random_texture(R, BASE + used, (SIZE - used) // 3, 8 if k % 4 else 12)
    desc.append(d)
    used += size
with open("in.hex", "w") as f, open("out.hex", "w") as g:
    at, res = 0, None
    for n in range(int(sys.argv[1])):
        if n == 0 or R.random() < 0.5:
            at = R.randrange(32)
        biased, res = R.randrange(2), results(desc[at])
        tex = sample_quad(mem, desc[at], res, biased)
        for row in range(2):
            w = (row << 5 | at) << 1 | biased
            for p in (2 * row + 1, 2 * row):
                for x in reversed(res[p]):
                    w = w << 24 | x
            f.write("%050x\n" % w)
            g.write("%016x\n" % sum(tex[2 * row + i][c] << 32 * i + 8 * c for i in range(2) for c in range(4)))
with open("desc.hex", "w") as f:
    for d in desc:
        w = d.to_words()
        f.write("%016x\n%016x\n%016x\n" % tuple(w[2 * k] | w[2 * k + 1] << 32 for k in range(3)))
lines = {a >> 3 for a in mem.seen}
with open("mem.hex", "w") as f:
    for line in sorted(lines):
        for a in range(8 * line, 8 * line + 8):
            f.write("%06x%016x\n" % (a, struct.unpack_from("<Q", mem.data, 8 * a)[0]))
