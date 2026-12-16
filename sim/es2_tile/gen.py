"""A frame for tb_es2_tile.sv: gen.py SEED, or gen.py picture

mem.hex: {address, word} of the memory before the frame, with the binned frame in it. want.hex: the words that the frame
may change, as they must be afterwards. info.txt: the descriptor's address."""
import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests"))
from es2_helpers import FB, Scene, align, core  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.gpu import DISCARD, Gpu  # noqa: E402
from pinedra.es2.host import pack_program, pack_uniforms  # noqa: E402
from pinedra.es2.hwimage import build_image  # noqa: E402

HEAP, DESC, FENCE = 0x400000, 0x3FFF00, 0x3FFF80
COORD, FACE, KILLS = 1 << 22, 1 << 23, 1 << 21
src, ins = core.src, core.ins


class Capture(Gpu):
    """Writes the binned frame into the memory before it renders it"""

    def frame_end(self, flags):
        build_image(self.bins, self.fb, HEAP, DESC, FENCE, 0x600DF00D, bool(flags & DISCARD)).to_memory(self.mem)
        self.before = bytes(self.mem.data)
        self.records = sum(len(b) for b in self.bins.values())
        Gpu.frame_end(self, flags)


def program(r, inputs, length, slots):
    """A random program that reads only what it has written, or the `inputs` first registers"""
    known, out = set(range(inputs)), []

    def source():
        if not known or r.random() < 0.3:
            return src(0, [r.randrange(4) for _ in range(4)], True, r.random() < 0.3, r.random() < 0.2)
        return src(r.choice(sorted(known)), [r.randrange(4) for _ in range(4)], False, r.random() < 0.2, r.random() < 0.2)

    def one(kind):
        op = r.choice([4, 5]) if kind in (core.KILL, core.BRK) else r.choice([0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 7])
        dst = r.randrange(16)
        mask = r.randrange(1, 16) if dst in known else 15
        i = ins(kind, op, dst, source(), source(), source(), u=r.randrange(slots), sat=r.random() < 0.3, wmask=mask)
        if kind in (core.ALU, core.SCL):
            known.add(dst)
        return i

    kinds = lambda n: [one(r.choices([core.ALU, core.SCL, core.KILL], [80, 15, 5])[0]) for _ in range(n)]
    out += kinds(length)
    if r.random() < 0.3:
        before = set(known)
        out += [ins(core.LOOP, u=r.randrange(1, 5))] + kinds(2) + [one(core.BRK)] + kinds(1) + [ins(core.ENDLOOP)]
        known.intersection_update(before)  # a pixel that left the loop has not written the rest
    if inputs and r.random() < 0.6:
        return out + [ins(core.END, 2, a=src(r.randrange(inputs)), b=src(r.randrange(inputs)))]
    return out + [ins(core.END, r.choice([0, 1, 2, 7]), a=source(), b=source(), c=source(), sat=True)]


def corners(r, w, h):
    k = r.random()
    if k < 0.45:
        x, y, d = r.uniform(0, w), r.uniform(0, h), r.choice([3, 20, 60])
        return [(x + r.uniform(-d, d), y + r.uniform(-d, d)) for _ in range(3)]
    if k < 0.85:
        return [(r.uniform(-w / 2, 1.5 * w), r.uniform(-h / 2, 1.5 * h)) for _ in range(3)]
    if k < 0.9:  # so thin that planes become too steep for their format
        x, y, d = r.randrange(w), r.randrange(h), r.randrange(10, 400)
        return [(x, y), (x + d, y + d), (x + 2 * d, y + 2 * d + r.choice([-1, 1, 2, 40]) / 256)]
    if k < 0.95:
        return [(r.uniform(-8000, 8000), r.uniform(-8000, 8000)) for _ in range(3)]
    return [(0, 0), (2 * w + 2, 0), (0, 2 * h + 2)]


def vertices(r, w, h, count, sizes):
    out, flat = [], r.random() < 0.3
    for _ in range(count):
        depth, level = r.random(), r.random()
        wide = [r.random() < 0.15 for _ in sizes]
        for x, y in corners(r, w, h):
            var = [
                tuple(r.uniform(-1, 1) * 2 ** r.randint(-20, 20) if big else r.uniform(-0.1, 1.1) for _ in range(n))
                for big, n in zip(wide, sizes)
            ]
            z = depth if level < 0.5 else r.random()
            out.append((x, y, z, 1.0 if flat else 2 ** r.uniform(-10, 3), *var))
    return out


