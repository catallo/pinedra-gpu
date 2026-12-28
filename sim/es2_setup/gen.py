"""A frame of random draws and clears for tb_es2_setup.sv: gen.py SEED; or gen.py rate N: one draw of 600 small triangles
with N components, to see how many clocks one takes

mem.hex: {address, word} of vertices and indices; draws.hex: the draws with their state; want0.hex and want1.hex: what
the record reader must give, without and with the binner's tile test: {kind, ...} as the bench prints it."""
import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra import f32 as F
from pinedra.es2.gpu import ClearRecord, decode_vertex
from pinedra.es2.hwimage import record_words
from pinedra.es2.raster import tiles_of_bbox
from pinedra.es2.setup import setup_triangle
from pinedra.es2.state import NUM_REGS, RESET_VALUES, FramebufferConfig, StateSnapshot

RATE = int(sys.argv[2]) if sys.argv[1] == "rate" else None
R = random.Random(1 if RATE is not None else int(sys.argv[1]))
W, H = R.choice([(256, 192), (320, 240), (640, 480), (1000, 700), (1920, 1080)])
bits = lambda x: struct.unpack("<I", struct.pack("<f", x))[0]


def real(lo, hi):
    """A binary32 of any size in 2^lo to 2^hi"""
    if R.random() < 0.05:
        return 0.0
    return F.f32(R.choice([-1, 1]) * R.uniform(1, 2) * 2.0 ** R.randint(lo, hi))


def corners():
    k = 0 if RATE is not None else R.random()
    if k < 0.5:
        x, y, d = R.uniform(0, W), R.uniform(0, H), 20 if RATE is None else 8
        return [(x + R.uniform(-d, d), y + R.uniform(-d, d)) for _ in range(3)]
    if k < 0.9:
        return [(R.uniform(-W / 2, 1.5 * W), R.uniform(-H / 2, 1.5 * H)) for _ in range(3)]
    if k < 0.94:  # so thin that planes become too steep for their format
        x, y, d = R.randrange(W), R.randrange(H), R.randrange(100, 4000)
        return [(x, y), (x + d, y + d), (x + 2 * d, y + 2 * d + R.choice([-1, 1, 2]) / 256)]
    if k < 0.97:
        return [(R.uniform(-8000, 8000), R.uniform(-8000, 8000)) for _ in range(3)]
    return [(R.randrange(W), R.randrange(H))] * 3 if R.random() < 0.3 else [(R.randrange(W), y) for y in (3, 3, 90)]


