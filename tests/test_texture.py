"""Texture unit (SPEC §8, §9.8): layout, decode, wrap, filtering, LOD."""

from dataclasses import replace

from helpers import Scene, rgb, TEX_BASE
from pinedra import Memory
from pinedra import state as S
from pinedra.commands import DRAW_TEX0
from pinedra.host import pack_vertex, upload_texture
from pinedra.texture import (wrap, texel_address, level_bytes, level_base, fetch, sample,
                             lod_lambda, lerp8_bin)
from pinedra.state import TextureDescriptor, FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444, FMT_L8, FMT_A8, FMT_LA88, FMT_P8


def test_wrap_modes():
    assert [wrap(i, 4, 0) for i in range(-5, 9)] == [3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0]
    assert [wrap(i, 4, 1) for i in range(-5, 9)] == [0, 0, 0, 0, 0, 0, 1, 2, 3, 3, 3, 3, 3, 3]
    assert [wrap(i, 4, 2) for i in range(-5, 9)] == [3, 3, 2, 1, 0, 0, 1, 2, 3, 3, 2, 1, 0, 0]


def test_block_layout_addresses():
    # 32 bpp: 4x4 texels per 64-byte block; an 8x8 level has 2x2 blocks
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 0, 0) == 0
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 3, 0) == 12
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 4, 0) == 64
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 0, 1) == 16
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 0, 4) == 128
    assert texel_address(FMT_RGBA8888, 8, 8, 0, 7, 7) == 192 + 60
    # 16 bpp: 8x4 per block ; 8bpp: 8x8
    assert texel_address(FMT_RGB565, 16, 8, 0, 8, 0) == 64
    assert texel_address(FMT_RGB565, 16, 8, 0, 1, 1) == 18
    assert texel_address(FMT_L8, 16, 16, 0, 8, 8) == 64 * 3
    # tiny levels occupy one block
    assert level_bytes(FMT_RGBA8888, 1, 1) == 64
    assert level_bytes(FMT_RGBA8888, 64, 2) == 16 * 64


