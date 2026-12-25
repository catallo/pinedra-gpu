"""A frame for tb_es2_tile.sv: gen.py SEED, gen.py picture or gen.py textures

mem.hex: {address, word} of the memory before the frame, with the binned frame in it. want.hex: the words that the frame
may change, as they must be afterwards. info.txt: the descriptor's address."""
import copy
import os
import random
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests"))
from es2_helpers import FB, TB, ZB, Scene, align, core, random_texture  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.commands import FORGET, SIGS  # noqa: E402
from pinedra.es2.gpu import DISCARD, KEEP_DEPTH, LOAD_DEPTH, Gpu  # noqa: E402
from pinedra.es2.host import pack_program, pack_uniforms  # noqa: E402
from pinedra.es2.hwimage import build_image  # noqa: E402

HEAP, DESC, FENCE, MAP = 0x400000, 0x3FFF00, 0x3FFF80, 0x3FD000
COORD, FACE, KILLS, HALF, NARROW = 1 << 22, 1 << 23, 1 << 21, 1 << 24, 1 << 25
src, ins = core.src, core.ins


class Capture(Gpu):
    """Writes the binned frame into the memory before it renders it. With signatures in the map, `hits` of the tiles get
    the signature the frame gives them (from a run of the frame on a copy), so their writes are left out"""

    hits, rng = 0.0, None

    def frame_end(self, flags):
        build_image(self.bins, self.fb, HEAP, DESC, FENCE, 0x600DF00D, flags, self.cmap).to_memory(self.mem)
        self.map = self.cmap[0] & ~7
        n = min(((self.fb.width + 31) >> 5) * ((self.fb.height + 31) >> 5), 2048)
        self.nsig = n + 1 & ~1 if self.map and self.cmap[0] & SIGS else 0
        if self.nsig and not self.cmap[0] & FORGET and self.hits:
            dry = copy.deepcopy(self)
            Gpu.frame_end(dry, flags)
            for k in range(n):
                if self.rng.random() < self.hits:
                    self.mem.write32(self.map + 256 + 4 * k, dry.mem.read32(self.map + 256 + 4 * k))
        self.before = bytes(self.mem.data)
        self.records = sum(len(b) for b in self.bins.values())
        Gpu.frame_end(self, flags)


