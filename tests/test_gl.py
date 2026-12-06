"""The GL front end (driver model): matrices, lighting, clipping, arrays, lists, textures."""

import math
import struct

from helpers import rgb
from pinedra import Gpu, Memory
from pinedra import state as S
from pinedra.gl import Driver
from pinedra.gl.glconst import *   # noqa: F401,F403

FB, VR, TH, FENCE = 0x100000, (0x200000, 4 << 20), (0x600000, 8 << 20), 0x1000


def make(width=64, height=48, msaa=False):
    mem = Memory(16 << 20)
    gpu = Gpu(mem)
    drv = Driver(gpu, width, height, FB, VR, TH, FENCE, msaa=msaa)
    return drv, gpu


def tri_immediate(drv, pts, color=(1, 1, 1, 1)):
    drv.glColor4f(*color)
    drv.glBegin(GL_TRIANGLES)
    for p in pts:
        drv.glVertex3f(*p)
    drv.glEnd()


def test_swap_discards_color_unless_preserved():
    """By default the frame after a swap starts from color 0 where it does not draw
    (SPEC §4.3, D18); discard_on_swap=False keeps the previous frame's picture."""
    for preserve in (False, True):
        gpu = Gpu(Memory(16 << 20))
        drv = Driver(gpu, 64, 48, FB, VR, TH, FENCE, discard_on_swap=not preserve)
        drv.glClearColor(1.0, 0.0, 0.0, 1.0)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.end_frame()
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 64, 0, 48, -1, 1)
        tri_immediate(drv, [(0, 0, 0), (64, 0, 0), (0, 48, 0)], (0, 0, 1, 1))   # bottom-left half
        drv.end_frame()
        rows = gpu.read_framebuffer()
        assert rgb(rows[40][4]) == (0, 0, 255)
        assert rgb(rows[2][60]) == ((255, 0, 0) if preserve else (0, 0, 0)), preserve


def test_window_without_alpha():
    """alpha_bits=0 (the C driver's PND_ALPHA_BITS=0, SPEC D51): the window's destination alpha reads
    1 in blending, as on a 16-bit screen. Over a window cleared to alpha 0, white blended by
    (GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA) stays black with the window's alpha and comes out white
    without it; (GL_SRC_ALPHA_SATURATE, GL_ONE) the other way round (min(As, 1 - Ad) is 1, then 0).
    The registers are those of the factors GL takes for them."""
    def drawn(alpha_bits, src, dst):
        gpu = Gpu(Memory(16 << 20))
        drv = Driver(gpu, 32, 32, FB, VR, TH, FENCE, alpha_bits=alpha_bits)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 32, 0, 32, -1, 1)
        drv.glClearColor(0.0, 0.0, 0.0, 0.0)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glEnable(GL_BLEND)
        drv.glBlendFunc(src, dst)
        drv.glColor4f(1.0, 1.0, 1.0, 1.0)
        drv.glRectf(0, 0, 32, 32)
        reg = drv.regs_shadow[S.BLEND]
        drv.end_frame()
        return rgb(gpu.read_framebuffer()[16][16]), reg

    def reg_of(src, dst):
        return drawn(8, src, dst)[1]

    assert drawn(8, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA)[0] == (0, 0, 0)
    px, reg = drawn(0, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA)
    assert px == (255, 255, 255) and reg == reg_of(GL_ONE, GL_ZERO)
    assert drawn(8, GL_SRC_ALPHA_SATURATE, GL_ONE)[0] == (255, 255, 255)
    px, reg = drawn(0, GL_SRC_ALPHA_SATURATE, GL_ONE)
    assert px == (0, 0, 0) and reg == reg_of(GL_ZERO, GL_ONE)
    # factors that do not read the destination's alpha are the same either way
    assert reg_of(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA) == drawn(0, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)[1]


def test_ortho_triangle_and_clear():
    drv, gpu = make()
    drv.glClearColor(0.0, 0.0, 1.0, 1.0)
    drv.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 64, 0, 48, -1, 1)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    tri_immediate(drv, [(0, 0, 0), (64, 0, 0), (0, 48, 0)], (1, 0, 0, 1))   # bottom-left half (GL y up)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[40][4]) == (255, 0, 0)        # bottom-left on screen
    assert rgb(rows[4][60]) == (0, 0, 255)        # top-right untouched


def test_perspective_matches_host_helper():
    """glFrustum + modelview through the driver == host.project() by hand."""
    from pinedra.host import perspective, mat_mul, mat_vec, translate, rotate_y, project, pack_vertex
    drv, gpu = make(64, 48)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.gluPerspective(50, 64 / 48, 1.0, 20.0)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    drv.glTranslatef(0, 0, -4)
    drv.glRotatef(30, 0, 1, 0)
    pts = [(-1, -1, 0), (1, -1, 0), (0, 1, 0)]
    tri_immediate(drv, pts, (0, 1, 0, 1))
    drv._flush_draw()
    # read back the packed vertices from the ring and compare to the host helper
    m = mat_mul(perspective(50, 64 / 48, 1.0, 20.0), mat_mul(translate(0, 0, -4), rotate_y(30)))
    for i, p in enumerate(pts):
        clip = mat_vec(m, (p[0], p[1], p[2], 1.0))
        xs, ys, zw, rhw = project(clip, (0, 0, 64, 48), 48)
        expect = pack_vertex(xs, ys, zw, rhw, (0, 255, 0, 255))
        got = gpu.mem.read(VR[0] + 32 * i, 32)
        ex = struct.unpack("<iiIfI", expect[:20])
        gx = struct.unpack("<iiIfI", got[:20])
        assert abs(ex[0] - gx[0]) <= 1 and abs(ex[1] - gx[1]) <= 1 and abs(ex[2] - gx[2]) <= 2, (ex, gx)
        assert abs(ex[3] - gx[3]) < 1e-6 and ex[4] == gx[4]


def test_directional_light_diffuse():
    drv, gpu = make()
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(-1, 1, -1, 1, -1, 1)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    drv.glEnable(GL_LIGHTING)
    drv.glEnable(GL_LIGHT0)
    drv.glLightfv(GL_LIGHT0, GL_POSITION, [0, 0, 1, 0])           # directional from +z
    drv.glLightfv(GL_LIGHT0, GL_DIFFUSE, [1, 1, 1, 1])
    drv.glLightfv(GL_LIGHT0, GL_AMBIENT, [0, 0, 0, 1])
    drv.glLightModelfv(GL_LIGHT_MODEL_AMBIENT, [0, 0, 0, 1])
    drv.glMaterialfv(GL_FRONT_AND_BACK, GL_AMBIENT_AND_DIFFUSE, [0.5, 0.25, 1.0, 1.0])
    drv.glNormal3f(0, 0, 1)
    drv.glBegin(GL_QUADS)
    for p in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
        drv.glVertex3f(p[0], p[1], 0)
    drv.glEnd()
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[24][32]) == (128, 64, 255)
    # normal at 60 degrees -> cos = 0.5
    drv.glNormal3f(math.sin(math.radians(60)), 0, math.cos(math.radians(60)))
    drv.glBegin(GL_QUADS)
    for p in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
        drv.glVertex3f(p[0], p[1], 0)
    drv.glEnd()
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[24][32]) == (64, 32, 128)


def test_color_material_and_two_sided():
    drv, gpu = make()
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(-1, 1, -1, 1, -1, 1)
    drv.glEnable(GL_LIGHTING)
    drv.glEnable(GL_LIGHT0)
    drv.glEnable(GL_COLOR_MATERIAL)
    drv.glLightModelfv(GL_LIGHT_MODEL_AMBIENT, [0, 0, 0, 1])
    drv.glLightModeli(GL_LIGHT_MODEL_TWO_SIDE, 1)
    drv.glLightfv(GL_LIGHT0, GL_POSITION, [0, 0, 1, 0])
    drv.glColor4f(1.0, 0.5, 0.0, 1.0)
    drv.glNormal3f(0, 0, 1)
    # clockwise quad (back face in GL): two-sided lighting flips the normal -> n.l = -1 -> black
    drv.glBegin(GL_QUADS)
    for p in [(-1, -1), (-1, 1), (1, 1), (1, -1)]:
        drv.glVertex3f(p[0], p[1], 0)
    drv.glEnd()
    drv.end_frame()
    assert rgb(gpu.read_framebuffer()[24][32]) == (0, 0, 0)
    drv.glBegin(GL_QUADS)
    for p in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
        drv.glVertex3f(p[0], p[1], 0)
    drv.glEnd()
    drv.end_frame()
    assert rgb(gpu.read_framebuffer()[24][32]) == (255, 128, 0)