def vertices(n, count):
    out = []
    flat, small = R.random() < 0.4, R.random() < 0.5
    for _ in range(count // 3):
        constant = [real(-4, 4) if R.random() < 0.2 else None for _ in range(n)]
        big = R.randrange(60, 100)
        far = [R.random() < 0.05 for _ in range(n)]  # 2^126 apart: where scaling leaves the numbers of binary32
        for x, y in corners():
            rhw = 1.0 if flat else F.f32(2.0 ** R.uniform(-12, 3))
            extreme = [2.0**big, (2 - 2.0**-23) * 2.0 ** (big - 126), 1.5 * 2.0 ** (big - 126)]
            var = [c if c is not None else F.f32(R.uniform(-2, 2)) if small else real(-20, 12) for c in constant]
            v = [round(x * 256) & 0xFFFFFFFF, round(y * 256) & 0xFFFFFFFF, R.getrandbits(24), bits(rhw)]
            v += [bits(R.choice(extreme) if e else x) for e, x in zip(far, var)]
            out.append(v + [R.getrandbits(32)] * (len(v) & 1))
    return out


class Memory:
    def __init__(self):
        self.data = bytearray(1 << 22)


def crosses(rec, tx, ty):
    """The binner's tile test: no edge leaves the whole tile outside"""
    x, y = (tx * 32 << 8) - rec.rx, (ty * 32 << 8) - rec.ry
    return all(
        e + dx * x + dy * y + 8192 * (max(dx, 0) + max(dy, 0)) >= 0 for e, dx, dy in zip(rec.er, rec.dedx, rec.dedy)
    )


mem, at, words = Memory(), 64, {}


def put(values, size):
    """Values of 32 or 16 bits into memory; their address, which is a multiple of their size only"""
    global at
    at += R.randrange(8) * size
    base = at = at + size - 1 & -size
    struct.pack_into("<%d%s" % (len(values), "I" if size == 4 else "H"), mem.data, at, *values)
    at += len(values) * size
    return base


regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
fb = FramebufferConfig(width=W, height=H)
draws, bins, triangles, culled = [], {}, 0, 0
for state in range(1 if RATE is not None else max(16, min(250, 15000000 // (W * H)))):
    regs[0], regs[1] = 0, W | H << 16
    if RATE is None and R.random() < 0.3:
        x, y = R.randrange(W), R.randrange(H)
        regs[0], regs[1] = x | y << 16, R.randrange(x, W + 60) | R.randrange(y, H + 60) << 16
    regs[2] = R.randrange(8) if RATE is None and R.random() < 0.4 else 0
    regs[4] = regs[5] = 0
    if RATE is None and R.random() < 0.3:
        regs[4], regs[5] = R.choice([bits(real(-4, 4)), 0x80000000]), bits(real(-2, 8))
    snap = StateSnapshot(regs, [None] * 8, fb)
    if RATE is None and R.random() < 0.1:
        x0, y0 = regs[0] & 0xFFFF, regs[0] >> 16
        x1, y1 = min(regs[1] & 0xFFFF, W), min(regs[1] >> 16, H)
        if x1 <= x0 or y1 <= y0:
            continue
        mask = R.randrange(1, 8)
        draws.append([1, x0 | y0 << 16, x1 | y1 << 16, mask, 0, 0, 0, 0, 0, state])
        for t in tiles_of_bbox((x0, y0, x1, y1)):
            bins.setdefault(t, []).append((ClearRecord(mask, snap), state))
        continue
    n, count = R.choice([0, 32, R.randrange(33), R.randrange(13)]), 3 * R.randrange(1, 5)
    if RATE is not None:
        n, count = RATE, 1800
    v = vertices(n, count)
    index = list(range(count))
    ibase = 0
    if RATE is None and R.random() < 0.5:
        R.shuffle(index)
        ibase = put(index, 2)
    vbase = put(sum(v, []), 4)
    draws.append([0, vbase, count, ibase, n, regs[0], regs[1], regs[2], regs[4], regs[5], state])
    draws[-1][0] = n << 8
    del draws[-1][4]
    for t in range(0, count, 3):
        triangles += 1
        rec = setup_triangle(
            [decode_vertex(mem, vbase + 4 * len(v[0]) * k, n) for k in index[t : t + 3]], snap, W, H, [1] * n
        )
        # components as varyings of one each: the hardware does not see where a varying begins
        if rec is None:
            culled += 1
            continue
        rec.var = [[c[0]] for c in rec.var]
        for tile in tiles_of_bbox(rec.bbox):
            bins.setdefault(tile, []).append((rec, state))

with open("mem.hex", "w") as f:
    for a in range(0, at + 64, 8):
        f.write("%016x\n" % struct.unpack_from("<Q", mem.data, a))
with open("draws.hex", "w") as f:
    for d in draws:
        f.write("".join("%08x" % x for x in d) + "\n")
tx, ty = W + 31 >> 5, H + 31 >> 5
for test in (0, 1):
    # a word of the list: {kind, value}. 0 tile, 1 record (lines), 2 end of tile, 3 end; 4 to 6 words of a group; 7 snapshot
    with open("want%d.hex" % test, "w") as f:
        emit = lambda k, x: f.write("%x%016x\n" % (k, x))
        before = None
        for y in range(ty):
            for x in range(tx):
                recs = [
                    r for r in bins.get((x, y), []) if not test or isinstance(r[0], ClearRecord) or crosses(r[0], x, y)
                ]
                if not recs:
                    continue
                emit(0, x << 11 | y << 4)
                for rec, state in recs:
                    w = record_words(rec, state)
                    emit(1, len(w) // 8)
                    if isinstance(rec, ClearRecord):
                        n = 1
                    else:
                        n = 12 + 2 * len(rec.var)
                    if state != before:
                        emit(7, state)
                    before = state
                    for k in range(n):
                        emit(4 + (k if k < 2 else (k - 2) % 3 if k < 8 else k % 2), w[k])  # its place in the group
                emit(2, 0)
        emit(3, 0)
with open("info.txt", "w") as f:
    f.write("%d %d %d %d %d\n" % (len(draws), W, H, triangles, culled))
