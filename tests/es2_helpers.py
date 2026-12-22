"""A small scene builder on the ES2 profile's model (doc/SPEC_ES2.md). With MODEL=c in the environment the scenes run
on the model in C (model/es2_c) instead of the Python one."""

import os
import sys
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "model"))

from pinedra.es2 import CommandWriter, Gpu, Memory  # noqa: E402
from pinedra.es2 import core  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.host import pack_program, pack_uniforms, pack_vertex, upload_texture  # noqa: E402
from pinedra.es2.texture import face_bytes  # noqa: E402

FB, ZB, VB, PB, TB = 0x100000, 0x180000, 0x10000, 0x200000, 0x280000
# colour = varying 0
COPY = [core.ins(core.END, op=2, a=core.src(0), b=core.src(0))]
# colour = texture 0 at varying 0
TEXTURE = [
    core.ins(core.TEX, op=2, dst=1, a=core.src(0), b=core.src(0)),
    core.ins(core.END, op=2, a=core.src(1), b=core.src(1)),
]


def python_model_only():
    """for a test of the Python model's own functions, which has nothing to check with MODEL=c"""
    if os.environ.get("MODEL") == "c":
        raise unittest.SkipTest("tests the Python model's functions")


def gpu_class():
    """the Python model, or with MODEL=c the C model"""
    if os.environ.get("MODEL") != "c":
        return Gpu
    sys.path.insert(0, os.path.join(ROOT, "model", "es2_c"))
    import cmodel

    return cmodel.Gpu


def align(n, to):
    return (n + to - 1) & -to


class Scene:
    def __init__(self, w, h, mem=8 << 20):
        self.mem = Memory(mem)
        self.gpu = gpu_class()(self.mem)
        self.w, self.h = w, h
        self.next = {"vertices": VB, "programs": PB, "textures": TB}
        self.cw = CommandWriter()
        self.target()

    def target(self, base=FB, w=None, h=None, depth=ZB):
        w, h = w or self.w, h or self.h
        self.cw.set_fb(base, w, h, align(w * 4, 64), depth)
        self.cw.set_reg(S.SCISSOR_MIN, 0)
        self.cw.set_reg(S.SCISSOR_MAX, h << 16 | w)

    def put(self, region, blob, to):
        at = align(self.next[region], to)
        self.mem.write(at, blob)
        self.next[region] = at + len(blob)
        return at

    def shader(self, prog, uniforms=(), flags=0):
        self.cw.set_reg(S.SHADER_PROG, self.put("programs", pack_program(prog), 16))
        self.cw.set_reg(S.SHADER_UNI, self.put("programs", pack_uniforms(uniforms), 16))
        self.cw.set_reg(S.SHADER_SIZE, len(prog) - 1 | len(uniforms) << 10 | flags)

    def texture(self, unit, *args, **kw):
        at = align(self.next["textures"], 64)
        desc, used = upload_texture(self.mem, at, *args, **kw)
        self.next["textures"] = at + used
        self.cw.bind_texture(unit, desc)
        return desc

    def draw(self, verts, sizes=(4,), index=None, early=()):
        """verts: (x, y, z, 1/w, a tuple for each varying). sizes: the components of each varying. early: (varying, unit)
        of up to two texels fetched before the program, or (varying, unit, True) if the varying stays"""
        e = sum((64 | 128 * any(s) | u << 3 | v) << 16 + 8 * k for k, (v, u, *s) in enumerate(early))
        self.cw.set_reg(S.VARYING_SIZE, sum(n - 1 << 2 * k for k, n in enumerate(sizes)) | e)
        at = self.put("vertices", b"".join(pack_vertex(*v) for v in verts), 64)
        ibase = self.put("vertices", b"".join(i.to_bytes(2, "little") for i in index), 4) if index else 0
        self.cw.draw(at, len(index or verts), len(sizes), ibase)

    def rect(self, x0, y0, x1, y1, *corners, z=0.5, rhw=1.0, sizes=(4,)):
        """corners: for each varying a function of (0 or 1, 0 or 1)"""
        v = [
            (x1 if i else x0, y1 if j else y0, z, rhw, *(c(i, j) for c in corners))
            for i, j in ((0, 0), (0, 1), (1, 1), (1, 0))
        ]
        self.draw(v, sizes, [0, 1, 2, 0, 2, 3])

    def clear(self, rgba=(0, 0, 0, 0), depth=0xFFFFFF, stencil=0):
        self.cw.set_reg(S.CLEAR_COLOR, S.rgba_pack(*rgba))
        self.cw.set_reg(S.CLEAR_DEPTH, depth)
        self.cw.set_reg(S.CLEAR_STENCIL, stencil)
        self.cw.clear()

    def end(self, flags=0):
        self.cw.frame_end(flags)
        self.gpu.execute(self.cw.words)
        self.cw = CommandWriter()

    def pixels(self):
        return rgba_rows(self.gpu)


def random_texture(r, at, room, top):
    """A descriptor of any kind, of at most `room` bytes from `at` on and 2^top texels a side. Returns it and its bytes"""
    cube, rows = r.random() < 0.25, r.random() < 0.1
    w, h = r.randrange(top + 1), r.randrange(top + 1)
    if cube:
        w = h = min(w, 9)
    d = dict(fmt=8 if rows and not cube else r.randrange(7), mag_filter=r.randrange(2))
    d.update(lod_bias=r.choice([0, 0, r.randrange(-600, 600), r.randrange(-32768, 32768)]))
    if not cube and r.random() < 0.25:
        s = [r.randrange(1, (1 << top) + 1) for _ in range(2)]
        d.update(width=s[0], height=s[1], min_filter=r.randrange(2), wrap_s=1, wrap_t=1)
        if not (s[0] & s[0] - 1 or s[1] & s[1] - 1):
            d.update(wrap_s=r.randrange(3), wrap_t=r.randrange(3))
    else:
        full = max(w, h) + 1
        d.update(width=1 << w, height=1 << h, levels=full if r.random() < 0.8 else r.randrange(1, full + 1))
        d.update(min_filter=r.randrange(6), wrap_s=r.randrange(3), wrap_t=r.randrange(3), cube=cube)
    size = face_bytes(S.TextureDescriptor(base=at, **d)) * (6 if cube else 1)
    if size > room:
        return random_texture(r, at, room, top - 1)
    return S.TextureDescriptor(base=at, **d), size


def rgba_rows(gpu):
    return [[(p >> 16 & 255, p >> 8 & 255, p & 255, p >> 24) for p in row] for row in gpu.read_framebuffer()]