def test_near_plane_clipping_keeps_visible_part():
    drv, gpu = make(64, 48)
    drv.glClearColor(0, 0, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.gluPerspective(90, 64 / 48, 1.0, 100.0)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    # a huge floor quad passing through the camera: from z=+10 (behind) to z=-50
    drv.glColor4f(0, 1, 0, 1)
    drv.glBegin(GL_QUADS)
    drv.glVertex3f(-50, -1, 10)
    drv.glVertex3f(50, -1, 10)
    drv.glVertex3f(50, -1, -50)
    drv.glVertex3f(-50, -1, -50)
    drv.glEnd()
    st = drv.end_frame()
    rows = gpu.read_framebuffer()
    assert st["clipped"] == 2
    assert rgb(rows[47][32]) == (0, 255, 0)      # bottom of the screen: floor
    assert rgb(rows[2][32]) == (0, 0, 0)         # sky
    # the horizon at y = 24 (eye height 1, floor at -1): rows above are black
    assert rgb(rows[20][32]) == (0, 0, 0)
    assert rgb(rows[28][32]) == (0, 255, 0)


def test_user_clip_plane():
    """glClipPlane (GL ES 1.1 §2.11, SPEC F15): the plane is kept in eye coordinates as the
    modelview was when it was given; triangles are clipped against it, points outside are dropped."""
    def frame(plane_mv_x, draw_mv_x, enable=True, point_x=None):
        drv, gpu = make()
        drv.glClearColor(0.0, 0.0, 1.0, 1.0)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 64, 0, 48, -1, 1)
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()
        drv.glTranslatef(plane_mv_x, 0, 0)
        drv.glClipPlane(GL_CLIP_PLANE0, [1.0, 0.0, 0.0, -32.0])      # object x >= 32
        if enable:
            drv.glEnable(GL_CLIP_PLANE0)
        drv.glLoadIdentity()
        drv.glTranslatef(draw_mv_x, 0, 0)
        tri_immediate(drv, [(-64, -48, 0), (128, -48, 0), (-64, 144, 0)], (1, 0, 0, 1))
        if point_x is not None:
            drv.glPointSize(4.0)
            drv.glColor4f(0, 1, 0, 1)
            drv.glBegin(GL_POINTS)
            drv.glVertex3f(point_x - draw_mv_x, 4.5, 0)
            drv.glEnd()
        drv.end_frame()
        return gpu.read_framebuffer()

    red, blue = (255, 0, 0), (0, 0, 255)
    rows = frame(0, 8)                      # given under the identity: eye x >= 32, wherever drawn
    assert rgb(rows[24][30]) == blue and rgb(rows[24][34]) == red
    rows = frame(8, 0)                      # given under a translation by 8: eye x >= 40
    assert rgb(rows[24][38]) == blue and rgb(rows[24][42]) == red
    rows = frame(0, 0, enable=False)        # disabled: nothing is clipped
    assert rgb(rows[24][4]) == red
    rows = frame(0, 0, point_x=10.5)        # a point outside is dropped, one inside drawn
    assert rgb(rows[43][10]) == blue
    rows = frame(0, 0, point_x=50.5)
    assert rgb(rows[43][50]) == (0, 255, 0)


def test_texgen():
    """Texture coordinate generation (desktop GL 1.x §2.11.4, SPEC F16): object and eye planes,
    the eye plane kept as the modelview was when it was given, the sphere map, the texture matrix
    after it, per unit; saved by glPushAttrib(GL_TEXTURE_BIT) and kept in display lists."""
    drv, _ = make()
    cur = [[0.25, 0.75, 0.0, 1.0], [0.25, 0.75, 0.0, 1.0]]

    def tex(pos=(10.0, 4.0, -1.0), normal=(0.0, 0.0, 1.0), unit=0):
        s, t, q = drv._make_vertex(list(pos) + [1.0], list(normal), [1.0, 1.0, 1.0, 1.0], cur)["tex"][unit]
        return (s / q, t / q)

    assert tex() == (0.25, 0.75)                                    # nothing enabled: the current ones
    drv.glTexGeni(GL_S, GL_TEXTURE_GEN_MODE, GL_OBJECT_LINEAR)
    drv.glTexGenfv(GL_S, GL_OBJECT_PLANE, [0.5, 0.0, 0.0, 0.25])
    drv.glEnable(GL_TEXTURE_GEN_S)
    assert tex() == (5.25, 0.75) and tex(unit=1) == (0.25, 0.75)    # s = x / 2 + 1/4, unit 0 only
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glTranslatef(8.0, 0.0, 0.0)
    drv.glTexGeni(GL_T, GL_TEXTURE_GEN_MODE, GL_EYE_LINEAR)
    drv.glTexGenfv(GL_T, GL_EYE_PLANE, [1.0, 0.0, 0.0, 0.0])          # eye x - 8 from now on
    drv.glEnable(GL_TEXTURE_GEN_T)
    drv.glLoadIdentity()
    assert tex() == (5.25, 2.0)
    drv.glMatrixMode(GL_TEXTURE)
    drv.glScalef(2.0, 1.0, 1.0)                                     # the texture matrix after it
    assert tex() == (10.5, 2.0)
    drv.glLoadIdentity()
    drv.glMatrixMode(GL_MODELVIEW)

    drv.glPushAttrib(GL_TEXTURE_BIT)
    drv.glTexGeni(GL_S, GL_TEXTURE_GEN_MODE, GL_SPHERE_MAP)
    drv.glTexGeni(GL_T, GL_TEXTURE_GEN_MODE, GL_SPHERE_MAP)
    s, t = tex(pos=(0.0, 0.0, -1.0))                                # facing the eye: the middle
    assert (s, t) == (0.5, 0.5)
    k = math.sqrt(0.5)
    s, t = tex(pos=(0.0, 0.0, -1.0), normal=(k, 0.0, k))             # tilted 45 degrees to +x
    assert abs(s - (0.5 + 0.25 * math.sqrt(2.0))) < 1e-12 and abs(t - 0.5) < 1e-12
    drv.glPopAttrib()
    assert tex() == (5.25, 2.0)                                     # the planes are back

    lst = drv.glGenLists(1)
    drv.glNewList(lst, GL_COMPILE)
    drv.glDisable(GL_TEXTURE_GEN_S)
    drv.glDisable(GL_TEXTURE_GEN_T)
    drv.glEndList()
    assert tex() == (5.25, 2.0)                                     # compiled, not carried out
    drv.glCallList(lst)
    assert tex() == (0.25, 0.75)