def program(r, inputs, length, slots):
    """A random program that reads only what it has written, or the `inputs` first registers"""
    known, out, tex = set(range(inputs)), [], r.choice([0, 10, 60])
    few = r.random() < 0.5 and [1, 2, 4, 8, 3, 6, 9, 12]  # components written: narrow instructions

    def source():
        if not known or r.random() < 0.3:
            return src(0, [r.randrange(4) for _ in range(4)], True, r.random() < 0.3, r.random() < 0.2)
        return src(r.choice(sorted(known)), [r.randrange(4) for _ in range(4)], False, r.random() < 0.2, r.random() < 0.2)

    def one(kind):
        op = r.choice([4, 5]) if kind in (core.KILL, core.BRK) else r.choice([0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 7])
        if kind == core.SCL:
            op = r.choice([0, 1, 2, 3, 4, 5, core.DP3, core.FRC, core.FRC])
        dst = r.randrange(16)
        mask = r.choice(few or range(1, 16)) if dst in known else 15
        i = ins(kind, op, dst, source(), source(), source(), u=r.randrange(slots), sat=r.random() < 0.3, wmask=mask)
        if kind == core.TEX:
            i.update(samp=r.randrange(8), bias=r.random() < 0.3)
        if kind in (core.ALU, core.SCL, core.TEX):
            known.add(dst)
        return i

    kinds = lambda n: [one(r.choices([core.ALU, core.SCL, core.KILL, core.TEX], [80, 15, 5, tex])[0]) for _ in range(n)]
    out += kinds(length)
    if r.random() < 0.3:
        before = set(known)
        out += [ins(core.LOOP, u=r.randrange(1, 5))] + kinds(2) + [one(core.BRK)] + kinds(1) + [ins(core.ENDLOOP)]
        known.intersection_update(before)  # a pixel that left the loop has not written the rest
    if tex and known and r.random() < 0.6:  # a texture's colour is the pixel's
        a, b = src(r.choice(sorted(known))), src(r.choice(sorted(known)))
        out += [ins(core.TEX, 2, dst=1, a=a, b=b, samp=r.randrange(8), bias=r.random() < 0.3)]
        return out + [ins(core.END, 2, a=src(1), b=src(1))]
    if inputs and r.random() < 0.6:
        return out + [ins(core.END, 2, a=src(r.randrange(inputs)), b=src(r.randrange(inputs)))]
    a, b, c = source(), source(), source()
    if r.random() < 0.4:  # r, g and b are one: a narrow END
        a, b, c = ((un, reg, (sw[0],) * 3 + (sw[3],), ng, ab) for un, reg, sw, ng, ab in (a, b, c))
        return out + [ins(core.END, r.choice([0, 1, 2, 7]), a=a, b=b, c=c, sat=True, wmask=9)]
    return out + [ins(core.END, r.choice([0, 1, 2, 7]), a=a, b=b, c=c, sat=True)]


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
        first = r.random() < 0.8 and core.mark(self.prog)  # else as from a driver that does not know level 8
        self.at = s.put("programs", pack_program(self.prog), 16), s.put("programs", pack_uniforms(uni), 16)
        self.regs = 1 + max(max([i["dst"]] + [i[k][1] for k in "abc" if not i[k][0]]) for i in self.prog)
        kills = any(i["kind"] == core.KILL for i in self.prog)
        self.size = len(self.prog) - 1 | slots << 10 | kills * KILLS | first * NARROW


def random_textures(r, s):
    """Twelve textures, and one for each unit. None shares a line with another: the cache keeps a line in the order of its
    texture's format"""
    out, at = [], TB
    for _ in range(12):
        d, size = random_texture(r, at, MAP - at, 8)
        s.mem.write(at, r.randbytes(size))
        out.append(d)
        at += size
    for unit in range(8):
        s.cw.bind_texture(unit, r.choice(out))
    return out