def test_row_layout_addresses():
    # RGBA8888 in rows (a framebuffer): a block is 16 texels of one row
    R = S.FMT_RGBA8888_ROWS
    assert texel_address(R, 64, 8, 0, 0, 0) == 0
    assert texel_address(R, 64, 8, 0, 15, 0) == 60
    assert texel_address(R, 64, 8, 0, 16, 0) == 64
    assert texel_address(R, 64, 8, 0, 0, 1) == 256            # the next row: 64 texels on
    assert texel_address(R, 64, 8, 0, 5, 3) == 3 * 256 + 20   # v * W * 4 + u * 4
    assert texel_address(R, 8, 8, 0, 3, 2) == 2 * 64 + 12     # narrower than a block: a block a row
    assert level_bytes(R, 64, 8) == 64 * 8 * 4
    assert level_bytes(R, 640 // 640 * 1024, 480) == 1024 * 480 * 4


def test_rows_sample_as_blocks():
    # the same texels stored both ways give the same samples, nearest and bilinear, every wrap mode
    import random
    rnd = random.Random(5)
    for lw, lh in ((6, 5), (4, 3), (2, 2), (10, 1)):
        w, h = 1 << lw, 1 << lh
        mem = Memory(1 << 22)
        texels = [tuple(rnd.randrange(256) for _ in range(4)) for _ in range(w * h)]
        base_b, base_r = 0x1000, 0x100000
        for v in range(h):
            for u in range(w):
                r, g, b, a = texels[v * w + u]
                word = r | g << 8 | b << 16 | a << 24
                mem.write32(texel_address(FMT_RGBA8888, w, h, base_b, u, v), word)
                mem.write32(base_r + (v * max(w, 16) + u) * 4, b | g << 8 | r << 16 | a << 24)   # a framebuffer's rows, 0xAARRGGBB
        for wrap_mode in (0, 1, 2):
            for filt in (0, 1):
                kw = dict(log2w=lw, log2h=lh, levels=1, wrap_s=wrap_mode, wrap_t=wrap_mode, min_filter=filt,
                          mag_filter=filt, palette=0, lod_bias=0, base_class=0)
                db = TextureDescriptor(base=base_b, fmt=FMT_RGBA8888, **kw)
                dr = TextureDescriptor(base=base_r, fmt=S.FMT_RGBA8888_ROWS, **kw)
                assert TextureDescriptor.from_words(dr.to_words()).fmt == S.FMT_RGBA8888_ROWS
                for _ in range(200):
                    u = rnd.randrange(-2 * w * 65536, 3 * w * 65536)
                    v = rnd.randrange(-2 * h * 65536, 3 * h * 65536)
                    assert sample(mem, db, u, v, 0) == sample(mem, dr, u, v, 0), (lw, lh, wrap_mode, filt, u, v)


def test_level_offsets():
    desc = TextureDescriptor(base=0x1000, log2w=3, log2h=3, levels=4, fmt=FMT_RGBA8888,
                             wrap_s=0, wrap_t=0, min_filter=0, mag_filter=0, palette=0, lod_bias=0, base_class=0)
    assert level_base(desc, 0) == 0x1000
    assert level_base(desc, 1) == 0x1000 + 256         # 8x8x4 = 256
    assert level_base(desc, 2) == 0x1000 + 256 + 64    # 4x4 = one block
    assert level_base(desc, 3) == 0x1000 + 256 + 128   # 2x2 padded to one block


def _upload_checker(mem, fmt, size=8, **kw):
    tex = [((255, 255, 255, 255) if (x + y) % 2 == 0 else (0, 0, 0, 0)) for y in range(size) for x in range(size)]
    if fmt == FMT_P8:
        pal = [(0, 0, 0, 0), (255, 255, 255, 255)] + [(0, 0, 0, 0)] * 254
        idx = [(1, 0, 0, 0) if (x + y) % 2 == 0 else (0, 0, 0, 0) for y in range(size) for x in range(size)]
        return upload_texture(mem, TEX_BASE, size, size, idx, fmt=fmt, palette=pal, palette_addr=TEX_BASE + 0x8000, **kw)[0]
    return upload_texture(mem, TEX_BASE, size, size, tex, fmt=fmt, **kw)[0]


def test_formats_roundtrip_nearest():
    for fmt, white in ((FMT_RGBA8888, (255, 255, 255, 255)), (FMT_RGB565, (255, 255, 255, 255)),
                       (FMT_RGBA5551, (255, 255, 255, 255)), (FMT_RGBA4444, (255, 255, 255, 255)),
                       (FMT_L8, (255, 255, 255, 255)), (FMT_A8, (0, 0, 0, 255)),
                       (FMT_LA88, (255, 255, 255, 255)), (FMT_P8, (255, 255, 255, 255))):
        mem = Memory(1 << 20)
        desc = _upload_checker(mem, fmt, mipmaps=False, min_filter=0, mag_filter=0)
        assert fetch(mem, desc, 0, 0, 0) == white, fmt
        black = (0, 0, 0, 0) if fmt not in (FMT_RGB565, FMT_L8) else (0, 0, 0, 255)
        assert fetch(mem, desc, 0, 1, 0) == black, fmt


def test_expansion_values():
    mem = Memory(1 << 16)
    tex = [(8, 4, 248, 17)]
    desc = upload_texture(mem, 0, 1, 1, tex, fmt=FMT_RGB565, mipmaps=False)[0]
    assert fetch(mem, desc, 0, 0, 0) == (8, 4, 255, 255)          # 5->8: 1 -> 8 ; 6->8: 1 -> 4 ; 31 -> 255
    desc = upload_texture(mem, 0, 1, 1, [(255, 0, 128, 255)], fmt=FMT_RGBA4444, mipmaps=False)[0]
    assert fetch(mem, desc, 0, 0, 0) == (255, 0, 136, 255)        # 8 * 17 = 136


def test_bilinear_at_texel_centers_is_exact_and_midpoints_average():
    mem = Memory(1 << 20)
    tex = [(x * 32, y * 32, 0, 255) for y in range(8) for x in range(8)]
    desc = upload_texture(mem, TEX_BASE, 8, 8, tex, mipmaps=False, min_filter=1, mag_filter=1)[0]
    # texel (3, 5) center at u = 3.5, v = 5.5 (S.16)
    u, v = int(3.5 * 65536), int(5.5 * 65536)
    assert sample(mem, desc, u, v, 0) == (96, 160, 0, 255)
    # halfway between texel 3 and 4 in u: weight 128 -> average
    u = int(4.0 * 65536)
    assert sample(mem, desc, u, v, 0) == (96 + ((32 * 128 + 128) >> 8), 160, 0, 255)
    assert lerp8_bin(96, 128, 128) == 112


def test_three_point_filter():
    # One hot corner per channel. The diagonal is a mixture of T10 and
    # T01 only. Lower three fraction bits do not affect the answer.
    mem = Memory(1 << 20)
    tex = [(255, 0, 0, 0), (0, 255, 0, 0), (0, 0, 255, 0), (0, 0, 0, 255)]
    old = upload_texture(mem, TEX_BASE, 2, 2, tex, min_filter=S.MIN_LML)[0]
    desc = replace(old, three_point=True)
    words = desc.to_words()
    assert words[1] ^ old.to_words()[1] == 1 << 27
    assert TextureDescriptor.from_words(words) == desc
    assert not TextureDescriptor.from_words(old.to_words()).three_point

    def at(u, v, d=desc, lam=0):
        return sample(mem, d, 0x8000 + (u << 8), 0x8000 + (v << 8), lam)

    assert at(0, 0) == tex[0]
    assert at(7, 7) == tex[0]
    assert at(64, 64) == (128, 64, 64, 0)
    assert at(128, 128) == (0, 128, 128, 0)
    assert at(135, 135) == at(128, 128)
    assert at(192, 192) == (0, 64, 64, 128)
    assert at(128, 128, old) == (64, 64, 64, 64)
    assert at(128, 128, replace(desc, mag_filter=0)) == tex[3]
    assert at(128, 128, replace(desc, min_filter=S.MIN_NEAREST), 1) == tex[3]
    # Halfway between the triangular level-0 midpoint and a 1x1 mip.
    assert at(128, 128, desc, 128) == (32, 96, 96, 32)


def test_lod_lambda_and_mip_selection():
    desc = TextureDescriptor(base=0, log2w=6, log2h=6, levels=7, fmt=0, wrap_s=0, wrap_t=0,
                             min_filter=5, mag_filter=1, palette=0, lod_bias=0, base_class=0)
    one = 1 << 16
    # one texel per pixel -> lambda 0
    assert lod_lambda(desc, [(0, 0), (one, 0), (0, one), (one, one)]) == 0
    # two texels per pixel -> lambda 1.0 ; four -> 2.0 ; half -> -1.0
    assert lod_lambda(desc, [(0, 0), (2 * one, 0), (0, 2 * one), (0, 0)]) == 256
    assert lod_lambda(desc, [(0, 0), (4 * one, 0), (0, 4 * one), (0, 0)]) == 512
    assert lod_lambda(desc, [(0, 0), (one // 2, 0), (0, one // 2), (0, 0)]) == -256
    # 1.5 texels/pixel -> log2(1.5) = 0.585 ; linear approx gives frac 0.5 -> 128
    assert lod_lambda(desc, [(0, 0), (3 * one // 2, 0), (0, 3 * one // 2), (0, 0)]) == 128
    # anisotropic: rho = max + min/2 ; (2, 1) -> 2.5 -> log2 = 1.32 -> int 1, frac of 1.25 -> 0.25 -> 64
    assert lod_lambda(desc, [(0, 0), (2 * one, one), (0, 0), (0, 0)]) == 256 + 64
    # bias
    biased = TextureDescriptor(**{**desc.__dict__, "lod_bias": -256})
    assert lod_lambda(biased, [(0, 0), (2 * one, 0), (0, 2 * one), (0, 0)]) == 0


def test_mipmap_levels_are_selected_by_lambda():
    mem = Memory(1 << 20)
    # level 0 white, generated mips grey? use explicit colors by nearest filter and known box averages:
    # level 0 = checker of 255/0 -> level 1 is exactly 128 average everywhere
    tex = [((255, 255, 255, 255) if (x + y) % 2 == 0 else (0, 0, 0, 0)) for y in range(8) for x in range(8)]
    desc = upload_texture(mem, TEX_BASE, 8, 8, tex, mipmaps=True, min_filter=2, mag_filter=0)[0]
    assert desc.levels == 4
    u = v = int(0.5 * 65536)
    assert sample(mem, desc, u, v, 0) == (255, 255, 255, 255)          # lambda 0 -> mag -> level 0 nearest
    assert sample(mem, desc, u, v, 256) == (128, 128, 128, 128)        # lambda 1 -> level 1
    assert sample(mem, desc, u, v, 100 * 256) == (128, 128, 128, 128)  # clamps to the last level (also 128)
    # trilinear between level 0 (255) and level 1 (128) at lambda 0.5 -> 255 + ((128-255)*128+128>>8)
    desc = TextureDescriptor(**{**desc.__dict__, "min_filter": 5})
    assert sample(mem, desc, int(0.5 * 65536), int(0.5 * 65536), 128)[0] == 255 + (((128 - 255) * 128 + 128) >> 8)


def test_textured_quad_end_to_end_perspective_correct():
    """A trapezoid receding in depth with horizontal texture stripes: with correct perspective
    division the stripe edges land where the exact projective mapping puts them.  (Stripes vary
    only in t: the s mapping of a 3D trapezoid split into two triangles is not shared between
    the triangles, which is a property of the geometry, not of the rasterizer.)"""
    sc = Scene(64, 64, msaa=False)
    sc.clear(0xFF000000)
    mem = sc.mem
    tex = [((255, 255, 255, 255) if (y // 4) % 2 == 0 else (0, 0, 0, 255)) for y in range(32) for x in range(32)]
    desc = upload_texture(mem, TEX_BASE, 32, 32, tex, mipmaps=False, min_filter=0, mag_filter=0)[0]
    sc.cw.bind_texture(0, desc)
    sc.set_reg(S.TEXENV0, 0)   # REPLACE
    # quad spanning the screen: top edge far (w=4, t=0), bottom edge near (w=1, t=1)
    wn, wf = 1.0, 4.0
    v = [pack_vertex(0, 64, 0.5, 1 / wn, (255, 255, 255, 255), 0.0, 1.0),
         pack_vertex(64, 64, 0.5, 1 / wn, (255, 255, 255, 255), 1.0, 1.0),
         pack_vertex(64, 0, 0.5, 1 / wf, (255, 255, 255, 255), 1.0, 0.0),
         pack_vertex(0, 0, 0.5, 1 / wf, (255, 255, 255, 255), 0.0, 0.0)]
    sc.triangles([v[0], v[1], v[2], v[0], v[2], v[3]], flags=DRAW_TEX0)
    rows = sc.run()
    # 1/w and t/w are screen-linear in y: f = (y+0.5)/64 from the far (top) edge
    mism = 0
    for x in (5, 32, 60):
        for y in range(64):
            f = (y + 0.5) / 64
            t = (f / wn) / (1 / wf + f * (1 / wn - 1 / wf))
            expect = 255 if (int(t * 32) // 4) % 2 == 0 else 0
            if rgb(rows[y][x])[0] != expect:
                mism += 1
    assert mism <= 3, mism      # only pixels whose center sits within rounding of a stripe edge may differ
    # and a screen-linear interpolation would be badly wrong: count mismatches against it
    lin = 0
    for y in range(64):
        t_lin = (y + 0.5) / 64
        expect = 255 if (int(t_lin * 32) // 4) % 2 == 0 else 0
        if rgb(rows[y][32])[0] != expect:
            lin += 1
    assert lin > 10, lin


def test_wrap_and_filter_end_to_end_repeat_vs_clamp():
    for mode in (0, 1, 2):
        sc = Scene(16, 4, msaa=False)
        sc.clear(0xFF000000)
        tex = [(255, 0, 0, 255), (0, 255, 0, 255), (0, 0, 255, 255), (255, 255, 255, 255)]
        desc = upload_texture(sc.mem, TEX_BASE, 4, 1, tex, mipmaps=False, min_filter=0, mag_filter=0, wrap_s=mode)[0]
        sc.cw.bind_texture(0, desc)
        # s from -1 to 3 across 16 px -> texel index -4 .. 11
        v = [pack_vertex(0, 0, 0.5, 1.0, (255,) * 4, -1.0, 0.5), pack_vertex(16, 0, 0.5, 1.0, (255,) * 4, 3.0, 0.5),
             pack_vertex(16, 4, 0.5, 1.0, (255,) * 4, 3.0, 0.5), pack_vertex(0, 4, 0.5, 1.0, (255,) * 4, -1.0, 0.5)]
        sc.triangles([v[0], v[1], v[2], v[0], v[2], v[3]], flags=DRAW_TEX0)
        rows = sc.run()
        got = [rgb(rows[2][x]) for x in range(16)]
        idx = [wrap(i, 4, mode) for i in range(-4, 12)]
        expect = [tuple(tex[i][:3]) for i in idx]
        assert got == expect, (mode, got)