def test_projective_texture_coordinates():
    """q other than 1 that varies across a triangle (SPEC D38): PrBoom+'s sky (texgen on s, t and
    q with eye planes, q = eye z, a texture matrix that scales and translates) is a texture fixed to
    the screen, whatever the walls it is drawn on. Two walls at different angles meet in the middle
    of the screen, a third passes through the near plane; each pixel shows the texel of its screen
    column. Dividing by q at the corners and interpolating that (the drivers before 0.5.37) bent the
    texture on each wall by its own perspective, by several texels."""
    def frame(walls):
        drv, gpu = make(64, 48)
        drv.glClearColor(0, 0, 0, 1)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.gluPerspective(90, 64 / 48, 1.0, 100.0)        # x_ndc = 0.75 x / -z, y_ndc = y / -z
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()
        # 16 x 1 texels, red 16 i + 8 in texel i, nearest
        texels = b"".join(bytes([16 * i + 8, 0, 0, 255]) for i in range(16))
        drv.glGenTextures(1, [3])
        drv.glBindTexture(GL_TEXTURE_2D, 3)
        drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels)
        drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
        drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
        drv.glEnable(GL_TEXTURE_2D)
        drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_REPLACE)
        # s = eye x, t = eye y (the default eye planes), q = eye z, as PrBoom+ sets them
        drv.glTexGenfv(GL_Q, GL_EYE_PLANE, [0.0, 0.0, 1.0, 0.0])
        for c in (GL_S, GL_T, GL_Q):
            drv.glTexGeni(c, GL_TEXTURE_GEN_MODE, GL_EYE_LINEAR)
        for c in (GL_TEXTURE_GEN_S, GL_TEXTURE_GEN_T, GL_TEXTURE_GEN_Q):
            drv.glEnable(c)
        # s/q = -x_ndc / 0.75 to the screen's x from 0 to 1: -0.375 (s/q - 4/3); the translation
        # is multiplied by q, as GL's texture matrix does
        drv.glMatrixMode(GL_TEXTURE)
        drv.glScalef(-0.375, 1.0, 1.0)
        drv.glTranslatef(-4.0 / 3.0, 0.0, 0.0)
        drv.glMatrixMode(GL_MODELVIEW)
        for (x1, z1), (x2, z2) in walls:
            drv.glBegin(GL_TRIANGLE_STRIP)
            drv.glVertex3f(x1, 60.0, z1)
            drv.glVertex3f(x1, -60.0, z1)
            drv.glVertex3f(x2, 60.0, z2)
            drv.glVertex3f(x2, -60.0, z2)
            drv.glEnd()
        st = drv.end_frame()
        return gpu.read_framebuffer(), st

    def check(rows, cols):
        for y in (4, 24, 43):
            for x in cols:
                assert rgb(rows[y][x])[0] == 16 * (x // 4) + 8, (x, y, rgb(rows[y][x]))

    # the left wall from far left (w 10) to the middle (w 40), the right one back to w 15
    rows, st = frame([((-30.0, -10.0), (0.0, -40.0)), ((0.0, -40.0), (30.0, -15.0))])
    assert st["clipped"] == 0
    check(rows, range(64))
    # a wall from in front of the near plane (eye z -0.5, off the screen's left) to x_ndc 0.75
    # (column 56): clipped, the new corners' coordinates interpolated with their q
    rows, st = frame([((-5.0, -0.5), (20.0, -20.0))])
    assert st["clipped"] > 0
    check(rows, range(0, 55))


def test_attribute_stacks_and_vertex_variants():
    """glPushAttrib / glPopAttrib restore the saved groups (and only those) and the GPU's registers
    follow; glPushClientAttrib keeps the pixel store; glVertex2iv draws as glVertex2f."""
    drv, gpu = make()
    drv.glEnable(GL_DEPTH_TEST)
    drv.glDepthFunc(GL_LEQUAL)
    drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
    drv.glFogf(GL_FOG_DENSITY, 0.5)
    drv.glPushAttrib(GL_FOG_BIT | GL_DEPTH_BUFFER_BIT | GL_ENABLE_BIT)
    drv.glDisable(GL_DEPTH_TEST)
    drv.glDepthFunc(GL_ALWAYS)
    drv.glEnable(GL_BLEND)
    drv.glFogf(GL_FOG_DENSITY, 2.0)
    drv.glBlendFunc(GL_ONE, GL_ONE)                     # COLOR_BUFFER_BIT: not saved, stays
    drv.glPopAttrib()
    assert GL_DEPTH_TEST in drv.enabled and drv.depth_func == GL_LEQUAL
    assert GL_BLEND not in drv.enabled                  # ENABLE_BIT restored it
    assert drv.fog["density"] == 0.5
    assert (drv.blend_src, drv.blend_dst) == (GL_ONE, GL_ONE)
    depth_reg = drv.regs_shadow[S.DEPTH]
    assert depth_reg & 1 and (depth_reg >> 1) & 7 == GL_LEQUAL - GL_NEVER
    drv.glPixelStorei(GL_UNPACK_ALIGNMENT, 1)
    drv.glPushClientAttrib(GL_CLIENT_PIXEL_STORE_BIT)
    drv.glPixelStorei(GL_UNPACK_ALIGNMENT, 8)
    drv.glPopClientAttrib()
    assert drv.unpack_alignment == 1

    drv, gpu = make()
    drv.glClearColor(0.0, 0.0, 1.0, 1.0)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glOrtho(0, 64, 0, 48, -1, 1)
    drv.glColor4f(1, 0, 0, 1)
    drv.glBegin(GL_TRIANGLES)
    drv.glVertex2iv([0, 0])
    drv.glVertex2iv([64, 0])
    drv.glVertex2iv([0, 48])
    drv.glEnd()
    drv.end_frame()
    assert rgb(gpu.read_framebuffer()[40][4]) == (255, 0, 0)


def test_point_sprites_and_size_array():
    """Point sprites and point size arrays (GL ES 1.1's OES_point_sprite, OES_point_size_array; SPEC
    4.9, D52). A sprite of a 2 x 2 texture (rows red green, blue white) shows its first texel row
    at the top, s to the right; without GL_COORD_REPLACE_OES the point takes the vertex's
    coordinate. Points from glDrawArrays take the size array's value, glArrayElement glPointSize's.
    The texel's corner coordinates follow GL's formula: an 8-pixel sprite's left pixel column s 1/16."""
    def setup(w=32, h=32):
        drv, gpu = make(w, h)
        drv.glClearColor(0, 0, 0, 1)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, w, 0, h, -1, 1)
        return drv, gpu

    def texture(drv):
        tex = bytes([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
        drv.glGenTextures(1, [7])
        drv.glBindTexture(GL_TEXTURE_2D, 7)
        drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, tex)
        drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
        drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
        drv.glEnable(GL_TEXTURE_2D)
        drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_REPLACE)

    for replace in (True, False):
        drv, gpu = setup()
        texture(drv)
        drv.glEnable(GL_POINT_SPRITE_OES)
        drv.glTexEnvi(GL_POINT_SPRITE_OES, GL_COORD_REPLACE_OES, 1 if replace else 0)
        drv.glPointSize(16.0)
        drv.glTexCoord2f(0.75, 0.25)                    # texel (1, 0): green
        drv.glBegin(GL_POINTS)
        drv.glVertex2f(16.0, 16.0)
        drv.glEnd()
        drv.end_frame()
        rows = gpu.read_framebuffer()                    # row 0 is the top one
        quads = [rgb(rows[12][12]), rgb(rows[12][20]), rgb(rows[20][12]), rgb(rows[20][20])]
        if replace:
            assert quads == [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)], quads
        else:
            assert quads == [(0, 255, 0)] * 4, quads
        assert rgb(rows[7][16]) == (0, 0, 0) and rgb(rows[8][16]) != (0, 0, 0)    # 16 pixels: rows 8 to 23

    # the corner coordinates: q = r / size, 1/2 -+ q, as the packed vertices carry them
    drv, gpu = setup()
    texture(drv)
    drv.glEnable(GL_POINT_SPRITE_OES)
    drv.glTexEnvi(GL_POINT_SPRITE_OES, GL_COORD_REPLACE_OES, 1)
    drv.glPointSize(8.0)
    drv.glBegin(GL_POINTS)
    drv.glVertex2f(16.0, 16.0)
    drv.glEnd()
    v = drv.pending[0]
    s0, t0 = struct.unpack("<2f", v[20:28])
    assert (s0, t0) == (0.0, 0.0)                       # the top left corner (cull flip off)

    # sizes from the array in glDrawArrays, glPointSize's in glArrayElement
    drv, gpu = setup(64, 16)
    drv.glPointSize(2.0)
    pos = struct.pack("<6f", 8, 8, 24, 8, 40, 8)
    sizes = struct.pack("<3f", 2.0, 6.0, 10.0)
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glVertexPointer(2, GL_FLOAT, 0, pos)
    drv.glEnableClientState(GL_POINT_SIZE_ARRAY_OES)
    drv.glPointSizePointerOES(GL_FLOAT, 0, sizes)
    drv.glColor4f(1, 1, 1, 1)
    drv.glDrawArrays(GL_POINTS, 0, 3)
    drv.glBegin(GL_POINTS)
    drv.glArrayElement(2)                               # at x 40 again, at glPointSize's 2
    drv.glEnd()
    drv.end_frame()
    rows = gpu.read_framebuffer()
    lit = [sum(1 for x in range(x0, x0 + 16) if rgb(rows[8][x]) != (0, 0, 0)) for x0 in (0, 16, 32)]
    assert lit == [2, 6, 10], lit

    # a point whose centre is outside the viewport but whose square reaches in is drawn, cut at the
    # edge (it slides off); one whose square lies wholly outside is not packed (D53)
    drv, gpu = setup(32, 32)
    drv.glPointSize(10.0)
    drv.glColor4f(1, 1, 1, 1)
    drv.glBegin(GL_POINTS)
    drv.glVertex2f(-1.0, 16.0)                          # 4 of its 10 columns in the window
    drv.glVertex2f(-6.0, 4.0)                           # wholly outside
    drv.glEnd()
    assert len(drv.pending) == 6                        # one square packed
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[15][1]) == (255, 255, 255) and rgb(rows[15][5]) == (0, 0, 0)


def test_arrays_draw_elements_and_texture():
    drv, gpu = make(32, 32)
    drv.glClearColor(0, 0, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    # 2x2 RGBA texture, nearest
    tex = bytes([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
    drv.glGenTextures(1, [7])
    drv.glBindTexture(GL_TEXTURE_2D, 7)
    drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, tex)
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
    drv.glEnable(GL_TEXTURE_2D)
    drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_REPLACE)
    verts = struct.pack("<8f", 0, 0, 32, 0, 32, 32, 0, 32)
    uvs = struct.pack("<8f", 0, 0, 1, 0, 1, 1, 0, 1)
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glEnableClientState(GL_TEXTURE_COORD_ARRAY)
    drv.glVertexPointer(2, GL_FLOAT, 0, verts)
    drv.glTexCoordPointer(2, GL_FLOAT, 0, uvs)
    drv.glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, struct.pack("<6H", 0, 1, 2, 0, 2, 3))
    st = drv.end_frame()
    rows = gpu.read_framebuffer()
    # GL t=0 is the first texel row -> at the bottom of the screen (y up)
    assert rgb(rows[28][4]) == (255, 0, 0) and rgb(rows[28][28]) == (0, 255, 0)
    assert rgb(rows[4][4]) == (0, 0, 255) and rgb(rows[4][28]) == (255, 255, 255)
    assert st["tex_uploads"] == 1 and st["draws"] == 1


def test_texsubimage_copy_on_write_within_frame():
    """A texture modified after a draw in the same frame must not change that draw."""
    drv, gpu = make(32, 16)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 16, -1, 1)
    drv.glGenTextures(1, [1])
    drv.glBindTexture(GL_TEXTURE_2D, 1)
    drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 1, 1, 0, GL_RGB, GL_UNSIGNED_BYTE, bytes([255, 0, 0]))
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
    drv.glEnable(GL_TEXTURE_2D)
    drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_REPLACE)
    drv.glRectf(0, 0, 16, 16)
    drv.glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 1, 1, GL_RGB, GL_UNSIGNED_BYTE, bytes([0, 0, 255]))
    drv.glRectf(16, 0, 32, 16)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[8][4]) == (255, 0, 0) and rgb(rows[8][24]) == (0, 0, 255)