def random_draws(r, s, w, h, shaders, textures, count):
    """`count` draws with their states, and clears between them"""
    sh = shaders[0]
    for _ in range(count):
        if r.random() < 0.6:
            sh = r.choice(shaders)
        if r.random() < 0.3:
            s.cw.bind_texture(r.randrange(8), r.choice(textures))
        s.cw.set_reg(S.SHADER_PROG, sh.at[0])
        s.cw.set_reg(S.SHADER_UNI, sh.at[1])
        inputs = sh.inputs
        if r.random() < 0.8:
            s.cw.set_reg(S.DEPTH, r.choice([0, 1 | 1 << 1 | 16, 1 | 3 << 1 | 16, 1 | 3 << 1, r.randrange(32)]))
            s.cw.set_reg(S.BLEND, S.blend_word(r.randrange(15), r.randrange(15), r.randrange(3)) if r.random() < 0.4 else 0)
            s.cw.set_reg(S.BLEND_ALPHA, S.blend_word(r.randrange(15), r.randrange(15), r.randrange(3)) if r.random() < 0.4 else 0)
            s.cw.set_reg(S.BLEND_COLOR, r.getrandbits(32))
            s.cw.set_reg(S.COLOR_MASK, 15 if r.random() < 0.7 else r.randrange(16))
            for func, op in (S.STENCIL_FUNC, S.STENCIL_OP), (S.STENCIL_FUNC_BACK, S.STENCIL_OP_BACK):
                on = r.random() < 0.3
                s.cw.set_reg(func, r.getrandbits(32) | 1 if on else r.getrandbits(32) & ~1 if r.random() < 0.5 else 0)
                s.cw.set_reg(op, r.choice([0, 7, r.randrange(8)]) << 6 | r.choice([0, r.getrandbits(6)]))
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
        # texels for registers behind the inputs, the program's last ones
        stay = r.randrange(1, 3) if 2 < inputs <= 10 and r.random() < 0.4 else 0
        low = max(stay, inputs - coord - face - stay)
        sizes = [r.randrange(1, 5) for _ in range(r.randrange(low, 9) if r.random() < 0.3 else min(8, low))]
        half = max(sh.regs, len(sizes) + coord + face + stay) <= 8 and r.random() < 0.7
        s.cw.set_reg(S.SHADER_SIZE, sh.size | coord * COORD | face * FACE | half * HALF)
        early = []
        if sizes and (stay or r.random() < 0.5):
            early = [(v, r.randrange(8)) for v in r.sample(range(len(sizes)), min(len(sizes), max(stay, r.choice([1, 1, 2]))))]
            early = [e + (True,) if k < stay else e for k, e in enumerate(early)]
        s.draw(vertices(r, w, h, r.choice([1, 2, 6]), sizes), sizes, early=early)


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
        s.mem.write(ZB + y * align(w * 4, 64), r.randbytes(4 * w))
    textures = random_textures(r, s)
    shaders = [Shader(r, s, small) for _ in range(r.choice([1, 2, 3, 6, 9]))]
    rgba = [r.randrange(256) for _ in range(4)]
    if r.random() < 0.5:  # a clear map (ES2 §7), mostly of the clear's colour; the tiles whose bit is set hold it
        stored = S.rgba_pack(*rgba)
        stored = stored & 0xFF00FF00 | (stored & 255) << 16 | stored >> 16 & 255 if r.random() < 0.8 else r.getrandbits(32)
        nx, ny = (w + 31) // 32, (h + 31) // 32
        bits = [r.random() < 0.7 for _ in range(nx * ny)]
        for t, b in enumerate(bits):
            if b:
                tx, ty = t % nx, t // nx
                for y in range(ty * 32, min(h, ty * 32 + 32)):
                    s.mem.write(FB + y * align(w * 4, 64) + tx * 128, stored.to_bytes(4, "little") * min(32, w - tx * 32))
        s.mem.write(MAP, sum(b << t for t, b in enumerate(bits)).to_bytes(256, "little"))
        sigs = r.random() < 0.6
        if sigs:  # signatures: random, some of them those the frame gives
            s.mem.write(MAP + 256, r.randbytes(8192))
            s.gpu.hits, s.gpu.rng = r.choice([0.0, 0.5, 1.0]), r
        s.cw.set_clear_map(MAP, stored, r.random() < 0.2, sigs)
    if r.random() < 0.6:
        s.cw.set_reg(S.DEPTH, 0x1F)
        s.clear(rgba, r.choice([0xFFFFFF, r.getrandbits(24)]), r.randrange(256))
    random_draws(r, s, w, h, shaders, textures, r.choice([1, 3, 8, 20]))
    s.end(DISCARD * r.randrange(2) | KEEP_DEPTH * r.randrange(2) | LOAD_DEPTH * r.randrange(2))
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


