"""Texture environment, fog, alpha test and the shared compare function (SPEC §9.9)."""

from .state import CLASS_RGBA, CLASS_RGB, CLASS_L, CLASS_LA, CLASS_A


def mul8(a, b):
    """RNE(a*b/255); ties cannot occur (SPEC §2)."""
    t = a * b + 128
    return (t + (t >> 8)) >> 8


def div255_round(t):
    """round(t / 255) for a signed integer t; no ties can occur for products of
    UNORM8 values, but we define round-half-away-from-zero for completeness."""
    if t >= 0:
        return (t + 127) // 255
    return -((-t + 127) // 255)


def lerp8(x, z, y):
    """x*(1-y) + z*y with exact endpoints: x + round((z - x) * y / 255)."""
    return x + div255_round((z - x) * y)


def sat8(x):
    return 0 if x < 0 else 255 if x > 255 else x


def compare(func, a, b):
    """Shared compare codes (SPEC §9.10.4)."""
    return (False, a < b, a == b, a <= b, a > b, a != b, a >= b, True)[func]


# --- fixed-function modes (§9.9.1) ---------------------------------------

def texenv_fixed(mode, cls, cp, ct, cc):
    """cp: previous RGBA, ct: texel RGBA, cc: constant RGBA. Returns RGBA."""
    has_color = cls in (CLASS_RGBA, CLASS_RGB, CLASS_L, CLASS_LA)
    has_alpha = cls in (CLASS_RGBA, CLASS_LA, CLASS_A)
    decal_defined = cls in (CLASS_RGBA, CLASS_RGB)
    pr, pg, pb, pa = cp
    tr, tg, tb, ta = ct
    rgb_p = (pr, pg, pb)
    rgb_t = (tr, tg, tb)
    if mode == 0:    # REPLACE
        rgb = rgb_t if has_color else rgb_p
        a = ta if has_alpha else pa
    elif mode == 1:  # MODULATE
        rgb = tuple(mul8(p, t) for p, t in zip(rgb_p, rgb_t)) if has_color else rgb_p
        a = mul8(pa, ta) if has_alpha else pa
    elif mode == 2:  # DECAL
        if not decal_defined:
            rgb, a = rgb_p, pa
        elif cls == CLASS_RGBA:
            rgb = tuple(lerp8(p, t, ta) for p, t in zip(rgb_p, rgb_t))
            a = pa
        else:
            rgb, a = rgb_t, pa
    elif mode == 3:  # BLEND
        rgb = tuple(lerp8(p, c, t) for p, c, t in zip(rgb_p, cc[:3], rgb_t)) if has_color else rgb_p
        a = mul8(pa, ta) if has_alpha else pa
    elif mode == 4:  # ADD
        rgb = tuple(sat8(p + t) for p, t in zip(rgb_p, rgb_t)) if has_color else rgb_p
        a = mul8(pa, ta) if has_alpha else pa
    else:
        raise ValueError("texenv mode")
    return (rgb[0], rgb[1], rgb[2], a)


# --- COMBINE (§9.9.2) ----------------------------------------------------

def _source(code, ct, cc, cf, cp):
    return (ct, cc, cf, cp)[code]


def _operand_rgb(op, src):
    r, g, b, a = src
    if op == 0:
        return (r, g, b)
    if op == 1:
        return (255 - r, 255 - g, 255 - b)
    if op == 2:
        return (a, a, a)
    return (255 - a, 255 - a, 255 - a)


def _operand_a(op, src):
    a = src[3]
    return a if op in (0, 2) else 255 - a


def _combine_scalar(func, a0, a1, a2):
    if func == 0:
        return a0
    if func == 1:
        return mul8(a0, a1)
    if func == 2:
        return a0 + a1
    if func == 3:
        return a0 + a1 - 128
    if func == 4:
        return lerp8(a1, a0, a2)
    if func == 5:
        return a0 - a1
    raise ValueError("combine function")


def _scale_sat(x, scale):
    return sat8(x << scale)


def texenv_combine(reg_rgb, reg_a, ct, cc, cf, cp):
    def decode(reg):
        return (reg & 7, (reg >> 4) & 3, (reg >> 8) & 3, (reg >> 10) & 3, (reg >> 12) & 3,
                (reg >> 16) & 3, (reg >> 18) & 3, (reg >> 20) & 3)

    func, scale, s0, s1, s2, o0, o1, o2 = decode(reg_rgb)
    args = [_operand_rgb(o, _source(s, ct, cc, cf, cp)) for s, o in ((s0, o0), (s1, o1), (s2, o2))]
    if func in (6, 7):
        d = sum((args[0][c] - 128) * (args[1][c] - 128) for c in range(3))
        dot = sat8(div255_round(4 * d) << scale)
        rgb = (dot, dot, dot)
    else:
        rgb = tuple(_scale_sat(_combine_scalar(func, args[0][c], args[1][c], args[2][c]), scale)
                    for c in range(3))
    if func == 7:
        return (rgb[0], rgb[1], rgb[2], rgb[0])
    funca, scalea, s0, s1, s2, o0, o1, o2 = decode(reg_a)
    aargs = [_operand_a(o, _source(s, ct, cc, cf, cp)) for s, o in ((s0, o0), (s1, o1), (s2, o2))]
    if funca in (6, 7):
        funca = 0
    a = _scale_sat(_combine_scalar(funca, aargs[0], aargs[1], aargs[2]), scalea)
    return (rgb[0], rgb[1], rgb[2], a)


def texenv_stage(state, stage, desc, cp, ct, cf):
    env, comb_rgb, comb_a, const = state.texenv(stage)
    mode = env & 7
    cc = (const & 0xFF, (const >> 8) & 0xFF, (const >> 16) & 0xFF, (const >> 24) & 0xFF)
    if mode == 5:
        return texenv_combine(comb_rgb, comb_a, ct, cc, cf, cp)
    return texenv_fixed(mode, desc.base_class, cp, ct, cc)


def apply_fog(state, color, f):
    from .state import FOG, FOG_COLOR
    if not (state.r(FOG) & 1):
        return color
    fc = state.r(FOG_COLOR)
    fog = (fc & 0xFF, (fc >> 8) & 0xFF, (fc >> 16) & 0xFF)
    return (lerp8(fog[0], color[0], f), lerp8(fog[1], color[1], f), lerp8(fog[2], color[2], f), color[3])


def alpha_test(state, alpha):
    en, func, ref = state.alpha_test()
    if not en:
        return True
    return compare(func, alpha, ref)
