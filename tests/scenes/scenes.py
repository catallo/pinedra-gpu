"""Demo scenes for the reference model.  Each returns (name, rows) at 256x192.
`python3 tests/scenes/render.py` renders them to PNG and checks the goldens."""

from dataclasses import replace
import math
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))
sys.path.insert(0, os.path.join(HERE, ".."))

from helpers import Scene, TEX_BASE, FB_BASE, FENCE_ADDR  # noqa: E402
from pinedra import state as S                            # noqa: E402
from pinedra.commands import DRAW_TEX0, DRAW_TEX1         # noqa: E402
from pinedra.host import (pack_vertex, project, perspective, mat_mul, mat_vec,   # noqa: E402
                          rotate_x, rotate_y, translate, upload_texture)
from pinedra.state import FMT_RGB565, FMT_P8, FMT_A8      # noqa: E402
from pinedra.state import TextureDescriptor, FMT_RGBA8888, CLASS_RGBA   # noqa: E402
from pinedra.texture import level_base, texel_address     # noqa: E402

W, H = 256, 192
VP = (0, 0, W, H)


def checker(size, cell, a=(255, 255, 255, 255), b=(40, 40, 40, 255)):
    return [a if ((x // cell) + (y // cell)) % 2 == 0 else b for y in range(size) for x in range(size)]


def vtx(sc_pos, color, uv=None, uv1=None, fog=255):
    x, y, z, rhw = sc_pos
    if uv is None:
        return pack_vertex(x, y, z, rhw, color, fog=fog)
    if uv1 is None:
        return pack_vertex(x, y, z, rhw, color, uv[0], uv[1], fog=fog)
    return pack_vertex(x, y, z, rhw, color, uv[0], uv[1], uv1[0], uv1[1], fog=fog)


def scene_gradients():
    """Overlapping Gouraud triangles with depth, MSAA edges."""
    sc = Scene(W, H, msaa=True)
    sc.clear(0xFF101820)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    verts = []
    for i in range(7):
        a = i * 0.9
        cx, cy = 128 + 40 * math.cos(a * 1.3), 96 + 30 * math.sin(a * 0.7)
        pts = [(cx + 70 * math.cos(a + k * 2.1), cy + 70 * math.sin(a + k * 2.1)) for k in range(3)]
        cols = [(255, 60, 60, 255), (60, 255, 90, 255), (80, 120, 255, 255)]
        z = 0.2 + 0.08 * i
        for k in range(3):
            verts.append(pack_vertex(pts[k][0], pts[k][1], z, 1.0, cols[(k + i) % 3]))
    sc.triangles(verts)
    return sc.run()


def scene_rows_cube():
    """The textured cube with its texture stored in rows, as a framebuffer is (format 8, SPEC §8.2,
    D25): one level, bilinear, repeating twice across each face."""
    return scene_textured_cube(rows=True)


def scene_textured_cube(rows=False):
    """A textured, vertex-lit cube in perspective with trilinear mipmapping."""
    sc = Scene(W, H, msaa=True)
    sc.clear(0xFF202830)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    sc.set_reg(S.CULL, 1)                                  # cull back faces (GL default CCW front)
    sc.set_reg(S.TEXENV0, 1)                               # MODULATE
    if rows:
        desc = upload_texture(sc.mem, TEX_BASE, 64, 64, checker(64, 8, (255, 220, 180, 255), (120, 60, 30, 255)),
                              fmt=S.FMT_RGBA8888_ROWS, mipmaps=False, min_filter=1, mag_filter=1)[0]
    else:
        desc = upload_texture(sc.mem, TEX_BASE, 64, 64, checker(64, 8, (255, 220, 180, 255), (120, 60, 30, 255)),
                              mipmaps=True, min_filter=5, mag_filter=1)[0]
    sc.cw.bind_texture(0, desc)
    proj = perspective(50, W / H, 1.0, 20.0)
    mv = mat_mul(translate(0, 0, -4.2), mat_mul(rotate_x(28), rotate_y(37)))
    m = mat_mul(proj, mv)
    faces = [  # (normal, 4 corners CCW seen from outside)
        ((0, 0, 1), [(-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1)]),
        ((0, 0, -1), [(1, -1, -1), (-1, -1, -1), (-1, 1, -1), (1, 1, -1)]),
        ((1, 0, 0), [(1, -1, 1), (1, -1, -1), (1, 1, -1), (1, 1, 1)]),
        ((-1, 0, 0), [(-1, -1, -1), (-1, -1, 1), (-1, 1, 1), (-1, 1, -1)]),
        ((0, 1, 0), [(-1, 1, 1), (1, 1, 1), (1, 1, -1), (-1, 1, -1)]),
        ((0, -1, 0), [(-1, -1, -1), (1, -1, -1), (1, -1, 1), (-1, -1, 1)]),
    ]
    light = (0.4, 0.7, 0.6)
    ln = math.sqrt(sum(c * c for c in light))
    light = tuple(c / ln for c in light)
    verts = []
    for n, corners in faces:
        nr = mat_vec(mv, (n[0], n[1], n[2], 0))
        nl = max(0.0, nr[0] * light[0] + nr[1] * light[1] + nr[2] * light[2])
        shade = int(60 + 195 * nl)
        col = (shade, shade, shade, 255)
        uvs = [(0, 0), (2, 0), (2, 2), (0, 2)]
        pv = []
        for c, uv in zip(corners, uvs):
            clip = mat_vec(m, (c[0], c[1], c[2], 1.0))
            pv.append(vtx(project(clip, VP, H), col, uv))
        verts += [pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]]
    sc.triangles(verts, flags=DRAW_TEX0)
    return sc.run()


def scene_floor_fog():
    """A long textured floor receding to the horizon: perspective, mip levels, fog."""
    sc = Scene(W, H, msaa=True)
    sc.clear(0xFF8090A0)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    sc.set_reg(S.TEXENV0, 1)
    sc.set_reg(S.FOG, 1)
    sc.set_reg(S.FOG_COLOR, S.rgba_pack(0x80, 0x90, 0xA0, 255))
    desc = upload_texture(sc.mem, TEX_BASE, 128, 128, checker(128, 16, (230, 230, 230, 255), (60, 70, 90, 255)),
                          fmt=FMT_RGB565, mipmaps=True, min_filter=5, mag_filter=1)[0]
    sc.cw.bind_texture(0, desc)
    proj = perspective(60, W / H, 0.5, 60.0)
    mv = translate(0, -1.2, 0)
    m = mat_mul(proj, mv)
    verts = []
    # floor as strips of quads along z so that fog per vertex is smooth
    for zi in range(0, 40, 2):
        z0, z1 = -0.6 - zi, -0.6 - zi - 2
        for xi in range(-6, 6, 2):
            x0, x1 = xi, xi + 2
            quad = [(x0, 0, z0), (x1, 0, z0), (x1, 0, z1), (x0, 0, z1)]
            uvs = [(x0 / 2, z0 / 2), (x1 / 2, z0 / 2), (x1 / 2, z1 / 2), (x0 / 2, z1 / 2)]
            pv = []
            for c, uv in zip(quad, uvs):
                clip = mat_vec(m, (c[0], c[1], c[2], 1.0))
                dist = -c[2]
                f = max(0.0, min(1.0, (45.0 - dist) / 40.0))       # GL_LINEAR fog start 5 end 45
                pv.append(vtx(project(clip, VP, H), (255, 255, 255, 255), uv, fog=int(round(f * 255))))
            verts += [pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]]
    sc.triangles(verts, flags=DRAW_TEX0)
    return sc.run()


def scene_three_point():
    """Both texture stages, opposite filter choices, a mode change within
    a tile and trilinear passes on stage 0. The first two bands magnify."""
    sc = Scene(W, H, msaa=False)
    sc.clear(0xFF181818)
    sc.set_reg(S.TEXENV0, 0)
    sc.set_reg(S.TEXENV1, 1)
    a = upload_texture(sc.mem, TEX_BASE, 32, 32, checker(32, 3), min_filter=5)[0]
    b = upload_texture(sc.mem, TEX_BASE + 0x10000, 16, 16, checker(16, 1), min_filter=1)[0]
    for i in range(8):
        sc.cw.bind_texture(0, replace(a, three_point=bool(i & 1)))
        sc.cw.bind_texture(1, replace(b, three_point=not (i & 1)))
        x = 7 + i * 29
        scale = 0.75 if i < 2 else 1.25
        pv = [vtx((x + 29 * s, 8 + 176 * t, 0.5, 1.0), (255, 255, 255, 255),
                  (scale * s, 3.5 * t), (s, 2.5 * t)) for s, t in [(0, 0), (1, 0), (1, 1), (0, 1)]]
        sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]], flags=DRAW_TEX0 | DRAW_TEX1, fmt=1)
    return sc.run()