def textures():
    """Each of the eight texture units on a plane that leads away, with a format and a filter of its own; one is a cube map"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    s.cw.set_reg(S.DEPTH, 1 | 3 << 1 | 16)
    ramp = lambda n, tint: [
        tuple((c * (3 if (x ^ y) & n // 4 else 1) // 4 * (x + n) // (2 * n)) for c in tint) + (255 - 128 * y // n,)
        for y in range(n)
        for x in range(n)
    ]
    tints = [(255, 80, 60), (80, 255, 90), (90, 120, 255), (255, 230, 60), (80, 230, 255), (255, 90, 255), (255, 255, 255), (255, 160, 70)]
    for unit, tint in enumerate(tints):
        if unit == 5:
            faces = [ramp(32, t) for t in tints[:6]]
            s.texture(unit, 32, 32, faces, 0, wrap_s=1, wrap_t=1, min_filter=3)
        else:
            s.texture(unit, 64, 64, ramp(64, tint), unit if unit < 5 else unit - 1, min_filter=[5, 4, 3, 2, 1, 5, 5, 0][unit], mag_filter=unit != 7)
    for unit in range(8):
        prog = [
            ins(core.TEX, op=3 if unit == 5 else 2, dst=1, a=src(0), b=src(0), samp=unit),
            ins(core.END, op=2, a=src(1), b=src(1)),
        ]
        s.shader(prog)
        x, y = 80 * (unit % 4) + 4, 120 * (unit // 4) + 6
        pts = [(x, y + 108, 0.2, 2.0), (x + 20, y, 0.8, 0.25), (x + 52, y, 0.8, 0.25), (x + 72, y + 108, 0.2, 2.0)]
        at = [(-1, 1, 1), (-1, -1, -1), (1, -1, -1), (1, 1, 1)] if unit == 5 else [(0, 0, 0), (0, 6, 0), (2, 6, 0), (2, 0, 0)]
        s.draw([(*p, uv) for p, uv in zip(pts, at)], (3,), [0, 1, 2, 0, 2, 3])
    s.end(DISCARD)
    return s


def early(on, mode=5):
    """Two planes with a texture times a colour, as glmark2's texture scene: the texel by TEX, or before the program. 2: with
    the colour in the coordinates' varying, which stays"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    r = random.Random(3)
    s.texture(0, 256, 256, [tuple(r.randrange(256) for _ in range(4)) for _ in range(65536)], 0, min_filter=mode)
    prog = [ins(core.END, op=7, a=src(0), b=src(1), sat=True)]
    if not on:
        prog = [ins(core.TEX, op=2, dst=1, a=src(1), b=src(1), samp=0)] + prog
    if on == 2:
        prog = [ins(core.END, op=7, a=src(0, swz=(2, 2, 2, 3)), b=src(1), sat=True)]
    s.shader(prog, flags=HALF)
    for k in range(2):
        pts = [(4, 4 + 118 * k, 0.5, 1.0), (4, 116 + 118 * k, 0.5, 1.0), (312, 116 + 118 * k, 0.5, 1.0), (312, 4 + 118 * k, 0.5, 1.0)]
        v = [(*p, (0.9, 0.8, 0.7, 1.0), uv) for p, uv in zip(pts, [(0, 0), (0, 1), (2, 1), (2, 0)])]
        if on == 2:
            v = [(*a[:4], (*a[5], 0.8, 1.0)) for a in v]
        s.draw(v, (4,) if on == 2 else (4, 2), [0, 1, 2, 0, 2, 3], early=[(0, 0, True)] if on == 2 else [(1, 0)] if on else [])
    s.end(DISCARD)
    return s


