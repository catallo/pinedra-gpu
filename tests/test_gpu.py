"""End-to-end behaviour of the command stream and per-sample operations (SPEC §7, §9.10–9.13)."""

import hashlib

from helpers import Scene, rgb, tri, FB_BASE
from pinedra import state as S
from pinedra.commands import DRAW_FLAT
from pinedra.host import pack_vertex


def _hash(rows):
    h = hashlib.sha256()
    for r in rows:
        h.update(bytes(b for p in r for b in ((p >> 16) & 255, (p >> 8) & 255, p & 255)))
    return h.hexdigest()


def test_clear_scissor_and_untouched_tiles():
    sc = Scene(80, 48, msaa=True)
    # first frame: clear everything red
    sc.clear(0xFFFF0000)
    rows = sc.run()
    assert all(rgb(p) == (255, 0, 0) for r in rows for p in r)
    # second frame: scissored clear to green on the right half; left half tiles untouched -> keep red
    sc.set_reg(S.SCISSOR_MIN, (0 << 16) | 40)
    sc.clear(0xFF00FF00)
    rows = sc.run()
    for y in range(48):
        for x in range(80):
            assert rgb(rows[y][x]) == ((0, 255, 0) if x >= 40 else (255, 0, 0)), (x, y)


def test_framebuffer_persists_without_clear():
    """Incremental drawing across frames accumulates (GL semantics, SPEC §4.3)."""
    sc = Scene(32, 32, msaa=True)
    sc.clear(0xFF000000)
    sc.run()
    sc.triangles(tri((0, 0), (32, 0), (0, 32), color=(255, 0, 0, 255)))
    sc.run()
    sc.triangles(tri((32, 32), (0, 32), (32, 0), color=(0, 0, 255, 255)))
    rows = sc.run()
    assert rgb(rows[4][4]) == (255, 0, 0) and rgb(rows[28][28]) == (0, 0, 255)
    # a pixel on the diagonal (center on x+y=32): frame 2 resolved it to (128,0,0) and frame 3
    # reloaded that into all four samples before blue took two of them: (64, 0, 128).
    # (This is the documented loss of sub-pixel coverage across frames, SPEC §4.3.)
    assert rgb(rows[15][16]) == (64, 0, 128), rgb(rows[15][16])


def test_discard_starts_touched_tiles_at_zero():
    """FRAME_END with DISCARD: touched tiles start with color 0 instead of the
    framebuffer, untouched tiles keep it (SPEC §4.3, D18)."""
    sc = Scene(64, 32, msaa=True)
    sc.clear(0xFFFF0000)
    sc.run()
    # left tile: a depth-only clear and a triangle; right tile: untouched
    sc.set_reg(S.SCISSOR_MAX, (32 << 16) | 32)
    sc.clear(mask=(False, True, False))
    sc.set_reg(S.SCISSOR_MAX, (32 << 16) | 64)
    sc.triangles(tri((0, 0), (30, 0), (0, 30), color=(0, 0, 255, 255)))
    rows = sc.run(discard=True)
    assert rgb(rows[4][4]) == (0, 0, 255)
    assert rows[28][28] == 0                                # touched, not drawn: color 0, alpha 0
    assert rgb(rows[16][48]) == (255, 0, 0)                 # untouched tile
    # the same frame without DISCARD loads the red framebuffer
    sc.set_reg(S.SCISSOR_MAX, (32 << 16) | 32)
    sc.clear(0xFFFF0000)
    sc.run()
    sc.clear(mask=(False, True, False))
    sc.set_reg(S.SCISSOR_MAX, (32 << 16) | 64)
    sc.triangles(tri((0, 0), (30, 0), (0, 30), color=(0, 0, 255, 255)))
    rows = sc.run()
    assert rgb(rows[28][28]) == (255, 0, 0)