def test_display_list_and_flat_shading():
    drv, gpu = make(32, 32)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    lst = drv.glGenLists(1)
    drv.glNewList(lst, GL_COMPILE)
    drv.glBegin(GL_TRIANGLES)
    drv.glColor3f(1, 0, 0)
    drv.glVertex2f(0, 0)
    drv.glColor3f(0, 1, 0)
    drv.glVertex2f(32, 0)
    drv.glColor3f(0, 0, 1)
    drv.glVertex2f(0, 32)
    drv.glEnd()
    drv.glEndList()
    drv.glShadeModel(GL_FLAT)
    drv.glCallList(lst)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[30][2]) == (0, 0, 255) and rgb(rows[30][20]) == (0, 0, 255)
    drv.glShadeModel(GL_SMOOTH)
    drv.glCallList(lst)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[30][2])[0] > 200          # red corner now red


def test_display_list_keeps_array_draws_as_compiled():
    """An array draw compiled into a list holds the arrays' values of that moment (OpenGL 1.5,
    section 5.4; SPEC D30): the list draws them after the arrays have changed and been disabled,
    for glDrawArrays and for glDrawElements, the same as the draw made directly."""
    tri = struct.pack("<6f", 2, 2, 30, 2, 2, 30)
    red = bytes([255, 0, 0, 255] * 3)
    other = struct.pack("<6f", 0, 0, 1, 0, 0, 1)
    for elements in (False, True):
        pics = []
        for listed in (False, True):
            drv, gpu = make(32, 32)
            drv.glMatrixMode(GL_PROJECTION)
            drv.glLoadIdentity()
            drv.glOrtho(0, 32, 0, 32, -1, 1)
            drv.glEnableClientState(GL_VERTEX_ARRAY)
            drv.glEnableClientState(GL_COLOR_ARRAY)
            drv.glVertexPointer(2, GL_FLOAT, 0, tri)
            drv.glColorPointer(4, GL_UNSIGNED_BYTE, 0, red)

            def draw():
                if elements:
                    drv.glDrawElements(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, struct.pack("<3H", 0, 1, 2))
                else:
                    drv.glDrawArrays(GL_TRIANGLES, 0, 3)
            if listed:
                lst = drv.glGenLists(1)
                drv.glNewList(lst, GL_COMPILE)
                draw()
                drv.glEndList()
                drv.glVertexPointer(2, GL_FLOAT, 0, other)
                drv.glDisableClientState(GL_COLOR_ARRAY)
                drv.glColor3f(0, 0, 1)
                drv.glCallList(lst)
            else:
                draw()
            drv.end_frame()
            pics.append(gpu.read_framebuffer())
        assert pics[0] == pics[1]
        assert rgb(pics[1][28][4]) == (255, 0, 0)


def test_display_list_keeps_color_calls():
    """Every color call in a list goes into it: glColor3f and the byte form color a quad drawn
    after another current color (the C driver lost them before 0.5.25)."""
    drv, gpu = make(32, 32)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    lst = drv.glGenLists(1)
    drv.glNewList(lst, GL_COMPILE)
    drv.glBegin(GL_TRIANGLES)
    drv.glColor3f(0, 1, 0)
    drv.glVertex2f(0, 0), drv.glVertex2f(16, 0), drv.glVertex2f(0, 16)
    drv.glEnd()
    drv.glColor4ub(0, 0, 255, 255)
    drv.glBegin(GL_TRIANGLES)
    drv.glVertex2f(16, 16), drv.glVertex2f(32, 16), drv.glVertex2f(16, 32)
    drv.glEnd()
    drv.glEndList()
    drv.glColor3f(1, 0, 1)
    drv.glCallList(lst)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[31 - 2][2]) == (0, 255, 0)
    assert rgb(rows[31 - 18][18]) == (0, 0, 255)


def test_lines_and_points_are_not_culled():
    """GL culls polygons only: a line and a point are drawn whatever glCullFace and glFrontFace
    say (SPEC D31; a line's quad is counter-clockwise, and culling back faces with GL_CW took every
    line away). With both faces culled no winding of the quad gets through: not tested."""
    for cull in (GL_BACK, GL_FRONT):
        for front in (GL_CCW, GL_CW):
            drv, gpu = make(32, 32)
            drv.glMatrixMode(GL_PROJECTION)
            drv.glLoadIdentity()
            drv.glOrtho(0, 32, 0, 32, -1, 1)
            drv.glEnable(GL_CULL_FACE)
            drv.glCullFace(cull)
            drv.glFrontFace(front)
            drv.glColor3f(1, 1, 1)
            drv.glLineWidth(2)
            drv.glBegin(GL_LINES)
            drv.glVertex2f(2, 8), drv.glVertex2f(30, 8)
            drv.glEnd()
            drv.glPointSize(4)
            drv.glBegin(GL_POINTS)
            drv.glVertex2f(16, 24)
            drv.glEnd()
            drv.end_frame()
            rows = gpu.read_framebuffer()
            assert rgb(rows[31 - 8][16]) == (255, 255, 255), (cull, front, "line")
            assert rgb(rows[31 - 24][16]) == (255, 255, 255), (cull, front, "point")


def test_polygon_mode_lines_points_and_culling():
    """glPolygonMode (SPEC D32): GL_LINE draws a polygon's edges and not its inside or a quad's
    diagonal, GL_POINT its corners; each face has its own mode, and a polygon drawn as lines is
    culled as a polygon (GL culls before it applies the mode)."""
    def draw(face_mode, front=GL_CCW, cull=False, ccw_quad=True, point=False):
        drv, gpu = make(32, 32)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 32, 0, 32, -1, 1)
        for face, mode in face_mode:
            drv.glPolygonMode(face, mode)
        drv.glFrontFace(front)
        if cull:
            drv.glEnable(GL_CULL_FACE)
        if point:
            drv.glPointSize(3)
        drv.glColor3f(1, 1, 1)
        corners = [(4, 4), (28, 4), (28, 28), (4, 28)]
        if not ccw_quad:
            corners.reverse()
        drv.glBegin(GL_QUADS)
        for x, y in corners:
            drv.glVertex2f(x, y)
        drv.glEnd()
        drv.end_frame()
        rows = gpu.read_framebuffer()
        # a pixel at (x, y) or beside it (a one-pixel line at x = 4 lights the pixel left of it)
        return lambda x, y: any(rgb(rows[31 - yy][xx]) == (255, 255, 255)
                                for xx in (x - 1, x, x + 1) for yy in (y - 1, y, y + 1))
    lit = draw([(GL_FRONT_AND_BACK, GL_LINE)])
    assert lit(16, 4) and lit(4, 16) and lit(28, 16) and lit(16, 28)      # the four edges
    assert not lit(16, 16) and not lit(12, 12)                          # no inside, no diagonal
    lit = draw([(GL_FRONT_AND_BACK, GL_POINT)], point=True)
    assert lit(4, 4) and lit(28, 28) and not lit(16, 4) and not lit(16, 16)
    lit = draw([(GL_FRONT, GL_FILL), (GL_BACK, GL_LINE)])                # counter-clockwise: front
    assert lit(16, 16)
    lit = draw([(GL_FRONT, GL_FILL), (GL_BACK, GL_LINE)], ccw_quad=False)  # clockwise: back
    assert lit(16, 4) and not lit(16, 16)
    lit = draw([(GL_FRONT_AND_BACK, GL_LINE)], cull=True, ccw_quad=False)  # a back face, culled
    assert not lit(16, 4) and not lit(4, 16)
    lit = draw([(GL_FRONT_AND_BACK, GL_LINE)], cull=True, front=GL_CW, ccw_quad=False)
    assert lit(16, 4)


def test_list_base_and_lists_called_while_compiling():
    """glListBase's number is added to glCallLists' names when the call runs, and is part of
    glPushAttrib's GL_LIST_BIT. A list called while another is compiled and carried out
    (GL_COMPILE_AND_EXECUTE) is drawn then and once each time the other is called: the other holds
    the call, not the inner list's calls as well (it did, and drew the inner one twice)."""
    drv, gpu = make(32, 32)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    drv.glEnable(GL_BLEND)
    drv.glBlendFunc(GL_ONE, GL_ONE)             # a square drawn twice is twice as bright
    base = drv.glGenLists(3)
    for i in range(3):
        drv.glNewList(base + i, GL_COMPILE)
        drv.glColor3f(0.25, 0.25, 0.25)
        drv.glRectf(8 * i, 0, 8 * i + 8, 8)
        drv.glEndList()

    def squares():
        drv.end_frame()
        rows = gpu.read_framebuffer()
        return [round(rgb(rows[28][8 * i + 4])[0] / 64) for i in range(3)]     # row 0 is the top one

    drv.glListBase(base)
    drv.glCallLists(2, GL_UNSIGNED_BYTE, bytes([0, 2]))
    assert squares() == [1, 0, 1]
    # compiled without a base of its own: the base of the moment it is called at
    text = drv.glGenLists(1)
    drv.glNewList(text, GL_COMPILE)
    drv.glCallLists(1, GL_UNSIGNED_BYTE, bytes([0]))
    drv.glEndList()
    drv.glListBase(base + 2)
    drv.glCallList(text)
    assert squares() == [0, 0, 1]
    drv.glPushAttrib(GL_LIST_BIT)
    drv.glListBase(base + 1)
    drv.glCallList(text)
    drv.glPopAttrib()
    drv.glCallList(text)
    assert squares() == [0, 1, 1]
    # compiled and carried out, with a list and a rectangle inside: once now, once at each call
    outer = drv.glGenLists(1)
    drv.glNewList(outer, GL_COMPILE_AND_EXECUTE)
    drv.glCallList(base + 1)
    drv.glRectf(0, 0, 8, 8)
    drv.glCallLists(1, GL_UNSIGNED_BYTE, bytes([0]))
    drv.glEndList()
    assert squares() == [1, 1, 1]
    drv.glCallList(outer)
    assert squares() == [1, 1, 1]


