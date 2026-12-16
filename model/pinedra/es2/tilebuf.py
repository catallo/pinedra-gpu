"""Tile buffer and what happens to a pixel after its shader (SPEC §9.10, 9.11; ES2 §6)."""

from .state import rgba_unpack, COLOR_MASK, BLEND_COLOR, CLEAR_COLOR, CLEAR_DEPTH, CLEAR_STENCIL
from ..texenv import compare
from ..tilebuf import TILE, _alpha_factor, blend_factor, stencil_op


def div255_round(t):
    """round(t / 255), half away from zero"""
    return (t + 127) // 255 if t >= 0 else -((-t + 127) // 255)


class Tile:
    """One 32x32 tile: colour, depth and stencil of each pixel."""

    def __init__(self):
        n = TILE * TILE
        self.color = [(0, 0, 0, 0)] * n
        self.depth = [0xFFFFFF] * n
        self.stencil = [0] * n


# --- blending (§9.10.5) --------------------------------------------------


def blend(state, src, dst):
    _, rgb, alpha = state.blend()
    const = rgba_unpack(state.r(BLEND_COLOR))
    fs, fd = (blend_factor(code, src, dst, const, False) for code in rgb[:2])
    out = [_equation(rgb[2], src[c] * fs[c], dst[c] * fd[c]) for c in range(3)]
    fs, fd = (255 if code == 10 else _alpha_factor(code, src, dst, const) for code in alpha[:2])
    out += [_equation(alpha[2], src[3] * fs, dst[3] * fd)]
    for c, (f, _, eq) in enumerate([rgb] * 3 + [alpha]):
        if eq == MIN_MAX:  # the factors are not used; the source factor's low bit chooses
            out[c] = max(src[c], dst[c]) if f & 1 else min(src[c], dst[c])
    return tuple(out)


MIN_MAX = 3  # equation code 3 (SPEC_ES2 §6, level 4)


def _equation(eq, s, d):
    v = div255_round(s + d if eq == 0 else s - d if eq == 1 else d - s)
    return 0 if v < 0 else 255 if v > 255 else v


# --- the per-pixel write path (SPEC §9.10) ---------------------------------


def write_pixel(tile, state, idx, color, depth, front):
    """Stencil, depth, blend and mask for one covered pixel that its shader kept."""
    st_en, st_func, st_ref, st_cmask, st_wmask, op_sfail, op_dpfail, op_dppass = state.stencil(front)
    d_en, d_func, d_wmask = state.depth()
    cmask = state.r(COLOR_MASK)
    s_old = tile.stencil[idx]

    def st(op):
        if st_en:
            tile.stencil[idx] = (s_old & ~st_wmask) | (stencil_op(op, s_old, st_ref) & st_wmask)

    if st_en and not compare(st_func, s_old & st_cmask, st_ref & st_cmask):
        return st(op_sfail)  # stored value first; the driver swaps GL's order
    if d_en:
        if not compare(d_func, depth, tile.depth[idx]):
            return st(op_dpfail)
        if d_wmask:
            tile.depth[idx] = depth
    st(op_dppass)
    dst = tile.color[idx]
    res = blend(state, color, dst) if state.blend()[0] else color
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
            idx = (y - ty * TILE) * TILE + x - tx * TILE
            if mask & 1:
                old = tile.color[idx]
                tile.color[idx] = tuple(cc[c] if (cmask >> c) & 1 else old[c] for c in range(4))
            if (mask & 2) and d_wmask:
                tile.depth[idx] = cd
            if mask & 4:
                tile.stencil[idx] = (tile.stencil[idx] & ~st_wmask) | (cs & st_wmask)
