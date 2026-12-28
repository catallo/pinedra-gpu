"""The ES2 profile's model in C (model/es2_c) against the Python model: its inner functions on random values and edge
cases, then random scenes that use everything, with all of memory and the counters compared. The C model is built
when it is not there (make -C model/es2_c). ES2_C_ROUNDS and ES2_C_SCENES set how many; test_es2_c.py --dump N FOLDER
writes N scenes as files for model/es2_c/build/replay."""

import ctypes as ct
import math
import os
import random
import struct
import sys

from es2_helpers import ROOT, Scene, core, S
from pinedra import f32 as F, fixed, recip as rc
from pinedra.es2 import Gpu, Memory, conv, f24, interp, scalar, texture
from pinedra.es2.host import pack_uniforms

sys.path.insert(0, os.path.join(ROOT, "model", "es2_c"))
import cmodel  # noqa: E402

FB, ZB = 0x100000, 0x180000
T2 = 0x1C0000
MAP = 0x8000  # two clear maps, with signatures (0x2100 bytes each)
ROUNDS = int(os.environ.get("ES2_C_ROUNDS", 20000))
SCENES = int(os.environ.get("ES2_C_SCENES", 40))


def units():
    cmodel.lib()
    L = ct.CDLL(os.path.join(cmodel.HERE, "build", "units.so"))
    for f, r, a in (
        ("lane", ct.c_uint32, [ct.c_int] * 2 + [ct.c_uint32] * 3),
        ("dot", ct.c_uint32, [ct.c_void_p] * 2),
        ("scalar", ct.c_uint32, [ct.c_int, ct.c_uint32]),
        ("u8", ct.c_uint32, [ct.c_uint32]),
        ("s16", ct.c_int32, [ct.c_uint32]),
        ("from8", ct.c_uint32, [ct.c_uint32]),
        ("fixed", ct.c_int32, [ct.c_uint32, ct.c_int, ct.c_uint32]),
        ("tof32", ct.c_uint32, [ct.c_uint32]),
        ("tof", ct.c_uint32, [ct.c_uint64, ct.c_int, ct.c_int]),
        ("recip", ct.c_uint32, [ct.c_uint32]),
        ("f32", ct.c_double, [ct.c_double]),
        ("quant", ct.c_int64, [ct.c_double, ct.c_int]),
        ("mix", ct.c_int, [ct.c_int] * 3),
        ("cube", ct.c_int, [ct.c_void_p] * 2),
        ("lod", ct.c_int, [ct.c_void_p, ct.c_int]),
        ("edge", ct.c_int, [ct.c_void_p, ct.c_int, ct.c_int]),
    ):
        getattr(L, "t_" + f).restype = r
        getattr(L, "t_" + f).argtypes = a
    L.t_texel.restype = ct.c_int64
    return L


R = random.Random(1)


def val(near=None):
    """any f24; or one whose exponent is close to another's, with round mantissas more often than chance"""
    e = R.randrange(128) if near is None else max(0, min(127, (near >> 16 & 127) + R.randrange(-26, 27)))
    return (
        R.getrandbits(1) << 23
        | e << 16
        | R.choice(
            [0, 0xFFFF, 1, 0x8000, 1 << R.randrange(16), R.getrandbits(16), R.getrandbits(16), R.getrandbits(16)]
        )
    )