class Shader:
    """A random program with its uniforms, in memory; some are as long as the core's banks, or longer"""

    def __init__(self, r, s, small):
        self.inputs = r.choice([0, 1, 1, 2, 3, 5, 8, 10])
        long = small and r.random() < 0.3
        slots = r.choice([1, 16, 64, 65, 127]) if r.random() < 0.3 else 8
        self.prog = program(r, self.inputs, r.choice([230, 255, 256, 400, 600]) if long else r.choice([0, 0, 1, 2, 4, 8]), slots)
        uni = [[r.uniform(-2, 2) for _ in range(4)] for _ in range(slots)]
        self.at = s.put("programs", pack_program(self.prog), 16), s.put("programs", pack_uniforms(uni), 16)
        kills = any(i["kind"] == core.KILL for i in self.prog)
        self.size = len(self.prog) - 1 | slots << 10 | kills * KILLS


def random_frame(seed):
    r = random.Random(seed)
    w, h = r.randrange(1, 170), r.randrange(1, 130)
    small = r.random() < 0.3
    if small:
        w, h = r.randrange(1, 50), r.randrange(1, 40)
    s = Scene(w, h)
    s.gpu = Capture(s.mem)
    for y in range(h):
        s.mem.write(FB + y * align(w * 4, 64), r.randbytes(4 * w))
    shaders = [Shader(r, s, small) for _ in range(r.choice([1, 2, 3, 6, 9]))]
    sh = shaders[0]
    if r.random() < 0.6:
        s.cw.set_reg(S.DEPTH, 0x1F)
        s.clear([r.randrange(256) for _ in range(4)], r.choice([0xFFFFFF, r.getrandbits(24)]), r.randrange(256))
    for _ in range(r.choice([1, 3, 8, 20])):
        if r.random() < 0.6:
            sh = r.choice(shaders)
        s.cw.set_reg(S.SHADER_PROG, sh.at[0])
        s.cw.set_reg(S.SHADER_UNI, sh.at[1])
        inputs = sh.inputs
        if r.random() < 0.8:
            s.cw.set_reg(S.DEPTH, r.choice([0, 1 | 1 << 1 | 16, 1 | 3 << 1 | 16, 1 | 3 << 1, r.randrange(32)]))
            s.cw.set_reg(S.BLEND, S.blend_word(r.randrange(15), r.randrange(15), r.randrange(3)) if r.random() < 0.4 else 0)
            s.cw.set_reg(S.BLEND_COLOR, r.getrandbits(32))
            s.cw.set_reg(S.COLOR_MASK, 15 if r.random() < 0.7 else r.randrange(16))
            f, o = (r.getrandbits(32) | 1, r.getrandbits(9)) if r.random() < 0.3 else (0, 0)
            for reg, v in ((S.STENCIL_FUNC, f), (S.STENCIL_FUNC_BACK, f), (S.STENCIL_OP, o), (S.STENCIL_OP_BACK, o)):
                s.cw.set_reg(reg, v)
            s.cw.set_reg(S.CULL, r.randrange(8) if r.random() < 0.3 else 0)
            x, y = r.randrange(w), r.randrange(h)
            box = (x, y, r.randrange(x, w + 20), r.randrange(y, h + 20)) if r.random() < 0.2 else (0, 0, w, h)
            s.cw.set_reg(S.SCISSOR_MIN, box[0] | box[1] << 16)
            s.cw.set_reg(S.SCISSOR_MAX, box[2] | box[3] << 16)
            s.cw.set_reg(S.WINDOW, r.getrandbits(12) | r.getrandbits(12) << 16 if r.random() < 0.5 else 0)
        if r.random() < 0.15:
            s.cw.set_reg(S.CLEAR_COLOR, r.getrandbits(32))
            s.cw.set_reg(S.CLEAR_DEPTH, r.getrandbits(24))
            s.cw.set_reg(S.CLEAR_STENCIL, r.getrandbits(8))
            s.cw.clear(*(r.random() < 0.6 for _ in range(3)))
        coord, face = (r.random() < 0.4, r.random() < 0.4) if inputs else (r.random() < 0.1, False)
        coord, face = coord or inputs > 8, face or inputs > 9
        low = max(0, inputs - coord - face)
        sizes = [r.randrange(1, 5) for _ in range(r.randrange(low, 9) if r.random() < 0.3 else min(8, low))]
        s.cw.set_reg(S.SHADER_SIZE, sh.size | coord * COORD | face * FACE)
        s.draw(vertices(r, w, h, r.choice([1, 2, 6]), sizes), sizes)
    s.end(DISCARD if r.random() < 0.5 else 0)
    return s