def equal():
    """Planes in front of, behind and through one another, and each again with GL_EQUAL and a blended colour, as a game's
    light passes: early rejection must leave out what is behind, and nothing else. Two are flat: there the walker's bound is
    the depth itself. Then small squares that raise the depth (GEQUAL) with a long program, each lit at once, while the
    depth of its pixels is still on the way"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    prog = [ins(core.END, op=2, a=src(0), b=src(0), sat=True)]
    s.shader(prog)
    r = random.Random(8)
    slow = [ins(op=7, dst=0, a=src(0), b=src(0), one=True)] * 40 + prog
    planes = [[(x + r.uniform(-9, 9), y + r.uniform(-9, 9), r.uniform(0.2, 0.8), r.uniform(0.5, 2)) for x, y in box]
              for box in [((20, 20), (20, 220), (300, 220), (300, 20)), ((60, 10), (40, 160), (250, 230), (280, 60)),
                          ((5, 90), (15, 200), (200, 190), (180, 40)), ((130, 5), (120, 120), (310, 130), (300, 15))]]
    planes += [[(x, y, z, 1.0) for x, y in box]
               for z, box in ((0.35, ((30, 130), (30, 235), (150, 235), (150, 130))), (0.6, ((100, 100), (100, 200), (290, 200), (290, 100))))]

    def passes(func, blend, colours, which):
        s.cw.set_reg(S.DEPTH, 1 | func << 1 | (16 if func != 2 else 0))
        s.cw.set_reg(S.BLEND, blend)
        for k in which:
            s.draw([(*p, colours[k]) for p in planes[k]], (4,), [0, 1, 2, 0, 2, 3])

    base = [(0.3, 0.1, 0.1, 1.0), (0.1, 0.3, 0.1, 1.0), (0.1, 0.1, 0.3, 1.0), (0.2, 0.2, 0.1, 1.0), (0.1, 0.3, 0.3, 1.0), (0.3, 0.1, 0.3, 1.0)]
    light = [(0.1, 0.2, 0.3, 0.5), (0.3, 0.1, 0.2, 0.5), (0.2, 0.3, 0.1, 0.5), (0.1, 0.1, 0.4, 0.5), (0.4, 0.2, 0.1, 0.5), (0.1, 0.4, 0.1, 0.5)]
    add = S.blend_word(1, 1, 0)
    passes(3, 0, base, range(6))
    passes(2, add, light, range(6))
    for k in range(40):
        x, y = 4 + 32 * (k % 10), 8 + 60 * (k // 10)
        planes.append([(a, b, 0.9, 1.0) for a, b in ((x, y), (x, y + 12), (x + 12, y + 12), (x + 12, y))])
        base.append((0.3, 0.3, 0.3, 1.0))
        light.append((0.2, 0.1, 0.4, 0.5))
        s.shader(slow)
        passes(6, 0, base, [6 + k])
        s.shader(prog)
        passes(2, add, light, [6 + k])
    s.end(DISCARD)
    return s


def crate(mode, colour=0):
    """A plane that fills most of 320 x 240 with a texture of 512 x 512 at a texel a pixel, turned by 20 degrees, as a side of
    the cube in glmark2's texture scene: one varying, the texel before the program. mode 5: with mipmaps; 0: nearest. colour 1: and a colour in a varying of its own;
    2: in the coordinates' varying, which stays"""
    import math

    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    r = random.Random(4)
    s.texture(0, 512, 512, [tuple(r.randrange(256) for _ in range(4)) for _ in range(1 << 18)], 0, min_filter=mode)
    grey = src(1) if colour < 2 else src(0, swz=(2, 2, 2, 3))
    s.shader([ins(core.END, op=7, a=src(colour - 1), b=grey, sat=True) if colour else ins(core.END, op=2, a=src(0), b=src(0), sat=True)], flags=HALF)
    c, d = math.cos(math.radians(20)) / 512, math.sin(math.radians(20)) / 512
    v = [(x, y, 0.5, 1.0, (0.2 + x * c - y * d, 0.1 + x * d + y * c)) for x, y in ((0, 0), (0, 240), (320, 240), (320, 0))]
    if colour == 1:
        v = [(*a, (0.8, 0.8, 0.8, 1.0)) for a in v]
    if colour == 2:
        v = [(*a[:4], (*a[4], 0.8, 1.0)) for a in v]
    s.draw(v, [(2,), (2, 4), (4,)][colour], [0, 1, 2, 0, 2, 3], early=[(0, 0, True) if colour == 2 else (0, 0)])
    s.end(DISCARD)
    return s