def test_fog_coordinate():
    """With GL_FOG_COORDINATE_SOURCE at GL_FOG_COORDINATE a vertex's fog comes from its fog
    coordinate (glFogCoord, or the fog coordinate array) in place of its depth: two squares at
    one depth, one coordinate near the fog's start and one near its end, and the same squares
    fogged alike by the depth."""
    drv, gpu = make(32, 32)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    drv.glEnable(GL_FOG)
    drv.glFogi(GL_FOG_MODE, GL_LINEAR_FOG)
    drv.glFogf(GL_FOG_START, 0.0)
    drv.glFogf(GL_FOG_END, 10.0)
    drv.glFogfv(GL_FOG_COLOR, [1.0, 1.0, 1.0, 1.0])
    drv.glColor3f(0, 0, 0)

    def squares(coords):
        for i, c in enumerate(coords):
            if c is not None:
                drv.glFogCoordf(c)
            drv.glRectf(16 * i, 0, 16 * i + 16, 16)
        drv.end_frame()
        rows = gpu.read_framebuffer()
        return [rgb(rows[24][16 * i + 8])[0] for i in range(2)]

    by_depth = squares([2.0, 8.0])              # the source is the depth: the coordinates do nothing
    assert by_depth[0] == by_depth[1]
    drv.glFogi(GL_FOG_COORDINATE_SOURCE, GL_FOG_COORDINATE)
    near, far = squares([2.0, -8.0])            # black under white fog: 20 % and 80 % of it
    assert abs(near - 51) <= 1 and abs(far - 204) <= 1
    # the array, a coordinate a vertex: the left square's from 0 at its left edge to 10 at its right
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glEnableClientState(GL_FOG_COORDINATE_ARRAY)
    drv.glVertexPointer(2, GL_FLOAT, 0, struct.pack("<8f", 0, 0, 16, 0, 16, 16, 0, 16))
    drv.glFogCoordPointer(GL_FLOAT, 0, struct.pack("<4f", 0, 10, 10, 0))
    drv.glDrawArrays(GL_TRIANGLE_FAN, 0, 4)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    left, right = rgb(rows[24][2])[0], rgb(rows[24][13])[0]
    assert left < 60 and right > 190 and left < rgb(rows[24][8])[0] < right
    drv.glFogi(GL_FOG_COORDINATE_SOURCE, GL_FRAGMENT_DEPTH)
    drv.glDrawArrays(GL_TRIANGLE_FAN, 0, 4)
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[24][2])[0] == rgb(rows[24][13])[0]


def test_fog_at_clipped_vertices_and_flat_shading():
    """Black GL_EXP fog on a white floor that runs from behind the eye far into the distance (D50):
    the vertices clipping makes at the near plane take the fog of their own distance, and a
    flat-shaded floor keeps each corner's own fog (GL flattens the color alone; PrBoom+ draws
    everything flat-shaded), so the floor in front of the eye is lit, as per-pixel fog gives, and
    darkens into the distance. Before both drivers drew it dark: the corner behind the eye 40 units
    away (|z| = 40), and under flat shading the far provoking corner's fog on the whole triangle."""
    W, H, D = 64, 48, 0.03

    def floor(flat):
        drv, gpu = make(W, H)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.gluPerspective(90, W / H, 1.0, 200.0)
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()
        drv.glEnable(GL_FOG)
        drv.glFogi(GL_FOG_MODE, GL_EXP)
        drv.glFogf(GL_FOG_DENSITY, D)
        drv.glFogfv(GL_FOG_COLOR, [0, 0, 0, 1])
        drv.glShadeModel(GL_FLAT if flat else GL_SMOOTH)
        drv.glColor4f(1, 1, 1, 1)
        drv.glBegin(GL_QUADS)
        for x, z in ((-50, 40), (50, 40), (50, -60), (-50, -60)):
            drv.glVertex3f(x, -1, z)
        drv.glEnd()
        drv.end_frame()
        return gpu.read_framebuffer()

    for flat in (False, True):
        rows = floor(flat)
        for y in (47, 40, 34):
            depth = 1 / (2 * (y + 0.5) / H - 1)          # the floor's eye depth on row y (eye height 1)
            want = 255 * math.exp(-D * depth)
            got = rgb(rows[y][32])[0]
            assert want - 2 <= got <= want + 8, (flat, y, got, want)
        assert rgb(rows[26][32])[0] < rgb(rows[47][32])[0] - 20     # darker into the distance


def test_points_lines_fog_and_scissor():
    drv, gpu = make(32, 32)
    drv.glClearColor(0, 0, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 32, 0, 32, -1, 1)
    drv.glPointSize(4)
    drv.glColor3f(1, 1, 0)
    drv.glBegin(GL_POINTS)
    drv.glVertex2f(8, 8)
    drv.glEnd()
    drv.glLineWidth(2)
    drv.glBegin(GL_LINES)
    drv.glVertex2f(16, 2)
    drv.glVertex2f(16, 30)
    drv.glEnd()
    drv.glEnable(GL_SCISSOR_TEST)
    drv.glScissor(24, 0, 8, 8)                # GL: bottom-right 8x8
    drv.glEnable(GL_FOG)
    drv.glFogi(GL_FOG_MODE, GL_LINEAR_FOG)
    drv.glFogf(GL_FOG_START, 0.0)
    drv.glFogf(GL_FOG_END, 1.0)
    drv.glFogfv(GL_FOG_COLOR, [0, 1, 0, 1])
    drv.glColor3f(1, 0, 0)
    drv.glRectf(0, 0, 32, 32)                 # z = 0 -> fog factor 1 -> no fog in ortho (eye z=0)
    st = drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[24][8]) == (255, 255, 0)             # point (GL y=8 -> screen row 24)
    assert rgb(rows[16][16]) == (255, 255, 0)            # line
    assert rgb(rows[28][28]) == (255, 0, 0)              # scissored rect, bottom-right
    assert rgb(rows[4][4]) == (0, 0, 0)                  # outside the scissor
    assert st["points"] == 1 and st["lines"] == 1


def test_stats_and_bin_only_mode():
    drv, gpu = make(64, 64, msaa=True)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 64, 0, 64, -1, 1)
    for i in range(10):
        drv.glRectf(i * 6, 0, i * 6 + 5, 64)
    st = drv.end_frame(render=False)
    assert st["triangles_out"] == 20 and st["draws"] == 1
    assert st["bins"]["tiles"] == 4 and st["bins"]["records"] > 20


def test_intensity_texture_has_alpha():
    """GL_INTENSITY4 uploaded from LUMINANCE data (DXX-Rebirth fonts): alpha = intensity."""
    drv, gpu = make(16, 16)
    drv.glClearColor(0, 0, 1, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 16, 0, 16, -1, 1)
    drv.glGenTextures(1, [3])
    drv.glBindTexture(GL_TEXTURE_2D, 3)
    drv.glTexImage2D(GL_TEXTURE_2D, 0, 0x804A, 2, 1, 0, GL_LUMINANCE, GL_UNSIGNED_BYTE, bytes([0, 255]))
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
    drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
    drv.glEnable(GL_TEXTURE_2D)
    drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_MODULATE)
    drv.glEnable(GL_BLEND)
    drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
    drv.glColor4f(1, 1, 1, 1)
    drv.glBegin(GL_QUADS)
    drv.glTexCoord2f(0, 0); drv.glVertex2f(0, 0)
    drv.glTexCoord2f(1, 0); drv.glVertex2f(16, 0)
    drv.glTexCoord2f(1, 1); drv.glVertex2f(16, 16)
    drv.glTexCoord2f(0, 1); drv.glVertex2f(0, 16)
    drv.glEnd()
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[8][3]) == (0, 0, 255)          # intensity 0: transparent, background shows
    assert rgb(rows[8][12]) == (255, 255, 255)     # intensity 255: opaque white


