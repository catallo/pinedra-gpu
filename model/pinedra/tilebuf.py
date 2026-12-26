"""Tile buffer and per-sample operations (SPEC §9.10 – §9.12)."""

from .state import (rgba_pack, rgba_unpack, COLOR_MASK, MULTISAMPLE, BLEND_COLOR,
                    CLEAR_COLOR, CLEAR_DEPTH, CLEAR_STENCIL)
from .texenv import compare, div255_round

TILE = 32
A2C_MASK = (0b00, 0b01, 0b11)                  # 0, 1, 2 samples (appendix D, D29)


class Tile:
    """One 32x32 tile with S samples per pixel.  Samples are stored as
    parallel lists indexed by pixel*S + sample."""

    def __init__(self, samples):
        n = TILE * TILE * samples
        self.samples = samples
        self.color = [(0, 0, 0, 0)] * n
        self.depth = [0xFFFFFF] * n
        self.stencil = [0] * n

    def index(self, lx, ly, k):
        return (ly * TILE + lx) * self.samples + k


# --- stencil ops (§9.10.3) -----------------------------------------------

def stencil_op(op, old, ref):
    if op == 0:
        return old
    if op == 1:
        return 0
    if op == 2:
        return ref
    if op == 3:
        return min(old + 1, 255)
    if op == 4:
        return max(old - 1, 0)
    if op == 5:
        return (~old) & 0xFF
    if op == 6:
        return (old + 1) & 0xFF
    if op == 7:
        return (old - 1) & 0xFF
    raise ValueError("stencil op")


# --- blending (§9.10.5) --------------------------------------------------

def blend_factor(code, src, dst, const, is_alpha):
    sr, sg, sb, sa = src
    dr, dg, db, da = dst
    kr, kg, kb, ka = const
    if code == 0:
        return (0, 0, 0)
    if code == 1:
        return (255, 255, 255)
    if code == 2:
        return (sr, sg, sb)
    if code == 3:
        return (255 - sr, 255 - sg, 255 - sb)
    if code == 4:
        return (dr, dg, db)
    if code == 5:
        return (255 - dr, 255 - dg, 255 - db)
    if code == 6:
        return (sa, sa, sa)
    if code == 7:
        return (255 - sa,) * 3
    if code == 8:
        return (da, da, da)
    if code == 9:
        return (255 - da,) * 3
    if code == 10:
        f = 255 if is_alpha else min(sa, 255 - da)
        return (f, f, f)
    if code == 11:
        return (kr, kg, kb)
    if code == 12:
        return (255 - kr, 255 - kg, 255 - kb)
    if code == 13:
        return (ka, ka, ka)
    if code == 14:
        return (255 - ka,) * 3
    raise ValueError("blend factor")


def blend(state, src, dst):
    en, fs_code, fd_code, eq = state.blend()
    fsa_code, fda_code, eq_a = state.blend_alpha()      # the color's own unless BLEND_ALPHA says otherwise
    const = rgba_unpack(state.r(BLEND_COLOR))
    fs_rgb = blend_factor(fs_code, src, dst, const, False)
    fd_rgb = blend_factor(fd_code, src, dst, const, False)
    fs_a = blend_factor(fsa_code, src, dst, const, True)[0] if fsa_code == 10 else _alpha_factor(fsa_code, src, dst, const)
    fd_a = blend_factor(fda_code, src, dst, const, True)[0] if fda_code == 10 else _alpha_factor(fda_code, src, dst, const)
    out = []
    for c in range(4):
        fs = fs_rgb[c] if c < 3 else fs_a
        fd = fd_rgb[c] if c < 3 else fd_a
        e = eq if c < 3 else eq_a
        s_term = src[c] * fs
        d_term = dst[c] * fd
        if e == 0:
            t = s_term + d_term
        elif e == 1:
            t = s_term - d_term
        else:
            t = d_term - s_term
        v = div255_round(t)
        out.append(0 if v < 0 else 255 if v > 255 else v)
    return tuple(out)


def _alpha_factor(code, src, dst, const):
    """Alpha-channel factor: color-based codes use the alpha component."""
    sa, da, ka = src[3], dst[3], const[3]
    table = {0: 0, 1: 255, 2: sa, 3: 255 - sa, 4: da, 5: 255 - da, 6: sa, 7: 255 - sa,
             8: da, 9: 255 - da, 11: ka, 12: 255 - ka, 13: ka, 14: 255 - ka}
    return table[code]


# --- logic op (§9.10.6) --------------------------------------------------