def picture():
    """Three planes that cut each other, with a pattern that a program computes, and a hole it cuts out"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    x, y, z, w = [(k,) * 4 for k in range(4)]
    uni = [[8.0, 8.0, 0.5, 0.0], [0.15, 0.25, 0.6, 1.0], [0.25, 0.12, 1.0, 0.5]]
    prog = [
        ins(op=7, dst=2, a=src(0), b=src(0, (0, 1, 0, 1), True), u=0),  # r2 = eight squares a side
        ins(op=6, dst=3, a=src(2), b=src(2)),
        ins(op=0, dst=4, a=src(2), b=src(2), c=src(3, neg=True), one=True),  # the place inside a square
        ins(op=0, dst=4, a=src(4), b=src(4), c=src(0, z, True, neg=True), u=0, one=True),  # from its middle
        ins(op=7, dst=4, a=src(4), b=src(4)),
        ins(op=0, dst=4, a=src(4, x), b=src(4, x), c=src(4, y), one=True),  # r4 = squared distance
        ins(core.KILL, op=4, a=src(4), b=src(0, y, True), u=2),  # a round hole in every square
        ins(op=0, dst=5, a=src(3, x), b=src(3, x), c=src(3, y), one=True),
        ins(op=7, dst=5, a=src(5), b=src(0, z, True), u=0),
        ins(op=6, dst=6, a=src(5), b=src(5)),
        ins(op=0, dst=5, a=src(5), b=src(5), c=src(6, neg=True), one=True),  # 0 or 0.5 by turns
        ins(core.END, op=0, a=src(1), b=src(1), c=src(5), sat=True, one=True),
    ]
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    s.cw.set_reg(S.DEPTH, 1 | 3 << 1 | 16)
    s.shader(prog, uni, KILLS)
    for k, (tint, pts) in enumerate(
        [
            ((0.1, 0.2, 0.5, 1.0), [(10, 235, 0.2, 2.0), (110, 60, 0.8, 0.4), (210, 60, 0.8, 0.4), (310, 235, 0.2, 2.0)]),
            ((0.5, 0.15, 0.1, 1.0), [(40, 20, 0.35, 1.2), (30, 200, 0.35, 1.2), (290, 170, 0.75, 0.5), (280, 60, 0.75, 0.5)]),
            ((0.1, 0.45, 0.2, 1.0), [(60, 60, 0.75, 0.5), (50, 180, 0.75, 0.5), (270, 220, 0.3, 1.4), (290, 10, 0.3, 1.4)]),
        ]
    ):
        v = [(*p, uv, tint) for p, uv in zip(pts, [(0, 0), (0, 1), (1, 1), (1, 0)])]
        s.draw(v, (2, 4), [0, 1, 2, 0, 2, 3])
    s.end(DISCARD)
    return s


if __name__ == "__main__":
    if sys.argv[1] == "picture":
        s = picture()
    else:
        s = random_frame(int(sys.argv[1]))
    before, after, g = s.gpu.before, s.mem.data, s.gpu
    word = lambda m, a: struct.unpack_from("<Q", m, a)[0]
    with open("mem.hex", "w") as f:
        for a in range(0, len(before), 8):
            if word(before, a):
                f.write("%06x%016x\n" % (a >> 3, word(before, a)))
    with open("want.hex", "w") as f:
        for a in range(FB, FB + g.fb.stride * g.fb.height, 8):
            f.write("%06x%016x\n" % (a >> 3, word(after, a)))
        f.write("%06x%016x\n" % (FENCE >> 3, 0x600DF00D))
    with open("info.txt", "w") as f:
        f.write("%x %x %d %d %d %d %d\n" % (DESC, FB, g.fb.width, g.fb.height, g.fb.stride, g.records, g.stats["pixels"]))