def test_point_distance_attenuation_and_size_clamp():
    """glPointParameter: derived size = size / sqrt(a + b d + c d^2) with d the eye-space distance,
    clamped to [min, max] (what Quake II's gl1 renderer uses for particles)."""
    drv, gpu = make(32, 32)
    drv.glClearColor(0, 0, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(-16, 16, -16, 16, -20, 20)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    drv.glTranslatef(0, 0, -10)
    drv.glPointSize(8)
    drv.glPointParameterfv(GL_POINT_DISTANCE_ATTENUATION, [0.0, 0.0, 0.04])
    drv.glColor3f(1, 1, 0)
    drv.glBegin(GL_POINTS)
    drv.glVertex2f(0, 0)                   # eye (0, 0, -10): d = 10, derived 8 / sqrt(4) = 4 -> x, y in [14, 18)
    drv.glEnd()
    drv.glPointParameterf(GL_POINT_SIZE_MIN, 6)
    drv.glBegin(GL_POINTS)
    drv.glVertex2f(0, 8)                   # d = 12.8, derived 3.1, clamped up to 6 -> x in [13, 19), rows 5..10
    drv.glEnd()
    st = drv.end_frame()
    rows = gpu.read_framebuffer()
    on, off = (255, 255, 0), (0, 0, 0)
    assert rgb(rows[16][14]) == on and rgb(rows[16][17]) == on and rgb(rows[14][14]) == on and rgb(rows[17][17]) == on
    assert rgb(rows[16][13]) == off and rgb(rows[16][18]) == off and rgb(rows[13][16]) == off and rgb(rows[18][16]) == off
    assert rgb(rows[8][13]) == on and rgb(rows[8][18]) == on and rgb(rows[5][16]) == on and rgb(rows[10][16]) == on
    assert rgb(rows[8][12]) == off and rgb(rows[8][19]) == off and rgb(rows[4][16]) == off and rgb(rows[11][16]) == off
    assert st["points"] == 2 and "gpu_zkill_pixels" in st


def test_stencil_func_compares_ref_with_stencil():
    """GL's stencil test is ref OP stencil (GL_LESS passes where ref < stencil), the GPU's stencil OP
    ref (SPEC 9.10.3, D22): Warzone 2100 darkens its shadows with GL_LESS against 0."""
    drv, gpu = make()
    drv.glClearColor(0.0, 0.0, 0.0, 1.0)
    drv.glClearStencil(0)
    drv.glClear(GL_COLOR_BUFFER_BIT | GL_STENCIL_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 64, 0, 48, -1, 1)
    drv.glEnable(GL_STENCIL_TEST)
    drv.glColorMask(False, False, False, False)
    drv.glStencilFunc(GL_ALWAYS, 1, 0xFF)
    drv.glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE)
    tri_immediate(drv, [(0, 0, 0), (64, 0, 0), (0, 48, 0)])                 # stencil 1 bottom-left
    drv.glColorMask(True, True, True, True)
    drv.glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP)
    drv.glStencilFunc(GL_LESS, 0, 0xFF)                                      # 0 < stencil: inside
    tri_immediate(drv, [(0, 0, 0), (64, 0, 0), (64, 48, 0)], (1, 0, 0, 1))
    tri_immediate(drv, [(0, 0, 0), (64, 48, 0), (0, 48, 0)], (1, 0, 0, 1))
    drv.glStencilFunc(GL_GREATER, 1, 0xFF)                                   # 1 > stencil: outside
    tri_immediate(drv, [(0, 0, 0), (64, 0, 0), (64, 48, 0)], (0, 0, 1, 1))
    tri_immediate(drv, [(0, 0, 0), (64, 48, 0), (0, 48, 0)], (0, 0, 1, 1))
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[40][4]) == (255, 0, 0)          # bottom-left (GL y up): stencil 1
    assert rgb(rows[2][60]) == (0, 0, 255)          # top-right: stencil 0


def test_draws_cut_to_the_viewport_clears_not():
    """GL clips to the view volume, whose sides are the viewport's edges; the driver leaves x and y
    to the guard band, so the scissor registers are cut to the viewport for draws (SPEC D26). A
    clear goes by the scissor alone."""
    drv, gpu = make(64, 48)
    drv.glClearColor(0, 0, 1, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
    # a letterbox: the middle 64 x 24, and a triangle that reaches far past every edge of it
    drv.glViewport(0, 12, 64, 24)
    tri_immediate(drv, [(-9, -9, 0), (9, -9, 0), (0, 9, 0)], (1, 0, 0, 1))
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[24][32]) == (255, 0, 0)       # inside the viewport
    assert rgb(rows[12][32]) == (255, 0, 0) and rgb(rows[35][32]) == (255, 0, 0)   # its first and last row
    assert rgb(rows[11][32]) == (0, 0, 255) and rgb(rows[36][32]) == (0, 0, 255)   # the bars: the clear's
    assert rgb(rows[2][32]) == (0, 0, 255) and rgb(rows[45][3]) == (0, 0, 255)
    # the viewport still set: a clear takes the whole window, the next draw the viewport again
    drv.glClearColor(0, 1, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    tri_immediate(drv, [(-9, -9, 0), (9, -9, 0), (0, 9, 0)], (1, 1, 0, 1))
    # with the scissor: the draw in the part both hold, the clear in the scissor's box whole
    drv.glEnable(GL_SCISSOR_TEST)
    drv.glScissor(0, 0, 16, 48)                   # the left 16 columns, every row
    drv.glClearColor(1, 0, 1, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    tri_immediate(drv, [(-9, -9, 0), (9, -9, 0), (0, 9, 0)], (1, 1, 1, 1))
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[2][40]) == (0, 255, 0) and rgb(rows[45][40]) == (0, 255, 0)    # the first clear, the bars
    assert rgb(rows[24][40]) == (255, 255, 0)     # the first draw, right of the scissor
    assert rgb(rows[2][8]) == (255, 0, 255) and rgb(rows[45][8]) == (255, 0, 255)  # the second clear, past the viewport
    assert rgb(rows[24][8]) == (255, 255, 255)    # the second draw: the scissor's box within the viewport
    # the whole window again: the registers follow the viewport back
    drv.glDisable(GL_SCISSOR_TEST)
    drv.glViewport(0, 0, 64, 48)
    tri_immediate(drv, [(-9, -9, 0), (9, -9, 0), (0, 9, 0)], (0, 1, 1, 1))
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[2][32]) == (0, 255, 255) and rgb(rows[45][60]) == (0, 255, 255)


def test_tex16_stores_mipmapped_textures_in_16_bits():
    """tex16 (the C driver's PND_TEX16): a mipmapped texture the application left at 32 bits is
    stored in 16, by what its levels hold: RGB565 without an alpha, RGBA5551 with an alpha of 0 or
    255, any other alpha as it is with 1 and RGBA4444 with 2; a texture without mipmaps and the
    switch off change nothing. The picture stays within the formats' steps."""
    def frame(tex16):
        gpu = Gpu(Memory(16 << 20))
        drv = Driver(gpu, 64, 48, FB, VR, TH, FENCE, msaa=False, tex16=tex16)
        drv.glClearColor(0, 0, 0, 1)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 64, 0, 48, -1, 1)
        drv.glEnable(GL_TEXTURE_2D)
        drv.glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_REPLACE)
        fmts = []
        # internal format, alpha of texel i, mipmaps
        kinds = [(GL_RGB, lambda i: 255, True), (GL_RGBA, lambda i: 255, True), (GL_RGBA, lambda i: 255 * (i & 1), True),
                 (GL_RGBA, lambda i: 16 * i + 7, True), (GL_RGBA, lambda i: 255, False)]
        for n, (internal, alpha, mips) in enumerate(kinds):
            drv.glBindTexture(GL_TEXTURE_2D, n + 1)
            size, lvl = 4, 0
            while size >= 1:
                tex = b"".join(bytes([37 * i & 255, 255 - 13 * i, 101 + 9 * i & 255, alpha(i)]) for i in range(size * size))
                drv.glTexImage2D(GL_TEXTURE_2D, lvl, internal, size, size, 0, GL_RGBA, GL_UNSIGNED_BYTE, tex)
                size, lvl = size // 2, lvl + 1
                if not mips:
                    break
            drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR if mips else GL_LINEAR)
            drv.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
            x = 12 * n
            drv.glBegin(GL_QUADS)
            drv.glTexCoord2f(0, 0); drv.glVertex2f(x, 0)
            drv.glTexCoord2f(1, 0); drv.glVertex2f(x + 12, 0)
            drv.glTexCoord2f(1, 1); drv.glVertex2f(x + 12, 48)
            drv.glTexCoord2f(0, 1); drv.glVertex2f(x, 48)
            drv.glEnd()
            t = drv._tex()
            fmts.append((t.desc.fmt, t.desc.levels, t.fmt))
        drv.end_frame()
        return fmts, gpu.read_framebuffer()

    f0, p0 = frame(0)
    f1, p1 = frame(1)
    f2, p2 = frame(2)
    A, B, C, D = S.FMT_RGBA8888, S.FMT_RGB565, S.FMT_RGBA5551, S.FMT_RGBA4444
    assert [f[0] for f in f0] == [A, A, A, A, A]
    assert [f[0] for f in f1] == [B, B, C, A, A]
    assert [f[0] for f in f2] == [B, B, C, D, A]
    for f in (f1, f2):
        assert [x[1] for x in f] == [x[1] for x in f0]         # the levels
        assert all(x[2] == A for x in f)                        # the texture's own format stays
    def worst(p, q):
        return max(abs(a - b) for r, s in zip(p, q) for x, y in zip(r, s) for a, b in zip(rgb(x), rgb(y)))
    assert 0 < worst(p0, p1) <= 8
    assert worst(p1, p2) <= 17 and p1 != p2