def scene_blend_alpha_multitex():
    """Lightmap x base multitexture wall, alpha-tested grate (A8 texture) and
    alpha-blended glass in front; the GL ES 1.1 fixed-function toolbox in one frame."""
    sc = Scene(W, H, msaa=True)
    sc.clear(0xFF181818)
    sc.set_reg(S.DEPTH, 1 | (3 << 1) | (1 << 4))
    base = upload_texture(sc.mem, TEX_BASE, 64, 64,
                          [((200, 160, 120, 255) if (x // 8 + y // 8) % 2 else (150, 110, 80, 255)) for y in range(64) for x in range(64)],
                          mipmaps=True, min_filter=5, mag_filter=1)[0]
    lm = [(0, 0, 0, 255)] * 16
    for y in range(4):
        for x in range(4):
            d = math.hypot(x - 1.2, y - 1.6)
            v = int(max(30, 255 - 90 * d))
            lm[y * 4 + x] = (v, v, int(v * 0.85), 255)
    lmdesc = upload_texture(sc.mem, TEX_BASE + 0x10000, 4, 4, lm, mipmaps=False, min_filter=1, mag_filter=1,
                            wrap_s=1, wrap_t=1)[0]
    sc.cw.bind_texture(0, base)
    sc.cw.bind_texture(1, lmdesc)
    sc.set_reg(S.TEXENV0, 0)         # REPLACE base
    sc.set_reg(S.TEXENV1, 1)         # MODULATE lightmap
    wall = [(8, 20), (248, 20), (248, 172), (8, 172)]
    uv0 = [(0, 0), (4, 0), (4, 2.5), (0, 2.5)]
    uv1 = [(0, 0), (1, 0), (1, 1), (0, 1)]
    pv = [vtx((p[0], p[1], 0.9, 1.0), (255, 255, 255, 255), a, b) for p, a, b in zip(wall, uv0, uv1)]
    sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]], flags=DRAW_TEX0 | DRAW_TEX1, fmt=1)
    # grate: A8 texture with alpha test
    grate = upload_texture(sc.mem, TEX_BASE + 0x20000, 32, 32,
                           [(0, 0, 0, 255 if (x % 8 < 3 or y % 8 < 3) else 0) for y in range(32) for x in range(32)],
                           fmt=FMT_A8, mipmaps=False, min_filter=0, mag_filter=0)[0]
    sc.cw.bind_texture(0, grate)
    sc.set_reg(S.TEXENV0, 1)         # MODULATE: alpha from texture, color from vertex
    sc.set_reg(S.ALPHA_TEST, 1 | (4 << 1) | (128 << 8))
    g = [(40, 50), (130, 50), (130, 150), (40, 150)]
    guv = [(0, 0), (3, 0), (3, 3), (0, 3)]
    pv = [vtx((p[0], p[1], 0.5, 1.0), (90, 90, 100, 255), a) for p, a in zip(g, guv)]
    sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]], flags=DRAW_TEX0)
    sc.set_reg(S.ALPHA_TEST, 0)
    # glass: alpha blend
    sc.set_reg(S.BLEND, 1 | (6 << 1) | (7 << 5))
    gl = [(110, 30), (230, 60), (210, 160), (100, 140)]
    pv = [vtx((p[0], p[1], 0.3, 1.0), (80, 160, 255, 110)) for p in gl]
    sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]])
    return sc.run()


