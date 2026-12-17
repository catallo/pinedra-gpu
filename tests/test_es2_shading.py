"""The ES2 profile's varyings, textures and programs (doc/SPEC_ES2.md 3 to 5)."""

import math
import random
from fractions import Fraction

from es2_helpers import COPY, TEXTURE, VB, ZB, Scene, core, pack_vertex, python_model_only
from pinedra.es2 import f24
from pinedra.es2 import state as S
from pinedra.es2.commands import DISCARD, KEEP_DEPTH
from pinedra.es2.gpu import decode_vertex, vertex_bytes
from pinedra.es2.interp import to_f24, varyings
from pinedra.es2.setup import setup_triangle
from pinedra.es2.texture import cube_face, rho_lambda, sample_quad

W, H = 70, 50
NEAREST = dict(mipmaps=False, wrap_s=1, wrap_t=1, min_filter=0, mag_filter=0)


def barycentric(pos, x, y):
    (x0, y0), (x1, y1), (x2, y2) = pos
    area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
    b = ((x - x0) * (y2 - y0) - (x2 - x0) * (y - y0)) / area
    c = ((x1 - x0) * (y - y0) - (x - x0) * (y1 - y0)) / area
    return 1 - b - c, b, c


def test_varyings():
    """Against doubles: one to eight varyings of one to four components, strong perspective"""
    python_model_only()
    R = random.Random(5)
    worst = 0
    for _ in range(40):
        sizes = [R.randrange(1, 5) for _ in range(R.randrange(1, 9))]
        scale = 10 ** R.uniform(-3, 3)
        pos = [(R.randrange(W * 256) / 256, R.randrange(H * 256) / 256) for _ in range(3)]
        (x0, y0), (x1, y1), (x2, y2) = pos
        if abs((x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)) < 100:
            continue
        rhw = [R.uniform(0.05, 2) for _ in range(3)]
        values = [[[R.uniform(-scale, scale) for _ in range(n)] for n in sizes] for _ in range(3)]
        sc = Scene(W, H)
        sc.gpu.execute(sc.cw.words)
        sc.mem.write(VB, b"".join(pack_vertex(*p, 0.5, r, *v) for p, r, v in zip(pos, rhw, values)))
        verts = [decode_vertex(sc.mem, VB + i * vertex_bytes(sizes), sum(sizes)) for i in range(3)]
        rec = setup_triangle(verts, sc.gpu.snapshot(), W, H, sizes)
        for _ in range(20):
            px, py = R.randrange(W), R.randrange(H)
            bary = barycentric(pos, px + 0.5, py + 0.5)
            if min(bary) < 0:
                continue
            got = [[f24.dec(x) for x in v] for v in varyings(rec, px, py, True, True)]
            w = sum(b * r for b, r in zip(bary, rhw))
            for i, n in enumerate(sizes):
                for c in range(n):
                    want = sum(b * r * v[i][c] for b, r, v in zip(bary, rhw, values)) / w
                    worst = max(worst, abs(got[i][c] - want) / scale)
                assert got[i][n:] == [0.0, 0.0, 0.0, 1.0][n:]
            coord, face = got[len(sizes) :]
            assert coord[:2] == [px + 0.5, py + 0.5]
            assert abs(coord[2] - 0.5) < 1e-4 and abs(coord[3] / w - 1) < 1e-4
            assert abs(face[0]) == 1
    assert 0 < worst < 2e-5, worst


def test_quotient_rounding():
    """The nearest f24, half up; the far depth is 1.0"""
    R = random.Random(9)
    for _ in range(20000):
        m = R.getrandbits(R.randrange(1, 60)) | 1
        n = m.bit_length()
        e = R.randrange(-40, 10) - n
        x = to_f24(m, e)
        want = int(Fraction(m, 2**n) * 2**17 + Fraction(1, 2)) * Fraction(2) ** (n + e - 17)
        assert (x & 0xFFFF | 0x10000) * Fraction(2) ** ((x >> 16) - f24.BIAS - 16) == want, (m, e)
    assert to_f24(0xFFFFFF, -24) == f24.ONE


def test_cube_faces():
    """Face and coordinates against GLES2 table 3.10"""
    R = random.Random(6)
    for _ in range(4000):
        v = [R.uniform(-3, 3) for _ in range(3)]
        x, y, z = v
        axis = max(range(3), key=lambda k: abs(v[k]))
        sc = (-z if x > 0 else z, x, x if z > 0 else -x)[axis]
        tc = (-y, z if y > 0 else -z, -y)[axis]
        face, (s, t) = cube_face([f24.enc(c) for c in v])
        assert face == 2 * axis + (v[axis] < 0)
        assert abs(s / 2**18 - (sc / abs(v[axis]) + 1) / 2) < 3e-5
        assert abs(t / 2**18 - (tc / abs(v[axis]) + 1) / 2) < 3e-5