def _gl_line_pixels(x0, y0, x1, y1, width):
    """GL's single-sampled line from pixel centre (x0, y0) to pixel centre (x1, y1), window
    coordinates: along the major axis from the first pixel up to the last (not drawn), in each
    column (row) the width's pixels around the line; columns where the line runs exactly between
    two pixels are left out (GL leaves the choice to the implementation)."""
    px, ties = set(), set()
    dx, dy = x1 - x0, y1 - y0
    xmajor = abs(dx) >= abs(dy)
    n = abs(dx) if xmajor else abs(dy)
    step = 1 if (dx if xmajor else dy) > 0 else -1
    for i in range(n):
        if xmajor:
            u = x0 + i * step
            num = (u - x0) * dy                       # the minor coordinate, times dx
            v2 = 2 * y0 * dx + 2 * num                # 2 * dx * v
            den = dx
        else:
            u = y0 + i * step
            num = (u - y0) * dx
            v2 = 2 * x0 * dy + 2 * num
            den = dy
        # v = v2 / (2 * den); the pixel centre nearest it, a tie when v is exactly halfway
        v = v2 / (2 * den)
        c = v - (width - 1) / 2.0                     # the lowest of the width's pixels, unrounded
        lo = math.floor(c + 0.5)
        tie = abs(c - math.floor(c) - 0.5) < 1e-9
        for k in range(width):
            p = (u, lo + k) if xmajor else (lo + k, u)
            (ties if tie else px).add(p)
    return px, ties


def test_single_sampled_lines_follow_gls_rule():
    """SPEC D40: without multisampling a line is GL's single-sampled one: from its first pixel up
    to its last (not drawn), one pixel per column of the major axis (the width's for wider ones),
    in all eight directions; with multisampling the rectangle around the segment, as before."""
    W = H = 48
    cases = [(5, 10, 40, 21), (40, 21, 5, 10), (10, 5, 21, 40), (21, 40, 10, 5),
             (5, 40, 40, 30), (40, 30, 5, 40), (30, 5, 41, 42), (41, 42, 30, 5),
             (4, 24, 44, 24), (44, 24, 4, 24), (24, 4, 24, 44), (24, 44, 24, 4), (6, 6, 40, 40)]
    for width in (1, 3):
        for x0, y0, x1, y1 in cases:
            drv, gpu = make(W, H, msaa=False)
            drv.glClearColor(0, 0, 0, 1)
            drv.glClear(GL_COLOR_BUFFER_BIT)
            drv.glMatrixMode(GL_PROJECTION)
            drv.glLoadIdentity()
            drv.glOrtho(0, W, 0, H, -1, 1)
            drv.glLineWidth(width)
            drv.glColor3f(1, 1, 1)
            drv.glBegin(GL_LINES)
            drv.glVertex2f(x0 + 0.5, y0 + 0.5)
            drv.glVertex2f(x1 + 0.5, y1 + 0.5)
            drv.glEnd()
            drv.end_frame()
            rows = gpu.read_framebuffer()
            got = {(x, H - 1 - r) for r in range(H) for x in range(W) if rgb(rows[r][x])[0] > 128}
            want, ties = _gl_line_pixels(x0, y0, x1, y1, width)
            case = (width, x0, y0, x1, y1)
            assert want <= got, (case, sorted(want - got)[:6])
            assert not (got - want - ties), (case, sorted(got - want - ties)[:6])
    # multisampled: the rectangle around the segment (its last pixel half covered, drawn)
    drv, gpu = make(W, H, msaa=True)
    drv.glClearColor(0, 0, 0, 1)
    drv.glClear(GL_COLOR_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, W, 0, H, -1, 1)
    drv.glColor3f(1, 1, 1)
    drv.glBegin(GL_LINES)
    drv.glVertex2f(4.5, 24.5)
    drv.glVertex2f(44.5, 24.5)
    drv.glEnd()
    drv.end_frame()
    rows = gpu.read_framebuffer()
    assert rgb(rows[H - 1 - 24][44])[0] > 0


def test_single_sampled_lines_are_the_same_both_ways():
    """SPEC D40: without multisampling a line and its reverse draw the same pixels but at their
    two ends (the first drawn, the last not), also where a line runs within a 256th of a pixel of
    halfway between two (a screen saver's lines, drawn out and back with XOR); a closed
    out-and-back polyline under XOR leaves its turning point alone."""
    W, H = 96, 72
    GL_XOR = 0x1506

    def draw(segs, xor=False, cap=None):
        drv, gpu = make(W, H, msaa=False)
        drv.glClearColor(0, 0, 0, 1)
        drv.glClear(GL_COLOR_BUFFER_BIT)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, W, H, 0, -1, 1)                # X's y down, as jwxyz draws
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()
        drv.glTranslatef(0.5, 0.5, 0)
        if xor:
            drv.glEnable(GL_COLOR_LOGIC_OP)
            drv.glLogicOp(GL_XOR)
        drv.glColor3f(1, 1, 1)
        for strip in segs:
            drv.glBegin(GL_LINE_STRIP)
            for p in strip:
                drv.glVertex2f(*p)
            drv.glEnd()
        if cap:
            drv.glBegin(GL_POINTS)
            for p in cap:
                drv.glVertex2f(*p)
            drv.glEnd()
        drv.end_frame()
        rows = gpu.read_framebuffer()
        return {(x, r) for r in range(H) for x in range(W) if rgb(rows[r][x])[0] > 128}

    seed = 7
    lines = [((10, 4), (53, 99 - 20)), ((70, 10), (8, 60)), ((5, 30), (90, 37)), ((60, 2), (48, 70))]
    for _ in range(12):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        x0, y0 = seed % W, (seed >> 8) % H
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        x1, y1 = seed % W, (seed >> 8) % H
        if (x0, y0) != (x1, y1):
            lines.append(((x0, y0), (x1, y1)))
    for p0, p1 in lines:
        p0 = (p0[0], min(p0[1], H - 1))
        p1 = (p1[0], min(p1[1], H - 1))
        fwd, back = draw([[p0, p1]]), draw([[p1, p0]])
        assert fwd - back <= {p0}, (p0, p1, sorted(fwd - back))
        assert back - fwd <= {p1}, (p0, p1, sorted(back - fwd))
        assert p0 in fwd and p1 not in fwd, (p0, p1)
        # out and back with XOR, the last point drawn as X's cap: the turning point alone
        assert draw([[p0, p1, p0]], xor=True, cap=[p0]) == {p1}, (p0, p1)


def _packets(words):
    """The command words as (op, the header's a field, the words) packets."""
    from pinedra.commands import PACKET_WORDS
    out, i = [], 0
    while i < len(words):
        op = words[i] >> 24
        n = PACKET_WORDS[op]
        out.append((op, (words[i] >> 16) & 0xFF, words[i:i + n]))
        i += n
    return out


def test_a_read_ends_the_part_drawn_so_far():
    """SPEC §4.4, D41: a copy from the framebuffer in the middle of a frame ends the part drawn so
    far (a FRAME_END not shown, DISCARD as a frame's first part has it) and waits at the reads'
    fence; the frame's end then has no DISCARD, so the picture keeps both parts. With depth values
    in the part (the depth test and mask on) nothing ends early (the core keeps no depth across an
    end: the read takes the frame before); after a whole clear of the depth it ends again."""
    from pinedra.commands import OP_FRAME_END, OP_FENCE
    for case in ("plain", "depth", "depth cleared"):
        drv, gpu = make()
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(0, 64, 0, 48, -1, 1)
        drv.glBindTexture(GL_TEXTURE_2D, 1)
        drv.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)
        drv.glClearColor(0.0, 0.0, 0.0, 1.0)
        drv.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
        if case != "plain":
            drv.glEnable(GL_DEPTH_TEST)
        tri_immediate(drv, [(0, 0, 0), (32, 0, 0), (0, 48, 0)], (1, 0, 0, 1))      # left
        drv.glDisable(GL_DEPTH_TEST)
        if case == "depth cleared":
            drv.glClear(GL_DEPTH_BUFFER_BIT)
        drv.glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 0, 0, 16, 16)
        # right, into the left one's tile too: a frame's end with DISCARD would start that tile black
        tri_immediate(drv, [(16, 0, 0), (64, 0, 0), (64, 48, 0)], (0, 0, 1, 1))
        pk = _packets(drv.cw.words)
        ends = [a for op, a, _ in pk if op == OP_FRAME_END]
        fences = [w[1] for op, _, w in pk if op == OP_FENCE]
        if case == "depth":
            assert ends == [] and fences == [], (case, ends, fences)
        else:
            assert ends == [3] and fences == [drv.rfence_addr], (case, ends, fences)   # OFFSCREEN | DISCARD
        drv.end_frame()
        rows = gpu.read_framebuffer()
        assert rgb(rows[44][2]) == (255, 0, 0), case          # the first part's, kept in its tile
        assert rgb(rows[44][62]) == (0, 0, 255), case