def scene_blend_alpha_own():
    """The alpha channel with blend factors and an equation of its own (BLEND_ALPHA, D58): eight bands,
    each drawn as two translucent quads that overlap, with one color blend and eight settings for alpha
    (changes of state within a tile); then the alpha stored is made visible in the lower half by a white
    rectangle blended with it."""
    sc = Scene(W, H, msaa=True)
    sc.clear(0x00101820)
    sc.set_reg(S.BLEND, 1 | (6 << 1) | (7 << 5))             # SRC_ALPHA, ONE_MINUS_SRC_ALPHA
    own = [0,                                                # none: the color's factors
           1 | (1 << 1) | (7 << 5),                          # ONE, ONE_MINUS_SRC_ALPHA
           1 | (1 << 1) | (1 << 5),                          # ONE, ONE
           1 | (0 << 1) | (1 << 5),                          # ZERO, ONE: the alpha stored stays
           1 | (1 << 1) | (0 << 5),                          # ONE, ZERO: the source's
           1 | (1 << 1) | (1 << 5) | (2 << 9),               # ONE, ONE, destination less source
           1 | (10 << 1) | (9 << 5),                         # SRC_ALPHA_SATURATE (1 for alpha), ONE_MINUS_DST_ALPHA
           (1 << 1) | (1 << 5) | (2 << 9)]                   # bit 0 clear: the color's, whatever stands above
    for i, a in enumerate(own):
        sc.set_reg(S.BLEND_ALPHA, a)
        x = 7 + i * 30
        r, g, b = [(255, 90, 60), (60, 220, 110), (90, 130, 255)][i % 3]
        for y0, y1, alpha, lean in ((8, 124, 150, 5), (68, 184, 90, -5)):
            pv = [vtx((px, py, 0.5, 1.0), (r, g, b, alpha))
                  for px, py in [(x + lean, y0), (x + 26 + lean, y0), (x + 26 - lean, y1), (x - lean, y1)]]
            sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]])
    sc.set_reg(S.BLEND_ALPHA, 0)
    sc.set_reg(S.BLEND, 1 | (8 << 1) | (9 << 5))             # DST_ALPHA, ONE_MINUS_DST_ALPHA
    pv = [vtx((px, py, 0.5, 1.0), (255, 255, 255, 255)) for px, py in [(0, 96), (W, 96), (W, H), (0, H)]]
    sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]])
    return sc.run()


