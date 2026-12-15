"""Host-side helpers: what a driver does before the GPU sees anything
(SPEC §6.3, 8.2; ES2 §3.3, 4).  Informative, but used by the tests and scenes."""

import struct

from . import core, f24
from .. import f32 as F
from .state import TextureDescriptor, FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444, FMT_L8, FMT_A8, FMT_LA88
from .texture import level_bytes, level_base, texel_address
from ..host import box_mip, rne


def pack_vertex(x_s, y_s, z_w, rhw, *var):
    """A window-space vertex: x_s, y_s in pixels, z_w in [0, 1], then each varying as a tuple of its components."""
    v = [F.f32(c) for t in var for c in t]
    out = struct.pack(
        "<iiIf%df" % len(v), rne(x_s * 256), rne(y_s * 256), max(0, min(0xFFFFFF, rne(z_w * 16777215))), F.f32(rhw), *v
    )
    return out + bytes(-len(out) % 8)


def pack_program(ins):
    return b"".join(core.encode(i).to_bytes(16, "little") for i in ins)


def pack_uniforms(slots):
    """slots: lists of up to four numbers"""
    return b"".join(struct.pack("<4I", *([f24.enc(x) for x in s] + [0] * (4 - len(s)))) for s in slots)


# --- textures -------------------------------------------------------------


def encode_texel(fmt, rgba):
    r, g, b, a = rgba
    if fmt == FMT_RGBA8888:
        return struct.pack("<I", r | (g << 8) | (b << 16) | (a << 24))
    if fmt == 8:  # FMT_RGBA8888_ROWS: a framebuffer's word 0xAARRGGBB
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
    raise ValueError("format")


def upload_texture(
    mem,
    base,
    w,
    h,
    texels,
    fmt=FMT_RGBA8888,
    mipmaps=True,
    wrap_s=0,
    wrap_t=0,
    min_filter=5,
    mag_filter=1,
    lod_bias=0,
):
    """Write a texture and return (descriptor, bytes used).

    texels: level 0 as RGBA tuples in rows, or six such lists for a cube map."""
    assert base % 64 == 0
    cube = isinstance(texels[0], list)
    faces = []
    for t in texels if cube else [texels]:
        levels = [(t, w, h)]
        while mipmaps and levels[-1][1:] != (1, 1):
            levels.append(box_mip(*levels[-1]))
        faces.append(levels)
    desc = TextureDescriptor(base, w, h, len(faces[0]), fmt, wrap_s, wrap_t, min_filter, mag_filter, cube, lod_bias)
    for f, levels in enumerate(faces):
        for l, (tex, lw, lh) in enumerate(levels):
            lb = level_base(desc, l, f)
            for k, c in enumerate(tex):
                mem.write(texel_address(fmt, lw, lh, lb, k % lw, k // lw), encode_texel(fmt, c))
            used = lb + level_bytes(fmt, lw, lh) - base
    return desc, used