def _rect_frame(setup, convert, msaa, w=40, h=24):
    """A frame with a draw before and a blended one after `setup`'s, as the driver draws it with
    window-filling rectangles as clears (SPEC 4.8) and without."""
    gpu = Gpu(Memory(16 << 20))
    drv = Driver(gpu, w, h, FB, VR, TH, FENCE, msaa=msaa)
    if not convert:
        drv._rect_clear = lambda mode, verts: False
    drv.glClearColor(0.2, 0.4, 0.6, 1.0)
    drv.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, w, 0, h, -1, 1)
    tri_immediate(drv, [(1.3, 1.1, 0), (w - 3.7, 2.2, 0), (5.1, h - 1.6, 0)], (0.9, 0.1, 0.3, 1))
    setup(drv, w, h)
    drv.glDisable(GL_SCISSOR_TEST)
    drv.glDisable(GL_DEPTH_TEST)
    drv.glDisable(GL_TEXTURE_2D)
    drv.glViewport(0, 0, w, h)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, w, 0, h, -1, 1)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()
    drv.glDisableClientState(GL_COLOR_ARRAY)
    drv.glEnable(GL_BLEND)
    drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
    tri_immediate(drv, [(2.6, 20.3, 0), (w - 1.2, 3.4, 0), (w - 6.9, h - 0.7, 0)], (0.1, 0.8, 0.5, 0.5))
    st = drv.end_frame()
    return gpu.read_framebuffer(), st


def _sdl_rects(drv, rects, mode=GL_TRIANGLES):
    """Rectangles as SDL2's OpenGL renderer draws them: y down, interleaved x, y and color bytes."""
    data = b""
    for (x0, y0, x1, y1, rgba) in rects:
        corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        order = [0, 1, 3, 1, 2, 3] if mode == GL_TRIANGLES else [0, 1, 3, 2] if mode == GL_TRIANGLE_STRIP else [0, 1, 2, 3]
        for k in order:
            data += struct.pack("<2f4B", corners[k][0], corners[k][1], *rgba)
    drv.glEnableClientState(GL_VERTEX_ARRAY)
    drv.glEnableClientState(GL_COLOR_ARRAY)
    drv.glVertexPointer(2, GL_FLOAT, 12, data)
    drv.glColorPointer(4, GL_UNSIGNED_BYTE, 12, data[8:])
    drv.glDrawArrays(mode, 0, len(data) // 12)


def _sdl_view(drv, w, h):
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, w, h, 0, 0, 1)
    drv.glMatrixMode(GL_MODELVIEW)
    drv.glLoadIdentity()


def test_window_filling_rectangles_drawn_as_clears():
    """A draw that is pairs of triangles each filling the window in one color, in a state that
    writes the color as it is, becomes a clear (SPEC 4.8, D46): the same bytes in every case, a
    clear only where the rule holds."""
    def sdl(rects, mode=GL_TRIANGLES, pre=None):
        def f(drv, w, h):
            _sdl_view(drv, w, h)
            if pre:
                pre(drv, w, h)
            _sdl_rects(drv, [r(w, h) if callable(r) else r for r in rects], mode)
        return f

    def full(rgba):
        return lambda w, h: (0, 0, w, h, rgba)

    def blend(drv, w, h):
        drv.glEnable(GL_BLEND)
        drv.glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)

    def rectf(drv, w, h):
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()
        drv.glColor4f(0.3, 0.5, 0.7, 1.0)
        drv.glRectf(-1, -1, 1, 1)

    def adjacent(drv, w, h):
        _sdl_view(drv, w, h)
        c = (40, 50, 60, 255)
        data = b"".join(struct.pack("<2f4B", x, y, *c) for (x, y) in
                        [(0, 0), (w, 0), (w, h), (0, 0), (w, 0), (0, h)])
        drv.glEnableClientState(GL_VERTEX_ARRAY)
        drv.glEnableClientState(GL_COLOR_ARRAY)
        drv.glVertexPointer(2, GL_FLOAT, 12, data)
        drv.glColorPointer(4, GL_UNSIGNED_BYTE, 12, data[8:])
        drv.glDrawArrays(GL_TRIANGLES, 0, 6)

    def two_colors(drv, w, h):
        _sdl_view(drv, w, h)
        data = b"".join(struct.pack("<2f4B", x, y, *c) for (x, y, c) in
                        [(0, 0, (1, 2, 3, 255)), (w, 0, (1, 2, 3, 255)), (0, h, (1, 2, 3, 255)),
                         (w, 0, (1, 2, 3, 255)), (w, h, (1, 2, 4, 255)), (0, h, (1, 2, 3, 255))])
        drv.glEnableClientState(GL_VERTEX_ARRAY)
        drv.glEnableClientState(GL_COLOR_ARRAY)
        drv.glVertexPointer(2, GL_FLOAT, 12, data)
        drv.glColorPointer(4, GL_UNSIGNED_BYTE, 12, data[8:])
        drv.glDrawArrays(GL_TRIANGLES, 0, 6)

    def wide_view(drv, w, h):
        drv.glViewport(-10, -6, w + 20, h + 12)
        drv.glMatrixMode(GL_PROJECTION)
        drv.glLoadIdentity()
        drv.glOrtho(-10, w + 10, h + 6, -6, 0, 1)
        drv.glMatrixMode(GL_MODELVIEW)
        drv.glLoadIdentity()

    cases = [
        ("three rectangles, the last one's color", True,
         sdl([full((0, 0, 0, 255)), full((10, 20, 30, 255)), full((200, 100, 50, 255))])),
        ("blended, alpha 255", True, sdl([full((70, 80, 90, 255))], pre=blend)),
        ("blended, alpha 200", False, sdl([full((70, 80, 90, 200))], pre=blend)),
        ("glRectf over the view volume", True, rectf),
        ("a strip", True, sdl([full((5, 250, 5, 255))], GL_TRIANGLE_STRIP)),
        ("quads", True, sdl([full((9, 9, 9, 255)), full((99, 1, 199, 255))], GL_QUADS)),
        ("1/32 px off the corners", True, sdl([lambda w, h: (-1 / 32, 1 / 32, w + 1 / 32, h - 1 / 32, (33, 66, 99, 255))])),
        ("1/8 px inside", False, sdl([lambda w, h: (0.125, 0, w, h, (33, 66, 99, 255))])),
        ("one column short", False, sdl([lambda w, h: (0, 0, w - 1, h, (33, 66, 99, 255))])),
        ("a pair whose left-out corners are adjacent", False, adjacent),
        ("two colors in a pair", False, two_colors),
        ("depth test on", False, sdl([full((1, 2, 3, 255))], pre=lambda d, w, h: d.glEnable(GL_DEPTH_TEST))),
        ("texturing on", False, sdl([full((1, 2, 3, 255))], pre=lambda d, w, h: d.glEnable(GL_TEXTURE_2D))),
        ("color mask", False, sdl([full((1, 2, 3, 255))], pre=lambda d, w, h: d.glColorMask(1, 0, 1, 1))),
        ("a scissor box", True, sdl([full((150, 160, 170, 255))],
                                    pre=lambda d, w, h: (d.glEnable(GL_SCISSOR_TEST), d.glScissor(5, 3, 20, 10)))),
        ("a viewport wider than the window", True, lambda d, w, h: (wide_view(d, w, h),
                                                                     _sdl_rects(d, [(0, 0, w, h, (4, 5, 6, 255))]))),
        ("a viewport narrower than the window", False, lambda d, w, h: (d.glViewport(0, 0, w // 2, h), _sdl_view(d, w, h),
                                                                         _sdl_rects(d, [(0, 0, w, h, (4, 5, 6, 255))]))),
    ]
    for msaa in (False, True):
        for name, converted, setup in cases:
            want, st0 = _rect_frame(setup, False, msaa)
            got, st1 = _rect_frame(setup, True, msaa)
            assert st0["rect_clears"] == 0
            assert st1["rect_clears"] == (1 if converted else 0), (name, msaa)
            assert got == want, (name, msaa)


def test_gl_multisample_switches_the_frame_after():
    """glDisable(GL_MULTISAMPLE) takes the triangles' second sample away from the next frame on, and
    glEnable gives it back (SPEC D49): the core takes FB_CONFIG for a whole frame, so the frame being
    drawn keeps its setting. A slanted edge: half-covered pixels (a third shade) only with it."""
    drv, gpu = make(64, 48, msaa=True)
    drv.glMatrixMode(GL_PROJECTION)
    drv.glLoadIdentity()
    drv.glOrtho(0, 64, 0, 48, -1, 1)

    def frame():
        drv.glClear(GL_COLOR_BUFFER_BIT)
        tri_immediate(drv, [(2, 2, 0), (62, 9, 0), (7, 46, 0)], (1, 1, 1, 1))
        drv.end_frame()
        return len({rgb(p) for row in gpu.read_framebuffer() for p in row})

    assert frame() == 3                            # multisampled
    drv.glDisable(GL_MULTISAMPLE)
    assert frame() == 3                            # switched during the frame: from the next one
    assert frame() == 2                            # one sample a pixel
    assert drv.regs_shadow[S.FB_CONFIG] == 0
    drv.glEnable(GL_MULTISAMPLE)
    assert frame() == 2
    assert frame() == 3
    plain, _ = make(64, 48, msaa=False)            # without the context's multisampling it stays off
    plain.glDisable(GL_MULTISAMPLE)
    plain.end_frame()
    plain.glEnable(GL_MULTISAMPLE)
    plain.end_frame()
    assert plain.regs_shadow[S.FB_CONFIG] == 0