def scene_mesh_seams():
    """A dense radial mesh drawn with additive blending of 1/255 per hit.  Every pixel of
    the disc must read exactly 1 (0x010101 x 1); seams or double hits would show as 0 or 2."""
    sc = Scene(W, H, msaa=False)
    sc.clear(0xFF000000)
    sc.set_reg(S.BLEND, 1 | (1 << 1) | (1 << 5))
    verts = []
    cx, cy = 128.3, 96.7
    rings = [0, 15, 33.5, 52, 70.25, 88]
    n = 48
    for r in range(len(rings) - 1):
        r0, r1 = rings[r], rings[r + 1]
        for i in range(n):
            a0, a1 = i * 2 * math.pi / n, (i + 1) * 2 * math.pi / n
            p00 = (cx + r0 * math.cos(a0), cy + r0 * math.sin(a0))
            p01 = (cx + r0 * math.cos(a1), cy + r0 * math.sin(a1))
            p10 = (cx + r1 * math.cos(a0), cy + r1 * math.sin(a0))
            p11 = (cx + r1 * math.cos(a1), cy + r1 * math.sin(a1))
            c = (1, 1, 1, 255)
            if r0 == 0:
                verts += [pack_vertex(cx, cy, 0.5, 1.0, c), pack_vertex(*p10, 0.5, 1.0, c), pack_vertex(*p11, 0.5, 1.0, c)]
            else:
                verts += [pack_vertex(*p00, 0.5, 1.0, c), pack_vertex(*p10, 0.5, 1.0, c), pack_vertex(*p11, 0.5, 1.0, c),
                          pack_vertex(*p00, 0.5, 1.0, c), pack_vertex(*p11, 0.5, 1.0, c), pack_vertex(*p01, 0.5, 1.0, c)]
    sc.triangles(verts)
    rows = sc.run()
    # amplify for the PNG (values are 0/1/2) but return the raw rows for hashing
    return rows


