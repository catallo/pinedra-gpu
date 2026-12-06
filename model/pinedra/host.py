"""Host-side helpers: what a driver does before the GPU sees anything
(SPEC §6.3, §8.2).  Informative, but used by the tests and scenes."""

import math
import struct

from . import f32 as F
from .state import TextureDescriptor, FMT_BPP, FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444, FMT_L8, FMT_A8, FMT_LA88, FMT_P8, CLASS_RGBA, CLASS_RGB, CLASS_L, CLASS_LA, CLASS_A
from .texture import level_dims, level_bytes, level_base, texel_address, BLOCK_DIMS


def rne(x):
    return int(round(x))


def pack_vertex(x_s, y_s, z_w, rhw, rgba, s0=0.0, t0=0.0, s1=None, t1=None, fog=255):
    """Pack a screen-space vertex (SPEC §6.1).  x_s, y_s in pixels; z_w in [0,1]."""
    x = rne(x_s * 256)
    y = rne(y_s * 256)
    z = max(0, min(0xFFFFFF, rne(z_w * 16777215)))
    r, g, b, a = rgba
    col = (r & 0xFF) | ((g & 0xFF) << 8) | ((b & 0xFF) << 16) | ((a & 0xFF) << 24)
    out = struct.pack("<iiIfIff", x, y, z | (fog << 24), F.f32(rhw), col, F.f32(s0), F.f32(t0))
    if s1 is None:
        return out + struct.pack("<I", 0)
    return out + struct.pack("<ffI", F.f32(s1), F.f32(t1), 0)


def project(clip, viewport, fb_height, depth_range=(0.0, 1.0)):
    """Clip coords (xc, yc, zc, wc) -> (x_s, y_s, z_w, rhw) per SPEC §6.3."""
    xc, yc, zc, wc = clip
    vx, vy, vw, vh = viewport
    n, f = depth_range
    x_s = vx + (xc / wc + 1.0) * vw / 2.0
    y_s = fb_height - (vy + (yc / wc + 1.0) * vh / 2.0)
    z_w = n + (zc / wc + 1.0) * (f - n) / 2.0
    return x_s, y_s, z_w, 1.0 / wc


def perspective(fovy_deg, aspect, near, far):
    f = 1.0 / math.tan(math.radians(fovy_deg) / 2.0)
    return [[f / aspect, 0, 0, 0], [0, f, 0, 0],
            [0, 0, (far + near) / (near - far), 2 * far * near / (near - far)], [0, 0, -1, 0]]


def mat_vec(m, v):
    return [sum(m[i][j] * v[j] for j in range(4)) for i in range(4)]


def mat_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(4)) for j in range(4)] for i in range(4)]


def rotate_y(deg):
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    return [[c, 0, s, 0], [0, 1, 0, 0], [-s, 0, c, 0], [0, 0, 0, 1]]


def rotate_x(deg):
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    return [[1, 0, 0, 0], [0, c, -s, 0], [0, s, c, 0], [0, 0, 0, 1]]


def translate(x, y, z):
    return [[1, 0, 0, x], [0, 1, 0, y], [0, 0, 1, z], [0, 0, 0, 1]]


# --- textures -------------------------------------------------------------

def encode_texel(fmt, rgba):
    r, g, b, a = rgba
    if fmt == FMT_RGBA8888:
        return struct.pack("<I", r | (g << 8) | (b << 16) | (a << 24))
    if fmt == 8:                                # FMT_RGBA8888_ROWS: a framebuffer's word 0xAARRGGBB
        return struct.pack("<I", b | (g << 8) | (r << 16) | (a << 24))
    if fmt == FMT_RGB565:
        return struct.pack("<H", ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3))
    if fmt == FMT_RGBA5551:
        return struct.pack("<H", ((r >> 3) << 11) | ((g >> 3) << 6) | ((b >> 3) << 1) | (1 if a >= 128 else 0))
    if fmt == FMT_RGBA4444:
        return struct.pack("<H", ((r >> 4) << 12) | ((g >> 4) << 8) | ((b >> 4) << 4) | (a >> 4))
    if fmt == FMT_L8:
        return bytes([r])
    if fmt == FMT_A8:
        return bytes([a])
    if fmt == FMT_LA88:
        return struct.pack("<H", r | (a << 8))
    if fmt == FMT_P8:
        return bytes([r])          # caller passes the palette index in r
    raise ValueError("format")


def default_class(fmt):
    return {FMT_RGBA8888: CLASS_RGBA, FMT_RGB565: CLASS_RGB, FMT_RGBA5551: CLASS_RGBA,
            FMT_RGBA4444: CLASS_RGBA, FMT_L8: CLASS_L, FMT_A8: CLASS_A, FMT_LA88: CLASS_LA,
            FMT_P8: CLASS_RGBA, 8: CLASS_RGBA}[fmt]


def box_mip(level, w, h):
    """Box-filter one RGBA level (w x h list of tuples) to the next level."""
    nw, nh = max(1, w // 2), max(1, h // 2)
    out = []
    for y in range(nh):
        for x in range(nw):
            acc = [0, 0, 0, 0]
            cnt = 0
            for dy in (0, 1):
                for dx in (0, 1):
                    sx, sy = min(w - 1, 2 * x + dx), min(h - 1, 2 * y + dy)
                    px = level[sy * w + sx]
                    for c in range(4):
                        acc[c] += px[c]
                    cnt += 1
            out.append(tuple((v + cnt // 2) // cnt for v in acc))
    return out, nw, nh


def upload_texture(mem, base, w, h, texels, fmt=FMT_RGBA8888, mipmaps=True, wrap_s=0, wrap_t=0,
                   min_filter=5, mag_filter=1, palette=None, palette_addr=0, lod_bias=0,
                   base_class=None):
    """Write a texture (level 0 = texels, list of RGBA tuples, row-major) in the
    block layout, generate mips if asked, and return (descriptor, bytes_used)."""
    assert base % 64 == 0
    assert w & (w - 1) == 0 and h & (h - 1) == 0
    log2w, log2h = w.bit_length() - 1, h.bit_length() - 1
    levels = []
    cur, cw, ch = texels, w, h
    levels.append((cur, cw, ch))
    if mipmaps:
        while cw > 1 or ch > 1:
            cur, cw, ch = box_mip(cur, cw, ch)
            levels.append((cur, cw, ch))
    desc = TextureDescriptor(base=base, log2w=log2w, log2h=log2h, levels=len(levels), fmt=fmt,
                             wrap_s=wrap_s, wrap_t=wrap_t, min_filter=min_filter,
                             mag_filter=mag_filter, palette=palette_addr, lod_bias=lod_bias,
                             base_class=default_class(fmt) if base_class is None else base_class)
    used = 0
    for l, (tex, lw, lh) in enumerate(levels):
        lb = level_base(desc, l)
        for v in range(lh):
            for u in range(lw):
                addr = texel_address(fmt, lw, lh, lb, u, v)
                mem.write(addr, encode_texel(fmt, tex[v * lw + u]))
        used = lb + level_bytes(fmt, lw, lh) - base
    if palette is not None:
        for i, rgba in enumerate(palette):
            mem.write(palette_addr + 4 * i, encode_texel(FMT_RGBA8888, rgba))
    return desc, used