def logic_op(op, s, d):
    m = 0xFFFFFFFF
    return (0, s & d, s & (~d & m), s, (~s & m) & d, d, s ^ d, s | d, (~(s | d)) & m,
            (~(s ^ d)) & m, (~d) & m, s | (~d & m), (~s) & m, (~s & m) | d, (~(s & d)) & m, m)[op]


# --- the per-pixel write path (§9.10) ------------------------------------

def write_pixel(tile, state, lx, ly, cov, color, depths, msaa):
    """Apply coverage modifiers, stencil, depth, blend/logic, mask for one pixel."""
    ms = state.r(MULTISAMPLE)
    alpha = color[3]
    if ms & 1:                                   # alpha to coverage
        n = (alpha + 64) >> 7
        cov &= A2C_MASK[n] if msaa else (1 if alpha >= 128 else 0)
    if ms & 2:                                   # sample coverage
        val = (ms >> 8) & 0xFF
        m = A2C_MASK[(val + 64) >> 7] if msaa else (1 if val >= 128 else 0)
        if ms & 4:
            m = (~m) & (0x3 if msaa else 1)
        cov &= m
    if cov == 0:
        return
    st_en, st_func, st_ref, st_cmask, st_wmask, op_sfail, op_dpfail, op_dppass = state.stencil()
    d_en, d_func, d_wmask = state.depth()
    b_en = state.blend()[0]
    l_en, l_op = state.logic_op()
    cmask = state.r(COLOR_MASK)
    for k in range(tile.samples):
        if not (cov >> k) & 1:
            continue
        idx = tile.index(lx, ly, k)
        s_old = tile.stencil[idx]
        if st_en:
            if not compare(st_func, s_old & st_cmask, st_ref & st_cmask):
                tile.stencil[idx] = (s_old & ~st_wmask) | (stencil_op(op_sfail, s_old, st_ref) & st_wmask)
                continue
        if d_en:
            if not compare(d_func, depths[k], tile.depth[idx]):
                if st_en:
                    tile.stencil[idx] = (s_old & ~st_wmask) | (stencil_op(op_dpfail, s_old, st_ref) & st_wmask)
                continue
            if d_wmask:
                tile.depth[idx] = depths[k]
        if st_en:
            tile.stencil[idx] = (s_old & ~st_wmask) | (stencil_op(op_dppass, s_old, st_ref) & st_wmask)
        dst = tile.color[idx]
        if l_en:
            res = rgba_unpack(logic_op(l_op, rgba_pack(*color), rgba_pack(*dst)))
        elif b_en:
            res = blend(state, color, dst)
        else:
            res = color
        tile.color[idx] = tuple(res[c] if (cmask >> c) & 1 else dst[c] for c in range(4))


# --- clear (§9.11) -------------------------------------------------------

def clear_tile(tile, state, tx, ty, mask):
    sx0, sy0, sx1, sy1 = state.scissor
    x0 = max(sx0, tx * TILE)
    y0 = max(sy0, ty * TILE)
    x1 = min(sx1, (tx + 1) * TILE)
    y1 = min(sy1, (ty + 1) * TILE)
    if x1 <= x0 or y1 <= y0:
        return
    cmask = state.r(COLOR_MASK)
    d_wmask = state.depth()[2]
    st_wmask = state.stencil()[4]
    cc = rgba_unpack(state.r(CLEAR_COLOR))
    cd = state.r(CLEAR_DEPTH) & 0xFFFFFF
    cs = state.r(CLEAR_STENCIL) & 0xFF
    for y in range(y0, y1):
        for x in range(x0, x1):
            for k in range(tile.samples):
                idx = tile.index(x - tx * TILE, y - ty * TILE, k)
                if mask & 1:
                    old = tile.color[idx]
                    tile.color[idx] = tuple(cc[c] if (cmask >> c) & 1 else old[c] for c in range(4))
                if (mask & 2) and d_wmask:
                    tile.depth[idx] = cd
                if mask & 4:
                    tile.stencil[idx] = (tile.stencil[idx] & ~st_wmask) | (cs & st_wmask)


# --- resolve (§9.12) -----------------------------------------------------

def resolve_pixel(tile, lx, ly):
    if tile.samples == 1:
        r, g, b, a = tile.color[tile.index(lx, ly, 0)]
    else:
        acc = [0, 0, 0, 0]
        for k in range(tile.samples):
            c = tile.color[tile.index(lx, ly, k)]
            for i in range(4):
                acc[i] += c[i]
        r, g, b, a = [(v + 1) >> 1 for v in acc]   # the rounded mean of two samples (§9.12, D29)
    return (a << 24) | (r << 16) | (g << 8) | b