def test_depth_test_orders_fragments():
    sc = Scene(32, 32, msaa=False)
    sc.clear(0xFF000000)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))        # LESS, write
    near = tri((2, 2), (30, 2), (2, 30), color=(255, 0, 0, 255), z=0.3)
    far = tri((2, 2), (30, 2), (2, 30), color=(0, 0, 255, 255), z=0.7)
    sc.triangles(far + near)                              # far first, near second -> red
    rows = sc.run()
    assert rgb(rows[8][8]) == (255, 0, 0)
    sc.clear(0xFF000000)
    sc.triangles(near + far)                              # near first, far fails LESS -> still red
    rows = sc.run()
    assert rgb(rows[8][8]) == (255, 0, 0)
    # GEQUAL lets the far one through
    sc.clear(0xFF000000)
    sc.set_reg(S.DEPTH, 1 | (6 << 1) | (1 << 4))
    sc.set_reg(S.CLEAR_DEPTH, 0)
    sc.cw.clear()
    sc.triangles(near + far)
    rows = sc.run()
    assert rgb(rows[8][8]) == (0, 0, 255)


def test_depth_per_sample_intersection_antialiased():
    """Two intersecting planes: along the intersection, MSAA resolves mixed colors."""
    sc = Scene(32, 32, msaa=True)
    sc.clear(0xFF000000)
    sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
    a = [pack_vertex(0, 0, 0.2, 1.0, (255, 0, 0, 255)), pack_vertex(32, 0, 0.8, 1.0, (255, 0, 0, 255)),
         pack_vertex(32, 32, 0.8, 1.0, (255, 0, 0, 255)), pack_vertex(0, 32, 0.2, 1.0, (255, 0, 0, 255))]
    # crossing at x = 14.545: pixel 14 has two samples on each side
    b = [pack_vertex(0, 0, 0.7, 1.0, (0, 0, 255, 255)), pack_vertex(32, 0, 0.2, 1.0, (0, 0, 255, 255)),
         pack_vertex(32, 32, 0.2, 1.0, (0, 0, 255, 255)), pack_vertex(0, 32, 0.7, 1.0, (0, 0, 255, 255))]
    sc.triangles([a[0], a[1], a[2], a[0], a[2], a[3], b[0], b[1], b[2], b[0], b[2], b[3]])
    rows = sc.run()
    assert rgb(rows[16][4]) == (255, 0, 0)
    assert rgb(rows[16][28]) == (0, 0, 255)
    mid = rgb(rows[16][14])
    assert mid == (128, 0, 128), mid                    # two samples red, two blue: (255+255+0+0+2)>>2


def test_stencil_mask_and_ops():
    sc = Scene(32, 32, msaa=False)
    sc.clear(0xFF000000, stencil=0)
    # pass 1: write stencil 1 in a triangle, no color
    sc.set_reg(S.COLOR_MASK, 0)
    sc.set_reg(S.STENCIL_FUNC, 1 | (7 << 1) | (1 << 8) | (0xFF << 16) | (0xFF << 24))   # ALWAYS ref 1
    sc.set_reg(S.STENCIL_OP, 2 | (2 << 3) | (2 << 6))                                   # REPLACE
    sc.triangles(tri((0, 0), (32, 0), (0, 32)))
    # pass 2: full-screen quad only where stencil == 1
    sc.set_reg(S.COLOR_MASK, 0xF)
    sc.set_reg(S.STENCIL_FUNC, 1 | (2 << 1) | (1 << 8) | (0xFF << 16) | (0xFF << 24))   # EQUAL 1
    sc.set_reg(S.STENCIL_OP, 0)
    sc.triangles(tri((0, 0), (32, 0), (32, 32), color=(0, 255, 0, 255)) + tri((0, 0), (32, 32), (0, 32), color=(0, 255, 0, 255)))
    rows = sc.run()
    assert rgb(rows[4][4]) == (0, 255, 0)
    assert rgb(rows[28][28]) == (0, 0, 0)
    # INCR_WRAP / DECR saturate semantics via the op function
    from pinedra.tilebuf import stencil_op
    assert stencil_op(3, 255, 0) == 255 and stencil_op(6, 255, 0) == 0
    assert stencil_op(4, 0, 0) == 0 and stencil_op(7, 0, 0) == 255 and stencil_op(5, 0x0F, 0) == 0xF0


