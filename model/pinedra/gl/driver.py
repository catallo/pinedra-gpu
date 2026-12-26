"""GL 1.x / ES 1.1 fixed-function driver model (host side of SPEC §4.1).

Entry points are methods named like the GL functions.  `call(name, args)`
dispatches a traced call (and records it into a display list when one is
being compiled).  Everything the host must do is here: matrix stacks,
lighting, fog factors, flat shading, near/far and guard-band clipping,
viewport mapping, primitive expansion for points, lines, quads and
polygons, texture objects and uploads in the block layout, and the
translation of GL state into Pinedra registers and packets.

Unsupported calls are counted in `self.unsupported`, never fatal.
"""

import copy
import math
import struct
from dataclasses import replace

from .. import f32 as F
from .. import state as S
from ..commands import CommandWriter, DRAW_TEX0, DRAW_TEX1
from ..host import pack_vertex, upload_texture, box_mip, default_class, rne
from . import order as ORD
from .glconst import *   # noqa: F401,F403


# --- small matrix helpers (column-major 4x4 as GL, stored as 16 floats) ----

def m_identity():
    return [1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0]


def m_mul(a, b):
    """a * b for column-major 4x4 (element (r, c) at [c*4 + r])."""
    out = [0.0] * 16
    for c in range(4):
        for r in range(4):
            out[c * 4 + r] = sum(a[k * 4 + r] * b[c * 4 + k] for k in range(4))
    return out


def m_vec(m, v):
    return [m[0] * v[0] + m[4] * v[1] + m[8] * v[2] + m[12] * v[3],
            m[1] * v[0] + m[5] * v[1] + m[9] * v[2] + m[13] * v[3],
            m[2] * v[0] + m[6] * v[1] + m[10] * v[2] + m[14] * v[3],
            m[3] * v[0] + m[7] * v[1] + m[11] * v[2] + m[15] * v[3]]


def m_normal_matrix(m):
    """Inverse transpose of the upper-left 3x3 (row-major 3x3 list of lists)."""
    a = [[m[0], m[4], m[8]], [m[1], m[5], m[9]], [m[2], m[6], m[10]]]
    det = (a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
           - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
           + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0]))
    if abs(det) < 1e-30:
        return [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
    inv = [[0.0] * 3 for _ in range(3)]
    inv[0][0] = (a[1][1] * a[2][2] - a[1][2] * a[2][1]) / det
    inv[0][1] = (a[0][2] * a[2][1] - a[0][1] * a[2][2]) / det
    inv[0][2] = (a[0][1] * a[1][2] - a[0][2] * a[1][1]) / det
    inv[1][0] = (a[1][2] * a[2][0] - a[1][0] * a[2][2]) / det
    inv[1][1] = (a[0][0] * a[2][2] - a[0][2] * a[2][0]) / det
    inv[1][2] = (a[0][2] * a[1][0] - a[0][0] * a[1][2]) / det
    inv[2][0] = (a[1][0] * a[2][1] - a[1][1] * a[2][0]) / det
    inv[2][1] = (a[0][1] * a[2][0] - a[0][0] * a[2][1]) / det
    inv[2][2] = (a[0][0] * a[1][1] - a[0][1] * a[1][0]) / det
    # transpose
    return [[inv[0][0], inv[1][0], inv[2][0]], [inv[0][1], inv[1][1], inv[2][1]], [inv[0][2], inv[1][2], inv[2][2]]]


def m_inverse(m):
    """Inverse of a column-major 4x4 by cofactors (the order of operations the C driver repeats),
    or None when it is singular."""
    inv = [0.0] * 16
    inv[0] = (m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15]
              + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10])
    inv[4] = (-m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15]
              - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10])
    inv[8] = (m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15]
              + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9])
    inv[12] = (-m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14]
               - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9])
    inv[1] = (-m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15]
              - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10])
    inv[5] = (m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15]
              + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10])
    inv[9] = (-m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15]
              - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9])
    inv[13] = (m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14]
               + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9])
    inv[2] = (m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15]
              + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6])
    inv[6] = (-m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15]
              - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6])
    inv[10] = (m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15]
               + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5])
    inv[14] = (-m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14]
               - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5])
    inv[3] = (-m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11]
              - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6])
    inv[7] = (m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11]
              + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6])
    inv[11] = (-m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11]
               - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5])
    inv[15] = (m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10]
               + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5])
    det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12]
    if det == 0.0:
        return None
    return [v / det for v in inv]


def v3_normalize(v):
    n = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
    if n == 0.0:
        return [0.0, 0.0, 0.0]
    return [v[0] / n, v[1] / n, v[2] / n]


def sphere_map(eye, n):
    """GL_SPHERE_MAP's s and t (desktop GL 1.x §2.11.4): u the unit vector from the eye to the
    vertex, r = u - 2 n (n . u) its reflection at the eye-space normal n, m = 2 |r + (0, 0, 1)|,
    s = r.x / m + 1/2, t = r.y / m + 1/2; the middle of the map where m is 0."""
    l = math.sqrt(eye[0] * eye[0] + eye[1] * eye[1] + eye[2] * eye[2])
    u = [0.0, 0.0, 0.0] if l == 0.0 else [eye[0] / l, eye[1] / l, eye[2] / l]
    d = n[0] * u[0] + n[1] * u[1] + n[2] * u[2]
    r = [u[0] - 2.0 * d * n[0], u[1] - 2.0 * d * n[1], u[2] - 2.0 * d * n[2]]
    m = 2.0 * math.sqrt(r[0] * r[0] + r[1] * r[1] + (r[2] + 1.0) * (r[2] + 1.0))
    if m == 0.0:
        return (0.5, 0.5)
    return (r[0] / m + 0.5, r[1] / m + 0.5)


def clamp01(x):
    return 0.0 if x < 0.0 else 1.0 if x > 1.0 else x


def to_u8(x):
    if x != x:          # NaN (a vertex made from NaN, GLExcess's particles): 0, as the C driver
        return 0
    return int(round(clamp01(x) * 255.0))


# --- enum translation tables ------------------------------------------------

BLEND_FACTOR = {GL_ZERO: 0, GL_ONE: 1, GL_SRC_COLOR: 2, GL_ONE_MINUS_SRC_COLOR: 3, GL_DST_COLOR: 4,
                GL_ONE_MINUS_DST_COLOR: 5, GL_SRC_ALPHA: 6, GL_ONE_MINUS_SRC_ALPHA: 7, GL_DST_ALPHA: 8,
                GL_ONE_MINUS_DST_ALPHA: 9, GL_SRC_ALPHA_SATURATE: 10, GL_CONSTANT_COLOR: 11,
                GL_ONE_MINUS_CONSTANT_COLOR: 12, GL_CONSTANT_ALPHA: 13, GL_ONE_MINUS_CONSTANT_ALPHA: 14}
BLEND_EQ = {GL_FUNC_ADD: 0, GL_FUNC_SUBTRACT: 1, GL_FUNC_REVERSE_SUBTRACT: 2}
STENCIL_OPS = {GL_KEEP: 0, GL_ZERO: 1, GL_REPLACE: 2, GL_INCR: 3, GL_DECR: 4, GL_INVERT: 5, GL_INCR_WRAP: 6, GL_DECR_WRAP: 7}
# GL's stencil test is ref OP stencil, the GPU's stencil OP ref (SPEC 9.10.3, D22): the operands
# swap, so do the order functions
STENCIL_FUNC_CODE = {GL_NEVER: 0, GL_LESS: 4, GL_EQUAL: 2, GL_LEQUAL: 6, GL_GREATER: 1, GL_NOTEQUAL: 5,
                     GL_GEQUAL: 3, GL_ALWAYS: 7}
TEXENV_MODE = {GL_REPLACE: 0, GL_MODULATE: 1, GL_DECAL: 2, GL_BLEND_ENV: 3, GL_ADD: 4, GL_COMBINE: 5}
COMBINE_FUNC = {GL_REPLACE: 0, GL_MODULATE: 1, GL_ADD: 2, GL_ADD_SIGNED: 3, GL_INTERPOLATE: 4, GL_SUBTRACT: 5, GL_DOT3_RGB: 6, GL_DOT3_RGBA: 7}
COMBINE_SRC = {GL_TEXTURE: 0, GL_CONSTANT: 1, GL_PRIMARY_COLOR: 2, GL_PREVIOUS: 3, GL_TEXTURE0: 0}
COMBINE_OP = {GL_SRC_COLOR: 0, GL_ONE_MINUS_SRC_COLOR: 1, GL_SRC_ALPHA: 2, GL_ONE_MINUS_SRC_ALPHA: 3}
WRAP = {GL_REPEAT: 0, GL_CLAMP: 1, GL_CLAMP_TO_EDGE: 1, GL_CLAMP_TO_BORDER: 1, GL_MIRRORED_REPEAT: 2}
MIN_FILTER = {GL_NEAREST: 0, GL_LINEAR: 1, GL_NEAREST_MIPMAP_NEAREST: 2, GL_LINEAR_MIPMAP_NEAREST: 3,
              GL_NEAREST_MIPMAP_LINEAR: 4, GL_LINEAR_MIPMAP_LINEAR: 5}

GUARD_PX = 8000.0          # keep screen coordinates inside the ±8192 px guard band with margin
# a window-space corner outside the guard band is cut at it when its x and y lie within 2^127 of the
# origin and its rhw is at least 2^-126 (SPEC 4.7, D47): the set's binary32 corners stay finite, the
# rhw a normal binary32, the homogeneous points (x W, y W, z W, W) far from binary64's limits
FAR_XY = 2.0 ** 127
FAR_RHW = 2.0 ** -126


_UNSET = object()


# how far single-sampled lines' ties go along the minor axis, 256ths of a pixel: toward GL's lower
# window coordinates, down a flat line's (+ in the framebuffer's y, which grows downward), left on a
# steep one's (-) (SPEC D40, D43; the C driver's LINE_TIE, gl_int.h)
LINE_TIE = 1

class GLTexture:
    __slots__ = ("id", "levels", "wrap_s", "wrap_t", "min_filter", "mag_filter", "generate_mipmap",
                 "lod_bias", "fmt", "base_class", "palette", "dirty", "desc", "used_in_frame", "bytes",
                 "tc_scale", "mem", "rows", "rows_never", "pidx", "idx_bits", "own_pal", "pal_cur")

    def __init__(self, tid):
        self.id = tid
        self.levels = {}              # level -> (w, h, [rgba tuples] or [indices])
        self.wrap_s = 0
        self.wrap_t = 0
        self.min_filter = 4           # GL default NEAREST_MIPMAP_LINEAR
        self.mag_filter = 1
        self.generate_mipmap = False
        self.lod_bias = 0
        self.fmt = S.FMT_RGBA8888
        self.base_class = S.CLASS_RGBA
        self.palette = None
        self.dirty = True
        self.desc = None
        self.used_in_frame = -1
        self.bytes = 0
        self.tc_scale = (1.0, 1.0)      # texcoord scale for padded NPOT textures
        self.mem = None                 # (base, size) of its block in the texture heap
        self.rows = False               # written whole as RGBA or BGRA bytes: kept in rows (format 8)
        self.rows_never = False         # it left that form once (changed in part, parameters): not again
        # a paletted texture (SPEC D35): its levels' color indices, level -> (w, h, [indices]), or
        # None, of idx_bits bits; levels then holds them expanded through pal_cur (a palette's key,
        # None: through none), the palette in effect at the last draw or definition
        self.pidx = None
        self.idx_bits = 8
        self.own_pal = None             # its palette (glColorTableEXT on GL_TEXTURE_2D): Driver._palette
        self.pal_cur = _UNSET

    def rows_fit(self):
        """It may be kept in rows (_upload): 32 bits a texel, clamped, no mipmaps, level 0 alone."""
        return (self.fmt == S.FMT_RGBA8888 and self.wrap_s == 1 and self.wrap_t == 1 and self.min_filter < 2
                and not self.rows_never and set(self.levels) == {0})


def next_pot(n):
    p = 1
    while p < n:
        p <<= 1
    return p


def pad_to_pot(texels, w, h):
    """Place a w x h image in the top-left of the next power-of-two canvas,
    replicating the last column/row (clamp-to-edge stays exact)."""
    wp, hp = next_pot(w), next_pot(h)
    out = []
    for y in range(hp):
        sy = min(y, h - 1)
        row = texels[sy * w:(sy + 1) * w]
        out += row + [row[-1]] * (wp - w)
    return out, wp, hp


def resample_to_pot(texels, w, h):
    """Bilinear resample a w x h image to the next power of two (for REPEAT wrap)."""
    wp, hp = next_pot(w), next_pot(h)
    out = []
    for y in range(hp):
        fy = (y + 0.5) * h / hp - 0.5
        y0 = max(0, min(h - 1, int(math.floor(fy))))
        y1 = min(h - 1, y0 + 1)
        ty = max(0.0, min(1.0, fy - y0))
        for x in range(wp):
            fx = (x + 0.5) * w / wp - 0.5
            x0 = max(0, min(w - 1, int(math.floor(fx))))
            x1 = min(w - 1, x0 + 1)
            tx = max(0.0, min(1.0, fx - x0))
            px = []
            for c in range(4):
                a = texels[y0 * w + x0][c] * (1 - tx) + texels[y0 * w + x1][c] * tx
                b = texels[y1 * w + x0][c] * (1 - tx) + texels[y1 * w + x1][c] * tx
                px.append(int(round(a * (1 - ty) + b * ty)))
            out.append(tuple(px))
    return out, wp, hp


class Light:
    def __init__(self, index):
        d = 1.0 if index == 0 else 0.0
        self.ambient = [0.0, 0.0, 0.0, 1.0]
        self.diffuse = [d, d, d, 1.0]
        self.specular = [d, d, d, 1.0]
        self.position = [0.0, 0.0, 1.0, 0.0]        # eye space
        self.spot_dir = [0.0, 0.0, -1.0]
        self.spot_exp = 0.0
        self.spot_cutoff = 180.0
        self.att = [1.0, 0.0, 0.0]


class Material:
    def __init__(self):
        self.ambient = [0.2, 0.2, 0.2, 1.0]
        self.diffuse = [0.8, 0.8, 0.8, 1.0]
        self.specular = [0.0, 0.0, 0.0, 1.0]
        self.emission = [0.0, 0.0, 0.0, 1.0]
        self.shininess = 0.0


class ArrayPointer:
    __slots__ = ("size", "type", "stride", "data", "enabled")

    def __init__(self):
        self.size, self.type, self.stride, self.data, self.enabled = 4, GL_FLOAT, 0, b"", False


TYPE_SIZE = {GL_UNSIGNED_BYTE: 1, GL_BYTE: 1, GL_UNSIGNED_SHORT: 2, GL_SHORT: 2, GL_UNSIGNED_INT: 4,
             GL_INT: 4, GL_FLOAT: 4, GL_DOUBLE: 8}
TYPE_FMT = {GL_UNSIGNED_BYTE: "B", GL_BYTE: "b", GL_UNSIGNED_SHORT: "H", GL_SHORT: "h", GL_UNSIGNED_INT: "I",
            GL_INT: "i", GL_FLOAT: "f", GL_DOUBLE: "d"}
TYPE_NORM = {GL_UNSIGNED_BYTE: 255.0, GL_BYTE: 127.0, GL_UNSIGNED_SHORT: 65535.0, GL_SHORT: 32767.0,
             GL_UNSIGNED_INT: 4294967295.0, GL_INT: 2147483647.0, GL_FLOAT: 1.0, GL_DOUBLE: 1.0}