def previous_picture(sc):
    """Fill the framebuffer as an earlier frame might have left it."""
    stride = ((W * 4 + 63) // 64) * 64
    prev = bytearray()
    for y in range(H):
        for x in range(W):
            prev += struct.pack("<I", 0xFF000000 | ((x * 3) & 255) << 16 | ((y * 4) & 255) << 8 | ((x ^ y) & 255))
        prev += bytes(stride - 4 * W)
    sc.mem.write(FB_BASE, bytes(prev))


def scene_partial_clears():
    """A previous picture in the framebuffer, then a scissored clear that covers
    some tiles whole and others only in part, a clear with blue masked off, and
    triangles over tiles that have no clear at all: tiles that must load the
    framebuffer next to tiles that skip the load (SPEC §4.3)."""
    sc = Scene(W, H, msaa=True)
    previous_picture(sc)
    sc.set_reg(S.SCISSOR_MIN, (20 << 16) | 40)
    sc.set_reg(S.SCISSOR_MAX, (140 << 16) | 170)
    sc.clear(0xFF2040A0)
    sc.set_reg(S.SCISSOR_MIN, (100 << 16) | 120)
    sc.set_reg(S.SCISSOR_MAX, (180 << 16) | 250)
    sc.set_reg(S.COLOR_MASK, 0b1011)                       # blue keeps its value
    sc.clear(0xFFE0E0E0, mask=(True, False, False))
    sc.set_reg(S.COLOR_MASK, 0xF)
    sc.set_reg(S.SCISSOR_MIN, 0)
    sc.set_reg(S.SCISSOR_MAX, (H << 16) | W)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    verts = []
    for (a, b, c), col, z in ((((4, 4), (110, 10), (20, 100)), (250, 200, 40, 255), 0.4),
                              (((150, 120), (252, 150), (190, 188)), (40, 220, 120, 255), 0.6),
                              (((60, 60), (200, 40), (130, 170)), (230, 60, 200, 255), 0.5)):
        verts += [pack_vertex(a[0], a[1], z, 1.0, col), pack_vertex(b[0], b[1], z, 1.0, col),
                  pack_vertex(c[0], c[1], z, 1.0, col)]
    sc.triangles(verts)
    return sc.run()


def scene_discard_depth_clear():
    """Quake II's frame start: an earlier picture in the framebuffer, a frame that
    discards it (FRAME_END with DISCARD, SPEC §4.3, D18) and clears only depth,
    scissored to cover some tiles whole and some in part, triangles reaching tiles
    with no clear: touched tiles start from color 0, untouched ones keep the picture."""
    sc = Scene(W, H, msaa=True)
    previous_picture(sc)
    sc.set_reg(S.SCISSOR_MAX, (150 << 16) | 200)
    sc.clear(mask=(False, True, False))
    sc.set_reg(S.SCISSOR_MAX, (H << 16) | W)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    verts = []
    for (a, b, c), col, z in ((((10, 10), (180, 20), (40, 140)), (250, 200, 40, 255), 0.5),
                              (((150, 100), (250, 110), (200, 175)), (40, 220, 120, 255), 0.4),
                              (((60, 90), (170, 60), (120, 145)), (230, 60, 200, 255), 0.6)):
        verts += [pack_vertex(a[0], a[1], z, 1.0, col), pack_vertex(b[0], b[1], z, 1.0, col),
                  pack_vertex(c[0], c[1], z, 1.0, col)]
    sc.triangles(verts)
    return sc.run(discard=True)


def scene_clear_sequence():
    """Descent's frame start: a color clear, then a depth clear, both of the whole
    screen as separate packets. Then more clears, some that every tile takes whole
    before its first pixel and some that cover tiles only in part or come after
    their triangles: a whole-screen color clear with green masked off, a scissored
    stencil clear under a write mask, stencil-tested triangles that show where it
    landed, and last a scissored color clear over drawn and untouched tiles."""
    sc = Scene(W, H, msaa=True)
    previous_picture(sc)
    sc.clear(0xFF183048, mask=(True, False, False))
    sc.clear(depth=0xC00000, mask=(False, True, False))
    sc.set_reg(S.COLOR_MASK, 0b1101)                       # green keeps its value
    sc.clear(0xFF905070, mask=(True, False, False))
    sc.set_reg(S.COLOR_MASK, 0xF)
    sc.set_reg(S.STENCIL_FUNC, 0x3CFF0000)                 # write mask 0x3C, test off
    sc.set_reg(S.SCISSOR_MIN, (40 << 16) | 48)
    sc.set_reg(S.SCISSOR_MAX, (150 << 16) | 200)
    sc.clear(stencil=0xFF, mask=(False, False, True))
    sc.set_reg(S.SCISSOR_MIN, 0)
    sc.set_reg(S.SCISSOR_MAX, (H << 16) | W)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    sc.set_reg(S.STENCIL_FUNC, 0xFFFF3C05)                 # EQUAL 0x3C
    sc.triangles([pack_vertex(4, 6, 0.5, 1.0, (240, 200, 60, 255)), pack_vertex(250, 20, 0.5, 1.0, (240, 200, 60, 255)),
                  pack_vertex(60, 186, 0.5, 1.0, (60, 120, 240, 255))])
    sc.set_reg(S.STENCIL_FUNC, 0xFFFF0000)
    sc.triangles([pack_vertex(150, 120, 0.6, 1.0, (40, 220, 120, 255)), pack_vertex(230, 130, 0.6, 1.0, (40, 220, 120, 255)),
                  pack_vertex(190, 170, 0.6, 1.0, (40, 220, 120, 255))])
    sc.set_reg(S.SCISSOR_MIN, (96 << 16) | 64)
    sc.set_reg(S.SCISSOR_MAX, (192 << 16) | 224)
    sc.clear(0xFFE0E0E0, mask=(True, False, False))
    sc.set_reg(S.SCISSOR_MIN, 0)
    sc.set_reg(S.SCISSOR_MAX, (H << 16) | W)
    return sc.run(discard=True)


def scene_frame_sequence():
    """Three frames in one session, as a double-buffered game sends them: the GPU
    bins a frame while the one before renders (SPEC §4.3, D19). Frame 1 draws a
    textured, mipmapped quad and two triangles into framebuffer 0. Frame 2 switches
    to framebuffer 1 without multisampling, binds another texture, turns fog on and
    draws. Frame 3 returns to framebuffer 0 with multisampling, clears only depth and
    blends over frame 1's picture, which its tiles load. Every frame has its own
    fence, the last one two. The picture is framebuffer 0 above framebuffer 1."""
    fb1 = FB_BASE + 0x40000
    stride = ((W * 4 + 63) // 64) * 64
    sc = Scene(W, H, msaa=True)
    tex_a = upload_texture(sc.mem, TEX_BASE, 64, 64, checker(64, 8, (250, 210, 160, 255), (90, 50, 30, 255)),
                           mipmaps=True, min_filter=5, mag_filter=1)[0]
    tex_b = upload_texture(sc.mem, TEX_BASE + 0x10000, 32, 32, checker(32, 4, (60, 200, 240, 255), (20, 40, 90, 255)),
                           fmt=FMT_RGB565, mipmaps=False, min_filter=1, mag_filter=1)[0]
    # frame 1
    sc.clear(0xFF203040)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    sc.set_reg(S.TEXENV0, 1)                               # MODULATE
    sc.cw.bind_texture(0, tex_a)
    q = [((16, 12), (0, 0), 0.7, 1.0), ((240, 24), (6, 0), 0.7, 0.4), ((228, 180), (6, 6), 0.7, 0.4),
         ((28, 172), (0, 6), 0.7, 1.0)]
    pv = [vtx((p[0], p[1], z, w), (255, 255, 255, 255), (uv[0] * w, uv[1] * w)) for p, uv, z, w in q]
    sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]], flags=DRAW_TEX0)
    sc.triangles([pack_vertex(40, 40, 0.5, 1.0, (250, 80, 60, 255)), pack_vertex(150, 70, 0.5, 1.0, (250, 80, 60, 255)),
                  pack_vertex(60, 160, 0.5, 1.0, (60, 80, 250, 255)),
                  pack_vertex(120, 20, 0.6, 1.0, (60, 230, 90, 255)), pack_vertex(250, 100, 0.6, 1.0, (60, 230, 90, 255)),
                  pack_vertex(170, 190, 0.6, 1.0, (60, 230, 90, 255))])
    sc.run(discard=True, fences=((FENCE_ADDR, 0xF0000001),))
    # frame 2: the other framebuffer, no multisampling, another texture, fog
    sc.cw.set_fb(fb1, W, H, stride)
    sc.set_reg(S.FB_CONFIG, 0)
    sc.clear(0xFF402010)
    sc.set_reg(S.DEPTH, 1 | (3 << 1) | (1 << 4))           # LEQUAL
    sc.set_reg(S.TEXENV0, 0)                               # REPLACE
    sc.set_reg(S.FOG, 1)
    sc.set_reg(S.FOG_COLOR, S.rgba_pack(0x40, 0x20, 0x10, 255))
    sc.cw.bind_texture(0, tex_b)
    verts = []
    for i in range(6):
        x0, f = 8 + 40 * i, 255 - 40 * i
        verts += [vtx((x0, 20, 0.5, 1.0), (255, 255, 255, 255), (0, 0), fog=f),
                  vtx((x0 + 60, 30, 0.5, 1.0), (255, 255, 255, 255), (2, 0), fog=f),
                  vtx((x0 + 10, 170, 0.5, 1.0), (255, 255, 255, 255), (0, 3), fog=f)]
    sc.triangles(verts, flags=DRAW_TEX0)
    sc.run(discard=True, fences=((FENCE_ADDR, 0xF0000002),))
    # frame 3: framebuffer 0 again, its picture loaded, blended over
    sc.cw.set_fb(FB_BASE, W, H, stride)
    sc.set_reg(S.FB_CONFIG, 1)
    sc.set_reg(S.FOG, 0)
    sc.clear(depth=0xFFFFFF, mask=(False, True, False))
    sc.set_reg(S.TEXENV0, 1)
    sc.cw.bind_texture(0, tex_a)
    sc.set_reg(S.BLEND, 1 | (6 << 1) | (7 << 5))           # SRC_ALPHA, ONE_MINUS_SRC_ALPHA
    pv = [vtx((p[0], p[1], 0.4, 1.0), (255, 255, 255, 120), (uv[0], uv[1])) for p, uv in
          (((70, 30), (0, 0)), ((220, 90), (3, 0)), ((100, 185), (0, 3)))]
    sc.triangles(pv, flags=DRAW_TEX0)
    sc.run(fences=((FENCE_ADDR, 0xF0000003), (FENCE_ADDR + 8, 0xF0000003)))
    rows = sc.gpu.read_framebuffer()
    for y in range(H):
        rows.append([sc.mem.read32(fb1 + y * stride + 4 * x) for x in range(W)])
    return rows


