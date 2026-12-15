"""Texture requests for rtl/es2/tex_request.sv: gen_vectors.py COUNT SEED

in.hex: two rows a quad; out.hex: the rows that must come out; cube.hex: which textures are cube maps."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2 import conv, f24
from pinedra.es2.texture import cube_face, edge_step

R = random.Random(int(sys.argv[2]))
CUBE = R.getrandbits(32)


def anything():
    if R.random() < 0.2:
        return R.choice([0, 0x800000, 0x3F0000, 0xBF0000, 0x7FFFFF, 0xFFFFFF, 0x010000, 0x00FFFF])
    return R.getrandbits(24)


def quad():
    k = R.random()
    if k < 0.15:
        return [[anything() for _ in range(4)] for _ in range(4)]
    size = 2.0 ** R.randrange(-12, 12)
    centre = [R.uniform(-1, 1) * size for _ in range(3)]
    if k < 0.6:  # on or near an edge or corner of the cube
        big = max(map(abs, centre))
        for i in range(3):
            if R.random() < 0.6:
                centre[i] = R.choice([-big, big])
    step = size * 2.0 ** -R.randrange(1, 14)
    res = [[f24.enc(c + R.uniform(-step, step)) for c in centre] for _ in range(4)]
    if R.random() < 0.1:
        res[1] = res[0][:]
    return [r + [f24.enc(R.uniform(-20, 20)) if R.random() < 0.9 else anything()] for r in res]


def row(step, n, slot, samp, pixels):
    """pixels: s, t, face, bias of two"""
    w = (step << 1 | n) << 5 | slot << 3 | samp
    for s, t, face, bias in pixels:
        w = (((w << 33 | s & (1 << 33) - 1) << 33 | t & (1 << 33) - 1) << 3 | face) << 22 | bias & (1 << 22) - 1
    return w


with open("in.hex", "w") as f, open("out.hex", "w") as g:
    for _ in range(int(sys.argv[1])):
        slot, samp, biased, res = R.randrange(4), R.randrange(8), R.randrange(2), quad()
        cube = CUBE >> (slot * 8 + samp) & 1
        bias = [conv.f24_to_s18(r[3]) >> 10 if biased else 0 for r in res]
        if cube:
            face, st = zip(*map(cube_face, res))
            st = [[min(max(x, 0), 0x40000) for x in p] for p in st]
            if len(set(face[:3])) > 1:
                g.write("%048x\n" % row(1, 0, slot, samp, [(edge_step(res), 0, 0, 0), (0, 0, 0, 0)]))
        else:
            face, st = [0] * 4, [[conv.f24_to_s18(x) for x in r[:2]] for r in res]
        for n in range(2):
            w = (n << 5 | slot << 3 | samp) << 1 | biased
            for p in (2 * n + 1, 2 * n):
                for x in reversed(res[p]):
                    w = w << 24 | x
            f.write("%050x\n" % w)
            g.write("%048x\n" % row(0, n, slot, samp, [(*st[p], face[p], bias[p]) for p in (2 * n, 2 * n + 1)]))
with open("cube.hex", "w") as f:
    f.write("%08x\n" % CUBE)