class Driver:
    def __init__(self, gpu, width, height, fb_base, vertex_ring, tex_heap, fence_addr, msaa=True,
                 discard_on_swap=True, tex16=0, alpha_bits=8, three_point=False):
        # tex16: mipmapped textures the application left at 32 bits stored in 16 (_tex16_format;
        # the C driver's PND_TEX16): 1 where the alpha stays as it is, 2 every one
        self.tex16 = tex16
        self.three_point = three_point  # PND_THREE_POINT, fixed for this context
        # alpha_bits 0: the window without alpha (the C driver's PND_ALPHA_BITS=0, SPEC D51): its
        # destination alpha reads 1 in blending (_blend_factor); the model has no render targets
        self.alpha_bits = alpha_bits
        # discard_on_swap: GL leaves the back buffer undefined after a swap, so every frame's
        # FRAME_END carries DISCARD (SPEC §4.3, D18); False keeps the back buffer's color
        self.discard_on_swap = discard_on_swap
        # reads of the frame being drawn (SPEC D41, _read_sync): something drawn into the frame's
        # part since its start, a part ended for a read before (the frame's end then keeps what
        # it left: no DISCARD), depth or stencil values in the part that a later draw could test
        # against, glReadBuffer of the front buffer, the reads' fence (a word beside the frames')
        self.part_drawn = False
        self.part_ended = False
        self.z_live = self.s_live = False
        self.read_front = False
        self.rfence = 0
        self.rfence_addr = fence_addr + 0x10
        self.gpu = gpu
        self.mem = gpu.mem
        self.width, self.height = width, height
        self.fb_base = fb_base
        self.vring_base, self.vring_size = vertex_ring
        self.theap_base, self.theap_size = tex_heap
        self.theap_ptr = self.theap_base            # the heap's high-water mark
        # first fit over free blocks (by address); a block given up in a frame is free once
        # the frame has run (frames read their textures when they render, SPEC §4.3)
        self.theap_free = [(self.theap_base, self.theap_size)]
        self.theap_later = []
        self.fence_addr = fence_addr
        self.fence_value = 0
        self.frame = 0
        self.cw = CommandWriter()
        self.vring_ptr = self.vring_base
        self.unsupported = {}
        self.stats = {}
        self._reset_frame_stats()

        # --- GL state ---------------------------------------------------
        self.matrix_mode = GL_MODELVIEW
        self.stacks = {GL_MODELVIEW: [m_identity()], GL_PROJECTION: [m_identity()],
                       GL_TEXTURE: [m_identity()]}
        self.tex_stacks = [[m_identity()], [m_identity()]]
        self.viewport = (0, 0, width, height)
        self.depth_range = (0.0, 1.0)
        self.enabled = set()
        self.user_planes = [[0.0, 0.0, 0.0, 0.0] for _ in range(MAX_CLIP_PLANES)]   # eye space
        self.cur_color = [1.0, 1.0, 1.0, 1.0]
        self.cur_normal = [0.0, 0.0, 1.0]
        self.cur_tex = [[0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 0.0, 1.0]]
        self.active_unit = 0
        self.client_unit = 0
        self.unit_tex = [0, 0]            # bound texture id per unit
        self.textures = {}
        self.shared_pal = None          # EXT_shared_texture_palette's palette (_palette), or None
        self.texenv = [self._default_texenv(), self._default_texenv()]
        self.texgen = [self._default_texgen(), self._default_texgen()]
        self.shade_flat = False
        self.cull_face = GL_BACK
        self.front_face = GL_CCW
        self.poly_mode = [GL_FILL, GL_FILL]       # glPolygonMode of front and back faces (D32)
        self.poly_fill_pass = False
        self.poly_back = False                    # a back face's lines/points: the back color
        self.depth_func = GL_LESS
        self.depth_mask = True
        self.blend_src, self.blend_dst, self.blend_eq = GL_ONE, GL_ZERO, GL_FUNC_ADD
        self.blend_src_a, self.blend_dst_a = GL_ONE, GL_ZERO       # alpha's own factors (glBlendFuncSeparate)
        self.blend_color = [0.0, 0.0, 0.0, 0.0]
        self.alpha_func, self.alpha_ref = GL_ALWAYS, 0.0
        self.stencil = dict(func=GL_ALWAYS, ref=0, cmask=0xFF, wmask=0xFF, sfail=GL_KEEP, dpfail=GL_KEEP, dppass=GL_KEEP)
        self.logic_op = 0x1503
        self.color_mask = [True, True, True, True]
        self.scissor = (0, 0, width, height)
        self.clear_color = [0.0, 0.0, 0.0, 0.0]
        self.clear_depth = 1.0
        self.clear_stencil = 0
        self.poly_offset = (0.0, 0.0)
        self.fog = dict(mode=GL_EXP, density=1.0, start=0.0, end=1.0, color=[0.0, 0.0, 0.0, 0.0],
                        src=GL_FRAGMENT_DEPTH)
        self.cur_fogc = 0.0
        self.lights = [Light(i) for i in range(8)]
        self.material = [Material(), Material()]          # front, back
        self.light_model_ambient = [0.2, 0.2, 0.2, 1.0]
        self.local_viewer = False
        self.two_side = False
        self.color_material_mode = GL_AMBIENT_AND_DIFFUSE
        self.color_material_face = GL_FRONT_AND_BACK
        self.point_size = 1.0
        # glPointParameter (ES 1.1 §3.3): size min/max, fade threshold, distance attenuation (a, b, c)
        self.point_params = {"min": 0.0, "max": 256.0, "fade": 1.0, "att": [1.0, 0.0, 0.0]}
        # point sprites (SPEC 4.9, D52; GL_POINT_SPRITE_OES in self.enabled): each unit's
        # GL_COORD_REPLACE_OES
        self.coord_replace = [False, False]
        self.gl_multisample = True            # GL_MULTISAMPLE enable (default on)
        self.line_width = 1.0
        self.line_stipple = (1, 0xFFFF)      # glLineStipple: factor, pattern
        self.unpack_alignment = 4
        self.unpack_row_length = 0
        self.sample_coverage = (1.0, False)
        self.arrays = {"vertex": ArrayPointer(), "normal": ArrayPointer(), "color": ArrayPointer(),
                       "tex0": ArrayPointer(), "tex1": ArrayPointer(), "fog": ArrayPointer(),
                       "key": ArrayPointer(), "psize": ArrayPointer()}
        # ordered translucency (SPEC 4.6, D45; GL_ORDERED_TRANSLUCENCY_PND in self.enabled): the
        # current key (glOrderKeyfPND; None: a vertex's key is its 1/w), the parameters as binary32,
        # the set collected (corners and the index of their state) and the states it draws with
        self.cur_key = None
        self.order_shallow, self.order_deep, self.order_cuts = 1.25, ORD.r32(1.05), 32.0
        self.order_parts = 1024.0       # GL_ORDER_PARTS_PND (D48)
        self.oset = []
        self.ostates = []
        # window-space vertices (SPEC 4.7; GL_WINDOW_VERTICES_PND in self.enabled), their origin,
        # and the minimum area of a triangle (glCullMinAreaPND, 0: none)
        self.win_origin = GL_LOWER_LEFT
        self.min_area = 0.0
        # immediate mode
        self.in_begin = None
        self.begin_verts = []
        # attribute stacks (glPushAttrib, glPushClientAttrib)
        self.attrib_stack = []
        self.client_attrib_stack = []
        # display lists
        self.lists = {}
        self.compiling = None
        self.compile_execute = False
        self.next_list = 1
        self.list_base = 0
        # pending draw batch
        self.pending = []           # packed vertex bytes
        self.pending_flags = None
        self.pending_fmt = 0
        self.regs_shadow = {}
        self._bound_desc = {}
        self._unit_scale = [(1.0, 1.0), (1.0, 1.0)]
        self.vp_scale = (1.0, 1.0)      # maps the traced window's pixels onto our framebuffer
        self.msaa = msaa
        self._wrap_for_lists()
        self._init_gpu()

    # ------------------------------------------------------------------ setup
    def _init_gpu(self):
        stride = ((self.width * 4 + 63) // 64) * 64
        self.fb_stride = stride
        self.cw.set_fb(self.fb_base, self.width, self.height, stride)
        self._set_reg(S.SCISSOR_MIN, 0)
        self._set_reg(S.SCISSOR_MAX, (self.height << 16) | self.width)
        self._set_reg(S.FB_CONFIG, 1 if self.msaa else 0)
        self._sync_all_state()

    def _reset_frame_stats(self):
        self.fstats = dict(draws=0, triangles_in=0, triangles_out=0, clipped=0, vertices_bytes=0,
                           state_packets=0, tex_binds=0, tex_uploads=0, tex_upload_bytes=0,
                           clears=0, points=0, lines=0, rect_clears=0)

    @staticmethod
    def _default_texenv():
        return dict(mode=GL_MODULATE, color=[0.0, 0.0, 0.0, 0.0],
                    combine_rgb=GL_MODULATE, combine_a=GL_MODULATE,
                    src_rgb=[GL_TEXTURE, GL_PREVIOUS, GL_CONSTANT], src_a=[GL_TEXTURE, GL_PREVIOUS, GL_CONSTANT],
                    op_rgb=[GL_SRC_COLOR, GL_SRC_COLOR, GL_SRC_ALPHA], op_a=[GL_SRC_ALPHA, GL_SRC_ALPHA, GL_SRC_ALPHA],
                    scale_rgb=1, scale_a=1)

    @staticmethod
    def _default_texgen():
        """Texture coordinate generation of a unit (desktop GL 1.x §2.11.4; SPEC F16, D23): for s,
        t, r and q the mode and the object and eye planes, the eye planes in eye coordinates."""
        planes = [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 0.0, 0.0], [0.0, 0.0, 0.0, 0.0]]
        return dict(mode=[GL_EYE_LINEAR] * 4, obj=copy.deepcopy(planes), eye=copy.deepcopy(planes))

    # ------------------------------------------------------------- dispatch
    NOT_LISTED = {"glEndList", "glNewList", "glGenLists", "glIsList", "glDeleteLists", "glGetError",
                  "glGetString", "glGetIntegerv", "glGetFloatv", "glFlush", "glFinish", "glGenTextures",
                  "glDeleteTextures", "glPixelStorei", "glEnableClientState", "glDisableClientState",
                  "glVertexPointer", "glNormalPointer", "glColorPointer", "glTexCoordPointer",
                  "glClientActiveTexture", "glClientActiveTextureARB", "glPushClientAttrib", "glPopClientAttrib",
                  "glFogCoordPointer", "glFogCoordPointerEXT", "glOrderKeyPointerPND",
                  # the array draws record what their arrays hold (_list_element), not themselves
                  "glDrawArrays", "glDrawElements", "glDrawRangeElements", "glArrayElement"}

    def _wrap_for_lists(self):
        """Every gl* entry point records itself into the display list being compiled
        (GL semantics: calls between glNewList and glEndList are stored, and executed
        too only for GL_COMPILE_AND_EXECUTE).  Client-state calls are never listed."""
        for name in dir(type(self)):
            if not name.startswith("gl") or name in self.NOT_LISTED:
                continue
            fn = getattr(self, name)
            if not callable(fn):
                continue

            def wrapper(*args, _fn=fn, _name=name):
                if self.compiling is not None:
                    self.lists[self.compiling].append((_name, args))
                    if not self.compile_execute:
                        return None
                    # Carried out too (GL_COMPILE_AND_EXECUTE): what the call does on its way,
                    # another list's calls or the calls a rectangle is made of, is part of it
                    # and not of the list. (Recorded there as well, it ran twice whenever the
                    # list was called later.)
                    compiling, self.compiling = self.compiling, None
                    try:
                        return _fn(*args)
                    finally:
                        self.compiling = compiling
                return _fn(*args)
            setattr(self, name, wrapper)

    def call(self, name, args):
        """Dispatch a traced call by name."""
        fn = getattr(self, name, None)
        if fn is None:
            self.unsupported[name] = self.unsupported.get(name, 0) + 1
            return
        return fn(*args)

    # --------------------------------------------------------- register sync
    def _set_reg(self, idx, value):
        value &= 0xFFFFFFFF
        if self.regs_shadow.get(idx) == value:
            return
        self._flush_draw()
        self.regs_shadow[idx] = value
        self.cw.set_reg(idx, value)
        self.fstats["state_packets"] += 1

    def _sync_all_state(self):
        self._sync_cull()
        self._sync_depth()
        self._sync_stencil()
        self._sync_alpha()
        self._sync_blend()
        self._sync_logic()
        self._sync_color_mask()
        self._sync_scissor()
        self._sync_fog()
        self._sync_poly_offset()
        self._sync_multisample()
        self._sync_texenv(0)
        self._sync_texenv(1)

    def _sync_cull(self):
        if GL_CULL_FACE in self.enabled:
            mode = {GL_BACK: 1, GL_FRONT: 2, GL_FRONT_AND_BACK: 3}[self.cull_face]
        else:
            mode = 0
        self._set_reg(S.CULL, mode | (4 if self.front_face == GL_CW else 0))

    def _quad_cull_flip(self, gl_ccw):
        """GL culls polygons only (OpenGL 1.5, section 3.5.1): True when the quad a line or a
        point is drawn as, of GL winding gl_ccw (counter-clockwise as y goes up), would be
        discarded by the CULL register and the other winding would not, so that it is mirrored
        (SPEC D31; with both faces culled no winding helps). The C driver's quad_cull_flip."""
        if GL_CULL_FACE not in self.enabled:
            return False
        mode = {GL_BACK: 1, GL_FRONT: 2}.get(self.cull_face, 0)
        if not mode:
            return False
        front = gl_ccw != (self.front_face == GL_CW)
        return (not front) if mode == 1 else front

    def _sync_depth(self):
        en = 1 if GL_DEPTH_TEST in self.enabled else 0
        self._set_reg(S.DEPTH, en | ((self.depth_func - GL_NEVER) << 1) | ((1 if self.depth_mask else 0) << 4))

    def _sync_stencil(self):
        st = self.stencil
        en = 1 if GL_STENCIL_TEST in self.enabled else 0
        self._set_reg(S.STENCIL_FUNC, en | (STENCIL_FUNC_CODE[st["func"]] << 1) | ((st["ref"] & 0xFF) << 8)
                      | ((st["cmask"] & 0xFF) << 16) | ((st["wmask"] & 0xFF) << 24))
        self._set_reg(S.STENCIL_OP, STENCIL_OPS[st["sfail"]] | (STENCIL_OPS[st["dpfail"]] << 3) | (STENCIL_OPS[st["dppass"]] << 6))

    def _sync_alpha(self):
        en = 1 if GL_ALPHA_TEST in self.enabled else 0
        self._set_reg(S.ALPHA_TEST, en | ((self.alpha_func - GL_NEVER) << 1) | (to_u8(self.alpha_ref) << 8))

    def _blend_factor(self, f):
        """A factor's code; without the window's alpha (alpha_bits 0, SPEC D51) destination alpha is 1:
        GL_DST_ALPHA blends as GL_ONE, GL_ONE_MINUS_DST_ALPHA and GL_SRC_ALPHA_SATURATE as GL_ZERO."""
        if self.alpha_bits == 0:
            f = {GL_DST_ALPHA: GL_ONE, GL_ONE_MINUS_DST_ALPHA: GL_ZERO, GL_SRC_ALPHA_SATURATE: GL_ZERO}.get(f, f)
        return BLEND_FACTOR[f]

    def _sync_blend(self):
        en = 1 if GL_BLEND in self.enabled else 0
        fs, fd = self._blend_factor(self.blend_src), self._blend_factor(self.blend_dst)
        fsa, fda = self._blend_factor(self.blend_src_a), self._blend_factor(self.blend_dst_a)
        self._set_reg(S.BLEND, en | (fs << 1) | (fd << 5) | (BLEND_EQ[self.blend_eq] << 9))
        # alpha's own factors only where they are not the color's (BLEND_ALPHA, SPEC D58): its equation is the color's
        self._set_reg(S.BLEND_ALPHA, 0 if (fsa, fda) == (fs, fd) else 1 | (fsa << 1) | (fda << 5) | (BLEND_EQ[self.blend_eq] << 9))
        c = self.blend_color
        self._set_reg(S.BLEND_COLOR, S.rgba_pack(to_u8(c[0]), to_u8(c[1]), to_u8(c[2]), to_u8(c[3])))

    def _sync_logic(self):
        en = 1 if GL_COLOR_LOGIC_OP in self.enabled else 0
        self._set_reg(S.LOGIC_OP, en | ((self.logic_op - GL_CLEAR_OP) << 1))

    def _sync_color_mask(self):
        m = sum(1 << i for i in range(4) if self.color_mask[i])
        self._set_reg(S.COLOR_MASK, m)

    def _sync_scissor(self):
        if GL_SCISSOR_TEST in self.enabled:
            x, y, w, h = self.scissor
            x0, x1 = max(0, x), min(self.width, x + w)
            y0, y1 = max(0, self.height - (y + h)), min(self.height, self.height - y)
        else:
            x0, y0, x1, y1 = 0, 0, self.width, self.height
        if x1 < x0:
            x1 = x0
        if y1 < y0:
            y1 = y0
        # what a clear goes by: the scissor alone
        self._sc_plain = ((y0 << 16) | x0, (y1 << 16) | x1)
        if GL_WINDOW_VERTICES_PND in self.enabled:
            # window-space vertices (SPEC 4.7): no viewport, so no cut to it either
            self._set_reg(S.SCISSOR_MIN, self._sc_plain[0])
            self._set_reg(S.SCISSOR_MAX, self._sc_plain[1])
            return
        # draws are cut to the viewport as well (SPEC D26): GL clips to the view volume, whose
        # sides are the viewport's edges, and the driver leaves x and y to the guard band (F3).
        # The pixels whose centers the viewport holds.
        vx, vy, vw, vh = self.viewport
        lim = 65536.0
        top = self.height - (vy + vh)
        a0 = int(math.ceil(max(-lim, min(lim, vx - 0.5))))
        a1 = int(math.ceil(max(-lim, min(lim, vx + vw - 0.5))))
        b0 = int(math.ceil(max(-lim, min(lim, top - 0.5))))
        b1 = int(math.ceil(max(-lim, min(lim, top + vh - 0.5))))
        x0, x1, y0, y1 = max(x0, a0), min(x1, a1), max(y0, b0), min(y1, b1)
        if x1 < x0:
            x1 = x0
        if y1 < y0:
            y1 = y0
        self._set_reg(S.SCISSOR_MIN, (y0 << 16) | x0)
        self._set_reg(S.SCISSOR_MAX, (y1 << 16) | x1)

    def _sync_fog(self):
        self._set_reg(S.FOG, 1 if GL_FOG in self.enabled else 0)
        c = self.fog["color"]
        self._set_reg(S.FOG_COLOR, S.rgba_pack(to_u8(c[0]), to_u8(c[1]), to_u8(c[2]), to_u8(c[3])))

    def _sync_poly_offset(self):
        if GL_POLYGON_OFFSET_FILL in self.enabled:
            f, u = self.poly_offset
        else:
            f, u = 0.0, 0.0
        self._set_reg(S.POLY_OFFSET_FACTOR, struct.unpack("<I", struct.pack("<f", f))[0])
        self._set_reg(S.POLY_OFFSET_UNITS, struct.unpack("<I", struct.pack("<f", u))[0])

    def _sync_multisample(self):
        v = 0
        if GL_SAMPLE_ALPHA_TO_COVERAGE in self.enabled:
            v |= 1
        if GL_SAMPLE_COVERAGE in self.enabled:
            v |= 2 | ((4 if self.sample_coverage[1] else 0)) | (to_u8(self.sample_coverage[0]) << 8)
        self._set_reg(S.MULTISAMPLE, v)

    def _sync_texenv(self, unit):
        e = self.texenv[unit]
        base = S.TEXENV0 + 4 * unit
        self._set_reg(base, TEXENV_MODE.get(e["mode"], 1))
        scale = {1: 0, 2: 1, 4: 2}
        rgb = (COMBINE_FUNC.get(e["combine_rgb"], 1) | (scale.get(e["scale_rgb"], 0) << 4)
               | (COMBINE_SRC.get(e["src_rgb"][0], 0) << 8) | (COMBINE_SRC.get(e["src_rgb"][1], 3) << 10)
               | (COMBINE_SRC.get(e["src_rgb"][2], 1) << 12)
               | (COMBINE_OP[e["op_rgb"][0]] << 16) | (COMBINE_OP[e["op_rgb"][1]] << 18) | (COMBINE_OP[e["op_rgb"][2]] << 20))
        a = (COMBINE_FUNC.get(e["combine_a"], 1) | (scale.get(e["scale_a"], 0) << 4)
             | (COMBINE_SRC.get(e["src_a"][0], 0) << 8) | (COMBINE_SRC.get(e["src_a"][1], 3) << 10)
             | (COMBINE_SRC.get(e["src_a"][2], 1) << 12)
             | (COMBINE_OP[e["op_a"][0]] << 16) | (COMBINE_OP[e["op_a"][1]] << 18) | (COMBINE_OP[e["op_a"][2]] << 20))
        self._set_reg(base + 1, rgb)
        self._set_reg(base + 2, a)
        c = e["color"]
        self._set_reg(base + 3, S.rgba_pack(to_u8(c[0]), to_u8(c[1]), to_u8(c[2]), to_u8(c[3])))

    # ------------------------------------------------------------ enables
    def glEnable(self, cap):
        self._enable(cap, True)

    def glDisable(self, cap):
        self._enable(cap, False)

    def _enable(self, cap, on):
        was = cap in self.enabled
        if on:
            self.enabled.add(cap)
        else:
            self.enabled.discard(cap)
        if cap == GL_ORDERED_TRANSLUCENCY_PND:
            if was and not on:
                self._ord_flush()       # the set collected is drawn when the capability goes off
            return
        if cap == GL_WINDOW_VERTICES_PND:
            self._sync_scissor()
            return
        if cap == GL_MULTISAMPLE:
            # the triangles' samples follow at the next swap (end_frame, SPEC D49); lines and
            # points take it from their next draw
            self.gl_multisample = on
        if cap == GL_CULL_FACE:
            self._sync_cull()
        elif cap == GL_DEPTH_TEST:
            self._sync_depth()
        elif cap == GL_STENCIL_TEST:
            self._sync_stencil()
        elif cap == GL_ALPHA_TEST:
            self._sync_alpha()
        elif cap == GL_BLEND:
            self._sync_blend()
        elif cap == GL_COLOR_LOGIC_OP:
            self._sync_logic()
        elif cap == GL_SCISSOR_TEST:
            self._sync_scissor()
        elif cap == GL_FOG:
            self._sync_fog()
        elif cap == GL_POLYGON_OFFSET_FILL:
            self._sync_poly_offset()
        elif cap in (GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE):
            self._sync_multisample()
        elif cap in (GL_TEXTURE_2D, GL_TEXTURE_1D):
            # a 1D texture is a 2D texture one texel high: the same switch and binding
            self.enabled.discard(cap)
            key = ("tex2d", self.active_unit)
            if on:
                self.enabled.add(key)
            else:
                self.enabled.discard(key)
            self._flush_draw()
        elif GL_TEXTURE_GEN_S <= cap <= GL_TEXTURE_GEN_Q:
            # per unit, as GL_TEXTURE_2D; the vertices made from now on carry it
            self.enabled.discard(cap)
            key = ("texgen", self.active_unit, cap - GL_TEXTURE_GEN_S)
            if on:
                self.enabled.add(key)
            else:
                self.enabled.discard(key)

    def glEnableClientState(self, cap):
        self._client_state(cap, True)

    def glDisableClientState(self, cap):
        self._client_state(cap, False)

    def _client_state(self, cap, on):
        key = {GL_VERTEX_ARRAY: "vertex", GL_NORMAL_ARRAY: "normal", GL_COLOR_ARRAY: "color",
               GL_TEXTURE_COORD_ARRAY: "tex%d" % self.client_unit, GL_FOG_COORDINATE_ARRAY: "fog",
               GL_ORDER_KEY_ARRAY_PND: "key", GL_POINT_SIZE_ARRAY_OES: "psize"}.get(cap)
        if key:
            self.arrays[key].enabled = on

    # ------------------------------------------------------------ matrices
    def _stack(self):
        if self.matrix_mode == GL_TEXTURE:
            return self.tex_stacks[self.active_unit]
        return self.stacks[self.matrix_mode]

    def glMatrixMode(self, mode):
        self.matrix_mode = mode

    def glClipPlane(self, plane, equation):
        """GL ES 1.1 §2.11: the plane is given in object coordinates and kept in eye coordinates,
        transformed by the inverse of the modelview matrix as it is now."""
        i = plane - GL_CLIP_PLANE0
        if not 0 <= i < MAX_CLIP_PLANES:
            self.unsupported["glClipPlane:%#x" % plane] = self.unsupported.get("glClipPlane:%#x" % plane, 0) + 1
            return
        e = [float(v) for v in equation]
        inv = m_inverse(self.stacks[GL_MODELVIEW][-1])
        if inv is None:
            inv = m_identity()
        # the row vector e times the inverse: component j is e . column j
        self.user_planes[i] = [e[0] * inv[j * 4] + e[1] * inv[j * 4 + 1] + e[2] * inv[j * 4 + 2]
                               + e[3] * inv[j * 4 + 3] for j in range(4)]

    glClipPlanef = glClipPlane

    # ------------------------------------- texture coordinate generation (desktop GL 1.x)
    def glTexGeni(self, coord, pname, param):
        if pname != GL_TEXTURE_GEN_MODE:
            self.unsupported["glTexGen pname %#x" % pname] = self.unsupported.get("glTexGen pname %#x" % pname, 0) + 1
            return
        self._texgen_set(coord, pname, [param])

    glTexGenf = glTexGend = glTexGeni

    def glTexGenfv(self, coord, pname, params):
        self._texgen_set(coord, pname, params)

    glTexGeniv = glTexGendv = glTexGenfv

    def _texgen_set(self, coord, pname, params):
        """Desktop GL 1.x §2.11.4 for the active unit: the mode, or a plane. An object plane is
        kept as given; an eye plane, like a clip plane, transformed by the inverse of the
        modelview matrix as it is now."""
        c = coord - GL_S
        tg = self.texgen[self.active_unit]
        if not 0 <= c < 4:
            self.unsupported["glTexGen coord %#x" % coord] = self.unsupported.get("glTexGen coord %#x" % coord, 0) + 1
            return
        if pname == GL_TEXTURE_GEN_MODE:
            mode = int(params[0])
            if mode in (GL_OBJECT_LINEAR, GL_EYE_LINEAR) or (mode == GL_SPHERE_MAP and c < 2):
                tg["mode"][c] = mode
            else:
                self.unsupported["glTexGen mode %#x" % mode] = self.unsupported.get("glTexGen mode %#x" % mode, 0) + 1
        elif pname == GL_OBJECT_PLANE:
            tg["obj"][c] = [float(v) for v in params[:4]]
        elif pname == GL_EYE_PLANE:
            e = [float(v) for v in params[:4]]
            inv = m_inverse(self.stacks[GL_MODELVIEW][-1])
            if inv is None:
                inv = m_identity()
            tg["eye"][c] = [e[0] * inv[j * 4] + e[1] * inv[j * 4 + 1] + e[2] * inv[j * 4 + 2]
                            + e[3] * inv[j * 4 + 3] for j in range(4)]
        else:
            self.unsupported["glTexGen pname %#x" % pname] = self.unsupported.get("glTexGen pname %#x" % pname, 0) + 1

    def glLoadIdentity(self):
        self._stack()[-1] = m_identity()

    def glLoadMatrixf(self, m):
        self._stack()[-1] = [float(v) for v in m]

    glLoadMatrixd = glLoadMatrixf

    def glMultMatrixf(self, m):
        st = self._stack()
        st[-1] = m_mul(st[-1], [float(v) for v in m])

    glMultMatrixd = glMultMatrixf

    def glLoadTransposeMatrixf(self, m):
        t = [m[(i % 4) * 4 + i // 4] for i in range(16)]
        self.glLoadMatrixf(t)

    def glPushMatrix(self):
        st = self._stack()
        st.append(list(st[-1]))

    def glPopMatrix(self):
        st = self._stack()
        if len(st) > 1:
            st.pop()

    def glTranslatef(self, x, y, z):
        self.glMultMatrixf([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1])

    glTranslated = glTranslatef

    def glScalef(self, x, y, z):
        self.glMultMatrixf([x, 0, 0, 0, 0, y, 0, 0, 0, 0, z, 0, 0, 0, 0, 1])

    glScaled = glScalef

    def glRotatef(self, angle, x, y, z):
        n = math.sqrt(x * x + y * y + z * z)
        if n == 0.0:
            return
        x, y, z = x / n, y / n, z / n
        c, s = math.cos(math.radians(angle)), math.sin(math.radians(angle))
        t = 1.0 - c
        m = [t * x * x + c, t * x * y + s * z, t * x * z - s * y, 0,
             t * x * y - s * z, t * y * y + c, t * y * z + s * x, 0,
             t * x * z + s * y, t * y * z - s * x, t * z * z + c, 0,
             0, 0, 0, 1]
        self.glMultMatrixf(m)

    glRotated = glRotatef

    def glOrtho(self, l, r, b, t, n, f):
        m = [2 / (r - l), 0, 0, 0, 0, 2 / (t - b), 0, 0, 0, 0, -2 / (f - n), 0,
             -(r + l) / (r - l), -(t + b) / (t - b), -(f + n) / (f - n), 1]
        self.glMultMatrixf(m)

    glOrthof = glOrtho

    def glFrustum(self, l, r, b, t, n, f):
        m = [2 * n / (r - l), 0, 0, 0, 0, 2 * n / (t - b), 0, 0,
             (r + l) / (r - l), (t + b) / (t - b), -(f + n) / (f - n), -1,
             0, 0, -2 * f * n / (f - n), 0]
        self.glMultMatrixf(m)

    glFrustumf = glFrustum

    def gluPerspective(self, fovy, aspect, n, f):
        t = n * math.tan(math.radians(fovy) / 2)
        self.glFrustum(-t * aspect, t * aspect, -t, t, n, f)

    def gluLookAt(self, ex, ey, ez, cx, cy, cz, ux, uy, uz):
        f = v3_normalize([cx - ex, cy - ey, cz - ez])
        up = v3_normalize([ux, uy, uz])
        s = v3_normalize([f[1] * up[2] - f[2] * up[1], f[2] * up[0] - f[0] * up[2], f[0] * up[1] - f[1] * up[0]])
        u = [s[1] * f[2] - s[2] * f[1], s[2] * f[0] - s[0] * f[2], s[0] * f[1] - s[1] * f[0]]
        m = [s[0], u[0], -f[0], 0, s[1], u[1], -f[1], 0, s[2], u[2], -f[2], 0, 0, 0, 0, 1]
        self.glMultMatrixf(m)
        self.glTranslatef(-ex, -ey, -ez)

    def glViewport(self, x, y, w, h):
        sx, sy = self.vp_scale
        self.viewport = (x * sx, y * sy, w * sx, h * sy)
        self._sync_scissor()

    def glDepthRange(self, n, f):
        self.depth_range = (float(n), float(f))

    glDepthRangef = glDepthRange

    # ------------------------------------------------------------- state
    def glShadeModel(self, mode):
        self.shade_flat = (mode == GL_FLAT)

    def glCullFace(self, mode):
        self.cull_face = mode
        self._sync_cull()

    def glPolygonMode(self, face, mode):
        """How the front and the back faces of polygons are drawn (SPEC D32; _poly_mode_draw)."""
        if mode not in (GL_POINT, GL_LINE, GL_FILL):
            return
        if face in (GL_FRONT, GL_FRONT_AND_BACK):
            self.poly_mode[0] = mode
        if face in (GL_BACK, GL_FRONT_AND_BACK):
            self.poly_mode[1] = mode

    def glFrontFace(self, mode):
        self.front_face = mode
        self._sync_cull()

    def glDepthFunc(self, func):
        self.depth_func = func
        self._sync_depth()

    def glDepthMask(self, flag):
        self.depth_mask = bool(flag)
        self._sync_depth()

    def glBlendFunc(self, src, dst):
        self.glBlendFuncSeparate(src, dst, src, dst)

    def glBlendFuncSeparate(self, src, dst, srca, dsta):
        self.blend_src, self.blend_dst, self.blend_src_a, self.blend_dst_a = src, dst, srca, dsta
        self._sync_blend()

    def glBlendEquation(self, eq):
        self.blend_eq = eq
        self._sync_blend()

    def glBlendColor(self, r, g, b, a):
        self.blend_color = [r, g, b, a]
        self._sync_blend()

    def glAlphaFunc(self, func, ref):
        self.alpha_func, self.alpha_ref = func, ref
        self._sync_alpha()

    def glStencilFunc(self, func, ref, mask):
        self.stencil.update(func=func, ref=ref, cmask=mask)
        self._sync_stencil()

    def glStencilOp(self, sfail, dpfail, dppass):
        self.stencil.update(sfail=sfail, dpfail=dpfail, dppass=dppass)
        self._sync_stencil()

    def glStencilMask(self, mask):
        self.stencil["wmask"] = mask
        self._sync_stencil()

    def glLogicOp(self, op):
        self.logic_op = op
        self._sync_logic()

    def glColorMask(self, r, g, b, a):
        self.color_mask = [bool(r), bool(g), bool(b), bool(a)]
        self._sync_color_mask()

    def glScissor(self, x, y, w, h):
        sx, sy = self.vp_scale
        self.scissor = (int(round(x * sx)), int(round(y * sy)), int(round(w * sx)), int(round(h * sy)))
        self._sync_scissor()

    def glClearColor(self, r, g, b, a):
        self.clear_color = [r, g, b, a]

    def glClearDepth(self, d):
        self.clear_depth = d

    glClearDepthf = glClearDepth

    def glClearStencil(self, s):
        self.clear_stencil = s

    def glPolygonOffset(self, factor, units):
        self.poly_offset = (factor, units)
        self._sync_poly_offset()

    def glSampleCoverage(self, value, invert):
        self.sample_coverage = (value, bool(invert))
        self._sync_multisample()

    def glPointSize(self, s):
        self.point_size = s

    def glPointParameterf(self, pname, param):
        if pname == GL_POINT_SIZE_MIN:
            self.point_params["min"] = param
        elif pname == GL_POINT_SIZE_MAX:
            self.point_params["max"] = param
        elif pname == GL_POINT_FADE_THRESHOLD_SIZE:
            self.point_params["fade"] = param
        elif pname == GL_POINT_DISTANCE_ATTENUATION:
            self.point_params["att"] = [param, 0.0, 0.0]

    def glPointParameterfv(self, pname, params):
        if pname == GL_POINT_DISTANCE_ATTENUATION:
            self.point_params["att"] = [float(x) for x in list(params)[:3]] + [0.0] * (3 - len(list(params)[:3]))
        else:
            self.glPointParameterf(pname, list(params)[0])

    glPointParameterx = glPointParameterf
    glPointParameterxv = glPointParameterfv

    def _point_size_and_fade(self, v):
        """Derived point size (ES 1.1 §3.3): size / sqrt(a + b d + c d^2) with d the eye distance,
        clamped to [min, max]; below the fade threshold the size is held and alpha fades with
        (derived / threshold)^2 when multisampling is on."""
        a, b, c = self.point_params["att"]
        ex, ey, ez = v["eye"][0], v["eye"][1], v["eye"][2]
        d = math.sqrt(ex * ex + ey * ey + ez * ez)
        att = a + b * d + c * d * d
        base = v.get("psize", self.point_size)          # a point size array's value (SPEC 4.9)
        derived = base / math.sqrt(att) if att > 0 else base
        derived = max(self.point_params["min"], min(self.point_params["max"], derived))
        fade = 1.0
        if self.msaa and self.gl_multisample and derived < self.point_params["fade"]:
            fade = (derived / self.point_params["fade"]) ** 2
            derived = self.point_params["fade"]
        return derived, fade

    def glLineWidth(self, w):
        self.line_width = w

    def glLineStipple(self, factor, pattern):
        """Dashed lines (SPEC D42, _line_stippled): each bit of the pattern, from the low one, for
        FACTOR pixels of a line in turn, while GL_LINE_STIPPLE is on."""
        self.line_stipple = (max(1, min(256, int(factor))), int(pattern) & 0xFFFF)

    def glPixelStorei(self, pname, value):
        if pname == GL_UNPACK_ALIGNMENT:
            self.unpack_alignment = value
        elif pname == GL_UNPACK_ROW_LENGTH:
            self.unpack_row_length = value

    def glHint(self, target, mode):
        pass

    def glFlush(self):
        pass

    def glFinish(self):
        self._ord_flush()               # draws the ordered set collected so far (SPEC 4.6)

    # -------------------------------- ordered translucency, window-space vertices (SPEC 4.6, 4.7)
    def glOrderKeyPointerPND(self, type_, stride, ptr):
        """The keys of the vertices of array draws (SPEC 4.6): binary32 values, one a vertex."""
        if type_ != GL_FLOAT:
            self.unsupported["glOrderKeyPointerPND: type"] = self.unsupported.get("glOrderKeyPointerPND: type", 0) + 1
            return
        self._set_pointer("key", 1, type_, stride, ptr)

    def glPointSizePointerOES(self, type_, stride, ptr):
        """The points' sizes in draws from the arrays (SPEC 4.9, D52): binary32 values, one a
        vertex, in place of glPointSize's."""
        if type_ != GL_FLOAT:
            self.unsupported["glPointSizePointerOES: type"] = self.unsupported.get("glPointSizePointerOES: type", 0) + 1
            return
        self._set_pointer("psize", 1, type_, stride, ptr)

    def glOrderKeyfPND(self, k):
        """The current key: of the vertices of immediate mode, and of array draws without the key
        array. Until it is set a vertex's key is its 1/w."""
        self.cur_key = ORD.r32(float(k))

    def glOrderParameterfPND(self, pname, value):
        v = ORD.r32(float(value))
        if pname == GL_ORDER_SHALLOW_PND:
            self.order_shallow = v
        elif pname == GL_ORDER_DEEP_PND:
            self.order_deep = v
        elif pname == GL_ORDER_CUTS_PND:
            self.order_cuts = v
        elif pname == GL_ORDER_PARTS_PND:
            self.order_parts = v

    def glWindowOriginPND(self, origin):
        if origin in (GL_LOWER_LEFT, GL_UPPER_LEFT):
            self.win_origin = origin

    def glCullMinAreaPND(self, a):
        """A triangle whose window cross product is less than A is not drawn (SPEC 4.7)."""
        self.min_area = ORD.r32(float(a))

    def glGetError(self):
        return 0

    def glClear(self, mask):
        # depth or stencil values a later draw could test against (_read_sync): none after a whole
        # clear to the start values (the C driver's gl_state.c, glClear)
        x, y, w, h = self.scissor
        whole = GL_SCISSOR_TEST not in self.enabled or (x <= 0 and y <= 0 and x + w >= self.width and y + h >= self.height)
        wm = self.stencil["wmask"] & 0xFF
        if (mask & GL_DEPTH_BUFFER_BIT) and self.depth_mask:
            self.z_live = not (whole and self.clear_depth >= 1.0)
        if (mask & GL_STENCIL_BUFFER_BIT) and wm:
            self.s_live = (not (whole and wm == 0xFF and not (self.clear_stencil & 0xFF))) or (self.s_live and wm != 0xFF)
        c = self.clear_color
        self._clear(mask, S.rgba_pack(to_u8(c[0]), to_u8(c[1]), to_u8(c[2]), to_u8(c[3])))

    def _clear(self, mask, color):
        """glClear's packets with the color word given (a window-filling rectangle's, SPEC 4.8)"""
        self._flush_draw()
        self._set_reg(S.CLEAR_COLOR, color)
        self._set_reg(S.CLEAR_DEPTH, max(0, min(0xFFFFFF, int(round(clamp01(self.clear_depth) * 16777215)))))
        self._set_reg(S.CLEAR_STENCIL, self.clear_stencil & 0xFF)
        # by the scissor alone, not the viewport the draws' registers are cut to (_sync_scissor)
        self._set_reg(S.SCISSOR_MIN, self._sc_plain[0])
        self._set_reg(S.SCISSOR_MAX, self._sc_plain[1])
        self.cw.clear(bool(mask & GL_COLOR_BUFFER_BIT), bool(mask & GL_DEPTH_BUFFER_BIT), bool(mask & GL_STENCIL_BUFFER_BIT))
        self._sync_scissor()
        self.fstats["clears"] += 1
        self.part_drawn = True

    # ------------------------------------------------------------- fog
    def glFogf(self, pname, v):
        if pname == GL_FOG_MODE:
            self.fog["mode"] = int(v)
        elif pname == GL_FOG_COORDINATE_SOURCE:
            self.fog["src"] = int(v)
        elif pname == GL_FOG_DENSITY:
            self.fog["density"] = v
        elif pname == GL_FOG_START:
            self.fog["start"] = v
        elif pname == GL_FOG_END:
            self.fog["end"] = v

    glFogi = glFogf

    def glFogfv(self, pname, v):
        if pname == GL_FOG_COLOR:
            self.fog["color"] = [float(x) for x in v[:4]]
            self._sync_fog()
        else:
            self.glFogf(pname, v[0])

    glFogiv = glFogfv

    def glFogCoordd(self, coord):
        """The fog coordinate (OpenGL 1.4, GL_EXT_fog_coord): with GL_FOG_COORDINATE_SOURCE at
        GL_FOG_COORDINATE a vertex's fog comes from this value (or the fog coordinate array's)
        in place of its distance."""
        self.cur_fogc = float(coord)

    glFogCoordf = glFogCoorddEXT = glFogCoordfEXT = glFogCoordd

    def glFogCoordfv(self, v):
        self.glFogCoordd(v[0])

    glFogCoorddv = glFogCoordfvEXT = glFogCoorddvEXT = glFogCoordfv

    def _fog_factor(self, eye, fogc=0.0):
        if GL_FOG not in self.enabled:
            return 255
        z = abs(fogc if self.fog["src"] == GL_FOG_COORDINATE else eye[2])
        fg = self.fog
        if fg["mode"] == GL_LINEAR_FOG:
            d = fg["end"] - fg["start"]
            f = (fg["end"] - z) / d if d != 0 else 1.0
        elif fg["mode"] == GL_EXP:
            f = math.exp(-fg["density"] * z)
        else:
            f = math.exp(-(fg["density"] * z) ** 2)
        return to_u8(f)

    # --------------------------------------------------------- lighting
    def glLightfv(self, light, pname, v):
        L = self.lights[light - GL_LIGHT0]
        v = [float(x) for x in v]
        if pname == GL_AMBIENT:
            L.ambient = v[:4]
        elif pname == GL_DIFFUSE:
            L.diffuse = v[:4]
        elif pname == GL_SPECULAR:
            L.specular = v[:4]
        elif pname == GL_POSITION:
            L.position = m_vec(self.stacks[GL_MODELVIEW][-1], v[:4])
        elif pname == GL_SPOT_DIRECTION:
            mv = self.stacks[GL_MODELVIEW][-1]
            d = m_vec(mv, [v[0], v[1], v[2], 0.0])
            L.spot_dir = d[:3]
        elif pname == GL_SPOT_EXPONENT:
            L.spot_exp = v[0]
        elif pname == GL_SPOT_CUTOFF:
            L.spot_cutoff = v[0]
        elif pname == GL_CONSTANT_ATTENUATION:
            L.att[0] = v[0]
        elif pname == GL_LINEAR_ATTENUATION:
            L.att[1] = v[0]
        elif pname == GL_QUADRATIC_ATTENUATION:
            L.att[2] = v[0]

    def glLightf(self, light, pname, v):
        self.glLightfv(light, pname, [v])

    glLighti = glLightf
    glLightiv = glLightfv

    def glLightModelfv(self, pname, v):
        if pname == GL_LIGHT_MODEL_AMBIENT:
            self.light_model_ambient = [float(x) for x in v[:4]]
        elif pname == GL_LIGHT_MODEL_LOCAL_VIEWER:
            self.local_viewer = bool(v[0])
        elif pname == GL_LIGHT_MODEL_TWO_SIDE:
            self.two_side = bool(v[0])

    def glLightModelf(self, pname, v):
        self.glLightModelfv(pname, [v])

    glLightModeli = glLightModelf
    glLightModeliv = glLightModelfv

    def glMaterialfv(self, face, pname, v):
        v = [float(x) for x in v]
        faces = [0, 1] if face == GL_FRONT_AND_BACK else [0] if face == GL_FRONT else [1]
        for fi in faces:
            M = self.material[fi]
            if pname == GL_AMBIENT:
                M.ambient = v[:4]
            elif pname == GL_DIFFUSE:
                M.diffuse = v[:4]
            elif pname == GL_AMBIENT_AND_DIFFUSE:
                M.ambient = v[:4]
                M.diffuse = v[:4]
            elif pname == GL_SPECULAR:
                M.specular = v[:4]
            elif pname == GL_EMISSION:
                M.emission = v[:4]
            elif pname == GL_SHININESS:
                M.shininess = v[0]

    def glMaterialf(self, face, pname, v):
        self.glMaterialfv(face, pname, [v])

    glMateriali = glMaterialf
    glMaterialiv = glMaterialfv

    def glColorMaterial(self, face, mode):
        self.color_material_face = face
        self.color_material_mode = mode

    def _material_for(self, fi, color):
        M = self.material[fi]
        if GL_COLOR_MATERIAL in self.enabled and (self.color_material_face == GL_FRONT_AND_BACK
                                                   or (self.color_material_face == GL_FRONT) == (fi == 0)):
            amb, dif, spec, emi = M.ambient, M.diffuse, M.specular, M.emission
            mode = self.color_material_mode
            if mode == GL_AMBIENT_AND_DIFFUSE:
                amb, dif = color, color
            elif mode == GL_AMBIENT:
                amb = color
            elif mode == GL_DIFFUSE:
                dif = color
            elif mode == GL_SPECULAR:
                spec = color
            elif mode == GL_EMISSION:
                emi = color
            return amb, dif, spec, emi, M.shininess
        return M.ambient, M.diffuse, M.specular, M.emission, M.shininess

    def _light_vertex(self, eye, n, color, back):
        amb_m, dif_m, spec_m, emi_m, shin = self._material_for(1 if back else 0, color)
        if back:
            n = [-n[0], -n[1], -n[2]]
        r = [emi_m[i] + self.light_model_ambient[i] * amb_m[i] for i in range(3)]
        for li in range(8):
            if (GL_LIGHT0 + li) not in self.enabled:
                continue
            L = self.lights[li]
            if L.position[3] == 0.0:
                vp = v3_normalize(L.position[:3])
                att = 1.0
            else:
                d = [L.position[0] / L.position[3] - eye[0], L.position[1] / L.position[3] - eye[1],
                     L.position[2] / L.position[3] - eye[2]]
                dist = math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2])
                vp = v3_normalize(d)
                att = 1.0 / (L.att[0] + L.att[1] * dist + L.att[2] * dist * dist) if (L.att[0] + L.att[1] * dist + L.att[2] * dist * dist) > 0 else 1.0
            spot = 1.0
            if L.spot_cutoff != 180.0:
                sd = v3_normalize(L.spot_dir)
                cosang = -(vp[0] * sd[0] + vp[1] * sd[1] + vp[2] * sd[2])
                if cosang < math.cos(math.radians(L.spot_cutoff)):
                    spot = 0.0
                else:
                    spot = max(cosang, 0.0) ** L.spot_exp if L.spot_exp > 0 else 1.0
            if att * spot == 0.0:
                continue
            ndl = max(0.0, n[0] * vp[0] + n[1] * vp[1] + n[2] * vp[2])
            if ndl > 0.0 and shin >= 0.0 and any(spec_m[i] * L.specular[i] > 0 for i in range(3)):
                if self.local_viewer:
                    ve = v3_normalize([-eye[0], -eye[1], -eye[2]])
                else:
                    ve = [0.0, 0.0, 1.0]
                h = v3_normalize([vp[0] + ve[0], vp[1] + ve[1], vp[2] + ve[2]])
                ndh = max(0.0, n[0] * h[0] + n[1] * h[1] + n[2] * h[2])
                specf = ndh ** shin if shin > 0 else (1.0 if ndh > 0 else 0.0)
            else:
                specf = 0.0
            for i in range(3):
                r[i] += att * spot * (L.ambient[i] * amb_m[i] + ndl * L.diffuse[i] * dif_m[i]
                                      + specf * L.specular[i] * spec_m[i])
        return [clamp01(r[0]), clamp01(r[1]), clamp01(r[2]), clamp01(dif_m[3])]

    # ----------------------------------------------------- immediate mode
    def glColor4f(self, r, g, b, a):
        self.cur_color = [float(r), float(g), float(b), float(a)]

    def glColor3f(self, r, g, b):
        self.glColor4f(r, g, b, 1.0)

    def glColor4fv(self, v):
        self.glColor4f(*v[:4])

    def glColor3fv(self, v):
        self.glColor4f(v[0], v[1], v[2], 1.0)

    def glColor4ub(self, r, g, b, a):
        self.glColor4f(r / 255.0, g / 255.0, b / 255.0, a / 255.0)

    def glColor3ub(self, r, g, b):
        self.glColor4ub(r, g, b, 255)

    def glColor4ubv(self, v):
        self.glColor4ub(*v[:4])

    def glColor3ubv(self, v):
        self.glColor3ub(*v[:3])

    glColor4d = glColor4f
    glColor3d = glColor3f
    glColor4dv = glColor4fv
    glColor3dv = glColor3fv

    def glNormal3f(self, x, y, z):
        self.cur_normal = [float(x), float(y), float(z)]

    def glNormal3fv(self, v):
        self.glNormal3f(*v[:3])

    glNormal3d = glNormal3f
    glNormal3dv = glNormal3fv

    def glTexCoord2f(self, s, t):
        self.cur_tex[0] = [float(s), float(t), 0.0, 1.0]

    def glTexCoord2fv(self, v):
        self.glTexCoord2f(v[0], v[1])

    glTexCoord2d = glTexCoord2f
    glTexCoord2i = glTexCoord2f
    glTexCoord2dv = glTexCoord2fv

    def glTexCoord4f(self, s, t, r, q):
        self.cur_tex[0] = [float(s), float(t), float(r), float(q)]

    def glTexCoord3f(self, s, t, r):
        self.glTexCoord4f(s, t, r, 1.0)

    def glMultiTexCoord2f(self, unit, s, t):
        self.cur_tex[unit - GL_TEXTURE0] = [float(s), float(t), 0.0, 1.0]

    glMultiTexCoord2fARB = glMultiTexCoord2f

    def glMultiTexCoord4f(self, unit, s, t, r, q):
        self.cur_tex[unit - GL_TEXTURE0] = [float(s), float(t), float(r), float(q)]

    glMultiTexCoord4fARB = glMultiTexCoord4f

    def glMultiTexCoord2fv(self, unit, v):
        self.glMultiTexCoord2f(unit, v[0], v[1])

    glMultiTexCoord2fvARB = glMultiTexCoord2fv

    def glBegin(self, mode):
        self.in_begin = mode
        self.begin_verts = []

    def glVertex4f(self, x, y, z, w):
        if self.in_begin is None:
            return
        self.begin_verts.append(self._make_vertex([float(x), float(y), float(z), float(w)],
                                                  self.cur_normal, self.cur_color,
                                                  [list(self.cur_tex[0]), list(self.cur_tex[1])], self.cur_fogc,
                                                  self.cur_key))

    def glVertex3f(self, x, y, z):
        self.glVertex4f(x, y, z, 1.0)

    def glVertex2f(self, x, y):
        self.glVertex4f(x, y, 0.0, 1.0)

    def glVertex3fv(self, v):
        self.glVertex4f(v[0], v[1], v[2], 1.0)

    def glVertex2fv(self, v):
        self.glVertex4f(v[0], v[1], 0.0, 1.0)

    def glVertex4fv(self, v):
        self.glVertex4f(*v[:4])

    glVertex3d = glVertex3f
    glVertex2d = glVertex2f
    glVertex3dv = glVertex3fv
    glVertex2dv = glVertex2fv
    glVertex3i = glVertex3f
    glVertex2i = glVertex2f
    glVertex2s = glVertex2f
    glVertex3s = glVertex3f

    def glVertex2iv(self, v):
        self.glVertex2f(v[0], v[1])

    def glVertex3iv(self, v):
        self.glVertex3f(v[0], v[1], v[2])

    glVertex2sv = glVertex2iv
    glVertex3sv = glVertex3iv

    def glEnd(self):
        if self.in_begin is None:
            return
        mode, verts = self.in_begin, self.begin_verts
        self.in_begin, self.begin_verts = None, []
        self._draw_primitives(mode, verts)

    def glRectf(self, x1, y1, x2, y2):
        self.glBegin(GL_QUADS)
        self.glVertex2f(x1, y1)
        self.glVertex2f(x2, y1)
        self.glVertex2f(x2, y2)
        self.glVertex2f(x1, y2)
        self.glEnd()

    glRecti = glRectf

    # ----------------------------------------------------- vertex arrays
    def glActiveTexture(self, unit):
        self.active_unit = unit - GL_TEXTURE0

    glActiveTextureARB = glActiveTexture

    def glClientActiveTexture(self, unit):
        self.client_unit = unit - GL_TEXTURE0

    glClientActiveTextureARB = glClientActiveTexture

    def _set_pointer(self, key, size, type_, stride, data):
        ap = self.arrays[key]
        ap.size, ap.type, ap.stride = size, type_, stride
        ap.data = bytes(data) if isinstance(data, (bytes, bytearray)) else b""

    def glVertexPointer(self, size, type_, stride, ptr):
        self._set_pointer("vertex", size, type_, stride, ptr)

    def glNormalPointer(self, type_, stride, ptr):
        self._set_pointer("normal", 3, type_, stride, ptr)

    def glColorPointer(self, size, type_, stride, ptr):
        self._set_pointer("color", size, type_, stride, ptr)

    def glTexCoordPointer(self, size, type_, stride, ptr):
        self._set_pointer("tex%d" % self.client_unit, size, type_, stride, ptr)

    def glFogCoordPointer(self, type_, stride, ptr):
        self._set_pointer("fog", 1, type_, stride, ptr)

    glFogCoordPointerEXT = glFogCoordPointer

    def _read_array(self, ap, i, normalize):
        n = ap.size
        bgra = n == GL_BGRA             # GL_ARB_vertex_array_bgra (SPEC 4.7): bytes B, G, R, A
        if bgra:
            if ap.type != GL_UNSIGNED_BYTE:
                return None
            n = 4
        ts = TYPE_SIZE[ap.type]
        stride = ap.stride if ap.stride else n * ts
        off = i * stride
        if off + n * ts > len(ap.data):
            return None
        vals = struct.unpack_from("<%d%s" % (n, TYPE_FMT[ap.type]), ap.data, off)
        if bgra:
            vals = (vals[2], vals[1], vals[0], vals[3])
        if normalize and ap.type not in (GL_FLOAT, GL_DOUBLE):
            k = TYPE_NORM[ap.type]
            return [v / k for v in vals]
        return list(vals)

    def _array_vertex(self, i, sized=False):
        """Array element i as a vertex; SIZED: of a draw from the arrays, which takes a point size
        array's value (SPEC 4.9; glArrayElement does not)."""
        v = self._read_array(self.arrays["vertex"], i, False)
        if v is None:
            return None
        pos = [v[0], v[1] if len(v) > 1 else 0.0, v[2] if len(v) > 2 else 0.0, v[3] if len(v) > 3 else 1.0]
        n = self.cur_normal
        if self.arrays["normal"].enabled:
            nn = self._read_array(self.arrays["normal"], i, True)
            if nn is not None:
                n = nn
        c = self.cur_color
        if self.arrays["color"].enabled:
            cc = self._read_array(self.arrays["color"], i, True)
            if cc is not None:
                c = cc + [1.0] if len(cc) == 3 else cc
        tex = [list(self.cur_tex[0]), list(self.cur_tex[1])]
        for u in range(2):
            ap = self.arrays["tex%d" % u]
            if ap.enabled:
                t = self._read_array(ap, i, False)
                if t is not None:
                    tex[u] = [t[0], t[1] if len(t) > 1 else 0.0, t[2] if len(t) > 2 else 0.0, t[3] if len(t) > 3 else 1.0]
        fogc = self.cur_fogc
        if self.arrays["fog"].enabled:
            fc = self._read_array(self.arrays["fog"], i, False)
            if fc is not None:
                fogc = fc[0]
        key = self.cur_key
        if self.arrays["key"].enabled:
            kk = self._read_array(self.arrays["key"], i, False)
            if kk is not None:
                key = kk[0]
        vert = self._make_vertex(pos, n, c, tex, fogc, key)
        if sized and self.arrays["psize"].enabled:
            ps = self._read_array(self.arrays["psize"], i, False)
            if ps is not None and vert is not None:
                vert["psize"] = ps[0]
        return vert

    @staticmethod
    def _f32(x):
        return struct.unpack("<f", struct.pack("<f", x))[0]

    def _list_element(self, i):
        """A display list being compiled: array element i as the calls GL defines it by (OpenGL
        1.5, section 5.4: the arrays are dereferenced when the draw is compiled), the values of
        the enabled arrays and then its vertex; an attribute whose array is off takes the current
        value of the time the list runs. The C driver records the same (gl_draw.c, list_element);
        texture coordinates of three or four values and the second unit's pass through binary32
        there, as its list replays them."""
        v = self._read_array(self.arrays["vertex"], i, False)
        if v is None:
            return False
        rec = self.lists[self.compiling]
        for u in range(2):
            ap = self.arrays["tex%d" % u]
            t = self._read_array(ap, i, False) if ap.enabled else None
            if t is None:
                continue
            k = len(t)
            tt = [t[0], t[1] if k > 1 else 0.0, t[2] if k > 2 else 0.0, t[3] if k > 3 else 1.0]
            if u == 1:
                rec.append(("glMultiTexCoord4f", (GL_TEXTURE1,) + tuple(self._f32(x) for x in tt)))
            elif k <= 2:
                rec.append(("glTexCoord2f", (tt[0], tt[1])))
            else:
                rec.append(("glTexCoord4f", tuple(self._f32(x) for x in tt)))
        if self.arrays["color"].enabled:
            c = self._read_array(self.arrays["color"], i, True)
            if c is not None:
                rec.append(("glColor4f", tuple(c + [1.0] if len(c) == 3 else c)))
        if self.arrays["fog"].enabled:
            fc = self._read_array(self.arrays["fog"], i, False)
            if fc is not None:
                rec.append(("glFogCoordd", (fc[0],)))
        if self.arrays["normal"].enabled:
            n = self._read_array(self.arrays["normal"], i, True)
            if n is not None:
                rec.append(("glNormal3f", tuple(n[:3])))
        if self.arrays["key"].enabled:
            kk = self._read_array(self.arrays["key"], i, False)
            if kk is not None:
                rec.append(("glOrderKeyfPND", (kk[0],)))
        rec.append(("glVertex4f", (v[0], v[1] if len(v) > 1 else 0.0, v[2] if len(v) > 2 else 0.0,
                                   v[3] if len(v) > 3 else 1.0)))
        return True

    LIST_ARRAYS = ("vertex", "normal", "color", "tex0", "tex1", "fog", "key")

    def _list_arrays(self, mode, lo, nv, idx=None):
        """A display list being compiled: an array draw as itself, with a copy of the elements
        lo .. lo + nv - 1 of each enabled array (in their own types) and, for glDrawElements, its
        indices less lo; the list draws it through the arrays' path (_arrays_run). The C driver
        records the same (gl_draw.c, list_arrays). False when an enabled array cannot give every
        element: the caller takes the draw apart into immediate calls instead."""
        if lo < 0 or nv <= 0 or nv > (1 << 24):
            return False
        copies = {}
        for key in self.LIST_ARRAYS:
            ap = self.arrays[key]
            if not ap.enabled:
                continue
            ts = TYPE_SIZE.get(ap.type, 0)
            if not ts or not 1 <= ap.size <= 4:
                return False
            es = ap.size * ts
            st = ap.stride if ap.stride else es
            if (lo + nv - 1) * st + es > len(ap.data):
                return False
            c = ArrayPointer()
            c.size, c.type, c.stride, c.enabled = ap.size, ap.type, 0, True
            c.data = b"".join(ap.data[(lo + j) * st:(lo + j) * st + es] for j in range(nv))
            copies[key] = c
        self.lists[self.compiling].append(("_arrays_run", (mode, nv, copies, idx)))
        return True

    def _arrays_run(self, mode, count, copies, idx):
        saved = self.arrays
        self.arrays = {key: copies.get(key, ArrayPointer()) for key in saved}
        try:
            if idx is not None:
                self.glDrawElements(mode, len(idx) // 4, GL_UNSIGNED_INT, idx)
            else:
                self.glDrawArrays(mode, 0, count)
        finally:
            self.arrays = saved

    def glDrawArrays(self, mode, first, count):
        if not self.arrays["vertex"].enabled:
            return
        if self.compiling is not None and count > 0:
            if not self._list_arrays(mode, first, count):
                self.lists[self.compiling].append(("glBegin", (mode,)))
                for i in range(first, first + count):
                    if not self._list_element(i):
                        break
                self.lists[self.compiling].append(("glEnd", ()))
            if not self.compile_execute:
                return
        verts = []
        for i in range(first, first + count):
            v = self._array_vertex(i, True)
            if v is None:
                break
            verts.append(v)
        self._draw_primitives(mode, verts)

    def glDrawElements(self, mode, count, type_, indices):
        if not self.arrays["vertex"].enabled or not isinstance(indices, (bytes, bytearray)):
            return
        fmt = TYPE_FMT[type_]
        ts = TYPE_SIZE[type_]
        n = min(count, len(indices) // ts)
        idx = struct.unpack_from("<%d%s" % (n, fmt), indices, 0)
        if self.compiling is not None and count > 0:
            done = False
            if n:
                lo, hi = min(idx), max(idx)
                if hi - lo < 4 * n + 4096:
                    done = self._list_arrays(mode, lo, hi - lo + 1, struct.pack("<%dI" % n, *(i - lo for i in idx)))
            if not done:
                self.lists[self.compiling].append(("glBegin", (mode,)))
                for i in idx:
                    self._list_element(i)
                self.lists[self.compiling].append(("glEnd", ()))
            if not self.compile_execute:
                return
        cache = {}
        verts = []
        for i in idx:
            if i not in cache:
                cache[i] = self._array_vertex(i, True)
            if cache[i] is None:
                continue
            verts.append(cache[i])
        self._draw_primitives(mode, verts)

    def glDrawRangeElements(self, mode, start, end, count, type_, indices):
        self.glDrawElements(mode, count, type_, indices)

    def glArrayElement(self, i):
        if self.compiling is not None:
            self._list_element(i)
            if not self.compile_execute:
                return
        if self.in_begin is None:
            return
        v = self._array_vertex(i)
        if v is not None:
            self.begin_verts.append(v)

    def glLockArraysEXT(self, first, count):
        pass

    def glUnlockArraysEXT(self):
        pass

    # ------------------------------------------------------- display lists
    def glGenLists(self, n):
        base = self.next_list
        self.next_list += n
        return base

    def glNewList(self, lst, mode):
        self.lists[lst] = []
        self.compiling = lst
        self.compile_execute = (mode == GL_COMPILE_AND_EXECUTE)

    def glEndList(self):
        self.compiling = None

    def glCallList(self, lst):
        # A list called while another is compiled and carried out: its calls are not recorded
        # into that one (the wrapper above keeps the call itself).
        compiling, self.compiling = self.compiling, None
        try:
            for name, args in list(self.lists.get(lst, [])):
                self.call(name, args)
        finally:
            self.compiling = compiling

    def glListBase(self, base):
        """The number added to every name glCallLists is given (a font's first list, the text's
        characters as the names). In a list the names stay as given: the base is the one of the
        moment the list runs."""
        self.list_base = base

    def glCallLists(self, n, type_, lists):
        if isinstance(lists, (bytes, bytearray)):
            fmt = TYPE_FMT[type_]
            ts = TYPE_SIZE[type_]
            lists = struct.unpack_from("<%d%s" % (min(n, len(lists) // ts), fmt), lists, 0)
        for l in lists:
            self.glCallList(self.list_base + int(l))

    def glDeleteLists(self, lst, n):
        for i in range(lst, lst + n):
            self.lists.pop(i, None)

    def glIsList(self, lst):
        return lst in self.lists

    # ------------------------------------- attribute stacks (desktop GL 1.x; not in ES 1.1)
    # glPushAttrib saves the state of the groups in its mask; glPopAttrib restores the groups it
    # saved, in this order (the enable flags of a group with it, GL_ENABLE_BIT all of them), and
    # then brings the GPU's registers up to date. The C driver keeps the same groups and order.
    ATTRIB_GROUPS = (
        (GL_CURRENT_BIT, ("cur_color", "cur_normal", "cur_tex", "cur_fogc", "cur_key"), ()),
        (GL_POINT_BIT, ("point_size", "point_params", "coord_replace"), (GL_POINT_SMOOTH, GL_POINT_SPRITE_OES)),
        (GL_LINE_BIT, ("line_width", "line_stipple"), (GL_LINE_SMOOTH, GL_LINE_STIPPLE)),
        (GL_POLYGON_BIT, ("cull_face", "front_face", "poly_offset", "poly_mode", "min_area"),
         (GL_CULL_FACE, GL_POLYGON_OFFSET_FILL)),
        (GL_LIGHTING_BIT, ("lights", "material", "light_model_ambient", "local_viewer", "two_side",
                           "color_material_mode", "color_material_face", "shade_flat"),
         (GL_LIGHTING, GL_COLOR_MATERIAL) + tuple(GL_LIGHT0 + i for i in range(8))),
        (GL_FOG_BIT, ("fog",), (GL_FOG,)),
        (GL_DEPTH_BUFFER_BIT, ("depth_func", "depth_mask", "clear_depth"), (GL_DEPTH_TEST,)),
        (GL_STENCIL_BUFFER_BIT, ("stencil", "clear_stencil"), (GL_STENCIL_TEST,)),
        (GL_VIEWPORT_BIT, ("viewport", "depth_range"), ()),
        (GL_TRANSFORM_BIT, ("matrix_mode", "user_planes"),
         (GL_NORMALIZE, GL_RESCALE_NORMAL) + tuple(GL_CLIP_PLANE0 + i for i in range(MAX_CLIP_PLANES))),
        (GL_COLOR_BUFFER_BIT, ("alpha_func", "alpha_ref", "blend_src", "blend_dst", "blend_src_a", "blend_dst_a", "blend_eq",
                               "blend_color",
                               "logic_op", "color_mask", "clear_color"),
         (GL_ALPHA_TEST, GL_BLEND, GL_COLOR_LOGIC_OP, GL_DITHER)),
        (GL_TEXTURE_BIT, ("unit_tex", "texenv", "texgen", "active_unit"),
         (("tex2d", 0), ("tex2d", 1)) + tuple(("texgen", u, c) for u in range(2) for c in range(4))),
        (GL_SCISSOR_BIT, ("scissor",), (GL_SCISSOR_TEST,)),
        (GL_LIST_BIT, ("list_base",), ()),
        (GL_MULTISAMPLE_BIT, ("sample_coverage", "gl_multisample"),
         (GL_MULTISAMPLE, GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE)),
    )

    def glPushAttrib(self, mask):
        saved = {}
        for bit, fields, caps in self.ATTRIB_GROUPS:
            if mask & bit:
                saved[bit] = ({f: copy.deepcopy(getattr(self, f)) for f in fields},
                              {c for c in caps if c in self.enabled})
        if mask & GL_ENABLE_BIT:
            saved[GL_ENABLE_BIT] = set(self.enabled)
        self.attrib_stack.append(saved)

    def glPopAttrib(self):
        if not self.attrib_stack:
            self.unsupported["glPopAttrib: stack underflow"] = self.unsupported.get("glPopAttrib: stack underflow", 0) + 1
            return
        saved = self.attrib_stack.pop()
        if (GL_ENABLE_BIT in saved and GL_ORDERED_TRANSLUCENCY_PND in self.enabled
                and GL_ORDERED_TRANSLUCENCY_PND not in saved[GL_ENABLE_BIT]):
            self._ord_flush()           # the capability goes off: the set first (SPEC 4.6)
        self._flush_draw()
        for bit, fields, caps in self.ATTRIB_GROUPS:
            if bit in saved:
                values, on = saved[bit]
                for f in fields:
                    setattr(self, f, values[f])
                for c in caps:
                    if c in on:
                        self.enabled.add(c)
                    else:
                        self.enabled.discard(c)
        if GL_ENABLE_BIT in saved:
            self.enabled = set(saved[GL_ENABLE_BIT])
        self._sync_all_state()

    def glPushClientAttrib(self, mask):
        saved = {}
        if mask & GL_CLIENT_PIXEL_STORE_BIT:
            saved[GL_CLIENT_PIXEL_STORE_BIT] = (self.unpack_alignment, self.unpack_row_length)
        if mask & GL_CLIENT_VERTEX_ARRAY_BIT:
            saved[GL_CLIENT_VERTEX_ARRAY_BIT] = ({k: copy.copy(v) for k, v in self.arrays.items()}, self.client_unit)
        self.client_attrib_stack.append(saved)

    def glPopClientAttrib(self):
        if not self.client_attrib_stack:
            self.unsupported["glPopClientAttrib: stack underflow"] = self.unsupported.get("glPopClientAttrib: stack underflow", 0) + 1
            return
        saved = self.client_attrib_stack.pop()
        if GL_CLIENT_PIXEL_STORE_BIT in saved:
            self.unpack_alignment, self.unpack_row_length = saved[GL_CLIENT_PIXEL_STORE_BIT]
        if GL_CLIENT_VERTEX_ARRAY_BIT in saved:
            self.arrays, self.client_unit = saved[GL_CLIENT_VERTEX_ARRAY_BIT]

    # ----------------------------------------------------------- textures
    def glGenTextures(self, n, ids):
        if isinstance(ids, (list, tuple)):
            for t in ids:
                self.textures.setdefault(t, GLTexture(t))

    def glDeleteTextures(self, n, ids):
        for t in ids or []:
            tex = self.textures.pop(t, None)
            if tex is not None and tex.mem is not None:
                self.theap_later.append(tex.mem)
            for u in range(2):
                if self.unit_tex[u] == t:
                    self.unit_tex[u] = 0

    def glBindTexture(self, target, tid):
        if tid not in self.textures:
            self.textures[tid] = GLTexture(tid)
        if self.unit_tex[self.active_unit] != tid:
            self._flush_draw()
        self.unit_tex[self.active_unit] = tid

    def _tex(self):
        return self.textures.setdefault(self.unit_tex[self.active_unit], GLTexture(self.unit_tex[self.active_unit]))

    def glTexParameteri(self, target, pname, value):
        t = self._tex()
        if pname == GL_TEXTURE_WRAP_S:
            field, v = "wrap_s", WRAP.get(value, 0)
        elif pname == GL_TEXTURE_WRAP_T:
            field, v = "wrap_t", WRAP.get(value, 0)
        elif pname == GL_TEXTURE_MIN_FILTER:
            field, v = "min_filter", MIN_FILTER.get(value, 1)
        elif pname == GL_TEXTURE_MAG_FILTER:
            field, v = "mag_filter", 0 if value == GL_NEAREST else 1
        elif pname == GL_GENERATE_MIPMAP:
            field, v = "generate_mipmap", bool(value)
        elif pname == GL_TEXTURE_LOD_BIAS:
            field, v = "lod_bias", max(-32768, min(32767, int(round(float(value) * 256))))
        else:
            return
        # the value it has already: nothing to upload again (Warzone 2100 sets its menu
        # backdrop's filters every frame)
        if getattr(t, field) == v:
            return
        setattr(t, field, v)
        t.dirty = True

    glTexParameterf = glTexParameteri

    def glTexParameteriv(self, target, pname, v):
        self.glTexParameteri(target, pname, v[0])

    glTexParameterfv = glTexParameteriv

    def glTexEnvi(self, target, pname, value):
        if target == GL_POINT_SPRITE_OES:
            if pname == GL_COORD_REPLACE_OES:
                self.coord_replace[self.active_unit] = bool(value)      # (no register: the draw's)
            return
        if target != GL_TEXTURE_ENV:
            return
        e = self.texenv[self.active_unit]
        if pname == GL_TEXTURE_ENV_MODE:
            e["mode"] = value
        elif pname == GL_COMBINE_RGB:
            e["combine_rgb"] = value
        elif pname == GL_COMBINE_ALPHA:
            e["combine_a"] = value
        elif pname in (GL_SRC0_RGB, GL_SRC1_RGB, GL_SRC2_RGB):
            e["src_rgb"][pname - GL_SRC0_RGB] = value
        elif pname in (GL_SRC0_ALPHA, GL_SRC1_ALPHA, GL_SRC2_ALPHA):
            e["src_a"][pname - GL_SRC0_ALPHA] = value
        elif pname in (GL_OPERAND0_RGB, GL_OPERAND1_RGB, GL_OPERAND2_RGB):
            e["op_rgb"][pname - GL_OPERAND0_RGB] = value
        elif pname in (GL_OPERAND0_ALPHA, GL_OPERAND1_ALPHA, GL_OPERAND2_ALPHA):
            e["op_a"][pname - GL_OPERAND0_ALPHA] = value
        elif pname == GL_RGB_SCALE:
            e["scale_rgb"] = int(value)
        elif pname == GL_ALPHA_SCALE:
            e["scale_a"] = int(value)
        else:
            return
        self._sync_texenv(self.active_unit)

    glTexEnvf = glTexEnvi

    def glTexEnvfv(self, target, pname, v):
        if target == GL_TEXTURE_ENV and pname == GL_TEXTURE_ENV_COLOR:
            self.texenv[self.active_unit]["color"] = [float(x) for x in v[:4]]
            self._sync_texenv(self.active_unit)
        else:
            self.glTexEnvi(target, pname, v[0])

    glTexEnviv = glTexEnvfv

    def _decode_pixels(self, w, h, fmt, type_, data):
        """Unpack a GL pixel rectangle into RGBA tuples (row 0 = bottom in GL,
        which we keep as the texture's row 0: GL texture coordinates t=0 is the
        first row of data)."""
        if not isinstance(data, (bytes, bytearray)):
            return None
        ncomp = {GL_RGBA: 4, GL_BGRA: 4, GL_RGB: 3, GL_BGR: 3, GL_LUMINANCE: 1, GL_ALPHA: 1,
                 GL_LUMINANCE_ALPHA: 2, GL_INTENSITY: 1}.get(fmt)
        if ncomp is None:
            return None
        if type_ in (GL_UNSIGNED_SHORT_5_6_5, GL_UNSIGNED_SHORT_4_4_4_4, GL_UNSIGNED_SHORT_5_5_5_1,
                     GL_UNSIGNED_SHORT_5_6_5_REV, GL_UNSIGNED_SHORT_4_4_4_4_REV, GL_UNSIGNED_SHORT_1_5_5_5_REV):
            bpp = 2
        elif type_ in (GL_UNSIGNED_INT_8_8_8_8, GL_UNSIGNED_INT_8_8_8_8_REV):
            bpp = 4
        elif type_ == GL_UNSIGNED_BYTE:
            bpp = ncomp
        else:
            return None
        row_px = self.unpack_row_length if self.unpack_row_length else w
        row_bytes = row_px * bpp
        al = self.unpack_alignment
        row_bytes = ((row_bytes + al - 1) // al) * al
        out = []
        for y in range(h):
            base = y * row_bytes
            for x in range(w):
                o = base + x * bpp
                if o + bpp > len(data):
                    out.append((0, 0, 0, 0))
                    continue
                if type_ == GL_UNSIGNED_BYTE:
                    px = data[o:o + bpp]
                    if fmt == GL_RGBA:
                        out.append((px[0], px[1], px[2], px[3]))
                    elif fmt == GL_BGRA:
                        out.append((px[2], px[1], px[0], px[3]))
                    elif fmt == GL_RGB:
                        out.append((px[0], px[1], px[2], 255))
                    elif fmt == GL_BGR:
                        out.append((px[2], px[1], px[0], 255))
                    elif fmt == GL_LUMINANCE:
                        out.append((px[0], px[0], px[0], 255))
                    elif fmt == GL_ALPHA:
                        out.append((0, 0, 0, px[0]))
                    elif fmt == GL_INTENSITY:
                        out.append((px[0], px[0], px[0], px[0]))
                    else:
                        out.append((px[0], px[0], px[0], px[1]))
                elif bpp == 2:
                    v = data[o] | (data[o + 1] << 8)
                    if type_ == GL_UNSIGNED_SHORT_5_6_5:
                        r, g, b, a = (v >> 11) & 31, (v >> 5) & 63, v & 31, 1
                        out.append(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2), 255))
                    elif type_ == GL_UNSIGNED_SHORT_4_4_4_4:
                        out.append(((v >> 12) * 17, ((v >> 8) & 15) * 17, ((v >> 4) & 15) * 17, (v & 15) * 17))
                    elif type_ == GL_UNSIGNED_SHORT_5_5_5_1:
                        r, g, b = (v >> 11) & 31, (v >> 6) & 31, (v >> 1) & 31
                        out.append(((r << 3) | (r >> 2), (g << 3) | (g >> 2), (b << 3) | (b >> 2), 255 if v & 1 else 0))
                    elif type_ == GL_UNSIGNED_SHORT_1_5_5_5_REV:
                        r, g, b = v & 31, (v >> 5) & 31, (v >> 10) & 31
                        out.append(((r << 3) | (r >> 2), (g << 3) | (g >> 2), (b << 3) | (b >> 2), 255 if v & 0x8000 else 0))
                    elif type_ == GL_UNSIGNED_SHORT_4_4_4_4_REV:
                        out.append(((v & 15) * 17, ((v >> 4) & 15) * 17, ((v >> 8) & 15) * 17, (v >> 12) * 17))
                    else:  # 5_6_5_REV
                        b, g, r = (v >> 11) & 31, (v >> 5) & 63, v & 31
                        out.append(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2), 255))
                    if fmt == GL_BGRA:
                        # the packing names the format's components in its order: blue where red is
                        # with GL_RGBA (ARGB4444, ARGB1555; exchanged before driver 0.5.29)
                        c = out[-1]
                        out[-1] = (c[2], c[1], c[0], c[3])
                else:
                    v = struct.unpack_from("<I", data, o)[0]
                    if type_ == GL_UNSIGNED_INT_8_8_8_8_REV:
                        c = (v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24)
                    else:
                        c = (v >> 24, (v >> 16) & 255, (v >> 8) & 255, v & 255)
                    if fmt == GL_BGRA:
                        c = (c[2], c[1], c[0], c[3])
                    out.append(c)
        return out

    INTENSITY_FORMATS = (GL_INTENSITY, GL_INTENSITY4, GL_INTENSITY8, GL_INTENSITY12, GL_INTENSITY16)

    @staticmethod
    def _base_class(internal):
        if internal in (GL_ALPHA, GL_ALPHA4, GL_ALPHA8):
            return S.CLASS_A
        if internal in (GL_LUMINANCE, GL_LUMINANCE4, GL_LUMINANCE8, GL_LUMINANCE12, GL_LUMINANCE16, 1):
            return S.CLASS_L
        if internal in (GL_LUMINANCE_ALPHA, GL_LUMINANCE4_ALPHA4, GL_LUMINANCE6_ALPHA2, GL_LUMINANCE8_ALPHA8, 2) \
                or internal in Driver.INTENSITY_FORMATS:
            return S.CLASS_LA          # GL_INTENSITY: C = I, A = I behaves like LUMINANCE_ALPHA with l = a
        if internal in (GL_RGB, GL_RGB4, GL_RGB5, GL_RGB8, GL_RGB10, GL_RGB12, GL_RGB16, GL_RGB565, 3):
            return S.CLASS_RGB
        return S.CLASS_RGBA

    @staticmethod
    def _storage_format(internal, cls):
        if cls == S.CLASS_A:
            return S.FMT_A8
        if cls == S.CLASS_L:
            return S.FMT_L8
        if cls == S.CLASS_LA:
            return S.FMT_LA88
        if internal in (GL_RGB5, GL_RGB565):
            return S.FMT_RGB565
        if internal == GL_RGBA4:
            return S.FMT_RGBA4444
        if internal == GL_RGB5_A1:
            return S.FMT_RGBA5551
        return S.FMT_RGBA8888

    def glTexImage2D(self, target, level, internal, w, h, border, fmt, type_, pixels):
        if target != GL_TEXTURE_2D or w <= 0 or h <= 0:
            return
        if internal in self.INDEX_FORMATS:
            self._tex_image_index(level, internal, w, h, fmt, type_, pixels)
            return
        t = self._tex()
        t.pidx = None                   # a color level: the texture is no paletted one (any more)
        texels = self._decode_pixels(w, h, fmt, type_, pixels)
        if texels is None:
            texels = [(0, 0, 0, 0)] * (w * h)
            # without data (NULL: None, or 0 from a trace) the level is only allocated, its
            # contents undefined
            if pixels:
                self.unsupported["glTexImage2D:format"] = self.unsupported.get("glTexImage2D:format", 0) + 1
        if level == 0:
            t.base_class = self._base_class(internal)
            t.fmt = self._storage_format(internal, t.base_class)
            t.palette = None
            t.levels = {}
            t.rows = t.rows_never = False
        if internal in self.INTENSITY_FORMATS:
            texels = [(p[0], p[0], p[0], p[0]) for p in texels]
        t.levels[level] = (w, h, texels)
        t.dirty = True

    # OpenGL 1.0's 1D textures: 2D textures one texel high (the C driver's front.c, 0.5.25)
    def glTexImage1D(self, target, level, internal, w, border, fmt, type_, pixels):
        self.glTexImage2D(GL_TEXTURE_2D, level, internal, w, 1, border, fmt, type_, pixels)

    def glTexSubImage1D(self, target, level, xoff, w, fmt, type_, pixels):
        self.glTexSubImage2D(GL_TEXTURE_2D, level, xoff, 0, w, 1, fmt, type_, pixels)

    def glCopyTexImage1D(self, target, level, internal, x, y, w, border):
        self.glCopyTexImage2D(GL_TEXTURE_2D, level, internal, x, y, w, 1, border)

    def glCopyTexSubImage1D(self, target, level, xoff, x, y, w):
        self.glCopyTexSubImage2D(GL_TEXTURE_2D, level, xoff, 0, x, y, w, 1)

    def glTexSubImage2D(self, target, level, xoff, yoff, w, h, fmt, type_, pixels):
        t = self._tex()
        if level not in t.levels:
            return
        if t.pidx is not None or fmt == GL_COLOR_INDEX:
            self._tex_sub_image_index(t, level, xoff, yoff, w, h, fmt, type_, pixels)
            return
        texels = self._decode_pixels(w, h, fmt, type_, pixels)
        if texels is None:
            return
        lw, lh, data = t.levels[level]
        # the whole level 0 anew as RGBA or BGRA bytes: a texture written every frame, kept in rows
        # from now on (the C driver's rows_upload); changed in part after that, an ordinary one for good
        whole = (level == 0 and xoff == 0 and yoff == 0 and w == lw and h == lh and w > 0 and h > 0
                 and fmt in (GL_RGBA, GL_BGRA) and type_ in (GL_UNSIGNED_BYTE, GL_UNSIGNED_INT_8_8_8_8_REV))
        if whole and t.rows_fit():
            t.rows = True
        elif t.rows:
            t.rows = False
            t.rows_never = True
        data = list(data)
        for y in range(h):
            for x in range(w):
                px, py = xoff + x, yoff + y
                if 0 <= px < lw and 0 <= py < lh:
                    data[py * lw + px] = texels[y * w + x]
        t.levels[level] = (lw, lh, data)
        t.dirty = True

    def glCopyTexImage2D(self, target, level, internal, x, y, w, h, border):
        """A copy from the framebuffer: on the device the C driver takes the last finished frame
        (the current one is not resolved before its FRAME_END, SPEC §3.4); the model has none, so
        the texels are 0, as the C driver's without a device."""
        if target != GL_TEXTURE_2D or w <= 0 or h <= 0:
            return
        self._read_sync()
        self.glTexImage2D(target, level, internal, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)

    def glCopyTexSubImage2D(self, target, level, xoff, yoff, x, y, w, h):
        """As glCopyTexImage2D: the rectangle's texels become 0."""
        t = self._tex()
        if level not in t.levels or w <= 0 or h <= 0 or t.pidx is not None:
            return
        self._read_sync()
        lw, lh, data = t.levels[level]
        data = list(data)
        for yy in range(h):
            for xx in range(w):
                px, py = xoff + xx, yoff + yy
                if 0 <= px < lw and 0 <= py < lh:
                    data[py * lw + px] = (0, 0, 0, 0)
        t.levels[level] = (lw, lh, data)
        t.dirty = True

    def glCompressedTexImage2D(self, target, level, internal, w, h, border, size, data):
        """OES_compressed_paletted_texture: a paletted texture (SPEC D35), its palette its own, in
        the format the OES format names (stored in it: RGB565, RGBA4444 and RGBA5551 lose nothing).
        The core loads no palette, so its levels are expanded at the draw as EXT_paletted_texture's."""
        if not isinstance(data, (bytes, bytearray)) or level != 0 or w <= 0 or h <= 0:
            return
        pal_formats = {GL_PALETTE8_RGBA8_OES: (8, 4, GL_RGBA8), GL_PALETTE8_RGB8_OES: (8, 3, GL_RGB8),
                       GL_PALETTE4_RGBA8_OES: (4, 4, GL_RGBA8), GL_PALETTE4_RGB8_OES: (4, 3, GL_RGB8),
                       GL_PALETTE8_R5_G6_B5_OES: (8, 2, GL_RGB565), GL_PALETTE4_R5_G6_B5_OES: (4, 2, GL_RGB565),
                       GL_PALETTE8_RGBA4_OES: (8, 2, GL_RGBA4), GL_PALETTE4_RGBA4_OES: (4, 2, GL_RGBA4),
                       GL_PALETTE8_RGB5_A1_OES: (8, 2, GL_RGB5_A1), GL_PALETTE4_RGB5_A1_OES: (4, 2, GL_RGB5_A1)}
        if internal not in pal_formats:
            self.unsupported["glCompressedTexImage2D:format"] = self.unsupported.get("glCompressedTexImage2D:format", 0) + 1
            return
        bits, esize, pint = pal_formats[internal]
        n = 1 << bits
        if len(data) < n * esize:
            return
        ents = []
        for i in range(n):
            e = data[i * esize:(i + 1) * esize]
            v = e[0] | (e[1] << 8) if esize == 2 else 0
            if esize == 4:
                ents.append((e[0], e[1], e[2], e[3]))
            elif esize == 3:
                ents.append((e[0], e[1], e[2], 255))
            elif pint == GL_RGB565:
                r, g, b = v >> 11, (v >> 5) & 63, v & 31
                ents.append(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2), 255))
            elif pint == GL_RGBA4:
                ents.append(((v >> 12) * 17, ((v >> 8) & 15) * 17, ((v >> 4) & 15) * 17, (v & 15) * 17))
            else:
                r, g, b = v >> 11, (v >> 6) & 31, (v >> 1) & 31
                ents.append(((r << 3) | (r >> 2), (g << 3) | (g >> 2), (b << 3) | (b >> 2), 255 if v & 1 else 0))
        idx = data[n * esize:]
        indices = []
        for i in range(w * h):
            if bits == 8:
                indices.append(idx[i] if i < len(idx) else 0)
            else:
                byte = idx[i // 2] if i // 2 < len(idx) else 0
                indices.append((byte >> 4) if i % 2 == 0 else (byte & 15))
        t = self._tex()
        cls = self._base_class(pint)
        t.own_pal = (n, cls, self._storage_format(pint, cls), tuple(ents), pint)
        self._define_index_level(t, 0, w, h, indices, bits)

    # ------------------------------------------------ paletted textures (SPEC D35)
    # EXT_paletted_texture and EXT_shared_texture_palette on the host: a paletted texture keeps its
    # levels' indices and its own palette, and at every draw its levels are what the indices give
    # through the palette in effect then (the shared one while GL_SHARED_TEXTURE_PALETTE_EXT is on,
    # else its own), stored in that palette's format. A palette never set is the extensions'
    # initial one: one RGBA entry of 1.0 (PAL_DEFAULT). An index is masked to the table's width
    # (a power of two, 1 to 256). The C driver keeps the images made with up to eight palettes per
    # texture (gl_tex.c, pal_apply): the packets are the same. For ports whose renderer picks a
    # texture's palette per draw, as Sega Naomi games do (asked for by a player porting them).
    PAL_DEFAULT = (1, S.CLASS_RGBA, S.FMT_RGBA8888, ((255, 255, 255, 255),), GL_RGBA)
    INDEX_FORMATS = {GL_COLOR_INDEX1_EXT: 1, GL_COLOR_INDEX2_EXT: 2, GL_COLOR_INDEX4_EXT: 4, GL_COLOR_INDEX8_EXT: 8,
                     GL_COLOR_INDEX12_EXT: 8, GL_COLOR_INDEX16_EXT: 8}
    INDEX_TYPES = {GL_UNSIGNED_BYTE: 1, GL_BYTE: 1, GL_UNSIGNED_SHORT: 2, GL_SHORT: 2, GL_UNSIGNED_INT: 4, GL_INT: 4}

    def _decode_indices(self, w, h, type_, data):
        """GL_COLOR_INDEX pixels as indices of 8 bits (an index's low byte), by the unpack state."""
        size = self.INDEX_TYPES.get(type_)
        if not isinstance(data, (bytes, bytearray)) or size is None:
            return None
        row_px = self.unpack_row_length if self.unpack_row_length else w
        al = self.unpack_alignment
        row_bytes = ((row_px * size + al - 1) // al) * al
        out = []
        for y in range(h):
            for x in range(w):
                o = y * row_bytes + x * size
                out.append(data[o] if o + size <= len(data) else 0)
        return out

    def _pal_effective(self, t):
        pal = self.shared_pal if GL_SHARED_TEXTURE_PALETTE_EXT in self.enabled else t.own_pal
        return (pal if pal is not None else self.PAL_DEFAULT)[:4]

    @staticmethod
    def _pal_expand_level(t, level, key):
        w, h, idx = t.pidx[level]
        if key is None:
            t.levels[level] = (w, h, [(0, 0, 0, 0)] * (w * h))
        else:
            n, ents = key[0], key[3]
            t.levels[level] = (w, h, [ents[i & (n - 1)] for i in idx])

    def _pal_expand(self, t, key):
        for level in t.pidx:
            self._pal_expand_level(t, level, key)
        t.base_class, t.fmt = (key[1], key[2]) if key is not None else (S.CLASS_RGBA, S.FMT_RGBA8888)
        t.pal_cur = key

    def _define_index_level(self, t, level, w, h, indices, bits):
        """Level `level` as indices: expanded at once, through the palette the other levels were
        made with, or for level 0 the one in effect (the C driver's define_index_level)."""
        if level == 0:
            t.levels = {}
            t.pidx = {}
            t.palette = None
            t.rows = t.rows_never = False
            t.idx_bits = bits
        elif t.pidx is None:
            return
        t.pidx[level] = (w, h, indices)
        if level == 0 or t.pal_cur is _UNSET:
            self._pal_expand(t, self._pal_effective(t))
        else:
            self._pal_expand_level(t, level, t.pal_cur)
        t.dirty = True

    def _tex_image_index(self, level, internal, w, h, fmt, type_, pixels):
        t = self._tex()
        idx = self._decode_indices(w, h, type_, pixels) if fmt == GL_COLOR_INDEX else None
        if idx is None:
            idx = [0] * (w * h)
            if pixels:
                self.unsupported["glTexImage2D:index format"] = self.unsupported.get("glTexImage2D:index format", 0) + 1
        if internal in (GL_COLOR_INDEX12_EXT, GL_COLOR_INDEX16_EXT):
            self.unsupported["glTexImage2D:index bits"] = self.unsupported.get("glTexImage2D:index bits", 0) + 1
        bits = self.INDEX_FORMATS[internal]
        self._define_index_level(t, level, w, h, [i & ((1 << bits) - 1) for i in idx], bits)

    def _tex_sub_image_index(self, t, level, xoff, yoff, w, h, fmt, type_, pixels):
        """Indices into a paletted texture's level; anything else into one is an error, as are
        indices into another texture."""
        if t.pidx is None or fmt != GL_COLOR_INDEX or level not in t.pidx:
            return
        idx = self._decode_indices(w, h, type_, pixels)
        if idx is None:
            return
        lw, lh, data = t.pidx[level]
        data = list(data)
        m = (1 << t.idx_bits) - 1
        for y in range(h):
            for x in range(w):
                px, py = xoff + x, yoff + y
                if 0 <= px < lw and 0 <= py < lh:
                    data[py * lw + px] = idx[y * w + x] & m
        t.pidx[level] = (lw, lh, data)
        self._pal_expand_level(t, level, t.pal_cur)
        t.dirty = True

    def _palette(self, internal, width, fmt, type_, data):
        """A palette: (width, base class, storage format, entries, internal format); its first four
        are its key. None for a width that is no power of two from 1 to 256, or pixels not known."""
        if width <= 0 or width > 256 or width & (width - 1):
            self.unsupported["glColorTableEXT:width"] = self.unsupported.get("glColorTableEXT:width", 0) + 1
            return None
        ents = self._decode_pixels(width, 1, fmt, type_, data)
        if ents is None:
            self.unsupported["glColorTableEXT:format"] = self.unsupported.get("glColorTableEXT:format", 0) + 1
            return None
        if internal in self.INTENSITY_FORMATS:
            ents = [(p[0], p[0], p[0], p[0]) for p in ents]
        cls = self._base_class(internal)
        return (width, cls, self._storage_format(internal, cls), tuple(ents), internal)

    def glColorTableEXT(self, target, internal, width, fmt, type_, table):
        pal = self._palette(internal, width, fmt, type_, table)
        if pal is None:
            return
        if target in (GL_TEXTURE_2D, GL_TEXTURE_1D):
            self._tex().own_pal = pal
        elif target == GL_SHARED_TEXTURE_PALETTE_EXT:
            self.shared_pal = pal

    def glColorSubTableEXT(self, target, start, count, fmt, type_, data):
        t = self._tex() if target in (GL_TEXTURE_2D, GL_TEXTURE_1D) else None
        if t is None and target != GL_SHARED_TEXTURE_PALETTE_EXT:
            return
        pal = t.own_pal if t is not None else self.shared_pal
        if pal is None:
            pal = self.PAL_DEFAULT          # the initial palette, changed
        if count <= 0 or start < 0 or start + count > pal[0]:
            return
        ents = self._decode_pixels(count, 1, fmt, type_, data)
        if ents is None:
            return
        if pal[4] in self.INTENSITY_FORMATS:
            ents = [(p[0], p[0], p[0], p[0]) for p in ents]
        e = list(pal[3])
        e[start:start + count] = ents
        pal = (pal[0], pal[1], pal[2], tuple(e), pal[4])
        if t is not None:
            t.own_pal = pal
        else:
            self.shared_pal = pal

    def _pal_apply(self, t):
        """At a draw: the levels through the palette in effect, where that is another than the one
        they were made with (the C driver keeps the images made with other palettes and binds one
        again instead: the same packets)."""
        key = self._pal_effective(t)
        if t.pal_cur is not _UNSET and t.pal_cur == key:
            return
        self._pal_expand(t, key)
        t.dirty = True

    @staticmethod
    def _tex16_format(base_class, levels, mode):
        """The 16-bit format a mipmapped texture is stored in instead of RGBA8888 (tex16): what
        misses in the core's texture cache cost is bytes, and a minified texture misses most. By
        what its levels hold, the application's and the generated ones: RGB565 without an alpha
        (the class, or every alpha 255: the format decodes to 255), RGBA5551 when every alpha is 0
        or 255, so that the alpha is the application's to the bit in both; any other alpha keeps
        RGBA8888 with mode 1 and is RGBA4444 with mode 2 (as ioquake3's r_texturebits 16 has it).
        A texture without mipmaps keeps its 32 bits: lightmaps, the 2D pictures, skies."""
        if base_class == S.CLASS_RGB:
            return S.FMT_RGB565
        opaque = binary = True
        for lv in levels:
            for p in lv:
                if p[3] != 255:
                    opaque = False
                    if p[3] != 0:
                        binary = False
                        break
            if not binary:
                break
        if opaque:
            return S.FMT_RGB565
        if binary:
            return S.FMT_RGBA5551
        return S.FMT_RGBA4444 if mode >= 2 else S.FMT_RGBA8888

    def _upload(self, t):
        """(Re)upload a dirty texture.  Copy-on-write: storage already read by the
        GPU in this frame is never overwritten (SPEC §4.3: the GPU reads textures
        at FRAME_END)."""
        if 0 not in t.levels:
            return False
        w, h, texels = t.levels[0]
        t.tc_scale = (1.0, 1.0)
        if t.rows and not t.rows_fit():
            t.rows = False
            t.rows_never = True
        if t.rows:
            return self._upload_rows(t)
        if w & (w - 1) or h & (h - 1):
            # Pinedra needs power-of-two textures.  Clamped textures are padded (exact,
            # texcoords rescaled); repeating ones are resampled to the next power of two.
            self.fstats["npot_textures"] = self.fstats.get("npot_textures", 0) + 1
            if t.wrap_s == 1 and t.wrap_t == 1 and t.fmt != S.FMT_P8:
                texels, wp, hp = pad_to_pot(texels, w, h)
                t.tc_scale = (w / wp, h / hp)
            else:
                texels, wp, hp = resample_to_pot(texels, w, h)
            w, h = wp, hp
            if len(t.levels) > 1:
                t.levels = {0: t.levels[0]}       # app-supplied NPOT mips cannot be reused
        needs_mips = t.min_filter >= 2
        levels = [texels]
        cw, ch = w, h
        lvl = 1
        while needs_mips and (cw > 1 or ch > 1):
            if lvl in t.levels and t.levels[lvl][0] == max(1, cw // 2) and t.levels[lvl][1] == max(1, ch // 2) and t.fmt != S.FMT_P8:
                nxt = t.levels[lvl][2]
                cw, ch = t.levels[lvl][0], t.levels[lvl][1]
            else:
                nxt, cw, ch = box_mip(levels[-1], cw, ch)
            levels.append(nxt)
            lvl += 1
        fmt = t.fmt
        if self.tex16 and fmt == S.FMT_RGBA8888 and len(levels) > 1:
            fmt = self._tex16_format(t.base_class, levels, self.tex16)
        # the block: the palette (P8), then every level
        from ..texture import level_bytes as _level_bytes
        size = 1024 if t.fmt == S.FMT_P8 else 0
        cw, ch = w, h
        for _ in levels:
            size += _level_bytes(fmt, cw, ch)
            cw, ch = max(1, cw // 2), max(1, ch // 2)
        size = (size + 63) & ~63
        block = self._theap_alloc(size)
        self.mem.write(block, bytes(size))      # a reused block: no old bytes in the padding of small levels
        base = block
        pal_addr = 0
        if t.fmt == S.FMT_P8:
            pal_addr = base
            base += 1024
        desc, used = upload_texture(self.mem, base, w, h, texels, fmt=fmt, mipmaps=False,
                                    wrap_s=t.wrap_s, wrap_t=t.wrap_t, min_filter=t.min_filter,
                                    mag_filter=t.mag_filter, palette=t.palette, palette_addr=pal_addr,
                                    lod_bias=t.lod_bias, base_class=t.base_class)
        # write remaining levels by hand (upload_texture generated none)
        if len(levels) > 1:
            from ..state import TextureDescriptor
            desc = TextureDescriptor(**{**desc.__dict__, "levels": len(levels)})
            from ..texture import level_base, texel_address, level_dims, level_bytes
            from ..host import encode_texel
            cw, ch = w, h
            for l in range(1, len(levels)):
                cw, ch = max(1, cw // 2), max(1, ch // 2)
                lb = level_base(desc, l)
                for v in range(ch):
                    for u in range(cw):
                        self.mem.write(texel_address(fmt, cw, ch, lb, u, v), encode_texel(fmt, levels[l][v * cw + u]))
                used = lb + level_bytes(fmt, cw, ch) - base
        if t.mem is not None:
            self.theap_later.append(t.mem)
        t.mem = (block, size)
        self.theap_ptr = max(self.theap_ptr, block + size)
        t.desc = replace(desc, three_point=True) if self.three_point else desc
        t.dirty = False
        t.bytes = used
        self.fstats["tex_uploads"] += 1
        self.fstats["tex_upload_bytes"] += used
        return True

    def _upload_rows(self, t):
        """A texture written whole every frame, in rows (format 8, SPEC 8.2: a framebuffer's layout,
        one level): the picture the first w x h of the next powers of two (16 wide at least), each
        row's last texel once more behind it (twice behind an even width) and the last row once
        more below, where there is room: what a bilinear tap at the picture's edge reads. The rest
        of the block is zero."""
        w, h, texels = t.levels[0]
        wp, hp = max(16, 1 << (w - 1).bit_length()), 1 << (h - 1).bit_length()
        pads = (1 if w & 1 else 2) if w < wp else 0
        rows = h + 1 if h < hp else h
        size = wp * 4 * hp
        block = self._theap_alloc(size)
        self.mem.write(block, bytes(size))
        for y in range(rows):
            src = texels[min(y, h - 1) * w:min(y, h - 1) * w + w]
            row = src + [src[-1]] * pads
            self.mem.write(block + y * wp * 4, b"".join(bytes((b, g, r, a)) for r, g, b, a in row))
        from ..state import TextureDescriptor
        desc = TextureDescriptor(base=block, log2w=wp.bit_length() - 1, log2h=hp.bit_length() - 1, levels=1,
                                 fmt=S.FMT_RGBA8888_ROWS, wrap_s=t.wrap_s, wrap_t=t.wrap_t, min_filter=t.min_filter,
                                 mag_filter=t.mag_filter, palette=0, lod_bias=t.lod_bias, base_class=t.base_class)
        t.tc_scale = (w / wp, h / hp)
        if t.mem is not None:
            self.theap_later.append(t.mem)
        t.mem = (block, size)
        self.theap_ptr = max(self.theap_ptr, block + size)
        t.desc = replace(desc, three_point=True) if self.three_point else desc
        t.dirty = False
        t.bytes = w * 4 * h
        self.fstats["tex_uploads"] += 1
        self.fstats["tex_upload_bytes"] += w * 4 * h
        return True

    def _theap_alloc(self, size):
        for i, (b, n) in enumerate(self.theap_free):
            if n >= size:
                if n == size:
                    del self.theap_free[i]
                else:
                    self.theap_free[i] = (b + size, n - size)
                return b
        raise MemoryError("texture heap exhausted")

    def _theap_release(self):
        """The blocks given up in the frame that just ran return to the heap."""
        for b, n in self.theap_later:
            free = self.theap_free
            i = 0
            while i < len(free) and free[i][0] < b:
                i += 1
            free.insert(i, (b, n))
            if i + 1 < len(free) and b + n == free[i + 1][0]:
                free[i] = (b, n + free[i + 1][1])
                del free[i + 1]
            if i > 0 and free[i - 1][0] + free[i - 1][1] == free[i][0]:
                free[i - 1] = (free[i - 1][0], free[i - 1][1] + free[i][1])
                del free[i]
        self.theap_later = []

    def _bind_for_draw(self):
        """Returns (flags, fmt) for the current texture enables; emits BIND_TEXTURE as needed."""
        flags = 0
        for u in range(2):
            if ("tex2d", u) not in self.enabled:
                continue
            t = self.textures.get(self.unit_tex[u])
            if t is None or 0 not in t.levels:
                continue
            if t.pidx is not None:
                self._pal_apply(t)
            if t.dirty or t.desc is None:
                if not self._upload(t):
                    continue
                self._flush_draw()
                self.cw.bind_texture(u, t.desc)
                self.fstats["tex_binds"] += 1
                self._bound_desc[u] = t.desc
            elif self._bound_desc.get(u) is not t.desc:
                self._flush_draw()
                self.cw.bind_texture(u, t.desc)
                self.fstats["tex_binds"] += 1
                self._bound_desc[u] = t.desc
            t.used_in_frame = self.frame
            self._unit_scale[u] = t.tc_scale
            flags |= DRAW_TEX0 if u == 0 else DRAW_TEX1
        return flags

    # ----------------------------------------------- vertex processing
    def _make_win_vertex(self, pos, color, tex, fogc, key):
        """A window-space vertex (SPEC 4.7; the C driver's make_win_vertex): x and y in the window's
        pixels from its origin, z the window depth, w the rhw. "win" holds what is drawn (x and y
        on the framebuffer, y counted down from the top row, z, rhw), "win_ok" whether it may be
        drawn as it is (finite, 0 < rhw < 10^30, inside the guard band), "win_far" whether it lies
        outside the band but its triangles may be cut at it (D47: finite, 0 < rhw < 10^30, x and y
        less than 2^127 from the origin, the rhw at least 2^-126); none of the transform, lighting,
        texgen or clipping; the texture matrix applies; fog and point sizes take the distance
        1/rhw (the eye position (0, 0, -1/rhw)). "clip" carries the window's orientation (y up)
        for the face of polygon modes."""
        x, y, z, w = (float(c) for c in pos)
        sx, sy = self.vp_scale
        upper = self.win_origin == GL_UPPER_LEFT
        xs = x * sx
        ys = y * sy if upper else self.height - y * sy
        valid = math.isfinite(x) and math.isfinite(y) and math.isfinite(z) and 0.0 < w < ORD.KEY_LIMIT
        ok = valid and abs(xs) < 8192.0 and abs(ys) < 8192.0
        if ok:
            ok = abs(rne(xs * 256)) < (1 << 21) and abs(rne(ys * 256)) < (1 << 21)
        far = valid and not ok and abs(xs) < FAR_XY and abs(ys) < FAR_XY and w >= FAR_RHW
        d = ORD.fdiv(1.0, w)
        eye = [0.0, 0.0, -d, 1.0]
        col = [clamp01(c) for c in color]
        st = []
        for u in range(2):
            tc = m_vec(self.tex_stacks[u][-1], tex[u])
            q = tc[3] if tc[3] not in (0.0,) else 1.0
            st.append((tc[0], tc[1], q))
        return {"clip": [x, -y if upper else y, 0.0, 1.0], "eye": eye, "col": col, "colb": col,
                "fog": self._fog_factor(eye, fogc), "fogc": fogc, "tex": st, "key": key,
                "win": (xs, ys, clamp01(z), w), "win_ok": ok, "win_far": far}

    def _make_vertex(self, pos, normal, color, tex, fogc=0.0, key=None):
        if GL_WINDOW_VERTICES_PND in self.enabled:
            return self._make_win_vertex(pos, color, tex, fogc, key)
        mv = self.stacks[GL_MODELVIEW][-1]
        eye = m_vec(mv, pos)
        clip = m_vec(self.stacks[GL_PROJECTION][-1], eye)
        gen = [[c for c in range(4) if ("texgen", u, c) in self.enabled] for u in range(2)]
        sphere = any(self.texgen[u]["mode"][c] == GL_SPHERE_MAP for u in range(2) for c in gen[u])
        n = None
        if GL_LIGHTING in self.enabled or sphere:
            # the normal in eye coordinates, for lighting and sphere maps
            nm = m_normal_matrix(mv)
            n = [nm[0][0] * normal[0] + nm[0][1] * normal[1] + nm[0][2] * normal[2],
                 nm[1][0] * normal[0] + nm[1][1] * normal[1] + nm[1][2] * normal[2],
                 nm[2][0] * normal[0] + nm[2][1] * normal[1] + nm[2][2] * normal[2]]
            if GL_NORMALIZE in self.enabled or GL_RESCALE_NORMAL in self.enabled:
                n = v3_normalize(n)
        if GL_LIGHTING in self.enabled:
            col = self._light_vertex(eye, n, color, False)
            colb = self._light_vertex(eye, n, color, True) if self.two_side else col
        else:
            col = [clamp01(c) for c in color]
            colb = col
        fog = self._fog_factor(eye, fogc)
        # s, t and q after the texture matrix, not divided yet: a clipped edge interpolates them as
        # GL does (homogeneous), and the division by q comes with the packing (_scaled_tc, D38); a
        # q of 0 counts as 1
        st = []
        for u in range(2):
            tm = self.tex_stacks[u][-1]
            tc = m_vec(tm, self._texgen(u, gen[u], pos, eye, n, tex[u]) if gen[u] else tex[u])
            q = tc[3] if tc[3] not in (0.0,) else 1.0
            st.append((tc[0], tc[1], q))
        return {"clip": clip, "eye": eye, "col": col, "colb": colb, "fog": fog, "fogc": fogc, "tex": st, "key": key}

    def _texgen(self, u, coords, pos, eye, n, tex):
        """Unit u's texture coordinates with the generated ones (desktop GL 1.x §2.11.4) in place
        of the current ones, before the texture matrix: a plane's dot product with the object or
        the eye coordinates, or the sphere map's from the eye's direction reflected at the normal
        (the C driver in the same order of operations)."""
        tg = self.texgen[u]
        tc = list(tex)
        sm = None
        for c in coords:
            mode = tg["mode"][c]
            if mode == GL_OBJECT_LINEAR:
                p = tg["obj"][c]
                tc[c] = p[0] * pos[0] + p[1] * pos[1] + p[2] * pos[2] + p[3] * pos[3]
            elif mode == GL_EYE_LINEAR:
                p = tg["eye"][c]
                tc[c] = p[0] * eye[0] + p[1] * eye[1] + p[2] * eye[2] + p[3] * eye[3]
            else:
                if sm is None:
                    sm = sphere_map(eye, n)
                tc[c] = sm[c]
        return tc

    # ------------------------------------------------------- polygon modes (SPEC D32)
    @staticmethod
    def _poly_orient(p):
        """The sum of the determinants of (x, y, w) over a polygon's fan: positive is
        counter-clockwise as GL sees it."""
        s = 0.0
        for i in range(1, len(p) - 1):
            a, b, c = p[0]["clip"], p[i]["clip"], p[i + 1]["clip"]
            s += a[0] * (b[1] * c[3] - b[3] * c[1]) - a[1] * (b[0] * c[3] - b[3] * c[0]) + a[3] * (b[0] * c[1] - b[1] * c[0])
        return s

    def _poly_one(self, bound, fill_mode, fill):
        """One polygon by the mode of its face: filled as the primitive draws it (the GPU culls
        it), or culled here and drawn as its edges or its vertices (the GPU culls no line's or
        point's quad, D31). Every edge is drawn; a quad's diagonal is none. The C driver's
        poly_one."""
        front = (self._poly_orient(bound) > 0.0) != (self.front_face == GL_CW)
        md = self.poly_mode[0 if front else 1]
        if md == GL_FILL:
            self.poly_fill_pass = True
            try:
                self._draw_primitives(fill_mode, list(fill))
            finally:
                self.poly_fill_pass = False
            return
        if GL_CULL_FACE in self.enabled and (self.cull_face == GL_FRONT_AND_BACK
                                             or (self.cull_face == GL_BACK and not front)
                                             or (self.cull_face == GL_FRONT and front)):
            return
        # a back face's lines and points take the back color, as its fill does (two-sided lighting)
        self.poly_back = (not front) and self.two_side and GL_LIGHTING in self.enabled
        try:
            if md == GL_POINT:
                self.fstats["points"] += len(bound)
                self._draw_points(list(bound))
            else:
                segs = [(bound[i], bound[(i + 1) % len(bound)]) for i in range(len(bound))]
                self.fstats["lines"] += len(segs)
                self._draw_lines(segs, strip=True)
        finally:
            self.poly_back = False

    def _poly_mode_draw(self, mode, v):
        n = len(v)
        if mode == GL_TRIANGLES:
            for i in range(0, n - 2, 3):
                b = (v[i], v[i + 1], v[i + 2])
                self._poly_one(b, GL_TRIANGLES, b)
        elif mode == GL_TRIANGLE_STRIP:
            for i in range(n - 2):
                b = (v[i + 1], v[i], v[i + 2]) if i % 2 else (v[i], v[i + 1], v[i + 2])
                self._poly_one(b, GL_TRIANGLES, b)
        elif mode == GL_TRIANGLE_FAN:
            for i in range(1, n - 1):
                b = (v[0], v[i], v[i + 1])
                self._poly_one(b, GL_TRIANGLES, b)
        elif mode == GL_QUADS:
            for i in range(0, n - 3, 4):
                b = tuple(v[i:i + 4])
                self._poly_one(b, GL_QUADS, b)
        elif mode == GL_QUAD_STRIP:
            # a quad's boundary a, b, d, c; filled as the strip's two triangles (a, b, d), (a, d, c)
            for i in range(0, n - 3, 2):
                a, bb, c, d = v[i], v[i + 1], v[i + 2], v[i + 3]
                self._poly_one((a, bb, d, c), GL_TRIANGLES, (a, bb, d, a, d, c))
        elif mode == GL_POLYGON:
            if n >= 3:
                self._poly_one(tuple(v), GL_POLYGON, tuple(v))

    def _draw_primitives(self, mode, verts):
        if not verts:
            return
        if self._rect_clear(mode, verts):
            return
        n = len(verts)
        if (mode in (GL_TRIANGLES, GL_TRIANGLE_STRIP, GL_TRIANGLE_FAN, GL_QUADS, GL_QUAD_STRIP, GL_POLYGON)
                and not self.poly_fill_pass and self.poly_mode != [GL_FILL, GL_FILL]):
            self._poly_mode_draw(mode, verts)
            return
        tris = []
        if mode == GL_TRIANGLES:
            tris = [(verts[i], verts[i + 1], verts[i + 2]) for i in range(0, n - n % 3, 3)]
        elif mode == GL_TRIANGLE_STRIP:
            for i in range(n - 2):
                if i % 2 == 0:
                    tris.append((verts[i], verts[i + 1], verts[i + 2]))
                else:
                    tris.append((verts[i + 1], verts[i], verts[i + 2]))
        elif mode == GL_TRIANGLE_FAN or mode == GL_POLYGON:
            for i in range(1, n - 1):
                if mode == GL_POLYGON:
                    tris.append((verts[i], verts[i + 1], verts[0]))     # provoking vertex = first
                else:
                    tris.append((verts[0], verts[i], verts[i + 1]))
        elif mode == GL_QUADS:
            # split along the 1st-3rd diagonal, as a polygon fan (NVIDIA's split, D24); the
            # provoking vertex is the 4th for both
            for i in range(0, n - n % 4, 4):
                a, b, c, d = verts[i:i + 4]
                tris += [(a, b, c, d), (a, c, d)]
        elif mode == GL_QUAD_STRIP:
            for i in range(0, n - 3, 2):
                a, b, c, d = verts[i], verts[i + 1], verts[i + 2], verts[i + 3]
                tris += [(a, b, d), (a, d, c)]
        elif mode == GL_POINTS:
            self.fstats["points"] += n
            self._draw_points(verts)
            return
        elif mode in (GL_LINES, GL_LINE_STRIP, GL_LINE_LOOP):
            segs = []
            if mode == GL_LINES:
                segs = [(verts[i], verts[i + 1]) for i in range(0, n - n % 2, 2)]
            else:
                segs = [(verts[i], verts[i + 1]) for i in range(n - 1)]
                if mode == GL_LINE_LOOP and n > 2:
                    segs.append((verts[-1], verts[0]))
            self.fstats["lines"] += len(segs)
            self._draw_lines(segs, strip=mode != GL_LINES)
            return
        else:
            self.unsupported["primitive:%d" % mode] = self.unsupported.get("primitive:%d" % mode, 0) + 1
            return
        self.fstats["triangles_in"] += len(tris)
        flags = self._bind_for_draw()
        fmt = 1 if flags & DRAW_TEX1 else 0
        if self.pending and (self.pending_flags != flags or self.pending_fmt != fmt):
            self._flush_draw()
        self.pending_flags, self.pending_fmt = flags, fmt
        for tri in tris:
            self._emit_triangle(tri, fmt)

    # ------------------------------- window-filling rectangles drawn as clears (SPEC 4.8, D46)
    RECT_PAIRS = 16

    def _rect_state_ok(self):
        """A triangle writes every sample it covers with its color as packed (SPEC 4.8); the C
        driver's rect_state_ok."""
        e = self.enabled
        if any(c in e for c in (GL_CULL_FACE, GL_DEPTH_TEST, GL_STENCIL_TEST, GL_ALPHA_TEST, GL_FOG, GL_LIGHTING,
                                GL_COLOR_LOGIC_OP, GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE,
                                GL_ORDERED_TRANSLUCENCY_PND, GL_WINDOW_VERTICES_PND, ("tex2d", 0), ("tex2d", 1))):
            return False
        if self._enabled_user_planes() or self.min_area > 0.0 or self.poly_mode != [GL_FILL, GL_FILL]:
            return False
        if not all(self.color_mask):
            return False
        if GL_BLEND in e and (self.blend_eq != GL_FUNC_ADD or self.blend_src not in (GL_ONE, GL_SRC_ALPHA)
                              or self.blend_dst not in (GL_ZERO, GL_ONE_MINUS_SRC_ALPHA)):
            return False
        vx, vy, vw, vh = self.viewport
        return vx <= 0 and vy <= 0 and vx + vw >= self.width and vy + vh >= self.height

    def _rect_corner(self, p):
        """The window's corner within 1/16 px of a projected vertex (bit 0 right, bit 1 bottom), or -1"""
        t = 1.0 / 16
        c = 0
        if -t <= p[0] <= t:
            pass
        elif self.width - t <= p[0] <= self.width + t:
            c |= 1
        else:
            return -1
        if -t <= p[1] <= t:
            pass
        elif self.height - t <= p[1] <= self.height + t:
            c |= 2
        else:
            return -1
        return c

    def _rect_clear(self, mode, verts):
        """The draw as a clear of the color buffer when it is pairs of triangles that each fill the
        window in one color, under a state that writes it as it is (SPEC 4.8); True when it was.
        The C driver's rect_clear."""
        n = len(verts)
        if mode == GL_TRIANGLES and n and n % 6 == 0 and n <= 6 * self.RECT_PAIRS:
            tris = [verts[i:i + 3] for i in range(0, n, 3)]
        elif mode == GL_QUADS and n and n % 4 == 0 and n <= 4 * self.RECT_PAIRS:
            tris = []
            for i in range(0, n, 4):
                a, b, c, d = verts[i:i + 4]
                tris += [(a, b, c), (a, c, d)]
        elif n == 4 and mode in (GL_TRIANGLE_STRIP, GL_TRIANGLE_FAN, GL_POLYGON, GL_QUAD_STRIP):
            a, b, c, d = verts
            tris = [(a, b, c), (b, c, d)] if mode == GL_TRIANGLE_STRIP else \
                [(a, b, d), (a, d, c)] if mode == GL_QUAD_STRIP else [(a, b, c), (a, c, d)]
        else:
            return False
        if not self._rect_state_ok():
            return False
        color = None
        for k in range(0, len(tris), 2):
            rgba = None
            at = [{}, {}]                       # per triangle: corner -> its window x, y
            for j in (0, 1):
                tri = tris[k + j]
                if self._needs_clip(tri):
                    return False
                for v in tri:
                    p = self._project(v)
                    if p is None:
                        return False
                    c = self._rect_corner(p)
                    if c < 0 or c in at[j]:
                        return False
                    at[j][c] = (p[0], p[1])
                    b = tuple(to_u8(x) for x in v["col"])
                    if rgba is None:
                        rgba = b
                    elif b != rgba:
                        return False
            m0, m1 = [({0, 1, 2, 3} - set(at[j])).pop() for j in (0, 1)]
            if m0 ^ m1 != 3:
                return False
            if any(at[0][c] != at[1][c] for c in range(4) if c not in (m0, m1)):
                return False
            if GL_BLEND in self.enabled and rgba[3] != 255:
                return False
            color = rgba
        self.fstats["rect_clears"] += 1
        self._clear(GL_COLOR_BUFFER_BIT, S.rgba_pack(*color))
        return True

    # clip planes in clip space: (a, b, c, d) with a*x + b*y + c*z + d*w >= 0 inside
    def _clip_planes(self):
        vx, vy, vw, vh = self.viewport
        # screen x = vx + (x/w + 1) * vw/2 must stay within [-GUARD, GUARD]
        xlo = (-GUARD_PX - vx) * 2.0 / vw - 1.0
        xhi = (GUARD_PX - vx) * 2.0 / vw - 1.0
        ylo = (-GUARD_PX - vy) * 2.0 / vh - 1.0
        yhi = (GUARD_PX - vy) * 2.0 / vh - 1.0
        return [(0, 0, 1, 1), (0, 0, -1, 1), (1, 0, 0, -xlo), (-1, 0, 0, xhi), (0, 1, 0, -ylo), (0, -1, 0, yhi)]

    def _enabled_user_planes(self):
        return [self.user_planes[i] for i in range(MAX_CLIP_PLANES) if GL_CLIP_PLANE0 + i in self.enabled]

    @staticmethod
    def _lerp_vertex(a, b, t):
        out = {"clip": [a["clip"][i] + (b["clip"][i] - a["clip"][i]) * t for i in range(4)],
               "eye": [a["eye"][i] + (b["eye"][i] - a["eye"][i]) * t for i in range(4)],
               "col": [a["col"][i] + (b["col"][i] - a["col"][i]) * t for i in range(4)],
               "colb": [a["colb"][i] + (b["colb"][i] - a["colb"][i]) * t for i in range(4)],
               "fog": a["fog"] + (b["fog"] - a["fog"]) * t,
               "fogc": a.get("fogc", 0.0) + (b.get("fogc", 0.0) - a.get("fogc", 0.0)) * t,
               "tex": [(a["tex"][u][0] + (b["tex"][u][0] - a["tex"][u][0]) * t,
                        a["tex"][u][1] + (b["tex"][u][1] - a["tex"][u][1]) * t,
                        a["tex"][u][2] + (b["tex"][u][2] - a["tex"][u][2]) * t) for u in range(2)]}
        # the key of a vertex made by clipping (SPEC 4.6): its 1/w when both ends have theirs;
        # else the ends' keys (a 1/w as binary32) interpolated as a value linear on the screen
        # is, s = t wb / w of the new vertex (NaN where that w is 0). The C driver's lerp_vertex.
        ka, kb = a.get("key"), b.get("key")
        out["key"] = None
        if ka is not None or kb is not None:
            wa, wb, wn = a["clip"][3], b["clip"][3], out["clip"][3]
            ka = ORD.r32(ORD.fdiv(1.0, wa)) if ka is None else ka
            kb = ORD.r32(ORD.fdiv(1.0, wb)) if kb is None else kb
            out["key"] = math.nan if wn == 0.0 else ORD.r32(ka + (kb - ka) * (t * wb / wn))
        return out

    def _clip_polygon(self, poly):
        # the user planes first (in eye coordinates), then near, far and the guard band
        planes = [("eye", p) for p in self._enabled_user_planes()] + [("clip", p) for p in self._clip_planes()]
        for key, (a, b, c, d) in planes:
            if not poly:
                return poly
            out = []
            m = len(poly)
            for i in range(m):
                p, q = poly[i], poly[(i + 1) % m]
                dp = a * p[key][0] + b * p[key][1] + c * p[key][2] + d * p[key][3]
                dq = a * q[key][0] + b * q[key][1] + c * q[key][2] + d * q[key][3]
                if dp >= 0:
                    out.append(p)
                if (dp >= 0) != (dq >= 0):
                    t = dp / (dp - dq)
                    v = self._lerp_vertex(p, q, t)
                    # its fog from its own distance, the eye z or the fog coordinate interpolated,
                    # not the ends' factors interpolated: an end behind the eye is far by its
                    # distance, and a floor running past the viewer darkened in front of it (D50)
                    v["fog"] = self._fog_factor(v["eye"], v["fogc"])
                    out.append(v)
            poly = out
        return poly

    def _needs_clip(self, tri):
        for v in tri:
            x, y, z, w = v["clip"]
            if not (-w <= z <= w) or w <= 0:
                return True
        for (a, b, c, d) in self._enabled_user_planes():
            for v in tri:
                e = v["eye"]
                if a * e[0] + b * e[1] + c * e[2] + d * e[3] < 0:
                    return True
        planes = self._clip_planes()
        for v in tri:
            x, y, z, w = v["clip"]
            for (a, b, c, d) in planes[2:]:
                if a * x + b * y + c * z + d * w < 0:
                    return True
        return False

    def _emit_triangle(self, tri, fmt):
        # a fourth entry is the provoking vertex (flat shading) where it is not the third (GL_QUADS)
        prov = tri[3] if len(tri) > 3 else tri[2]
        tri = tri[:3]
        wins = sum(1 for v in tri if "win" in v)
        if wins:
            # window-space vertices (SPEC 4.7): no clipping against the view volume; a corner that
            # may not be drawn drops the triangle, one outside the guard band has it cut at the
            # band (D47)
            if wins != 3:
                return
            if not (tri[0]["win_ok"] and tri[1]["win_ok"] and tri[2]["win_ok"]):
                if all(v["win_ok"] or v["win_far"] for v in tri):
                    self._win_far_triangle(tri, prov, fmt)
                return
            fan = [tri]
        elif self._needs_clip(tri):
            self.fstats["clipped"] += 1
            poly = self._clip_polygon(list(tri))
            if len(poly) < 3:
                return
            fan = [(poly[0], poly[i], poly[i + 1]) for i in range(1, len(poly) - 1)]
        else:
            fan = [tri]
        for t in fan:
            self._emit_screen_triangle(t, prov, fmt)

    # ------------------------- window-space triangles cut at the guard band (SPEC 4.7, D47)
    def _win_far_triangle(self, tri, prov, fmt):
        """A window-space triangle with a corner outside the guard band (the C driver's
        win_far_triangle): the minimum area on the triangle as given; under ordered translucency
        into the set as given (cut at the band as it is drawn, _ord_flush); else cut at the band
        in its corners' homogeneous points and drawn as a fan."""
        pts = [v["win"] for v in tri]
        if self.min_area > 0.0:
            ax, ay, bx, by, cx, cy = pts[0][0], pts[0][1], pts[1][0], pts[1][1], pts[2][0], pts[2][1]
            if abs((bx - ax) * (cy - ay) - (cx - ax) * (by - ay)) < self.min_area:
                return
        if GL_ORDERED_TRANSLUCENCY_PND in self.enabled:
            # (no lighting applies to window-space vertices: the back colors are the front ones)
            self._ord_add(tri, pts, prov, "col", far=True)
            return
        self.fstats["clipped"] += 1
        poly = self._band_cut(list(tri))
        for i in range(1, len(poly) - 1):
            self._emit_screen_triangle((poly[0], poly[i], poly[i + 1]), prov, fmt, area=False)

    @staticmethod
    def _band_dist(k, h):
        """How far inside plane k of the guard band a homogeneous point (x W, y W, z W, W) lies:
        x >= -8000, x <= 8000, y >= -8000, y <= 8000 on the framebuffer (C: band_dist)."""
        if k == 0:
            return h[0] + GUARD_PX * h[3]
        if k == 1:
            return GUARD_PX * h[3] - h[0]
        if k == 2:
            return h[1] + GUARD_PX * h[3]
        return GUARD_PX * h[3] - h[1]

    def _band_cut(self, poly):
        """A window-space polygon cut at the guard band (D47) as clip coordinates are cut
        (_clip_polygon): its corners' homogeneous points (x W, y W, z W, W) with W = 1/rhw, x, y and
        z as drawn (binary64), by the four planes in turn; a corner inside a plane kept as it is.
        The C driver's win_far_triangle."""
        hom = []
        for v in poly:
            x, y, z, r = v["win"]
            w = 1.0 / r
            hom.append((x * w, y * w, z * w, w))
        poly = list(zip(poly, hom))
        for k in range(4):
            if not poly:
                break
            out = []
            m = len(poly)
            for i in range(m):
                (p, hp), (q, hq) = poly[i], poly[(i + 1) % m]
                dp, dq = self._band_dist(k, hp), self._band_dist(k, hq)
                if dp >= 0:
                    out.append((p, hp))
                if (dp >= 0) != (dq >= 0):
                    out.append(self._band_lerp(p, hp, q, hq, dp / (dp - dq)))
            poly = out
        return [v for v, _ in poly]

    @staticmethod
    def _band_lerp(a, ha, b, hb, t):
        """The corner where the edge from a to b crosses a plane of the guard band, at t (D47), and
        its homogeneous point: the point, colors, texture coordinates (s, t, q), fog factor and
        the rest interpolated with the cut's parameter as a vertex made by clipping is
        (_lerp_vertex), but each as a (1 - t) + b t: the W of a window-space triangle's corners can
        differ by far more than 2^53 (an rhw from 2^-126 to 10^30), where a + (b - a) t could give
        a W of 0; its window values the point divided by its W, its rhw 1/W; its key by SPEC 4.6's
        rule for such a vertex (a 1/w key is the rhw, as binary32). The C driver's band_lerp."""
        u = 1.0 - t

        def mix(x, y):
            return x * u + y * t
        h = tuple(mix(ha[i], hb[i]) for i in range(4))
        w = h[3]
        out = {"clip": [mix(a["clip"][i], b["clip"][i]) for i in range(4)],
               "eye": [mix(a["eye"][i], b["eye"][i]) for i in range(4)],
               "col": [mix(a["col"][i], b["col"][i]) for i in range(4)],
               "colb": [mix(a["colb"][i], b["colb"][i]) for i in range(4)],
               "fog": mix(a["fog"], b["fog"]),
               "tex": [tuple(mix(a["tex"][k][i], b["tex"][k][i]) for i in range(3)) for k in range(2)],
               "win": (h[0] / w, h[1] / w, clamp01(h[2] / w), 1.0 / w), "win_ok": True, "win_far": False}
        ka, kb = a.get("key"), b.get("key")
        out["key"] = None
        if ka is not None or kb is not None:
            ka = ORD.r32(a["win"][3]) if ka is None else ka
            kb = ORD.r32(b["win"][3]) if kb is None else kb
            out["key"] = ORD.r32(ka + (kb - ka) * (t * hb[3] / w))
        return out, h

    def _project(self, v):
        if "win" in v:
            return v["win"] if v["win_ok"] else None
        x, y, z, w = v["clip"]
        if w <= 1e-30:
            return None
        vx, vy, vw, vh = self.viewport
        n, f = self.depth_range
        xs = vx + (x / w + 1.0) * vw / 2.0
        ys = self.height - (vy + (y / w + 1.0) * vh / 2.0)
        zw = n + (z / w + 1.0) * (f - n) / 2.0
        return xs, ys, clamp01(zw), 1.0 / w

    def _emit_screen_triangle(self, tri, prov, fmt, area=True):
        """AREA: the minimum area applies (not to the fan of a triangle cut at the guard band)"""
        pts = [self._project(v) for v in tri]
        if any(p is None for p in pts):
            return
        if area and self.min_area > 0.0:
            # glCullMinAreaPND (SPEC 4.7): the window cross product in binary64, before the grid
            ax, ay, bx, by, cx, cy = pts[0][0], pts[0][1], pts[1][0], pts[1][1], pts[2][0], pts[2][1]
            if abs((bx - ax) * (cy - ay) - (cx - ax) * (by - ay)) < self.min_area:
                return
        # facing for two-sided lighting: from the positions as packed (1/256 px), the GPU's A2
        # (SPEC 9.3.1), exact and the C driver's to the bit; GL's counter-clockwise (y up) is A2 < 0
        # on the window, whose y runs down
        back = False
        if self.two_side and GL_LIGHTING in self.enabled:
            (x0, y0), (x1, y1), (x2, y2) = [(rne(p[0] * 256), rne(p[1] * 256)) for p in pts]
            a2 = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
            ccw = a2 < 0
            front = ccw if self.front_face == GL_CCW else not ccw
            back = not front
        key = "colb" if back else "col"
        if GL_ORDERED_TRANSLUCENCY_PND in self.enabled:
            self._ord_add(tri, pts, prov, key)
            return
        packed = []
        for v, p in zip(tri, pts):
            src = prov if self.shade_flat else v
            col = src[key]
            rgba = (to_u8(col[0]), to_u8(col[1]), to_u8(col[2]), to_u8(col[3]))
            # the fog the corner's own: flat shading takes the provoking vertex's colors, not its
            # fog, which GL computes at every pixel (D50; PrBoom+ draws everything flat-shaded)
            fog = int(round(v["fog"]))
            s0, t0 = self._scaled_tc(v, 0)
            rhw = self._rhw_q(v, p[3])
            if fmt == 1:
                s1, t1 = self._scaled_tc(v, 1)
                packed.append(pack_vertex(p[0], p[1], p[2], rhw, rgba, s0, t0, s1, t1, fog=max(0, min(255, fog))))
            else:
                packed.append(pack_vertex(p[0], p[1], p[2], rhw, rgba, s0, t0, fog=max(0, min(255, fog))))
        self._batch_cap()
        self.pending += packed
        self.fstats["triangles_out"] += 1

    def _draw_points(self, verts):
        flags = self._bind_for_draw()
        fmt = 1 if flags & DRAW_TEX1 else 0
        if self.pending and (self.pending_flags != flags or self.pending_fmt != fmt):
            self._flush_draw()
        self.pending_flags, self.pending_fmt = flags, fmt
        user = self._enabled_user_planes()
        # point sprites (SPEC 4.9): on, with a unit the draw textures with replacing its coordinates
        sprites = GL_POINT_SPRITE_OES in self.enabled and any(
            self.coord_replace[u] and flags & bit for u, bit in ((0, DRAW_TEX0), (1, DRAW_TEX1)))
        for v in verts:
            if "win" not in v:
                x, y, z, w = v["clip"]
                if w <= 0 or not (-w <= z <= w):
                    continue
                e = v["eye"]
                if any(a * e[0] + b * e[1] + c * e[2] + d * e[3] < 0 for (a, b, c, d) in user):
                    continue
            p = self._project(v)
            if p is None:
                continue
            size, fade = self._point_size_and_fade(v)
            r = max(0.5, size / 2.0)
            if "win" not in v:
                # a point whose square lies wholly outside the viewport is not drawn: the viewport
                # cuts it away (D26), so the picture is the same, and nothing is packed (SPEC 4.9,
                # D53: Super Geometry Dust's stars off the window's sides). One whose square reaches
                # in is drawn, cut at the viewport, so that it slides off the edge.
                vx, vy, vw, vh = self.viewport
                x0, x1 = min(vx, vx + vw), max(vx, vx + vw)
                y0, y1 = min(self.height - vy - vh, self.height - vy), max(self.height - vy - vh, self.height - vy)
                if p[0] + r < x0 or p[0] - r > x1 or p[1] + r < y0 or p[1] - r > y1:
                    continue
            corners = [(p[0] - r, p[1] - r), (p[0] + r, p[1] - r), (p[0] + r, p[1] + r), (p[0] - r, p[1] + r)]
            sprite = None
            if sprites:
                # the corners' texture coordinates of a unit with GL_COORD_REPLACE_OES (SPEC 4.9):
                # 1/2 -+ r/size, s to the right, t downward (the sprite's origin at its upper left)
                q = r / size if size > 0 else 0.0
                lo, hi = 0.5 - q, 0.5 + q
                sprite = [(lo, lo), (hi, lo), (hi, hi), (lo, hi)]
            if self._quad_cull_flip(False):           # clockwise as GL sees it: the other way round
                corners = [corners[0], corners[3], corners[2], corners[1]]
                if sprite:
                    sprite = [sprite[0], sprite[3], sprite[2], sprite[1]]
            self._emit_screen_quad(v, corners, p, fmt, alpha_scale=fade, sprite=sprite)

    def _draw_lines(self, segs, strip=False):
        """strip: the dash counter goes on from segment to segment (a strip, a loop, a polygon's
        edges); else it starts again at each."""
        flags = self._bind_for_draw()
        fmt = 1 if flags & DRAW_TEX1 else 0
        if self.pending and (self.pending_flags != flags or self.pending_fmt != fmt):
            self._flush_draw()
        self.pending_flags, self.pending_fmt = flags, fmt
        hw = max(0.5, self.line_width / 2.0)
        sc = [0]
        for a, b in segs:
            if not strip:
                sc[0] = 0
            if "win" in a or "win" in b:
                # window-space vertices (SPEC 4.7): not clipped
                if not ("win" in a and "win" in b):
                    continue
                a2, b2 = a, b
            else:
                poly = self._clip_polygon([a, b, b])      # clip the segment via a degenerate polygon
                if len(poly) < 2:
                    continue
                # the clipped segment's ends: the polygon's two vertices farthest apart along the
                # segment (SPEC D31; its first two distinct ones could be the two points where it
                # crosses a plane, a rounding apart, and the line vanished). The C driver the same.
                d = [b["clip"][k] - a["clip"][k] for k in range(4)]
                a2 = b2 = None
                tmin, tmax = math.inf, -math.inf
                for v in poly:
                    t = 0.0
                    for k in range(4):
                        t += (v["clip"][k] - a["clip"][k]) * d[k]
                    if t < tmin:
                        tmin, a2 = t, v
                    if t > tmax:
                        tmax, b2 = t, v
            pa, pb = self._project(a2), self._project(b2)
            if pa is None or pb is None:
                continue
            dx, dy = pb[0] - pa[0], pb[1] - pa[1]
            ln = math.hypot(dx, dy)
            if ln == 0.0:
                continue
            if GL_LINE_STIPPLE in self.enabled:
                self._line_stippled(a2, b2, pa, pb, hw, fmt, sc)
                continue
            if not (self.msaa and self.gl_multisample) and pa[3] == pb[3]:
                self._line_pieces(a2, b2, pa, pb, hw, fmt)
                continue
            self._seg_quad(a2, b2, pa, pb, hw, fmt)

    def _seg_quad(self, a2, b2, pa, pb, hw, fmt):
        """A segment as a parallelogram (without multisampling, its ends at different w: SPEC
        D40) or a rectangle around it (multisampled, D31). The C driver's seg_quad."""
        dx, dy = pb[0] - pa[0], pb[1] - pa[1]
        ln = math.hypot(dx, dy)
        if ln == 0.0:
            return
        ax, ay, bx, by = pa[0], pa[1], pb[0], pb[1]
        if not (self.msaa and self.gl_multisample):
            # GL's rule without multisampling (SPEC D40): a parallelogram whose short sides run
            # along the minor axis, so every column (row) of the major axis gets the width's
            # pixels; both ends a 256th of a pixel back along the major axis, so the first
            # pixel is drawn and the last is not. The C driver the same.
            # The whole a 256th along the minor axis, always the same way (LINE_TIE, D43: toward
            # GL's lower window coordinates): a line running exactly between two pixels takes the
            # same one in both directions.
            if abs(dx) >= abs(dy):
                e = -1.0 / 256 if dx > 0 else 1.0 / 256
                ax, bx = ax + e, bx + e
                ay, by = ay + LINE_TIE / 256.0, by + LINE_TIE / 256.0
                nx, ny = 0.0, (hw if dx > 0 else -hw)
            else:
                e = -1.0 / 256 if dy > 0 else 1.0 / 256
                ay, by = ay + e, by + e
                ax, bx = ax - LINE_TIE / 256.0, bx - LINE_TIE / 256.0
                nx, ny = (-hw if dy > 0 else hw), 0.0
        else:
            nx, ny = -dy / ln * hw, dx / ln * hw
        if self._quad_cull_flip(True):            # counter-clockwise as GL sees it: mirrored
            nx, ny = -nx, -ny
        va = {**a2}
        vb = {**b2}
        quad = [(va, (ax + nx, ay + ny), pa), (vb, (bx + nx, by + ny), pb),
                (vb, (bx - nx, by - ny), pb), (va, (ax - nx, ay - ny), pa)]
        packed = []
        for v, (sx, sy), p in quad:
            col = v["colb"] if self.poly_back else v["col"]
            rgba = (to_u8(col[0]), to_u8(col[1]), to_u8(col[2]), to_u8(col[3]))
            s0, t0 = self._scaled_tc(v, 0)
            fog = max(0, min(255, int(round(v["fog"]))))
            rhw = self._rhw_q(v, p[3])
            if fmt == 1:
                s1, t1 = self._scaled_tc(v, 1)
                packed.append(pack_vertex(sx, sy, p[2], rhw, rgba, s0, t0, s1, t1, fog=fog))
            else:
                packed.append(pack_vertex(sx, sy, p[2], rhw, rgba, s0, t0, fog=fog))
        self._batch_cap()
        self.pending += [packed[0], packed[1], packed[2], packed[0], packed[2], packed[3]]
        self.fstats["triangles_out"] += 2

    def _line_stippled(self, a, b, pa, pb, hw, fmt, sc):
        """Dashed lines (SPEC D42; the C driver's line_stippled, to the bit). A segment's fragments
        are its columns (rows) of the major axis as a line without multisampling has them, counted
        from its first end from the counter sc[0]; fragment k is drawn where bit ((sc + k) //
        factor) % 16 of the pattern is set. Runs of drawn ones: pieces of the line without
        multisampling, else parts of the segment from their first column's edge to their last's
        (the first from the segment's start, the last to its end), drawn as segments between
        vertices interpolated perspective-correctly."""
        factor, pattern = self.line_stipple
        dx, dy = pb[0] - pa[0], pb[1] - pa[1]
        m = 0 if abs(dx) >= abs(dy) else 1
        fwd = pa[m] <= pb[m]
        cl = math.floor(pa[m] if fwd else pb[m])
        cu = math.floor(pb[m] if fwd else pa[m])
        n = cu - cl
        if n <= 0:
            return
        runs, cols = [], []
        k = 0
        while k < n:
            if not (pattern >> (((sc[0] + k) // factor) & 15) & 1):
                k += 1
                continue
            k0 = k
            while k < n and (pattern >> (((sc[0] + k) // factor) & 15) & 1):
                k += 1
            runs.append((k0, k))
            cols.append((cl + k0, cl + k) if fwd else (cu - k + 1, cu - k0 + 1))
        sc[0] += n
        if not (self.msaa and self.gl_multisample) and pa[3] == pb[3]:
            self._line_pieces(a, b, pa, pb, hw, fmt, cols)
            return
        span = pb[m] - pa[m]
        for (k0, k1), (c0, c1) in zip(runs, cols):
            e0, e1 = (c0, c1) if fwd else (c1, c0)
            ts = (0.0 if k0 == 0 else (e0 - pa[m]) / span, 1.0 if k1 == n else (e1 - pa[m]) / span)
            vs, ps = [], []
            for t in ts:
                t = min(1.0, max(0.0, t))
                den = (1.0 - t) * pa[3] + t * pb[3]
                tc = t * pb[3] / den if den != 0.0 else t
                v = {
                    "clip": [a["clip"][j] + (b["clip"][j] - a["clip"][j]) * tc for j in range(4)],
                    "eye": [a["eye"][j] + (b["eye"][j] - a["eye"][j]) * tc for j in range(len(a["eye"]))],
                    "col": list(b["col"]) if self.shade_flat else
                           [a["col"][j] + (b["col"][j] - a["col"][j]) * tc for j in range(4)],
                    "colb": list(b["colb"]) if self.shade_flat else
                            [a["colb"][j] + (b["colb"][j] - a["colb"][j]) * tc for j in range(4)],
                    "tex": [[a["tex"][u][j] + (b["tex"][u][j] - a["tex"][u][j]) * tc for j in range(3)] for u in range(2)],
                    "fog": a["fog"] + (b["fog"] - a["fog"]) * tc,
                }
                if "win" in a:
                    # window-space vertices: the window values linear on the screen
                    v["win"] = tuple(pa[j] + (pb[j] - pa[j]) * t for j in range(4))
                    v["win_ok"] = True
                vs.append(v)
                ps.append(self._project(v))
            if ps[0] is not None and ps[1] is not None:
                self._seg_quad(vs[0], vs[1], ps[0], ps[1], hw, fmt)

    def _line_pieces(self, a, b, pa, pb, hw, fmt, runs=None):
        """A single-sampled line whose ends have the same w (SPEC D40). Built from its ends in the
        order of the major axis, whichever way it runs, and cut at the pixel boundaries after its
        first column (row) and before its last: the middle has the same corners both ways, so a
        line and its reverse draw the same pixels but at their ends, and nothing lies on a cut (the
        pixel centres are half a pixel from it). A line draws its first column and the middle,
        never its last: GL's first pixel in, last out. The minor axis a 256th of a pixel the same
        way always, toward GL's lower window coordinates (LINE_TIE, D43). Attributes interpolated in
        screen space (the same w: GL's). The C driver the same, to the bit."""
        dx, dy = pb[0] - pa[0], pb[1] - pa[1]
        m = 0 if abs(dx) >= abs(dy) else 1             # the major axis
        o = 1 - m
        if pa[m] <= pb[m]:
            lo, hi, fwd = pa, pb, True
        else:
            lo, hi, fwd = pb, pa, False
        cl, cu = math.floor(lo[m]), math.floor(hi[m])
        if cu == cl:
            return
        slope = (hi[o] - lo[o]) / (hi[m] - lo[m])
        if fwd:
            cuts = [cl, cl + 1] + ([cu] if cu > cl + 1 else [])
        else:
            cuts = ([cl + 1] if cu > cl + 1 else []) + [cu, cu + 1]
        side = hw if m == 0 else -hw                  # GL's n for the line drawn lo to hi
        if self._quad_cull_flip(True):                # counter-clockwise as GL sees it: mirrored
            side = -side
        span = pb[m] - pa[m]

        def corner(c, s):
            mi = lo[o] + (c - lo[m]) * slope + (LINE_TIE if m == 0 else -LINE_TIE) / 256.0
            t = (c - pa[m]) / span
            v = {}
            for key in ("col", "colb"):
                v[key] = (list(b[key]) if self.shade_flat else
                          [a[key][k] + (b[key][k] - a[key][k]) * t for k in range(4)])
            v["tex"] = [[a["tex"][u][k] + (b["tex"][u][k] - a["tex"][u][k]) * t for k in range(3)] for u in range(2)]
            v["fog"] = a["fog"] + (b["fog"] - a["fog"]) * t
            z = pa[2] + (pb[2] - pa[2]) * t
            xy = (c, mi + s) if m == 0 else (mi + s, c)
            col = v["colb"] if self.poly_back else v["col"]
            rgba = (to_u8(col[0]), to_u8(col[1]), to_u8(col[2]), to_u8(col[3]))
            s0, t0 = self._scaled_tc(v, 0)
            fog = max(0, min(255, int(round(v["fog"]))))
            rhw = self._rhw_q(v, pa[3])
            if fmt == 1:
                s1, t1 = self._scaled_tc(v, 1)
                return pack_vertex(xy[0], xy[1], z, rhw, rgba, s0, t0, s1, t1, fog=fog)
            return pack_vertex(xy[0], xy[1], z, rhw, rgba, s0, t0, fog=fog)

        # runs: dashed (SPEC D42), the column (row) ranges drawn, one piece each
        for c0, c1 in (runs if runs is not None else zip(cuts, cuts[1:])):
            q = [corner(c0, side), corner(c1, side), corner(c1, -side), corner(c0, -side)]
            self._batch_cap()
            self.pending += [q[0], q[1], q[2], q[0], q[2], q[3]]
            self.fstats["triangles_out"] += 2

    def _scaled_tc(self, v, unit):
        s, t, q = v["tex"][unit]
        if q != 0.0:                    # 0 at a clipped vertex between two of another sign
            s, t = s / q, t / q
        sx, sy = self._unit_scale[unit]
        return s * sx, t * sy

    def _rhw_q(self, v, rhw):
        """rhw for the packing (SPEC §6.3, D38): 1/w times |q| where the units the draw textures
        with share a q other than 1 at this vertex, so that the GPU's division by the interpolated
        rhw is GL's division by the interpolated q at every pixel (projective coordinates:
        PrBoom+'s sky with q = eye z); 1/w where they do not, or where the product is no positive
        normal binary32"""
        q = None
        for u, bit in ((0, DRAW_TEX0), (1, DRAW_TEX1)):
            if self.pending_flags & bit:
                qu = v["tex"][u][2]
                if q is not None and qu != q:
                    return rhw
                q = qu
        if q is None or q == 1.0 or q == 0.0:
            return rhw
        r = rhw * abs(q)
        r32 = F.f32(r)
        return r if 0.0 < r32 < math.inf else rhw

    def _emit_screen_quad(self, v, corners, p, fmt, alpha_scale=1.0, sprite=None):
        """SPRITE: each corner's texture coordinates for the units with GL_COORD_REPLACE_OES (a
        point sprite, SPEC 4.9), before the scale for padded textures; None: the vertex's."""
        col = v["colb"] if self.poly_back else v["col"]
        rgba = (to_u8(col[0]), to_u8(col[1]), to_u8(col[2]), to_u8(col[3] * alpha_scale))
        fog = max(0, min(255, int(round(v["fog"]))))
        packed = []
        tcs = [self._scaled_tc(v, 0), self._scaled_tc(v, 1) if fmt == 1 else None]
        for k, (sx, sy) in enumerate(corners):
            st = list(tcs)
            if sprite is not None:
                for u in range(fmt + 1):
                    if self.coord_replace[u]:
                        st[u] = (sprite[k][0] * self._unit_scale[u][0], sprite[k][1] * self._unit_scale[u][1])
            if fmt == 1:
                packed.append(pack_vertex(sx, sy, p[2], p[3], rgba, st[0][0], st[0][1], st[1][0], st[1][1], fog=fog))
            else:
                packed.append(pack_vertex(sx, sy, p[2], p[3], rgba, st[0][0], st[0][1], fog=fog))
        self._batch_cap()
        self.pending += [packed[0], packed[1], packed[2], packed[0], packed[2], packed[3]]
        self.fstats["triangles_out"] += 2

    # ------------------------------------------- ordered translucency (SPEC 4.6, D45)
    ORD_REGS = 0x18                 # the registers a draw goes by: SCISSOR_MIN .. TEXENV1's color

    def _ord_add(self, tri, pts, prov, colkey, far=False):
        """A triangle into the ordered set instead of the batch (the C driver's ord_add): its
        corners as they would be packed (window values, rhw and texture coordinates as binary32,
        a flat-shaded one with the provoking vertex's colors on every corner, D50), its key a
        corner's own or 1/w, and the state it is drawn with (the registers, the textures bound for
        its stages, its batch's flags and format), shared with the triangle before when the same.
        FAR: a window-space triangle with a corner outside the guard band, its corners as given:
        it and its parts are cut at the band as they are drawn (D47)."""
        corners = []
        for v, p in zip(tri, pts):
            src = prov if self.shade_flat else v
            col = src[colkey]
            fog = max(0, min(255, int(round(v["fog"]))))
            s0, t0 = self._scaled_tc(v, 0)
            s1, t1 = self._scaled_tc(v, 1) if self.pending_fmt == 1 else (0.0, 0.0)
            rhw = self._rhw_q(v, p[3])
            k = v.get("key")
            corners.append((ORD.r32(p[0]), ORD.r32(p[1]), ORD.r32(p[2]), ORD.r32(rhw),
                            ORD.r32(p[3]) if k is None else k,
                            to_u8(col[0]), to_u8(col[1]), to_u8(col[2]), to_u8(col[3]), fog,
                            ORD.r32(s0), ORD.r32(t0), ORD.r32(s1), ORD.r32(t1)))
        f = self.pending_flags
        st = (tuple(self.regs_shadow.get(i) for i in range(self.ORD_REGS)),
              self._bound_desc.get(0) if f & DRAW_TEX0 else None,
              self._bound_desc.get(1) if f & DRAW_TEX1 else None, f, self.pending_fmt)
        last = self.ostates[-1] if self.ostates else None
        if not (last and last[0] == st[0] and last[1] is st[1] and last[2] is st[2] and last[3:] == st[3:]):
            self.ostates.append(st)
        self.oset.append((tuple(corners), len(self.ostates) - 1, far))

    def _ord_nothing(self, i):
        """Triangle i of the set draws nothing: its area on the 1/256 grid 0 (or a corner off the
        grid), or culled by its state's CULL register (SPEC 9.3)."""
        cs, si, _ = self.oset[i]
        xy = []
        for c in cs:
            if not (math.isfinite(c[ORD.X]) and math.isfinite(c[ORD.Y])):
                return True
            xy.append((rne(c[ORD.X] * 256), rne(c[ORD.Y] * 256)))
        (x0, y0), (x1, y1), (x2, y2) = xy
        a2 = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
        if a2 == 0:
            return True
        cull = self.ostates[si][0][S.CULL]
        mode = cull & 3
        front = (a2 < 0) != bool(cull & 4)
        return mode == 3 or (mode == 1 and not front) or (mode == 2 and front)

    def _ord_state(self, st):
        regs, d0, d1, flags, fmt = st
        for i in range(self.ORD_REGS):
            self._set_reg(i, regs[i])
        for u, d in ((0, d0), (1, d1)):
            if d is not None and self._bound_desc.get(u) is not d:
                self._flush_draw()
                self.cw.bind_texture(u, d)
                self.fstats["tex_binds"] += 1
                self._bound_desc[u] = d
        if self.pending and (self.pending_flags != flags or self.pending_fmt != fmt):
            self._flush_draw()
        self.pending_flags, self.pending_fmt = flags, fmt

    def _ord_flush(self):
        """The set collected so far, drawn in its order (SPEC 4.6), each triangle with its state;
        then the registers as they were. The C driver's ord_flush."""
        if not self.oset:
            return
        tris = [(cs, (si, far)) for cs, si, far in self.oset]
        # the surface's edges, on the framebuffer (D48)
        bounds = (0.0, 0.0, float(self.width), float(self.height))
        drawn = ORD.order(tris, self._ord_nothing, self.order_shallow, self.order_deep, self.order_cuts,
                          bounds=bounds, parts_floor=self.order_parts)
        saved = [self.regs_shadow.get(i) for i in range(self.ORD_REGS)]
        cur = -1
        for cs, (si, far) in drawn:
            if si != cur:
                self._ord_state(self.ostates[si])
                cur = si
            # a triangle with a window-space corner outside the guard band, and each of its parts,
            # cut at the band as it is drawn (D47)
            for c3 in (ORD.band_cut(cs) if far else (cs,)):
                self._batch_cap()
                for c in c3:
                    if self.pending_fmt == 1:
                        self.pending.append(pack_vertex(c[0], c[1], c[2], c[3], c[5:9], c[10], c[11], c[12], c[13], fog=c[9]))
                    else:
                        self.pending.append(pack_vertex(c[0], c[1], c[2], c[3], c[5:9], c[10], c[11], fog=c[9]))
                self.fstats["triangles_out"] += 1
        self.oset, self.ostates = [], []
        for i in range(self.ORD_REGS):
            self._set_reg(i, saved[i])

    # ------------------------------------------------------------ emission
    PENDING_CAP = 4 << 20

    def _batch_cap(self):
        """A batch ends at 4 MB, before the next primitive (the C driver's batch_cap, 0.5.26): a
        draw has to fit the room the vertex buffers have, and a batch grew for as long as the
        state stayed the same. No game's frame comes near 4 MB."""
        if len(self.pending) * (40 if self.pending_fmt == 1 else 32) >= self.PENDING_CAP:
            self._flush_draw()

    def _flush_draw(self):
        if not self.pending:
            return
        blob = b"".join(self.pending)
        stride = 40 if self.pending_fmt == 1 else 32
        count = len(blob) // stride
        base = (self.vring_ptr + 63) & ~63
        if base + len(blob) > self.vring_base + self.vring_size:
            raise MemoryError("vertex ring exhausted (%d bytes in this frame)" % (base - self.vring_base))
        self.mem.write(base, blob)
        self.vring_ptr = base + len(blob)
        self.cw.draw(base, count, fmt=self.pending_fmt, flags=self.pending_flags)
        self.part_drawn = True
        if (self.regs_shadow.get(S.DEPTH, 0) & 0x11) == 0x11:
            self.z_live = True
        if self.regs_shadow.get(S.STENCIL_FUNC, 0) & 1:
            self.s_live = True
        self.fstats["draws"] += 1
        self.fstats["vertices_bytes"] += len(blob)
        self.pending = []

    def _batch_zs(self):
        """The batch's registers write depth (the test on, the mask on) or test stencil."""
        return (self.regs_shadow.get(S.DEPTH, 0) & 0x11) == 0x11 or bool(self.regs_shadow.get(S.STENCIL_FUNC, 0) & 1)

    def _read_sync(self):
        """A read of the frame being drawn (SPEC D41; the C driver's gl_draw.c read_surface): the
        part drawn so far ends in a frame that is not shown and the read waits at the reads' fence,
        unless the part holds depth or stencil values a later draw could test against (the core
        keeps none across such an end), the front buffer is read, or nothing of the frame was drawn
        yet: then the frame before is read, and nothing ends. The model has no framebuffer: its
        packets are the C driver's, its texels 0."""
        self._ord_flush()               # what the ordered set holds is drawn before (SPEC 4.6)
        now = self.part_drawn or bool(self.pending)
        zs = self.z_live or self.s_live or (bool(self.pending) and self._batch_zs())
        if self.read_front or (not now and not self.part_ended) or (now and zs):
            return
        if now:
            self._flush_draw()
            self.cw.frame_end(discard=self.discard_on_swap and not self.part_ended, offscreen=True)
            self.part_drawn = False
            self.part_ended = True
            self.z_live = self.s_live = False
        self.rfence += 1
        self.cw.fence(self.rfence_addr, self.rfence)

    def glReadBuffer(self, mode):
        self.read_front = mode in (GL_FRONT, 0x0400, 0x0401)      # GL_FRONT, GL_FRONT_LEFT, GL_FRONT_RIGHT

    def end_frame(self, render=True):
        """Swap: FRAME_END + FENCE, execute on the GPU, return the frame's stats. The frame
        began after a swap (or with the context), so its color may be discarded; a frame whose
        part ended for a read keeps what that part left."""
        self._ord_flush()
        self._flush_draw()
        self.cw.frame_end(discard=self.discard_on_swap and not self.part_ended)
        self.part_drawn = self.part_ended = False
        self.z_live = self.s_live = False
        self.fence_value += 1
        self.cw.fence(self.fence_addr, self.fence_value)
        words = self.cw.words
        self.cw = CommandWriter()
        gpu_stats_before = dict(self.gpu.stats)
        if render:
            self.gpu.execute(words)
            assert self.mem.read32(self.fence_addr) == self.fence_value
        else:
            self.gpu.render_enabled = False
            self.gpu.execute(words)
            self.gpu.render_enabled = True
        st = dict(self.fstats)
        st["command_words"] = len(words)
        st["frame"] = self.frame
        for k in self.gpu.stats:
            if k != "frames":
                st["gpu_" + k] = self.gpu.stats[k] - gpu_stats_before[k]
        st["bins"] = dict(self.gpu.last_bin_stats)
        self._theap_release()
        self.frame += 1
        self.vring_ptr = self.vring_base
        self._reset_frame_stats()
        self._sync_fb_config()
        return st

    def _sync_fb_config(self):
        """The framebuffer's multisampling for the frame that starts (SPEC D49): on with the
        context's (msaa) while GL_MULTISAMPLE is on. The core takes FB_CONFIG for a whole frame at
        its first record, so it is written only here, before anything of the frame, and at the
        context's start (_init_gpu). The C driver's gl_draw.c swap the same."""
        self._set_reg(S.FB_CONFIG, 1 if self.msaa and self.gl_multisample else 0)
