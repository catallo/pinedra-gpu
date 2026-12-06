"""A frame rendered into a surface, bound as a texture by a later frame (SPEC §8.2 rows, §4.3
OFFSCREEN, D25): the render target of GL's framebuffer objects and SDL2's SDL_SetRenderTarget."""

from helpers import Scene, tri, FB_BASE, FENCE_ADDR
from pinedra import CommandWriter
from pinedra import state as S
from pinedra.commands import DRAW_TEX0
from pinedra.host import pack_vertex, upload_texture
from pinedra.state import TextureDescriptor

SURF = 0x200000         # the target's surface: 64 texels a row (256 bytes), 32 rows
TW, TH = 64, 32


def _quad(x0, y0, x1, y1, uv=((0, 0), (1, 0), (1, 1), (0, 1))):
    c = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
    v = [pack_vertex(c[k][0], c[k][1], 0.5, 1.0, (255, 255, 255, 255), float(uv[k][0]), float(uv[k][1])) for k in range(4)]
    return [v[0], v[1], v[2], v[0], v[2], v[3]]


def _target_frame(sc):
    """Into the surface: a dark red ground, a green and a half-transparent blue triangle."""
    sc.cw.set_fb(SURF, TW, TH, TW * 4)
    sc.cw.set_reg(S.SCISSOR_MAX, (TH << 16) | TW)
    sc.clear(0xFF400000)
    sc.triangles(tri((2, 2), (60, 6), (20, 30), color=(0, 255, 0, 255)))
    sc.triangles(tri((40, 1), (63, 31), (30, 20), color=(0, 0, 255, 128)))
    sc.cw.frame_end(discard=True, offscreen=True)


def _window(sc, desc, filt):
    sc.cw.set_fb(FB_BASE, sc.width, sc.height, ((sc.width * 4 + 63) // 64) * 64)
    sc.cw.set_reg(S.SCISSOR_MAX, (sc.height << 16) | sc.width)
    sc.clear(0xFF101010)
    sc.set_reg(S.TEXENV0, 0)                                # REPLACE
    sc.cw.bind_texture(0, desc)
    # 1:1, then stretched over a rectangle that is not a multiple of the target
    sc.triangles(_quad(8, 8, 8 + TW, 8 + TH), flags=DRAW_TEX0)
    sc.triangles(_quad(80, 10, 80 + 150, 10 + 90), flags=DRAW_TEX0)
    return sc.run()


def _desc(base, fmt, filt):
    return TextureDescriptor(base=base, log2w=6, log2h=5, levels=1, fmt=fmt, wrap_s=1, wrap_t=1,
                             min_filter=filt, mag_filter=filt, palette=0, lod_bias=0, base_class=0)


def test_surface_as_texture_matches_an_uploaded_copy():
    for filt in (0, 1):
        # the target rendered by the GPU, then bound as it lies in memory
        sc = Scene(256, 128, msaa=False)
        _target_frame(sc)
        got = _window(sc, _desc(SURF, S.FMT_RGBA8888_ROWS, filt), filt)
        assert sc.gpu.offscreen is False                    # the window's frame is the one shown
        # the reference: the same picture read back and uploaded as an ordinary RGBA8888 texture
        rf = Scene(256, 128, msaa=False)
        _target_frame(rf)
        rf.gpu.execute(rf.cw.words)
        rf.cw = CommandWriter()
        texels = []
        for y in range(TH):
            for x in range(TW):
                w = rf.mem.read32(SURF + (y * TW + x) * 4)   # 0xAARRGGBB
                texels.append(((w >> 16) & 255, (w >> 8) & 255, w & 255, w >> 24))
        assert any(t[1] == 255 for t in texels) and any(t[0] == 0x40 and t[1] == 0 for t in texels)
        desc = upload_texture(rf.mem, 0x300000, TW, TH, texels, mipmaps=False, wrap_s=1, wrap_t=1,
                              min_filter=filt, mag_filter=filt)[0]
        want = _window(rf, desc, filt)
        assert got == want, "filter %d" % filt


def test_offscreen_flag_in_the_packet():
    cw = CommandWriter()
    cw.frame_end(discard=True, offscreen=True)
    cw.frame_end(offscreen=True)
    cw.frame_end()
    assert [(w >> 16) & 0xFF for w in cw.words] == [3, 2, 0]