def test_blend_alpha_and_logic_op_and_color_mask():
    sc = Scene(16, 16, msaa=False)
    sc.clear(0xFF0000FF)                                      # blue (0xAARRGGBB)
    sc.set_reg(S.BLEND, 1 | (6 << 1) | (7 << 5))             # SRC_ALPHA, ONE_MINUS_SRC_ALPHA
    sc.triangles(tri((0, 0), (16, 0), (0, 16), color=(255, 0, 0, 128)) )
    rows = sc.run()
    assert rgb(rows[2][2]) == (round(255 * 128 / 255), 0, round(255 * 127 / 255))
    # logic op XOR overrides blending
    sc.clear(0xFF0F0F0F)
    sc.set_reg(S.LOGIC_OP, 1 | (6 << 1))
    sc.triangles(tri((0, 0), (16, 0), (0, 16), color=(0xFF, 0x0F, 0x00, 255)))
    rows = sc.run()
    assert rgb(rows[2][2]) == (0xF0, 0x00, 0x0F)
    sc.set_reg(S.LOGIC_OP, 6)
    sc.set_reg(S.BLEND, 0x22)
    # color mask: only green written
    sc.clear(0xFF000000)
    sc.set_reg(S.COLOR_MASK, 0x2)
    sc.triangles(tri((0, 0), (16, 0), (0, 16), color=(255, 200, 255, 255)))
    rows = sc.run()
    assert rgb(rows[2][2]) == (0, 200, 0)


def test_alpha_blends_with_factors_and_an_equation_of_its_own():
    """BLEND_ALPHA (0x1C, D58): the alpha channel's own factors and equation while its bit 0 is set."""
    def frame(sc):
        sc.clear(0x400000FF)                                  # blue, alpha 64
        sc.triangles(tri((0, 0), (16, 0), (0, 16), color=(255, 0, 0, 128)))
        p = sc.run()[2][2]
        return rgb(p), p >> 24

    sc = Scene(16, 16, msaa=False)
    sc.set_reg(S.BLEND, 1 | (6 << 1) | (7 << 5))             # SRC_ALPHA, ONE_MINUS_SRC_ALPHA for all four
    assert frame(sc) == ((128, 0, 127), 96)                   # alpha (128 * 128 + 64 * 127) / 255
    sc.set_reg(S.BLEND_ALPHA, 1 | (1 << 1) | (7 << 5))       # alpha: ONE, ONE_MINUS_SRC_ALPHA
    assert frame(sc) == ((128, 0, 127), 160)                  # (128 * 255 + 64 * 127) / 255, the color as before
    sc.set_reg(S.BLEND_ALPHA, 1 | (1 << 1) | (1 << 5) | (2 << 9))   # alpha: ONE, ONE, destination less source
    assert frame(sc) == ((128, 0, 127), 0)                    # 64 - 128, held at 0
    sc.set_reg(S.BLEND_ALPHA, 1 | (10 << 1) | (0 << 5))      # SRC_ALPHA_SATURATE is 1 for alpha
    assert frame(sc) == ((128, 0, 127), 128)
    sc.set_reg(S.BLEND_ALPHA, (1 << 1) | (1 << 5) | (2 << 9))       # bit 0 clear: BLEND's again, whatever stands above it
    assert frame(sc) == ((128, 0, 127), 96)
    sc.set_reg(S.BLEND, (6 << 1) | (7 << 5))                 # blending off: the source as it is
    sc.set_reg(S.BLEND_ALPHA, 1 | (1 << 1) | (1 << 5))
    assert frame(sc) == ((255, 0, 0), 128)


