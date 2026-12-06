"""Shared scaffolding for tests: a tiny scene builder on top of the model."""

import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))

from pinedra import Gpu, Memory, CommandWriter          # noqa: E402
from pinedra import state as S                          # noqa: E402
from pinedra.host import pack_vertex                    # noqa: E402

FB_BASE = 0x100000
VB_BASE = 0x010000
TEX_BASE = 0x040000
FENCE_ADDR = 0x001000


class Scene:
    def __init__(self, width, height, msaa=True, mem_size=4 << 20):
        self.mem = Memory(mem_size)
        self.gpu = Gpu(self.mem)
        self.cw = CommandWriter()
        self.width, self.height = width, height
        self.vb_ptr = VB_BASE
        self.tex_ptr = TEX_BASE
        self.cw.set_fb(FB_BASE, width, height, ((width * 4 + 63) // 64) * 64)
        self.cw.set_reg(S.SCISSOR_MAX, (height << 16) | width)
        self.cw.set_reg(S.FB_CONFIG, 1 if msaa else 0)

    def set_reg(self, idx, val):
        self.cw.set_reg(idx, val)

    def vertices(self, verts):
        """verts: list of pack_vertex() byte strings.  Returns the base address."""
        base = self.vb_ptr
        blob = b"".join(verts)
        self.mem.write(base, blob)
        self.vb_ptr = (base + len(blob) + 63) & ~63
        return base

    def triangles(self, verts, flags=0, fmt=0):
        base = self.vertices(verts)
        self.cw.draw(base, len(verts), fmt=fmt, flags=flags)

    def clear(self, color=0xFF000000, depth=0xFFFFFF, stencil=0, mask=(True, True, True)):
        """color is given as a framebuffer word 0xAARRGGBB (what read_framebuffer returns);
        the CLEAR_COLOR register takes the vertex-color layout (r in the low byte)."""
        a, r, g, b = color >> 24, (color >> 16) & 255, (color >> 8) & 255, color & 255
        self.cw.set_reg(S.CLEAR_COLOR, S.rgba_pack(r, g, b, a))
        self.cw.set_reg(S.CLEAR_DEPTH, depth)
        self.cw.set_reg(S.CLEAR_STENCIL, stencil)
        self.cw.clear(*mask)

    def run(self, discard=False, fences=((FENCE_ADDR, 0xC0FFEE),)):
        """discard: FRAME_END with DISCARD, the touched tiles start with color 0 (SPEC §4.3).
        fences: (address, value) of the FENCE packets after FRAME_END."""
        self.cw.frame_end(discard=discard)
        for addr, value in fences:
            self.cw.fence(addr, value)
        self.gpu.execute(self.cw.words)
        self.cw = CommandWriter()
        for addr, value in fences:
            assert self.mem.read32(addr) == value
        return self.gpu.read_framebuffer()


def rgb(word):
    return ((word >> 16) & 0xFF, (word >> 8) & 0xFF, word & 0xFF)


def tri(p0, p1, p2, color=(255, 255, 255, 255), z=0.5, rhw=1.0):
    return [pack_vertex(p0[0], p0[1], z, rhw, color),
            pack_vertex(p1[0], p1[1], z, rhw, color),
            pack_vertex(p2[0], p2[1], z, rhw, color)]
