"""Texture unit: memory layout, format decode, LOD, wrap, filtering (SPEC §8, 9.8; ES2 §5)."""

import math
from . import conv, f24, scalar
from .state import (
    FMT_BPP,
    FMT_RGBA8888_ROWS,
    FMT_RGBA8888,
    FMT_RGB565,
    FMT_RGBA5551,
    FMT_RGBA4444,
    FMT_L8,
    FMT_A8,
    FMT_LA88,
    WRAP_CLAMP,
)
from ..texture import (
    BLOCK_BYTES,
    block_dims,
    expand5,
    expand6,
    lerp8_bin,
    level_dims,
    select_levels,
    wrap,
)

# --- layout (§8.1, §8.2) -------------------------------------------------


def level_bytes(fmt, w, h):
    bw, bh = block_dims(fmt)
    return ((w + bw - 1) // bw) * ((h + bh - 1) // bh) * BLOCK_BYTES


def face_bytes(desc):
    return sum(level_bytes(desc.fmt, *level_dims(desc, l)) for l in range(desc.levels))


def level_base(desc, level, face=0):
    off = desc.base + (face * face_bytes(desc) if face else 0)
    for l in range(level):
        w, h = level_dims(desc, l)
        off += level_bytes(desc.fmt, w, h)
    return off


def texel_address(fmt, w, h, base, u, v):
    """Byte address and bit offset of texel (u, v) in a level stored at base."""
    bpp = FMT_BPP[fmt]
    bw, bh = block_dims(fmt)
    blocks_per_row = (w + bw - 1) // bw
    block_index = (v // bh) * blocks_per_row + (u // bw)
    within = (v % bh) * bw + (u % bw)
    return base + block_index * BLOCK_BYTES + (within * bpp) // 8


# --- format decode (§8.3) ------------------------------------------------


def decode_texel(mem, fmt, addr):
    if fmt == FMT_RGBA8888:
        w = mem.read32(addr)
        return (w & 0xFF, (w >> 8) & 0xFF, (w >> 16) & 0xFF, (w >> 24) & 0xFF)
    if fmt == FMT_RGBA8888_ROWS:  # a framebuffer's word, 0xAARRGGBB (§9.12)
        w = mem.read32(addr)
        return ((w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF, (w >> 24) & 0xFF)
    if fmt == FMT_RGB565:
        w = mem.read16(addr)
        return (expand5(w >> 11), expand6((w >> 5) & 0x3F), expand5(w & 0x1F), 255)
    if fmt == FMT_RGBA5551:
        w = mem.read16(addr)
        return (expand5(w >> 11), expand5((w >> 6) & 0x1F), expand5((w >> 1) & 0x1F), 255 if (w & 1) else 0)
    if fmt == FMT_RGBA4444:
        w = mem.read16(addr)
        return ((w >> 12) * 17, ((w >> 8) & 0xF) * 17, ((w >> 4) & 0xF) * 17, (w & 0xF) * 17)
    if fmt == FMT_L8:
        l = mem.read8(addr)
        return (l, l, l, 255)
    if fmt == FMT_A8:
        return (0, 0, 0, mem.read8(addr))
    if fmt == FMT_LA88:
        w = mem.read16(addr)
        l = w & 0xFF
        return (l, l, l, w >> 8)
    raise ValueError("unknown format %d" % fmt)


# --- LOD (§9.8.1) --------------------------------------------------------


def texel_coords(desc, s, t):
    """S14.18 texture coords -> S32.16 texel coords of level 0. At most 45 bits."""
    u = s * desc.width >> 2
    v = t * desc.height >> 2
    return u, v


def cube_face(r):
    """GLES2 table 3.10. r: three f24. Returns the face, +x -x +y -y +z -z, and s, t as S14.18"""
    mag = [f24.flush(x & 0x7FFFFF) for x in r[:3]]
    ax = 0 if mag[0] >= mag[1] and mag[0] >= mag[2] else 1 if mag[1] >= mag[2] else 2
    neg = r[ax] >> 23 and mag[ax] > 0
    n = lambda k, m: r[k] ^ (0x800000 if m else 0)
    sc, tc = ((n(2, not neg), n(1, True)), (n(0, False), n(2, neg)), (n(0, neg), n(1, True)))[ax]
    h = f24.mad(scalar.scalar(0, mag[ax]), 0x3E0000, 0)  # 1 / (2 * largest)
    return 2 * ax + bool(neg), [conv.f24_to_s18(f24.mad(c, h, 0x3E0000)) for c in (sc, tc)]


def edge_step(res):
    """A quad on two or three faces has no common s and t.

    Returns the largest step of x, y or z, over twice pixel 0's largest coordinate, with 18 fraction bits."""
    h = f24.mad(scalar.scalar(0, max(f24.flush(x & 0x7FFFFF) for x in res[0][:3])), 0x3E0000, 0)
    q = [[conv.f24_to_s18(f24.mad(x, h, 0)) for x in r[:3]] for r in res[:3]]
    return max(abs(q[k][i] - q[0][i]) for k in (1, 2) for i in range(3))


def sample_quad(mem, desc, res, bias=False):
    """A TEX instruction: res holds the four pixels' results, four f24 each. Returns four texels of four bytes"""
    if desc.cube:
        f, st = zip(*(cube_face(r) for r in res))
        w = [(min(max(s, 0), 0x40000), min(max(t, 0), 0x40000)) for s, t in st]
        uv = [texel_coords(desc, *x) for x in w]
        lam = lod_lambda(desc, uv) if f[0] == f[1] == f[2] else rho_lambda(desc, edge_step(res) * desc.width >> 2)
    else:
        f = (0,) * 4
        uv = [texel_coords(desc, conv.f24_to_s18(r[0]), conv.f24_to_s18(r[1])) for r in res]
        lam = lod_lambda(desc, uv)
    lams = [max(-32768, min(32512, lam + (conv.f24_to_s18(r[3]) >> 10))) if bias else lam for r in res]
    return [sample(mem, desc, *uv[i], lams[i], f[i]) for i in range(4)]


# log2(1 + x) - x for x = (k + 0.5) / 64, in 1/256. The bits below the leading one alone are up to 0.086 too small,
# which picks the wrong level
LOG2_FIX = [round(256 * (math.log2(1 + (k + 0.5) / 64) - (k + 0.5) / 64)) for k in range(64)]


def lod_lambda(desc, quad_uv):
    """quad_uv: four (u, v) for pixels (0,0), (1,0), (0,1), (1,1).  Returns S8.8 lambda."""
    (u00, v00), (u10, v10), (u01, v01), _ = quad_uv
    dudx, dvdx = u10 - u00, v10 - v00
    dudy, dvdy = u01 - u00, v01 - v00
    ax, bx = abs(dudx), abs(dvdx)
    ay, by = abs(dudy), abs(dvdy)
    rho_x = max(ax, bx) + (min(ax, bx) >> 1)
    rho_y = max(ay, by) + (min(ay, by) >> 1)
    return rho_lambda(desc, max(rho_x, rho_y))


def rho_lambda(desc, rho):
    """rho: texels a pixel with 16 fraction bits"""
    if rho == 0:
        lam = -128 * 256
    else:
        n = rho.bit_length() - 1
        if n >= 8:
            frac = (rho >> (n - 8)) & 0xFF
        else:
            frac = (rho << (8 - n)) & 0xFF
        lam = ((n - 16) << 8) + frac + LOG2_FIX[frac >> 2]
    lam += desc.lod_bias
    return -128 * 256 if lam < -128 * 256 else 127 * 256 if lam > 127 * 256 else lam


# --- sampling (§9.8.2, §9.8.3) -------------------------------------------


def fetch(mem, desc, level, i, j, face):
    w, h = level_dims(desc, level)
    i = wrap(i, w, WRAP_CLAMP if desc.cube else desc.wrap_s)
    j = wrap(j, h, WRAP_CLAMP if desc.cube else desc.wrap_t)
    addr = texel_address(desc.fmt, w, h, level_base(desc, level, face), i, j)
    return decode_texel(mem, desc.fmt, addr)


def taps(desc, level, u, v, linear):
    """The first texel (i, j) and the weights of the next ones, U0.8"""
    if not linear:
        # A pixel exactly between two texels takes the right or lower one: 2 units of s and t are added, which is
        # more than their rounding is off. Without this the rounding decides, and scaled pixel art gets uneven columns
        return u + (desc.width >> 1) >> 16 + level, v + (desc.height >> 1) >> 16 + level, 0, 0
    ub = (u >> level) - (1 << 15)
    vb = (v >> level) - (1 << 15)
    return ub >> 16, vb >> 16, (ub >> 8) & 0xFF, (vb >> 8) & 0xFF


def sample_level(mem, desc, level, u, v, linear, face):
    i, j, fu, fv = taps(desc, level, u, v, linear)
    t00 = fetch(mem, desc, level, i, j, face)
    if not linear:
        return t00
    t10 = fetch(mem, desc, level, i + 1, j, face)
    t01 = fetch(mem, desc, level, i, j + 1, face)
    t11 = fetch(mem, desc, level, i + 1, j + 1, face)
    out = []
    for c in range(4):
        top = lerp8_bin(t00[c], t10[c], fu)
        bot = lerp8_bin(t01[c], t11[c], fu)
        out.append(lerp8_bin(top, bot, fv))
    return tuple(out)


def sample(mem, desc, u, v, lam, face=0):
    """Filtered RGBA8 texel for texel coords (u, v) of level 0 and S8.8 lambda."""
    l0, l1, f, linear = select_levels(desc, lam)
    r0 = sample_level(mem, desc, l0, u, v, linear, face)
    if f == 0:
        return r0
    r1 = sample_level(mem, desc, l1, u, v, linear, face)
    return tuple(lerp8_bin(r0[c], r1[c], f) for c in range(4))