def mesh(size, comps=1, behind=False):
    """320 x 240 full of triangles whose sides are about `size` pixels, as a model of glmark2's: depth test LESS, a colour of
    `comps` components. `behind`: a nearer plane first, so that all of them fail the depth test"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    mesh_draw(s, size, comps, behind)
    s.end(DISCARD)
    return s


def mesh_draw(s, size, comps=1, behind=False):
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    s.cw.set_reg(S.DEPTH, 0x13)
    c = lambda k: min(k, comps - 1)
    p = [ins(core.END, op=2, a=src(0, swz=tuple(c(k) for k in range(4))), b=src(0, swz=tuple(c(k) for k in range(4))), sat=True, wmask=9 if comps == 1 else 15)]
    s.shader(p, flags=HALF | core.mark(p) * NARROW)
    if behind:
        s.draw([(x, y, 0.1, 1.0, (0.5,) * comps) for x, y in ((0, 0), (0, 240), (320, 240), (320, 0))], (comps,), [0, 1, 2, 0, 2, 3])
    r = random.Random(6)
    nx, ny = int(320 / size), int(240 / size)
    v = [((i + r.uniform(-0.3, 0.3)) * size, (j + r.uniform(-0.3, 0.3)) * size, 0.5 + 0.01 * r.random(), 1.0 + 0.1 * r.random(),
          tuple(r.random() for _ in range(comps))) for j in range(ny + 1) for i in range(nx + 1)]
    n = nx + 1
    s.draw(v, (comps,), [k for j in range(ny) for i in range(nx) for a in (j * n + i,) for k in (a, a + n, a + 1, a + 1, a + n, a + n + 1)])


def grid(grey):
    """320 x 240 in squares of 16 pixels and a program of three instructions, as glmark2's conditionals; `grey`: a narrow END"""
    s = Scene(320, 240)
    s.gpu = Capture(s.mem)
    s.cw.set_reg(S.DEPTH, 0x1F)
    s.clear((20, 24, 40, 255))
    x, w = (0, 0, 0, 0), (0, 0, 0, 1)
    p = [ins(core.ALU, op=0, dst=1, a=src(0, swz=x), b=src(0, swz=x), c=src(0, swz=x), wmask=1),
         ins(core.ALU, op=0, dst=1, a=src(1, swz=x), b=src(0, swz=x), c=src(0, swz=x), wmask=3),
         ins(core.END, op=0, a=src(1, swz=w), b=src(1, swz=x), c=src(1, swz=w), sat=True, wmask=9 if grey else 15)]
    s.shader(p, flags=HALF | core.mark(p) * NARROW)
    n = 21
    v = [(i * 16, j * 16, 0.5, 1.0, (0.4 * i / n + 0.2 * j / 16,)) for j in range(16) for i in range(n)]
    s.draw(v, (1,), [k for j in range(15) for i in range(20) for a in (j * n + i,) for k in (a, a + n, a + 1, a + 1, a + n, a + n + 1)])
    s.end(DISCARD)
    return s


