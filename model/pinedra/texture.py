"""Texture unit: memory layout, format decode, LOD, wrap, filtering (SPEC §8, §9.8)."""

from .fixed import sat_s
from .state import (FMT_BPP, FMT_RGBA8888_ROWS, FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444,
                    FMT_L8, FMT_A8, FMT_LA88, FMT_P8, WRAP_REPEAT, WRAP_CLAMP, WRAP_MIRROR,
                    MIN_NEAREST, MIN_LINEAR, MIN_NMN, MIN_LMN, MIN_NML, MIN_LML)

BLOCK_BYTES = 64
BLOCK_DIMS = {32: (4, 4), 16: (8, 4), 8: (8, 8)}
ROW_BLOCK = (16, 1)         # FMT_RGBA8888_ROWS: a block is 16 texels of one row


def block_dims(fmt):
    """The texels a 64-byte block holds, (bw, bh), by format (§8.2)."""
    return ROW_BLOCK if fmt == FMT_RGBA8888_ROWS else BLOCK_DIMS[FMT_BPP[fmt]]


# --- layout (§8.1, §8.2) -------------------------------------------------

def level_dims(desc, level):
    return max(1, desc.width >> level), max(1, desc.height >> level)


def level_bytes(fmt, w, h):
    bw, bh = block_dims(fmt)
    wp = max(w, bw)
    hp = max(h, bh)
    return (wp // bw) * (hp // bh) * BLOCK_BYTES


def level_base(desc, level):
    off = desc.base
    for l in range(level):
        w, h = level_dims(desc, l)
        off += level_bytes(desc.fmt, w, h)
    return off


def texel_address(fmt, w, h, base, u, v):
    """Byte address and bit offset of texel (u, v) in a level stored at base."""
    bpp = FMT_BPP[fmt]
    bw, bh = block_dims(fmt)
    wp = max(w, bw)
    blocks_per_row = wp // bw
    block_index = (v // bh) * blocks_per_row + (u // bw)
    within = (v % bh) * bw + (u % bw)
    return base + block_index * BLOCK_BYTES + (within * bpp) // 8


# --- format decode (§8.3) ------------------------------------------------

def expand5(v):
    return (v << 3) | (v >> 2)


def expand6(v):
    return (v << 2) | (v >> 4)


def decode_texel(mem, fmt, addr, palette):
    if fmt == FMT_RGBA8888:
        w = mem.read32(addr)
        return (w & 0xFF, (w >> 8) & 0xFF, (w >> 16) & 0xFF, (w >> 24) & 0xFF)
    if fmt == FMT_RGBA8888_ROWS:            # a framebuffer's word, 0xAARRGGBB (§9.12)
        w = mem.read32(addr)
        return ((w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF, (w >> 24) & 0xFF)
    if fmt == FMT_RGB565:
        w = mem.read16(addr)
        return (expand5(w >> 11), expand6((w >> 5) & 0x3F), expand5(w & 0x1F), 255)
    if fmt == FMT_RGBA5551:
        w = mem.read16(addr)
        return (expand5(w >> 11), expand5((w >> 6) & 0x1F), expand5((w >> 1) & 0x1F),
                255 if (w & 1) else 0)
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
    if fmt == FMT_P8:
        idx = mem.read8(addr)
        w = mem.read32(palette + 4 * idx)
        return (w & 0xFF, (w >> 8) & 0xFF, (w >> 16) & 0xFF, (w >> 24) & 0xFF)
    raise ValueError("unknown format %d" % fmt)


# --- wrap (§9.8.2) -------------------------------------------------------

def wrap(i, size, mode):
    if mode == WRAP_REPEAT:
        return i & (size - 1)
    if mode == WRAP_CLAMP:
        return 0 if i < 0 else size - 1 if i >= size else i
    if mode == WRAP_MIRROR:
        j = i & (2 * size - 1)
        return j if j < size else 2 * size - 1 - j
    raise ValueError("wrap mode")


# --- LOD (§9.8.1) --------------------------------------------------------

def texel_coords(desc, s16, t16):
    """S16.16 texture coords -> S32.16 texel coords of level 0."""
    u = sat_s(s16 << desc.log2w, 48)
    v = sat_s(t16 << desc.log2h, 48)
    return u, v


def lod_lambda(desc, quad_uv):
    """quad_uv: four (u, v) for pixels (0,0), (1,0), (0,1), (1,1).  Returns S8.8 lambda."""
    (u00, v00), (u10, v10), (u01, v01), _ = quad_uv
    dudx, dvdx = u10 - u00, v10 - v00
    dudy, dvdy = u01 - u00, v01 - v00
    ax, bx = abs(dudx), abs(dvdx)
    ay, by = abs(dudy), abs(dvdy)
    rho_x = max(ax, bx) + (min(ax, bx) >> 1)
    rho_y = max(ay, by) + (min(ay, by) >> 1)
    rho = max(rho_x, rho_y)
    if rho == 0:
        lam = -128 * 256
    else:
        n = rho.bit_length() - 1
        if n >= 8:
            frac = (rho >> (n - 8)) & 0xFF
        else:
            frac = (rho << (8 - n)) & 0xFF
        lam = ((n - 16) << 8) | frac
    lam += desc.lod_bias
    return -128 * 256 if lam < -128 * 256 else 127 * 256 if lam > 127 * 256 else lam


# --- sampling (§9.8.2, §9.8.3) -------------------------------------------

def lerp8_bin(a, b, f):
    """a + ((b - a) * f + 128) >> 8 with f in U0.8 (binary fraction of 256)."""
    return a + (((b - a) * f + 128) >> 8)


def fetch(mem, desc, level, i, j):
    w, h = level_dims(desc, level)
    i = wrap(i, w, desc.wrap_s)
    j = wrap(j, h, desc.wrap_t)
    addr = texel_address(desc.fmt, w, h, level_base(desc, level), i, j)
    return decode_texel(mem, desc.fmt, addr, desc.palette)


def three_point(t00, t10, t01, t11, fu, fv):
    """Three-point LINEAR (SPEC §9.8.3). Weights sum to 32 on both triangles."""
    x, y = fu >> 3, fv >> 3
    if x + y < 32:
        a, b, c, wa, wb, wc = t00, t10, t01, 32 - x - y, x, y
    else:
        a, b, c, wa, wb, wc = t11, t01, t10, x + y - 32, 32 - x, 32 - y
    return tuple((wa * i + wb * j + wc * k + 16) >> 5 for i, j, k in zip(a, b, c))


def sample_level(mem, desc, level, u, v, linear):
    ul = u >> level
    vl = v >> level
    if not linear:
        return fetch(mem, desc, level, ul >> 16, vl >> 16)
    ub = ul - (1 << 15)
    vb = vl - (1 << 15)
    i0, j0 = ub >> 16, vb >> 16
    fu, fv = (ub >> 8) & 0xFF, (vb >> 8) & 0xFF
    t00 = fetch(mem, desc, level, i0, j0)
    t10 = fetch(mem, desc, level, i0 + 1, j0)
    t01 = fetch(mem, desc, level, i0, j0 + 1)
    t11 = fetch(mem, desc, level, i0 + 1, j0 + 1)
    if desc.three_point:
        return three_point(t00, t10, t01, t11, fu, fv)
    out = []
    for c in range(4):
        top = lerp8_bin(t00[c], t10[c], fu)
        bot = lerp8_bin(t01[c], t11[c], fu)
        out.append(lerp8_bin(top, bot, fv))
    return tuple(out)


def select_levels(desc, lam):
    """Level selection of §9.8.1 for S8.8 lambda: (l0, l1, f, linear).
    f is the U0.8 fraction between l0 and l1 (0: only l0 is sampled);
    linear selects the descriptor's within-level interpolation."""
    max_level = desc.levels - 1
    if lam <= 0:
        return 0, 0, 0, desc.mag_filter == 1
    mf = desc.min_filter
    if mf in (MIN_NEAREST, MIN_LINEAR):
        return 0, 0, 0, mf == MIN_LINEAR
    linear = mf in (MIN_LMN, MIN_LML)
    if mf in (MIN_NMN, MIN_LMN):
        l = (lam + 128) >> 8
        l = 0 if l < 0 else max_level if l > max_level else l
        return l, l, 0, linear
    l0 = lam >> 8
    l0 = 0 if l0 < 0 else max_level if l0 > max_level else l0
    l1 = min(l0 + 1, max_level)
    f = 0 if l0 == max_level else (lam & 0xFF)
    return l0, l1, f, linear


def tap_lines(desc, u, v, lam):
    """The 64-byte lines (byte address >> 6) that sample() reads for one pixel
    (statistics for the texture cache simulation; no effect on results)."""
    l0, l1, f, linear = select_levels(desc, lam)
    out = set()
    for level in ((l0,) if f == 0 else (l0, l1)):
        ul, vl = u >> level, v >> level
        w, h = level_dims(desc, level)
        base = level_base(desc, level)
        if linear:
            ub, vb = ul - (1 << 15), vl - (1 << 15)
            i0, j0 = ub >> 16, vb >> 16
            taps = ((i0, j0), (i0 + 1, j0), (i0, j0 + 1), (i0 + 1, j0 + 1))
        else:
            taps = ((ul >> 16, vl >> 16),)
        for i, j in taps:
            a = texel_address(desc.fmt, w, h, base, wrap(i, w, desc.wrap_s), wrap(j, h, desc.wrap_t))
            out.add(a >> 6)
    return out


def sample(mem, desc, u, v, lam):
    """Filtered RGBA8 texel for texel coords (u, v) of level 0 and S8.8 lambda."""
    l0, l1, f, linear = select_levels(desc, lam)
    r0 = sample_level(mem, desc, l0, u, v, linear)
    if f == 0:
        return r0
    r1 = sample_level(mem, desc, l1, u, v, linear)
    return tuple(lerp8_bin(r0[c], r1[c], f) for c in range(4))
