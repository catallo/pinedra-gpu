"""Texture environment (SPEC §9.9)."""

from pinedra.texenv import texenv_fixed, texenv_combine, mul8, lerp8
from pinedra.state import CLASS_RGBA, CLASS_RGB, CLASS_L, CLASS_LA, CLASS_A

CP = (200, 100, 50, 128)
CT = (64, 128, 255, 192)
CC = (10, 20, 30, 40)


def test_replace():
    assert texenv_fixed(0, CLASS_RGBA, CP, CT, CC) == (64, 128, 255, 192)
    assert texenv_fixed(0, CLASS_RGB, CP, CT, CC) == (64, 128, 255, 128)
    assert texenv_fixed(0, CLASS_A, CP, CT, CC) == (200, 100, 50, 192)
    assert texenv_fixed(0, CLASS_L, CP, CT, CC) == (64, 128, 255, 128)
    assert texenv_fixed(0, CLASS_LA, CP, CT, CC) == (64, 128, 255, 192)


def test_modulate_decal_blend_add():
    m = tuple(mul8(p, t) for p, t in zip(CP, CT))
    assert texenv_fixed(1, CLASS_RGBA, CP, CT, CC) == m
    assert texenv_fixed(1, CLASS_RGB, CP, CT, CC) == m[:3] + (128,)
    assert texenv_fixed(1, CLASS_A, CP, CT, CC) == (200, 100, 50, mul8(128, 192))
    d = tuple(lerp8(p, t, 192) for p, t in zip(CP[:3], CT[:3])) + (128,)
    assert texenv_fixed(2, CLASS_RGBA, CP, CT, CC) == d
    assert texenv_fixed(2, CLASS_RGB, CP, CT, CC) == (64, 128, 255, 128)
    assert texenv_fixed(2, CLASS_L, CP, CT, CC) == CP
    b = tuple(lerp8(p, c, t) for p, c, t in zip(CP[:3], CC[:3], CT[:3])) + (mul8(128, 192),)
    assert texenv_fixed(3, CLASS_RGBA, CP, CT, CC) == b
    assert texenv_fixed(4, CLASS_RGBA, CP, CT, CC) == (255, 228, 255, mul8(128, 192))
    assert texenv_fixed(4, CLASS_RGB, CP, CT, CC) == (255, 228, 255, 128)


def _reg(func, scale=0, s=(0, 1, 2), o=(0, 0, 0)):
    return func | (scale << 4) | (s[0] << 8) | (s[1] << 10) | (s[2] << 12) | (o[0] << 16) | (o[1] << 18) | (o[2] << 20)


def test_combine_functions():
    cf = (30, 60, 90, 120)
    # MODULATE texture * previous, alpha REPLACE texture
    out = texenv_combine(_reg(1, s=(0, 3, 2)), _reg(0, s=(0, 0, 0)), CT, CC, cf, CP)
    assert out == tuple(mul8(t, p) for t, p in zip(CT[:3], CP[:3])) + (192,)
    # ADD with scale 2 saturates
    out = texenv_combine(_reg(2, scale=1, s=(0, 3, 2)), _reg(0), CT, CC, cf, CP)
    assert out[:3] == (min(255, (64 + 200) * 2), 255, 255)
    # ADD_SIGNED: a0 + a1 - 128
    out = texenv_combine(_reg(3, s=(0, 3, 2)), _reg(0), CT, CC, cf, CP)
    assert out[:3] == (64 + 200 - 128, 100, 255 + 50 - 128)
    # INTERPOLATE: a0*a2 + a1*(1-a2) with a2 = constant alpha (op SRC_ALPHA)
    out = texenv_combine(_reg(4, s=(0, 3, 1), o=(0, 0, 2)), _reg(0), CT, CC, cf, CP)
    assert out[:3] == tuple(lerp8(p, t, 40) for p, t in zip(CP[:3], CT[:3]))
    # SUBTRACT clamps at 0
    out = texenv_combine(_reg(5, s=(0, 3, 2)), _reg(0), CT, CC, cf, CP)
    assert out[:3] == (0, 28, 205)
    # ONE_MINUS_SRC_COLOR operand
    out = texenv_combine(_reg(0, o=(1, 0, 0)), _reg(0, o=(3, 2, 2)), CT, CC, cf, CP)
    assert out == (255 - 64, 255 - 128, 0, 255 - 192)


def test_dot3():
    # normal (0.5,0.5,1) encoded as (128,128,255) dot light (0,0,1) encoded (128,128,255): 4*(127*127)/255 = 253
    n = (128, 128, 255, 77)
    out = texenv_combine(_reg(6, s=(0, 1, 2)), _reg(0, s=(2, 2, 2)), n, n, (0, 0, 0, 99), CP)
    assert out[:3] == (253, 253, 253) and out[3] == 99
    out = texenv_combine(_reg(7, s=(0, 1, 2)), _reg(0, s=(2, 2, 2)), n, n, (0, 0, 0, 99), CP)
    assert out == (253, 253, 253, 253)
    # anti-parallel -> negative -> clamps to 0
    out = texenv_combine(_reg(6, s=(0, 1, 2)), _reg(0), (128, 128, 255, 0), (128, 128, 0, 0), CP, CP)
    assert out[:3] == (0, 0, 0)