def test_cube_picture():
    """Six rectangles, each looking at one face"""
    sc = Scene(60, 40)
    colours = [(k * 40, 255 - k * 40, 99, 255) for k in range(6)]
    sc.texture(3, 8, 8, [[c] * 64 for c in colours])
    sc.shader([dict(TEXTURE[0], samp=3), TEXTURE[1]])
    for k in range(6):

        def direction(i, j):
            v = [i - 0.5, j - 0.5]
            v.insert(k // 2, -1.0 if k & 1 else 1.0)
            return v

        sc.rect(k * 10, 0, k * 10 + 10, 40, direction, sizes=(3,))
    sc.end()
    assert [sc.pixels()[20][k * 10 + 5] for k in range(6)] == colours


def test_level_of_detail():
    """The logarithm is within 0.01 levels"""
    desc = S.TextureDescriptor(0, 4096, 4096, levels=13)
    R = random.Random(12)
    for _ in range(5000):
        rho = 2 ** R.uniform(-4, 12)
        assert abs(rho_lambda(desc, round(rho * 65536)) / 256 - math.log2(rho)) < 0.01, rho


def test_cube_edge_level():
    """Along an edge the level of detail is the neighbours': each level has its own colour"""
    sc = Scene(8, 8)
    desc = sc.texture(0, 64, 64, [[(0, 0, 0, 255)] * 4096 for _ in range(6)], min_filter=S.MIN_NMN)
    at = desc.base
    for _ in range(6):
        for level in range(7):
            size = max(64, (64 >> level) ** 2 * 4)
            sc.mem.write(at, bytes([level * 10, 0, 0, 255]) * (size // 4))
            at += size
    # a pixel is 8 texels wide, so level 3: first inside face +x, then across its edge to +z
    for z in (0.0, 0.9):
        quad = [(1.0, y, z + x) for y in (0.0, 0.25) for x in (0.0, 0.25)]
        got = sample_quad(sc.mem, desc, [[f24.enc(c) for c in (*v, 1.0)] for v in quad])
        assert [t[0] for t in got] == [30] * 4, (z, got)


def test_npot():
    """A 37 x 21 texture drawn at its own size is itself"""
    R = random.Random(7)
    for fmt in (S.FMT_RGBA8888, S.FMT_RGBA8888_ROWS):
        texels = [tuple(R.randrange(256) for _ in range(4)) for _ in range(37 * 21)]
        sc = Scene(40, 24)
        sc.texture(0, 37, 21, texels, fmt=fmt, **NEAREST)
        sc.shader(TEXTURE)
        sc.rect(0, 0, 37, 21, lambda i, j: (i, j), sizes=(2,))
        sc.end()
        assert sum((row[:37] for row in sc.pixels()[:21]), []) == texels


def test_nearest_ties():
    """A pixel exactly between two texels takes the right or lower one.

    And one a 400th of a texel before that takes the left or upper one. The widths are ones where the coordinate of a
    tie fits an f24 exactly, and ones where it does not."""
    R = random.Random(10)
    for n in (16, 37, 100, 480, 1000, 1584, 3000, 4095, 4096):
        texels = [(k & 255, k >> 8, 0, 255) for k in range(n)]
        for across in (True, False):
            for early in (0, 1) if n < 100 else (0,):
                first = R.randrange(n - 15)
                start = first - early / 400
                sc = Scene(64, 64)
                sc.texture(0, *((n, 1) if across else (1, n)), texels, **NEAREST)
                sc.shader(TEXTURE)
                # 16 texels on 40 pixels: the centres of pixels 2, 7, 12 ... are at texel 1, 3, 5 ...
                along = lambda k: (start + 16 * k) / n
                corner = (lambda i, j: (along(i), 0.5)) if across else (lambda i, j: (0.5, along(j)))
                sc.rect(0, 0, 40, 40, corner, rhw=R.choice([1.0, 0.37]), sizes=(2,))
                sc.end()
                rows = sc.pixels()
                for k in range(8):
                    p = rows[7][5 * k + 2] if across else rows[5 * k + 2][7]
                    assert p[0] | p[1] << 8 == max(0, first + 2 * k + 1 - early), (n, across, early, k)


def test_kill():
    """Discarded pixels change neither colour nor depth"""
    sc = Scene(16, 16)
    sc.clear((9, 9, 9, 9))
    sc.cw.set_reg(S.DEPTH, 1 | 7 << 1 | 1 << 4)
    x = core.src(0, (0,) * 4)
    half = core.src(0, (0,) * 4, uni=True)
    sc.shader([core.ins(core.KILL, 4, 0, x, half), *COPY], [[0.5]], flags=1 << 21)
    sc.rect(0, 0, 16, 16, lambda i, j: (i, 1, 1, 1))
    sc.end(KEEP_DEPTH)
    row = sc.pixels()[5]
    assert all(p == (9, 9, 9, 9) for p in row[:8]) and all(p[1] == 255 for p in row[8:])
    depth = [sc.mem.read32(ZB + 5 * 64 + 4 * x) & 0xFFFFFF for x in (3, 12)]
    assert depth[0] == 0xFFFFFF and abs(depth[1] - 0x800000) < 2


def test_level_bias():
    """A checkerboard of single texels becomes its mean at level 1 and above"""
    sc = Scene(16, 16)
    texels = [(255 * ((x ^ y) & 1), 0, 0, 255) for y in range(16) for x in range(16)]
    sc.texture(0, 16, 16, texels, min_filter=S.MIN_NMN)
    # coordinate * 1 + (0, 0, 0, 2), and the coordinate's own w is 1: a bias of 3
    tex = core.ins(
        core.TEX,
        dst=1,
        a=core.src(0),
        b=core.src(0, (0,) * 4, uni=True),
        c=core.src(0, (2, 2, 2, 1), uni=True),
        bias=True,
    )
    sc.shader([tex, TEXTURE[1]], [[1.0, 2.0, 0.0]])
    sc.rect(0, 0, 16, 16, lambda i, j: (i, j), sizes=(2,))
    sc.end()
    assert all(126 <= p[0] <= 129 for row in sc.pixels() for p in row)


def test_loop():
    """x counts up until it passes the pixel's own limit: each pixel leaves the loop by itself"""
    x, limit, step = core.src(1, (0,) * 4), core.src(0, (0,) * 4), core.src(0, (0,) * 4, uni=True)
    zero = core.src(0, (1,) * 4, uni=True)
    prog = [
        core.ins(core.ALU, 2, 1, zero, zero),
        core.ins(core.LOOP, u=10),
        core.ins(core.BRK, 5, 0, x, limit),  # x >= limit
        core.ins(core.ALU, 0, 1, x, step, step, one=True),  # x * 1 + step
        core.ins(core.ENDLOOP),
        core.ins(core.ALU, 2, 2, x, x),  # every pixel runs again after the loop
        core.ins(core.END, 2, 0, core.src(2), core.src(2), sat=True),
    ]
    sc = Scene(8, 4)
    sc.shader(prog, [[0.125, 0.0]])
    sc.rect(0, 0, 8, 4, lambda i, j: (i,), sizes=(1,))
    sc.end()
    # the limits are 1/16, 3/16 ... 15/16: one step more for each pixel
    assert [p[0] for p in sc.pixels()[1]] == [(255 * k + 4) // 8 for k in range(1, 9)]


def test_derivatives():
    """dFdx and dFdy of a varying that is linear on the screen, and of its square, which differs from quad to quad"""
    sc = Scene(W, H)
    src, v = core.src, core.src(0)
    minus = lambda r, swz=core.ID: src(r, swz, neg=True)
    sc.shader(
        [
            core.ins(core.ALU, f24.MUL, 1, v, v),
            core.ins(core.SCL, core.DDX, 2, v, c=minus(0), one=True, wmask=1),  # red: dFdx(x)
            core.ins(core.SCL, core.DDY, 2, v, c=minus(0), one=True, wmask=2),  # green: dFdy(y)
            core.ins(core.SCL, core.DDX, 2, src(1, (0,) * 4), c=minus(1, (0,) * 4), one=True, wmask=4),  # dFdx(x * x)
            core.ins(core.SCL, core.DDY, 2, src(1, (1,) * 4), c=minus(1, (1,) * 4), one=True, wmask=8),  # dFdy(y * y)
            core.ins(core.END, f24.MUL, 0, src(2), src(0, uni=True), sat=True),
        ],
        # x grows by 2 a pixel and y by 3, so a square by 2 * 2 * (4 * quad + 2) and 3 * 3 * (4 * quad + 2)
        [(50 / 255, 30 / 255, 1 / 255 / 4, 1 / 255 / 9)],
    )
    sc.rect(0, 0, W, H, lambda i, j: (2 * W * i, 3 * H * j), sizes=(2,))
    sc.end()
    for y, row in enumerate(sc.pixels()):
        for x, p in enumerate(row):
            want = (100, 90, 4 * (x // 2) + 2, 4 * (y // 2) + 2)
            assert all(abs(a - b) <= 1 for a, b in zip(p, want)), (x, y, p, want)


def test_render_to_texture():
    """Draw into a 24 x 20 target, then use it as a texture"""
    sc = Scene(24, 20)
    sc.target(0x1C0000)
    sc.clear((10, 20, 30, 255))
    sc.shader(COPY)
    sc.rect(4, 4, 12, 15, lambda i, j: (i, j, 0.5, 1))
    sc.end(DISCARD)
    first = sc.pixels()
    sc.target()
    desc = S.TextureDescriptor(0x1C0000, 24, 20, fmt=S.FMT_RGBA8888_ROWS, wrap_s=S.WRAP_CLAMP, wrap_t=S.WRAP_CLAMP)
    sc.cw.bind_texture(2, desc)
    sc.shader([dict(TEXTURE[0], samp=2), TEXTURE[1]])
    sc.rect(0, 0, 24, 20, lambda i, j: (i, j), sizes=(2,))
    sc.end(DISCARD)
    assert sc.pixels() == first and len(set(sum(first, []))) > 50
