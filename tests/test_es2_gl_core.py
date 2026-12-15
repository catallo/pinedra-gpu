"""The ES2 profile against the GL core's model: the same random draws on both, with every state they share."""

import random
import struct

from es2_helpers import COPY, FB, TEXTURE, VB, Scene, rgba_rows
import pinedra
from pinedra import host as gl_host
from pinedra import state as GL
from pinedra.es2 import state as S
from pinedra.es2.commands import KEEP_DEPTH, LOAD_DEPTH

W, H = 70, 50


def fbits(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def random_state(R, es2, gl):
    """Change a few registers on both. es2, gl: the command writers"""

    def both(reg, value):
        es2.set_reg(reg, value)
        gl.set_reg(reg, value)

    if R.random() < 0.3:
        both(S.DEPTH, R.choice([0, 1]) | R.randrange(8) << 1 | R.choice([0, 1, 1]) << 4)
    if R.random() < 0.2:
        both(S.CULL, R.choice([0, 1, 2, 5, 6]))
    if R.random() < 0.3:
        func = R.choice([0, 1, 1]) | R.randrange(8) << 1 | R.choice([0, 1, 3, 255]) << 8
        func |= R.choice([255, 3]) << 16 | R.choice([255, 15]) << 24
        ops = R.randrange(512)
        both(S.STENCIL_FUNC, func)
        both(S.STENCIL_OP, ops)
        es2.set_reg(S.STENCIL_FUNC_BACK, func)
        es2.set_reg(S.STENCIL_OP_BACK, ops)
    if R.random() < 0.5:
        both(S.BLEND, S.blend_word(R.randrange(15), R.randrange(15), R.randrange(3)) & ~(R.random() < 0.3))
        both(S.BLEND_COLOR, R.getrandbits(32))
    if R.random() < 0.1:
        both(S.COLOR_MASK, R.randrange(16))
    if R.random() < 0.2:
        both(S.SCISSOR_MIN, R.randrange(20) << 16 | R.randrange(20))
        both(S.SCISSOR_MAX, R.randrange(20, H + 1) << 16 | R.randrange(20, W + 1))
    if R.random() < 0.1:
        both(S.POLY_OFFSET_FACTOR, fbits(R.uniform(-2, 2)))
        both(S.POLY_OFFSET_UNITS, fbits(R.uniform(-9, 9)))
    if R.random() < 0.15:
        both(S.CLEAR_COLOR, R.getrandbits(32))
        both(S.CLEAR_DEPTH, R.getrandbits(24))
        both(S.CLEAR_STENCIL, R.getrandbits(8))
        k = R.randrange(1, 8)
        for w in (es2, gl):
            w.clear(k & 1, k & 2, k & 4)


def draw_on_both(R, frames=2, texture=None, split=False):
    """Returns both pictures. texture: upload_texture's arguments. split: end the profile's frames early, and go on"""
    es2 = Scene(W, H)
    mem = pinedra.Memory(4 << 20)
    gpu, gl = pinedra.Gpu(mem), pinedra.CommandWriter()
    gl.set_fb(FB, W, H, (W * 4 + 63) & ~63)
    gl.set_reg(GL.FB_CONFIG, 0)
    gl.set_reg(GL.SCISSOR_MAX, H << 16 | W)
    at = VB
    es2.shader(TEXTURE if texture else COPY)
    if texture:
        args, kw = texture
        es2.texture(0, *args, **kw)
        # texture mode 0 is "replace", and base class 0 takes all four channels from the texel
        gl.bind_texture(0, gl_host.upload_texture(mem, 0x40000, *args, **kw, base_class=0)[0])
        gl.set_reg(GL.TEXENV0, 0)
    for _ in range(frames):
        kept = 0
        if split:  # every tile's stored depth needs a first value
            es2.cw.clear()
            gl.clear()
        for _ in range(R.randrange(4, 14)):
            random_state(R, es2.cw, gl)
            colour = [R.randrange(256) for _ in range(4)]
            size, x, y = R.choice([3, 30, 90]), R.uniform(-5, W), R.uniform(-5, H)
            corners = []
            for _ in range(3):
                where = x + R.uniform(-size, size), y + R.uniform(-size, size), R.random()
                corners.append((*where, R.uniform(0.2, 3) if texture else 1.0, R.uniform(-2, 2), R.uniform(-2, 2)))
            if texture:
                es2.draw([(*v[:4], v[4:]) for v in corners], (2,))
            else:
                es2.draw([(*v[:4], [c / 255 for c in colour]) for v in corners])
            st = (lambda v: v[4:]) if texture else (lambda v: (0, 0))
            mem.write(at, b"".join(gl_host.pack_vertex(*v[:4], colour, *st(v)) for v in corners))
            gl.draw(at, 3, 0, 1 if texture else 0)
            at += 128
            if split and R.random() < 0.3:
                es2.end(KEEP_DEPTH | kept)
                kept = LOAD_DEPTH
        es2.end(kept)
        gl.frame_end()
    gpu.execute(gl.words)
    return es2.pixels(), rgba_rows(gpu)


def test_states():
    """Coverage, depth, stencil, blending, clears, scissor, culling and masks: identical"""
    for seed in range(60):
        a, b = draw_on_both(random.Random(seed))
        assert a == b, seed


def test_split_frame():
    """A frame that ends early with its depth kept, and then goes on, is the same frame"""
    for seed in range(40):
        a, b = draw_on_both(random.Random(1000 + seed), frames=1, split=True)
        assert a == b, seed


def test_textures():
    """Every format, filter and wrap. Coordinates are rounded differently, so a few texels may differ a little"""
    far = n = 0
    for seed in range(40):
        R = random.Random(2000 + seed)
        w, h = 1 << R.randrange(7), 1 << R.randrange(7)
        if seed % 2:
            texels = [(x * 255 // w, y * 255 // h, (x + y) * 127 // (w + h), 255) for y in range(h) for x in range(w)]
        else:
            texels = [tuple(R.randrange(256) for _ in range(4)) for _ in range(w * h)]
        fmt = (0, 1, 2, 3, 4, 5, 6, 8)[seed % 8]
        # format 8, a framebuffer's rows, has no mipmaps
        min_filter = R.randrange(2 if fmt == 8 else 6)
        kw = dict(fmt=fmt, mipmaps=min_filter > 1, wrap_s=R.randrange(3), wrap_t=R.randrange(3))
        kw.update(min_filter=min_filter, mag_filter=R.randrange(2))
        a, b = draw_on_both(R, 1, ((w, h, texels), kw))
        for p, q in zip(sum(a, []), sum(b, [])):
            far += max(abs(x - y) for x, y in zip(p, q)) > 3
            n += 1
    assert far < 0.004 * n, (far, n)