def test_alpha_test_fog_flat_shading():
    sc = Scene(16, 16, msaa=False)
    sc.clear(0xFF000000)
    sc.set_reg(S.ALPHA_TEST, 1 | (4 << 1) | (100 << 8))        # GREATER 100
    sc.triangles(tri((0, 0), (16, 0), (0, 16), color=(255, 255, 255, 50)))      # fails
    sc.triangles(tri((16, 16), (0, 16), (16, 0), color=(255, 255, 255, 200)))   # passes
    rows = sc.run()
    assert rgb(rows[2][2]) == (0, 0, 0) and rgb(rows[13][13]) == (255, 255, 255)
    sc.set_reg(S.ALPHA_TEST, 0)
    # fog: factor 0 -> pure fog color
    sc.clear(0xFF000000)
    sc.set_reg(S.FOG, 1)
    sc.set_reg(S.FOG_COLOR, (0 << 24) | (128 << 16) | (64 << 8) | 32)      # packed as the vertex color word: r=32,g=64,b=128
    v = [pack_vertex(0, 0, 0.5, 1.0, (255, 255, 255, 255), fog=0), pack_vertex(16, 0, 0.5, 1.0, (255, 255, 255, 255), fog=0),
         pack_vertex(0, 16, 0.5, 1.0, (255, 255, 255, 255), fog=0)]
    sc.triangles(v)
    rows = sc.run()
    assert rgb(rows[2][2]) == (32, 64, 128)
    sc.set_reg(S.FOG, 0)
    # flat shading takes vertex 2's color
    sc.clear(0xFF000000)
    v = [pack_vertex(0, 0, 0.5, 1.0, (255, 0, 0, 255)), pack_vertex(16, 0, 0.5, 1.0, (0, 255, 0, 255)),
         pack_vertex(0, 16, 0.5, 1.0, (0, 0, 255, 255))]
    sc.triangles(v, flags=DRAW_FLAT)
    rows = sc.run()
    assert rgb(rows[1][1]) == (0, 0, 255) and rgb(rows[1][12]) == (0, 0, 255)


def test_gouraud_interpolation_is_linear():
    sc = Scene(64, 8, msaa=False)
    sc.clear(0xFF000000)
    v = [pack_vertex(0, 0, 0.5, 1.0, (0, 0, 0, 255)), pack_vertex(64, 0, 0.5, 1.0, (255, 0, 0, 255)),
         pack_vertex(64, 8, 0.5, 1.0, (255, 0, 0, 255)), pack_vertex(0, 8, 0.5, 1.0, (0, 0, 0, 255))]
    sc.triangles([v[0], v[1], v[2], v[0], v[2], v[3]])
    rows = sc.run()
    for x in range(64):
        expect = round((x + 0.5) / 64 * 255)
        assert abs(rgb(rows[4][x])[0] - expect) <= 1, (x, rgb(rows[4][x]), expect)


def test_indexed_draw_and_multisample_edge_resolve():
    sc = Scene(16, 16, msaa=True)
    sc.clear(0xFF000000)
    verts = [pack_vertex(0, 0, 0.5, 1.0, (255, 255, 255, 255)), pack_vertex(16, 0, 0.5, 1.0, (255, 255, 255, 255)),
             pack_vertex(16, 16, 0.5, 1.0, (255, 255, 255, 255)), pack_vertex(0, 16, 0.5, 1.0, (255, 255, 255, 255))]
    base = sc.vertices(verts)
    ib = 0x30000
    import struct
    sc.mem.write(ib, struct.pack("<6H", 0, 1, 2, 0, 2, 3))
    sc.cw.draw(base, 6, index_base=ib)
    rows = sc.run()
    assert all(rgb(p) == (255, 255, 255) for r in rows for p in r)
    # a half-covered pixel column resolves to a mid grey
    sc.clear(0xFF000000)
    sc.triangles(tri((0, 0), (8.5, 0), (8.5, 16), color=(255, 255, 255, 255)) + tri((0, 0), (8.5, 16), (0, 16), color=(255, 255, 255, 255)))
    rows = sc.run()
    assert rgb(rows[4][3]) == (255, 255, 255)
    assert 0 < rgb(rows[4][8])[0] < 255
    assert rgb(rows[4][9]) == (0, 0, 0)