def plain(on, load=False, sigs=False, z=False):
    """600 x 450 cleared; with the clear map (`on`), its colour in memory where most bits are set. Small triangles in some
    tiles, a clear of another colour over a block of whole tiles, so tiles kept, written plain and drawn alternate.
    `load`: no clear of the whole target and no DISCARD, so the tiles are loaded, or filled with the map's colour.
    `sigs`: signatures in the map, 90 % of them those the frame gives. `z`: depth loaded too (LOAD_DEPTH)"""
    r = random.Random(5)
    w, h = (256, 160) if z else (600, 450)  # with depth: within the depth buffer's room
    nx, ny = (w + 31) // 32, (h + 31) // 32
    s = Scene(w, h)
    s.gpu = Capture(s.mem)
    color = 0xFF503C28
    if on:
        bits = [r.random() < 0.8 for _ in range(nx * ny)]
        for t, b in enumerate(bits):
            for y in range(t // nx * 32, min(h, t // nx * 32 + 32)) if b else ():
                s.mem.write(FB + y * align(w * 4, 64) + t % nx * 128, color.to_bytes(4, "little") * min(32, w - t % nx * 32))
        s.mem.write(MAP, sum(b << t for t, b in enumerate(bits)).to_bytes(256, "little"))
        if sigs:
            s.mem.write(MAP + 256, r.randbytes(8192))
            s.gpu.hits, s.gpu.rng = 0.9, r
        s.cw.set_clear_map(MAP, color, sigs=sigs)
    if not on or not load:  # with `load` the tiles whose bit is not set keep what memory had
        s.cw.set_reg(S.DEPTH, 0x1F)
        s.clear((0x50, 0x3C, 0x28, 0xFF))
    s.cw.set_reg(S.SCISSOR_MIN, 64 | 96 << 16)
    s.cw.set_reg(S.SCISSOR_MAX, 160 | 192 << 16)
    s.clear((0x10, 0x90, 0x20, 0xFF))
    s.cw.set_reg(S.SCISSOR_MIN, 0)
    s.cw.set_reg(S.SCISSOR_MAX, h << 16 | w)
    s.shader([ins(core.END, op=0, a=src(0), b=src(0), c=src(0), sat=True)])
    for _ in range(60):
        x, y = r.uniform(0, w), r.uniform(0, h)
        s.draw([(x, y, 0.5, 1.0, (1, 0, 0, 1)), (x + 9, y, 0.5, 1.0, (0, 1, 0, 1)), (x + 4, y + 9, 0.5, 1.0, (0, 0, 1, 1))])
    if z:
        for y in range(h):
            s.mem.write(ZB + y * align(w * 4, 64), r.randbytes(4 * w))
    s.end((0 if load else DISCARD) | (LOAD_DEPTH if z else 0))
    return s


if __name__ == "__main__":
    if sys.argv[1] in ("plain", "plain0", "plainload", "plainsig", "plainsigload", "plainloadz"):
        a = sys.argv[1]
        s = plain(a != "plain0", "load" in a, "sig" in a, a.endswith("z"))
    elif sys.argv[1] in ("picture", "textures"):
        s = picture() if sys.argv[1] == "picture" else textures()
    elif sys.argv[1] == "equal":
        s = equal()
    elif sys.argv[1].startswith("grid"):
        s = grid(sys.argv[1] == "grid1")
    elif sys.argv[1].startswith("mesh"):  # meshS, meshSbehind, meshScC: C components
        a = sys.argv[1][4:].removesuffix("behind").split("c")
        s = mesh(int(a[0]), int(a[1]) if a[1:] else 1, sys.argv[1].endswith("behind"))
    elif sys.argv[1].startswith("crate"):
        s = crate(int(sys.argv[1][5:6] or 0), int(sys.argv[1][6:] or 0))
    elif sys.argv[1].startswith("early"):
        s = early({"early": 1, "early0": 0, "early2": 2}[sys.argv[1].rstrip("n")], 0 if sys.argv[1][-1] == "n" else 5)
    else:
        s = random_frame(int(sys.argv[1]))
    before, after, g = s.gpu.before, s.mem.data, s.gpu
    word = lambda m, a: struct.unpack_from("<Q", m, a)[0]
    with open("mem.hex", "w") as f:
        for a in range(0, len(before), 8):
            if word(before, a):
                f.write("%06x%016x\n" % (a >> 3, word(before, a)))
    with open("want.hex", "w") as f:
        for base in (FB, ZB):
            for a in range(base, base + g.fb.stride * g.fb.height, 8):
                f.write("%06x%016x\n" % (a >> 3, word(after, a)))
        if g.map:
            for a in range(g.map, g.map + 256 + 4 * g.nsig, 8):
                f.write("%06x%016x\n" % (a >> 3, word(after, a)))
        f.write("%06x%016x\n" % (FENCE >> 3, 0x600DF00D))
    print("tiles kept by the clear map:", g.stats["kept"], "found by their signature:", g.stats["same"], file=sys.stderr)
    with open("info.txt", "w") as f:
        f.write("%x %x %d %d %d %d %d\n" % (DESC, FB, g.fb.width, g.fb.height, g.fb.stride, g.records, g.stats["pixels"]))