def scene_large_texture():
    """A 1024 x 1024 RGBA8888 texture with all 11 levels, every level its own colours (a checker
    of 8 x 8 cells in the level's hue), sampled by screen-aligned quads that are each scaled to one
    level: quad k has 2^k texels per pixel (lambda = k), trilinear. Level 0 is 2^16 blocks (4 MB):
    from that size on, a 4-bit sum in the core's level bases wrapped and every later level read
    from inside level 0. The texture lies at 16 MB, above the 4 MB the other scenes use."""
    size, tex = 1024, 0x0100_0000
    hues = [(255, 40, 40), (40, 255, 40), (40, 40, 255), (255, 255, 40), (255, 40, 255), (40, 255, 255),
            (255, 140, 0), (140, 0, 255), (0, 140, 255), (255, 255, 255), (120, 120, 120)]
    sc = Scene(W, H, msaa=False, mem_size=tex + (6 << 20))
    sc.clear(0xFF202020)
    sc.set_reg(S.TEXENV0, 1)
    desc = TextureDescriptor(base=tex, log2w=10, log2h=10, levels=11, fmt=FMT_RGBA8888, wrap_s=0, wrap_t=0,
                             min_filter=5, mag_filter=1, palette=0, lod_bias=0, base_class=CLASS_RGBA)
    for l in range(desc.levels):
        w = size >> l
        lb = level_base(desc, l)
        buf = bytearray(max(1, w // 4) * max(1, w // 4) * 64)
        cell = max(1, w // 8)
        r, g, b = hues[l]
        for v in range(w):
            for u in range(w):
                dark = ((u // cell) + (v // cell)) & 1
                a = texel_address(FMT_RGBA8888, w, w, lb, u, v) - lb
                buf[a:a + 4] = bytes((r // 2, g // 2, b // 2, 255) if dark else (r, g, b, 255))
        sc.mem.write(lb, bytes(buf))                       # one write per level: the scene stays quick
    sc.cw.bind_texture(0, desc)
    verts = []
    for k in range(12):
        x0, y0 = 64 * (k % 4), 64 * (k // 4)
        span = 64.0 * (1 << k) / size
        q = [(x0, y0, 0.37, 0.61), (x0 + 64, y0, 0.37 + span, 0.61), (x0 + 64, y0 + 64, 0.37 + span, 0.61 + span),
             (x0, y0 + 64, 0.37, 0.61 + span)]
        pv = [vtx((x, y, 0.5, 1.0), (255, 255, 255, 255), (s_, t_)) for x, y, s_, t_ in q]
        verts += [pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]]
    sc.triangles(verts, flags=DRAW_TEX0)
    return sc.run()


def scene_many_states():
    """320 quads, each its own state: blending (CONSTANT_COLOR, ZERO) paints every quad the blend
    color of its state snapshot, which changes before every draw. More snapshots than 256 in one
    frame: the core once put the tile table over snapshot 256 (doc/CORE.md §4)."""
    sc = Scene(W, H, msaa=False)
    sc.clear(0xFF000000)
    sc.set_reg(S.BLEND, 1 | (11 << 1) | (0 << 5))
    for i in range(320):
        x0, y0 = (i % 20) * 12 + 8, (i // 20) * 11 + 8
        sc.set_reg(S.BLEND_COLOR, S.rgba_pack((i * 37) & 0xFF, (i * 91) & 0xFF, i >> 1, 255))
        q = [(x0, y0), (x0 + 10, y0), (x0 + 10, y0 + 9), (x0, y0 + 9)]
        pv = [pack_vertex(x, y, 0.5, 1.0, (255, 255, 255, 255)) for x, y in q]
        sc.triangles([pv[0], pv[1], pv[2], pv[0], pv[2], pv[3]])
    return sc.run()


def scene_render_target():
    """A render target (SPEC §8.2 rows, §4.3 OFFSCREEN, D25): a frame that is not shown renders
    into a surface of 64 x 32, the next frame binds that surface as a texture (format 8) and
    draws it 1:1 with nearest filtering and stretched with bilinear filtering."""
    from pinedra.state import TextureDescriptor
    surf, tw, th = 0x200000, 64, 32
    sc = Scene(W, H, msaa=True)
    sc.cw.set_fb(surf, tw, th, tw * 4)
    sc.cw.set_reg(S.SCISSOR_MAX, (th << 16) | tw)
    sc.clear(0xFF400000)
    sc.triangles([vtx((2, 2, 0.5, 1.0), (0, 255, 0, 255), (0, 0)), vtx((60, 6, 0.5, 1.0), (0, 255, 0, 255), (0, 0)),
                  vtx((20, 30, 0.5, 1.0), (255, 255, 0, 255), (0, 0))])
    sc.triangles([vtx((40, 1, 0.5, 1.0), (0, 0, 255, 128), (0, 0)), vtx((63, 31, 0.5, 1.0), (0, 0, 255, 128), (0, 0)),
                  vtx((30, 20, 0.5, 1.0), (0, 0, 255, 128), (0, 0))])
    sc.cw.frame_end(discard=True, offscreen=True)
    sc.cw.set_fb(FB_BASE, W, H, ((W * 4 + 63) // 64) * 64)
    sc.cw.set_reg(S.SCISSOR_MAX, (H << 16) | W)
    sc.clear(0xFF101010)
    sc.set_reg(S.TEXENV0, 0)                                # REPLACE

    def quad(x0, y0, x1, y1):
        c = [((x0, y0), (0, 0)), ((x1, y0), (1, 0)), ((x1, y1), (1, 1)), ((x0, y1), (0, 1))]
        v = [vtx((p[0], p[1], 0.5, 1.0), (255, 255, 255, 255), uv) for p, uv in c]
        return [v[0], v[1], v[2], v[0], v[2], v[3]]

    for filt, rect in ((0, (8, 8, 8 + tw, 8 + th)), (1, (80, 10, 80 + 150, 10 + 90))):
        sc.cw.bind_texture(0, TextureDescriptor(base=surf, log2w=6, log2h=5, levels=1, fmt=S.FMT_RGBA8888_ROWS,
                                                wrap_s=1, wrap_t=1, min_filter=filt, mag_filter=filt, palette=0,
                                                lod_bias=0, base_class=0))
        sc.triangles(quad(*rect), flags=DRAW_TEX0)
    return sc.run()


SCENES = [
    ("gradients", scene_gradients),
    ("textured_cube", scene_textured_cube),
    ("floor_fog", scene_floor_fog),
    ("blend_alpha_multitex", scene_blend_alpha_multitex),
    ("three_point", scene_three_point),
    ("blend_alpha_own", scene_blend_alpha_own),
    ("mesh_seams", scene_mesh_seams),
    ("partial_clears", scene_partial_clears),
    ("discard_depth_clear", scene_discard_depth_clear),
    ("clear_sequence", scene_clear_sequence),
    ("frame_sequence", scene_frame_sequence),
    ("large_texture", scene_large_texture),
    ("many_states", scene_many_states),
    ("rows_cube", scene_rows_cube),
    ("render_target", scene_render_target),
]