def test_polygon_offset_pushes_coplanar_decal():
    sc = Scene(16, 16, msaa=False)
    sc.clear(0xFF000000)
    sc.set_reg(S.DEPTH, 1 | (3 << 1) | (1 << 4))       # LEQUAL
    base = tri((0, 0), (16, 0), (0, 16), color=(255, 0, 0, 255), z=0.5)
    decal = tri((0, 0), (16, 0), (0, 16), color=(0, 255, 0, 255), z=0.5)
    sc.triangles(base)
    import struct
    sc.set_reg(S.POLY_OFFSET_UNITS, struct.unpack("<I", struct.pack("<f", 2.0))[0])
    sc.set_reg(S.POLY_OFFSET_FACTOR, 0)
    sc.triangles(decal)                                 # pushed AWAY by +2 units -> fails LEQUAL -> stays red
    rows = sc.run()
    assert rgb(rows[3][3]) == (255, 0, 0)
    sc.clear(0xFF000000)
    sc.set_reg(S.POLY_OFFSET_UNITS, struct.unpack("<I", struct.pack("<f", -2.0))[0])
    sc.triangles(base + decal)                          # pulled toward the eye -> green
    rows = sc.run()
    assert rgb(rows[3][3]) == (0, 255, 0)


def test_determinism_and_fence():
    def render():
        sc = Scene(40, 40, msaa=True)
        sc.clear(0xFF101010)
        sc.set_reg(S.DEPTH, 1 | (1 << 1) | (1 << 4))
        sc.triangles(tri((1.3, 2.7), (38.2, 5.1), (20.0, 37.7), color=(200, 30, 90, 255), z=0.4)
                     + tri((5.0, 35.0), (36.0, 30.0), (22.0, 3.0), color=(30, 200, 90, 255), z=0.45))
        return _hash(sc.run())
    assert render() == render()


def test_display_mode_sizes_partial_tiles():
    """F13: framebuffer sizes of the display modes (1080 rows, 1024 x 768 viewports in odd
    windows, ...) need not be tile multiples; edge tiles are partial, and nothing is written
    past the last row."""
    # 320 x 240: 7.5 tile rows (a small stand-in for any non-multiple height); two triangles cover the frame
    sc = Scene(320, 240, msaa=True)
    sc.clear(0xFF000000)
    v = [pack_vertex(0, 0, 0.5, 1.0, (0, 0, 255, 255)), pack_vertex(320, 0, 0.5, 1.0, (0, 0, 255, 255)),
         pack_vertex(320, 240, 0.5, 1.0, (0, 0, 255, 255)), pack_vertex(0, 240, 0.5, 1.0, (0, 0, 255, 255))]
    sc.triangles([v[0], v[1], v[2], v[0], v[2], v[3]])
    rows = sc.run()
    assert len(rows) == 240 and all(len(r) == 320 for r in rows)
    assert all(rgb(p) == (0, 0, 255) for r in rows for p in r)
    stride = sc.gpu.fb.stride
    assert sc.mem.read32(FB_BASE + 240 * stride) == 0                 # row after the last: untouched
    assert sc.mem.read32(FB_BASE + 239 * stride + 320 * 4) == 0        # stride padding: untouched

    # 1920 x 1080: 60 x 33.75 tiles.  Scissor to the bottom-right corner so that only the
    # partial tile (59, 33) is touched; the rest of the frame is never loaded or written.
    sc = Scene(1920, 1080, msaa=True, mem_size=16 << 20)
    sc.set_reg(S.SCISSOR_MIN, (1056 << 16) | 1888)
    sc.clear(0xFF00FF00)
    rows = sc.run()
    stride = sc.gpu.fb.stride
    assert rgb(rows[1079][1919]) == (0, 255, 0) and rgb(rows[1056][1888]) == (0, 255, 0)
    assert rows[1055][1919] == 0 and rows[1079][1887] == 0                # outside the scissor: untouched
    assert sc.mem.read32(FB_BASE + 1080 * stride) == 0
    assert sc.gpu.last_bin_stats.get("tiles", 1) >= 1