def test_units():
    """lane, dot product, scalar unit, conversions, reciprocal, binary32, texture coordinates, cube faces, levels of detail"""
    L, n, wrong = units(), ROUNDS, []

    def eq(name, got, want, *a):
        if got != want:
            wrong.append((name, [hex(x) if isinstance(x, int) else x for x in a], got, want))

    for _ in range(n):
        a, b = val(), val()
        a = R.choice([a, val(0x3F0000)])
        b = R.choice([b, val(0x3F0000)])
        p = max(0, min(127, (a >> 16 & 127) + (b >> 16 & 127) - 63))
        c = R.choice([val(), val(p << 16), val(p << 16), (f24.mad(a, b, 0) ^ 0x800000) ^ R.choice([0, 1])])
        op, s = R.choice([0, 0, *range(8)]), R.random() < 0.2
        eq("lane", L.t_lane(op, s, a, b, c), f24.lane(op, s, a, b, c), op, s, a, b, c)
        u, v = [a, val(a), val(a)], [b, val(b), val(b)]
        k = R.random()  # in part of the cases two products cancel, or the third cancels the others
        if k < 0.3:
            u[1], v[1] = v[0] ^ 0x800000, u[0] ^ R.choice([0, 0, 1, 2])
        elif k < 0.5:
            u[2], v[2] = f24.mad(u[0], v[0], f24.mad(u[1], v[1], 0)) ^ 0x800000, 0x3F0000 | R.choice([0, 0, 1])
        k = R.randrange(3)
        u, v = u[k:] + u[:k], v[k:] + v[:k]
        eq("dot", L.t_dot((ct.c_uint32 * 3)(*u), (ct.c_uint32 * 3)(*v)), f24.dot3(u, v), *u, *v)
        op = R.randrange(4)
        x = R.choice([a, b, val(0x400000)])
        eq("scalar", L.t_scalar(op, x), scalar.scalar(op, x), op, x)
        eq("u8", L.t_u8(a), conv.f24_to_u8(a), a)
        eq("s16", L.t_s16(a), conv.f24_to_s18(a), a)
        k = R.choice([(8, 0x1FFFFF), (0, 0xFFFFFF)])
        eq("fixed", L.t_fixed(a, *k), conv.f24_to_fixed(a, *k), a, *k)
        eq("tof32", L.t_tof32(a), conv.f24_to_f32(a), a)
        m, e = R.getrandbits(R.randrange(1, 54)), R.randrange(-130, 60)
        eq("tof", L.t_tof(m, e, s), interp.to_f24(m, e, s), m, e)
        m = 1 << 26 | R.getrandbits(26)
        eq("recip", L.t_recip(m), rc.recip(m), m)
        d = R.choice(
            [R.uniform(-1, 1) * 2.0 ** R.randrange(-160, 135), float(R.getrandbits(50)), R.randrange(-999, 999) / 2]
        )
        eq("f32", L.t_f32(d), F.f32(d), d)
        f = R.choice([8, 31])
        d = F.f32(d)
        eq("quant", L.t_quant(d, f), fixed.quantize(d, f), d, f)
        k = R.randrange(256), R.randrange(256), R.randrange(256)
        eq("mix", L.t_mix(*k), texture.lerp8_bin(*k), *k)
        if _ % 4 == 0:
            r = [val(0x3F0000) for _ in range(4)]
            r = [r[0], R.choice([r[1], r[0], r[0] ^ 0x800000]), R.choice([r[2], r[1], r[0]]), r[3]]
            st = (ct.c_int32 * 2)()
            k = L.t_cube((ct.c_uint32 * 4)(*r), st)
            w = texture.cube_face(r)
            eq("cube", (k, *st), (w[0], *(max(0, min(0x40000, x)) for x in w[1])), *r)
            uv = [R.randrange(-1 << 40, 1 << 40) >> R.randrange(41) for _ in range(8)]
            bi = R.randrange(-32768, 32768)
            eq(
                "lod",
                L.t_lod((ct.c_int64 * 8)(*uv), bi),
                texture.lod_lambda(
                    S.TextureDescriptor(0, 1, 1, lod_bias=bi), [(uv[2 * k], uv[2 * k + 1]) for k in range(4)]
                ),
                *uv,
                bi,
            )
            q = [[val(0x3F0000) for _ in range(4)] for _ in range(4)]
            e = 1 << R.randrange(13)
            eq(
                "edge",
                L.t_edge((ct.c_uint32 * 16)(*sum(q, [])), e, bi),
                texture.rho_lambda(S.TextureDescriptor(0, e, e, lod_bias=bi), texture.edge_step(q) * e >> 2),
                e,
                bi,
                *q[0],
            )
    for _ in range(n // 10):
        x, y, w, h = (
            R.randrange(-1 << 31, 1 << 31),
            R.randrange(-1 << 31, 1 << 31),
            R.randrange(1, 4097),
            R.choice([1, 2048, 4096]),
        )
        d = S.TextureDescriptor(0, w, h, 1, 0, 1, 1)
        eq("texel", (L.t_texel(x, w), L.t_texel(y, h)), texture.texel_coords(d, x, y), x, y, w, h)
    for x in range(256):
        eq("from8", L.t_from8(x), conv.u8_to_f24(x), x)
    for x in (float("inf"), float("-inf"), float("nan"), 3.5e38, -3.5e38):
        eq("f32", L.t_f32(x), F.f32(x), x)
        eq("quant", L.t_quant(F.f32(x), 8), fixed.quantize(F.f32(x), 8), x)
    assert not wrong, f"{len(wrong)} wrong, the first: {wrong[:4]}"


def fbits(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def rand_program(R, nreg):
    """Any instruction bits; texture reads mostly with a varying as coordinate; at most one loop"""

    def src():
        u = R.random() < 0.3
        return core.src(
            0 if u else R.randrange(16) if R.random() < 0.3 else R.randrange(max(1, nreg)),
            [R.randrange(4) for _ in range(4)],
            u,
            R.random() < 0.25,
            R.random() < 0.15,
        )

    def one(k=None):
        k = k if k is not None else R.choices([core.ALU, core.SCL, core.TEX, core.KILL], [8, 3, 2, 0.3])[0]
        i = core.ins(
            k,
            R.randrange(8),
            R.randrange(16) if R.random() < 0.5 else R.randrange(max(1, nreg)),
            src(),
            src(),
            src(),
            R.randrange(20),
            R.random() < 0.2,
            R.randrange(16),
            R.randrange(8),
            R.random() < 0.1,
            k == core.TEX and R.random() < 0.3,
        )
        if k == core.TEX and R.random() < 0.8:
            i.update(op=2, a=core.src(R.randrange(max(1, nreg)), [0, 1, 2, 3]))
            i["b"] = i["a"]
            i["one"] = False
        if k in (core.KILL, core.BRK):
            i["op"] = R.choice([4, 5])
        return i

    p = [one() for _ in range(R.randrange(0, 12))]
    if R.random() < 0.3:
        p += (
            [core.ins(core.LOOP, u=R.choice([1, 2, 5, 9]))]
            + [
                one(R.choice([core.BRK, core.BRK, core.KILL]) if R.random() < 0.4 else None)
                for _ in range(R.randrange(1, 6))
            ]
            + [core.ins(core.ENDLOOP)]
        )
    return p + [one() for _ in range(R.randrange(0, 5))] + [one(core.END)]


def rand_scene(R):
    w, h = R.randrange(1, 76), R.randrange(1, 60)
    s = Scene(w, h, 4 << 20)
    cw = s.cw
    s.mem.write(FB, R.randbytes(0x18000))
    s.mem.write(ZB, R.randbytes(0x10000))
    s.mem.write(MAP, R.randbytes(0x4200))
    reg = cw.set_reg

    def texture(u):
        fmt = R.choice([0, 1, 2, 3, 4, 5, 6, 8])
        kind = R.random()
        px = lambda n: [tuple(R.randrange(256) for _ in range(4)) for _ in range(n)]
        f = R.randrange(6)
        q = dict(fmt=fmt, mag_filter=R.randrange(2), lod_bias=R.choice([0, 0, R.randrange(-900, 900)]))
        if kind < 0.3:
            n = 1 << R.randrange(5)
            s.texture(u, n, n, [px(n * n) for _ in range(6)], min_filter=f, mipmaps=f > 1 and fmt != 8, **q)
        elif kind < 0.4:
            a, b = R.randrange(1, 40), R.randrange(1, 40)
            s.texture(u, a, b, px(a * b), mipmaps=False, wrap_s=1, wrap_t=1, min_filter=f & 1, **q)
        elif kind < 0.43:
            a, b = R.choice([(4096, 1 << R.randrange(4)), (1 << R.randrange(4), 4096)])
            s.texture(
                u,
                a,
                b,
                px(a * b),
                min_filter=f,
                mipmaps=f > 1 and fmt != 8,
                wrap_s=R.randrange(3),
                wrap_t=R.randrange(3),
                **q,
            )
        elif kind < 0.5:
            cw.bind_texture(u, S.TextureDescriptor(T2, 40, 30, 1, 8, 1, 1, f & 1, R.randrange(2)))
        else:
            a, b = 1 << R.randrange(6), 1 << R.randrange(6)
            s.texture(
                u,
                a,
                b,
                px(a * b),
                min_filter=f,
                mipmaps=f > 1 and fmt != 8,
                wrap_s=R.randrange(3),
                wrap_t=R.randrange(3),
                **q,
            )

    for u in range(8):
        texture(u)
    for f in range(R.randrange(1, 4)):
        at = len(cw.words)
        if R.random() < 0.3:
            s.target(T2, 40, 30, ZB + 0x8000)
        else:
            s.target()
        if R.random() < 0.5:  # a clear map (ES2 §7), mostly of a clear of the whole target, its bits as memory has them
            c = R.getrandbits(32)
            reg(S.CLEAR_COLOR, c)
            reg(S.COLOR_MASK, 15)
            reg(S.SCISSOR_MIN, 0)
            reg(S.SCISSOR_MAX, 0xFFFFFFFF)
            cw.clear(True, R.random() < 0.5, R.random() < 0.5)
            stored = c & 0xFF00FF00 | (c & 255) << 16 | c >> 16 & 255
            cw.set_clear_map(
                MAP + 0x2100 * R.randrange(2),
                stored if R.random() < 0.8 else R.getrandbits(32),
                R.random() < 0.2,
                R.random() < 0.6,
            )
        fresh = True
        reg(S.CULL, 0)
        for _ in range(R.randrange(1, 10)):
            if fresh or R.random() < 0.4:
                sizes = [R.randrange(1, 5) for _ in range(R.randrange(0, 9))]
                flags = R.randrange(4) << 22
                fresh = False
                val = lambda: R.choice(
                    [0.0, 1.0, 0.5, -1.0, R.uniform(-2, 2), R.uniform(-2, 2), 10 ** R.uniform(-15, 15)]
                )
                s.shader(
                    rand_program(R, len(sizes) + (flags >> 22 & 1) + (flags >> 23)),
                    [[val() for _ in range(4)] for _ in range(R.randrange(0, 20))],
                    flags,
                )
            elif R.random() < 0.3:
                reg(
                    S.SHADER_UNI, s.put("programs", pack_uniforms([[val() for _ in range(4)] for _ in range(20)]), 16)
                )  # the same program with other uniforms
            if R.random() < 0.2:
                texture(R.randrange(8))
            if R.random() < 0.2:
                reg(S.WINDOW, R.randrange(4096) << 16 | R.randrange(4096))
            if R.random() < 0.4:
                reg(S.DEPTH, R.getrandbits(5) | (R.random() < 0.5) * 14)
            if R.random() < 0.2:
                reg(S.CULL, R.choice([0, 0, 0, 1, 2, 5, 6]))
            for a in (S.STENCIL_FUNC, S.STENCIL_FUNC_BACK):
                if R.random() < 0.2:
                    reg(a, R.getrandbits(32))
                    reg(a + 1, R.getrandbits(9))
            if R.random() < 0.5:
                [
                    reg(r, S.blend_word(*(R.randrange(n) for n in (15, 15, 4))) & ~int(R.random() < 0.4))
                    for r in (S.BLEND, S.BLEND_ALPHA)
                ]
                reg(S.BLEND_COLOR, R.getrandbits(32))
            if R.random() < 0.15:
                reg(S.COLOR_MASK, R.randrange(16))
            if R.random() < 0.2:
                k = R.random() < 0.5
                reg(S.SCISSOR_MIN, k * (R.randrange(h) << 16 | R.randrange(w)))
                reg(S.SCISSOR_MAX, R.randrange(k * (h + 9), h + 10) << 16 | R.randrange(k * (w + 9), w + 10))
            if R.random() < 0.15:
                reg(S.POLY_OFFSET_FACTOR, R.choice([0, fbits(R.uniform(-3, 3))]))
                reg(S.POLY_OFFSET_UNITS, R.choice([0, fbits(R.uniform(-1e5, 1e5))]))
            if R.random() < 0.2:
                reg(S.CLEAR_COLOR, R.getrandbits(32))
                reg(S.CLEAR_DEPTH, R.getrandbits(24))
                reg(S.CLEAR_STENCIL, R.getrandbits(8))
                cw.clear(*[R.random() < 0.7 for _ in range(3)])
            far = R.choice([5, 30, 90, 2000])
            persp = R.random() < 0.6
            scale = 10 ** R.choice([0, 0, 0, R.uniform(-9, 9)])
            n = R.choice([3, 3, 4, 6])
            x, y = R.uniform(0, w), R.uniform(0, h)
            v = [
                (
                    x + R.uniform(-far, far),
                    y + R.uniform(-far, far),
                    R.choice([0.0, 1.0, 1.0, R.random(), R.random()]),
                    10 ** R.uniform(-4, 2) if persp else 1.0,
                    *([R.uniform(-1, 2) * scale for _ in range(k)] for k in sizes),
                )
                for _ in range(n)
            ]
            if R.random() < 0.4:
                v = [(math.floor(q[0]) + 0.5, math.floor(q[1]) + 0.5, *q[2:]) for q in v]
                v[1] = (*v[1][:1], v[0][1], *v[1][2:])  # edges through pixel centres, one level
            s.draw(v, sizes, [R.randrange(n) for _ in range(3 * R.randrange(1, 4))] if R.random() < 0.4 else None,
                   [(R.randrange(8), R.randrange(8)) for _ in range(R.choice([0, 0, 1, 2]))])
        cw.frame_end(R.randrange(16))
        if R.random() < 0.3:  # the frame again: tiles drawn as before, which signatures find in memory
            cw.words += cw.words[at:]
        cw.fence(0x1000 + 4 * f, R.getrandbits(32))
    if (
        R.random() < 0.1
    ):  # a plain read of a texture of 4,096 at about one texel a pixel, with a linear filter: every bit of the coordinate shows
        s.target()
        reg(S.CULL, 0)
        reg(S.DEPTH, 0)
        reg(S.BLEND, S.RESET_VALUES[S.BLEND])
        reg(S.BLEND_ALPHA, 0)
        reg(S.COLOR_MASK, 15)
        reg(S.SCISSOR_MIN, 0)
        reg(S.SCISSOR_MAX, 0xFFFFFFFF)
        for r in (S.STENCIL_FUNC, S.STENCIL_FUNC_BACK):
            reg(r, 0xFFFF0000)
        flip = R.random() < 0.5
        q = (2, 4096) if flip else (4096, 2)
        s.texture(
            0,
            *q,
            [tuple(R.choice([0, 255]) for _ in range(4)) for _ in range(8192)],
            mipmaps=False,
            wrap_s=1,
            wrap_t=1,
            min_filter=1,
            mag_filter=1,
        )
        s.shader(
            [core.ins(core.TEX, 2, 0, core.src(0), core.src(0)), core.ins(core.END, 2, 0, core.src(0), core.src(0))],
            [],
            0,
        )
        a = R.random() * 0.97
        b = a + w / 4096 * R.uniform(0.2, 1.5)
        s.draw(
            [
                (x * w, y * h, 0.5, 1.0, [a, y][:: -1 if flip else 1] if not x else [b, y][:: -1 if flip else 1])
                for x, y in ((0, 0), (1, 0), (0, 1), (1, 1))
            ],
            [2],
            [0, 1, 2, 2, 1, 3],
        )
        cw.frame_end(0)
    elif (
        R.random() < 0.1
    ):  # a cube map seen from its centre with four or more faces in the picture: many quads lie on two faces
        s.target()
        reg(S.CULL, 0)
        reg(S.DEPTH, 0)
        reg(S.BLEND, S.RESET_VALUES[S.BLEND])
        reg(S.BLEND_ALPHA, 0)
        reg(S.COLOR_MASK, 15)
        reg(S.SCISSOR_MIN, 0)
        reg(S.SCISSOR_MAX, 0xFFFFFFFF)
        for r in (S.STENCIL_FUNC, S.STENCIL_FUNC_BACK):
            reg(r, 0xFFFF0000)
        e = 1 << R.randrange(3, 7)
        s.texture(
            0,
            e,
            e,
            [[tuple(R.randrange(256) for _ in range(4)) for _ in range(e * e)] for _ in range(6)],
            mipmaps=True,
            wrap_s=1,
            wrap_t=1,
            min_filter=R.randrange(2, 6),
            mag_filter=1,
            lod_bias=R.randrange(-512, 512),
        )
        s.shader(
            [core.ins(core.TEX, 2, 0, core.src(0), core.src(0)), core.ins(core.END, 2, 0, core.src(0), core.src(0))],
            [],
            0,
        )
        k = R.randrange(3)
        z = R.choice([-1, 1]) * R.uniform(0.05, 0.6)
        d = lambda x, y: (lambda p: p[k:] + p[:k])([2 * x - 1, 2 * y - 1, z])
        s.draw(
            [(x * w, y * h, 0.5, 1.0, d(x, y)) for x, y in ((0, 0), (1, 0), (0, 1), (1, 1))], [3], [0, 1, 2, 2, 1, 3]
        )
        cw.frame_end(0)
    return s


def run(k):
    """scene k on both models: the C model's error, the words that differ, the counters that differ"""
    return compare(rand_scene(random.Random(k)))


def test_scenes():
    """random scenes that use every state, packet and format: the same memory and counters"""
    for k in range(SCENES):
        e, words, counters = run(k)
        assert not e and not words and not counters, (
            f"scene {k}: error {e}, {len(words)} words differ, counters {counters}"
        )


def rand_vertices(R):
    """Vertices through random programs (ES2 §4.1): any instructions but TEX, KILL and derivatives, every output"""
    s = Scene(8, 8, 4 << 20)
    for _ in range(R.randrange(1, 4)):
        inputs = [R.randrange(1, 5) for _ in range(R.randrange(1, 9))]
        sizes = [R.randrange(1, 5) for _ in range(R.randrange(0, 9))]
        prog = [i for i in rand_program(R, len(inputs)) if i["kind"] not in (core.TEX, core.KILL)]
        for i in prog:
            if i["kind"] == core.SCL and i["op"] in (core.DDX, core.DDY):
                i["op"] = core.DP3
            if i["kind"] == core.END:
                i["dst"] = R.randrange(9)
        for o in range(9):
            if R.random() < 0.9:
                a = [core.src(R.randrange(16), [R.randrange(4) for _ in range(4)]) for _ in range(3)]
                prog.insert(R.randrange(len(prog)), core.ins(core.ALU, R.randrange(8), o, *a, wmask=0))
        value = lambda: R.choice([R.uniform(-2, 2), R.uniform(-2000, 2000), 10 ** R.uniform(-12, 12), 0.0, 1.0])
        uni = s.put("programs", pack_uniforms([[value() for _ in range(4)] for _ in range(20)]), 16)
        at = s.put("programs", core_bytes(prog), 16)
        n = R.randrange(1, 23)
        words = [R.getrandbits(8) << 24 | f24.enc(value()) for _ in range(n * sum(k + 1 & ~1 for k in inputs))]
        source = s.put("vertices", struct.pack("<%dI" % len(words), *words), 8)
        target = s.put("vertices", bytes(n * (16 + (4 * sum(sizes) + 7 & ~7))), 8)
        s.cw.set_reg(S.VARYING_SIZE, sum(k - 1 << 2 * j for j, k in enumerate(sizes)))
        s.cw.verts(at, len(prog) - 1 | 20 << 10, uni, source, target, n, inputs, len(sizes))
    return s


def core_bytes(prog):
    return b"".join(core.encode(i).to_bytes(16, "little") for i in prog)


def compare(s):
    m = Memory(s.mem.size)
    m.data[:] = s.mem.data
    c, py = cmodel.Gpu(m), Gpu(s.mem)
    py.execute(s.cw.words)
    e, st = c.run(s.cw.words), c.stats
    same = m.data == s.mem.data  # word by word only to name those that differ
    words = [] if same else [i for i in range(0, len(m.data), 4) if m.data[i : i + 4] != s.mem.data[i : i + 4]]
    return e, words, {q: (py.stats[q], st[q]) for q in st if py.stats[q] != st[q]}


def test_vertices():
    """vertices through random programs: the same memory and counters"""
    for k in range(SCENES * 5):
        e, words, counters = compare(rand_vertices(random.Random(k)))
        assert not e and not words and not counters, (
            f"vertices {k}: error {e}, {len(words)} words differ, counters {counters}"
        )


if __name__ == "__main__" and sys.argv[1:2] == ["--dump"]:
    n, d = int(sys.argv[2]), sys.argv[3]
    os.makedirs(d, exist_ok=True)
    for k in range(n):
        s = rand_scene(random.Random(k))
        w = s.cw.words
        with open(f"{d}/{k}.ring", "wb") as f:
            f.write(struct.pack(f"<2I{len(w)}I", s.mem.size, len(w), *w) + bytes(s.mem.data))
