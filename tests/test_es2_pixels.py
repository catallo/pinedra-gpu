"""What the ES2 profile does with a pixel after its program, its packets and descriptors (doc/SPEC_ES2.md 5 to 7)."""

import random
from fractions import Fraction

from es2_helpers import COPY, ZB, Scene
from pinedra import state as GL
from pinedra.commands import CommandWriter as GlWriter
from pinedra.es2 import state as S
from pinedra.es2.commands import DISCARD, KEEP_DEPTH, CommandWriter
from pinedra.es2.tilebuf import blend


def test_registers():
    """The profile's registers use numbers the GL core does not, and the shared ones mean the same"""
    own = [S.SHADER_PROG, S.SHADER_SIZE, S.SHADER_UNI, S.VARYING_SIZE, S.WINDOW]
    own += [S.STENCIL_FUNC_BACK, S.STENCIL_OP_BACK, S.BLEND_ALPHA]
    assert own == list(range(0x40, 0x48)) and GL.NUM_REGS <= 0x40
    for reg, value in S.RESET_VALUES.items():
        if reg < 0x40:
            assert GL.RESET_VALUES.get(reg, 0) == value, hex(reg)


def test_shared_packets():
    """SET_FB, and the descriptor of a power-of-two texture, are the GL core's"""
    es2, gl = CommandWriter(), GlWriter()
    es2.set_fb(0x100000, 640, 480, 2560)
    gl.set_fb(0x100000, 640, 480, 2560)
    kw = dict(levels=5, fmt=S.FMT_RGB565, wrap_s=1, wrap_t=2, min_filter=5, mag_filter=1, lod_bias=-77)
    es2.bind_texture(1, S.TextureDescriptor(0x200000, 64, 16, **kw))
    gl.bind_texture(1, GL.TextureDescriptor(base=0x200000, log2w=6, log2h=4, palette=0, base_class=0, **kw))
    assert es2.words == gl.words


def test_descriptor():
    R = random.Random(11)
    for _ in range(2000):
        pot = R.random() < 0.5
        w, h = (1 << R.randrange(13) if pot else R.randrange(1, 4097) for _ in range(2))
        kw = dict(fmt=R.randrange(7), min_filter=R.randrange(2), mag_filter=R.randrange(2))
        kw.update(lod_bias=R.randrange(-32768, 32768), wrap_s=S.WRAP_CLAMP, wrap_t=S.WRAP_CLAMP)
        d = S.TextureDescriptor(64 * R.randrange(1 << 20), w, h, cube=pot and w == h, **kw)
        assert S.TextureDescriptor.from_words(d.to_words()) == d


def test_separate_alpha():
    sc = Scene(8, 8)
    sc.clear((100, 100, 100, 200))
    sc.shader(COPY)
    sc.cw.set_reg(S.BLEND, S.blend_word(6, 7))  # source alpha, 1 - source alpha
    sc.cw.set_reg(S.BLEND_ALPHA, S.blend_word(0, 1))  # keep the target's
    sc.rect(0, 0, 8, 8, lambda i, j: (1, 0, 0, 128 / 255))
    sc.end()
    rest = round(100 * 127 / 255)
    assert sc.pixels()[4][4] == (128 + rest, rest, rest, 200)


def test_blend_table():
    """Every factor and equation, different ones for colour and alpha, against GLES2's formulas"""
    R = random.Random(8)

    def factor(code, s, d, c, i):
        saturate = 1 if i == 3 else min(s[3], 1 - d[3])
        table = [0, 1, s[i], 1 - s[i], d[i], 1 - d[i], s[3], 1 - s[3], d[3], 1 - d[3]]
        return (table + [saturate, c[i], 1 - c[i], c[3], 1 - c[3]])[code]

    for _ in range(4000):
        colour, alpha = ((R.randrange(15), R.randrange(15), R.randrange(4)) for _ in range(2))
        src, dst, const = (tuple(R.randrange(256) for _ in range(4)) for _ in range(3))
        regs = [0] * S.NUM_REGS
        regs[S.BLEND], regs[S.BLEND_ALPHA] = S.blend_word(*colour), S.blend_word(*alpha)
        regs[S.BLEND_COLOR] = S.rgba_pack(*const)
        got = blend(S.StateSnapshot(regs, [], None), src, dst)
        s, d, c = ([Fraction(x, 255) for x in v] for v in (src, dst, const))
        for i in range(4):
            fs, fd, eq = alpha if i == 3 else colour
            x, y = s[i] * factor(fs, s, d, c, i), d[i] * factor(fd, s, d, c, i)
            want = min(1, max(0, (x + y, x - y, y - x)[eq])) if eq < 3 else (max if fs & 1 else min)(s[i], d[i])
            assert abs(got[i] - 255 * want) <= Fraction(1, 2), (colour, alpha, src, dst, const, i)


def test_discard():
    """DISCARD starts tiles at 0; without it the old picture stays. A tile with nothing in it is not touched"""
    for flags in (0, DISCARD):
        sc = Scene(40, 8)
        sc.clear((50, 60, 70, 80))
        sc.end(DISCARD)
        sc.shader(COPY)
        sc.rect(0, 0, 4, 8, lambda i, j: (1, 1, 1, 1))
        sc.end(flags)
        row = sc.pixels()[3]
        assert row[2] == (255,) * 4
        assert row[20] == ((0,) * 4 if flags else (50, 60, 70, 80))
        assert row[36] == (50, 60, 70, 80)


def test_two_sided_stencil():
    """Front faces count up, back faces invert"""
    sc = Scene(8, 8)
    sc.clear(stencil=5)
    sc.shader(COPY)
    sc.cw.set_reg(S.DEPTH, 0)
    for reg in (S.STENCIL_FUNC, S.STENCIL_FUNC_BACK):
        sc.cw.set_reg(reg, 1 | 7 << 1 | 255 << 16 | 255 << 24)
    sc.cw.set_reg(S.STENCIL_OP, 3 << 6)
    sc.cw.set_reg(S.STENCIL_OP_BACK, 4 << 6)
    front = [(x, y, 0.5, 1.0, (1, 1, 1, 1)) for x, y in ((0, 0), (0, 8), (8, 0))]
    back = [(8 - v[0], 8 - v[1], *v[2:]) for v in (front[0], front[2], front[1])]
    for triangle in (front, front, back):
        sc.draw(triangle)
    sc.end(KEEP_DEPTH)
    stencil = [sc.mem.read32(ZB + y * 64 + x * 4) >> 24 for x, y in ((1, 1), (6, 6))]
    assert stencil == [7, 4]
