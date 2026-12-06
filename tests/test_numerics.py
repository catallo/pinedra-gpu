"""Numeric kernels: binary32, quantization, reciprocal, UNORM8 arithmetic (SPEC §2, §9.3.7, §9.7.1)."""

import math
import random

from pinedra import f32 as F
from pinedra.fixed import quantize, sat_s, floor_div_pow2
from pinedra.recip import RECIP_TABLE, recip, exact_recip, max_error_bits
from pinedra.texenv import mul8, lerp8, div255_round
from pinedra.tilebuf import blend
from pinedra.state import StateSnapshot, RESET_VALUES, NUM_REGS, BLEND, BLEND_COLOR, rgba_pack


def test_f32_rounding_and_ftz():
    assert F.f32(1.0 + 2.0 ** -24) == 1.0                   # below half ulp -> down
    assert F.f32(1.0 + 2.0 ** -23) == 1.0 + 2.0 ** -23      # one ulp representable
    assert F.f32(1.0 + 3 * 2.0 ** -24) == 1.0 + 2 * 2.0 ** -23   # tie to even
    assert F.f32(2.0 ** -127) == 0.0                         # subnormal flushed
    assert F.f32(2.0 ** -126) == 2.0 ** -126                 # smallest normal kept
    assert F.f32(1e40) == math.inf
    assert F.f32(float("nan")) == 0.0


def test_f32_ops_single_rounding():
    a, b = F.f32(1.0 / 3.0), F.f32(7.0 / 11.0)
    assert F.mul(a, b) == F.f32(a * b)
    assert F.div(1.0, 3.0) == F.f32(1.0 / 3.0)
    assert F.exponent(0.75) == 0 and F.exponent(1.0) == 1 and F.exponent(0.5) == 0
    assert F.scale2(0.75, -F.exponent(0.75)) == 0.75
    assert 0.5 <= F.scale2(123456.0, -F.exponent(123456.0)) < 1.0


def test_quantize_rne_and_saturation():
    assert quantize(0.5, 0) == 0 and quantize(1.5, 0) == 2 and quantize(2.5, 0) == 2
    assert quantize(-0.5, 0) == 0 and quantize(-1.5, 0) == -2
    assert quantize(1.0, 12) == 4096
    assert quantize(1e30, 12) == (1 << 47) - 1
    assert quantize(-1e30, 12) == -(1 << 47)
    assert quantize(math.inf, 8) == (1 << 47) - 1
    assert sat_s(5, 3) == 3 and sat_s(-5, 3) == -4
    assert floor_div_pow2(-5, -1) == -3 and floor_div_pow2(5, 2) == 20


def test_recip_table_endpoints():
    assert RECIP_TABLE[0] == 65408
    assert RECIP_TABLE[255] == 32800
    assert all(32768 < t <= 65536 for t in RECIP_TABLE)


def test_recip_precision_25_bits():
    # structured samples
    assert max_error_bits() <= 1
    # random samples: error must stay within 1 unit of 2^-26 (>= 25 correct bits; SPEC D17)
    rnd = random.Random(1)
    worst = 0
    for _ in range(20000):
        m = rnd.randrange(1 << 26, 1 << 27)
        err = abs(recip(m) - exact_recip(m))
        worst = max(worst, err)
    assert worst <= 1, worst
    assert abs(recip(1 << 26) - (1 << 26)) <= 1


def test_mul8_is_exact_rounding():
    for a in range(256):
        for b in range(256):
            assert mul8(a, b) == round(a * b / 255)


def test_lerp8_endpoints_and_monotonic():
    for x in (0, 17, 128, 255):
        for z in (0, 90, 200, 255):
            assert lerp8(x, z, 0) == x
            assert lerp8(x, z, 255) == z
            prev = lerp8(x, z, 0)
            for y in range(1, 256):
                v = lerp8(x, z, y)
                if z >= x:
                    assert v >= prev
                else:
                    assert v <= prev
                prev = v


def test_div255_round_matches_python_round():
    for t in range(-70000, 70000, 7):
        if (2 * abs(t)) % 255 != 0:        # no tie
            assert div255_round(t) == round(t / 255)


def _state(over):
    regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
    for k, v in over.items():
        regs[k] = v
    return StateSnapshot(regs, (None, None), None)


def test_blend_exactness():
    # SRC_ALPHA, ONE_MINUS_SRC_ALPHA: result = round((s*a + d*(255-a))/255)
    st = _state({BLEND: 1 | (6 << 1) | (7 << 5)})
    rnd = random.Random(2)
    for _ in range(2000):
        s = tuple(rnd.randrange(256) for _ in range(4))
        d = tuple(rnd.randrange(256) for _ in range(4))
        out = blend(st, s, d)
        for c in range(4):
            assert out[c] == round((s[c] * s[3] + d[c] * (255 - s[3])) / 255)
    # ONE, ONE saturates
    st = _state({BLEND: 1 | (1 << 1) | (1 << 5)})
    assert blend(st, (200, 200, 200, 200), (100, 0, 0, 0)) == (255, 200, 200, 200)
    # REVERSE_SUBTRACT clamps at zero
    st = _state({BLEND: 1 | (1 << 1) | (1 << 5) | (2 << 9)})
    assert blend(st, (200, 10, 0, 0), (100, 20, 0, 0)) == (0, 10, 0, 0)
    # constant color factor
    st = _state({BLEND: 1 | (11 << 1) | (0 << 5), BLEND_COLOR: rgba_pack(255, 0, 128, 64)})
    assert blend(st, (100, 100, 100, 100), (0, 0, 0, 0)) == (100, 0, 50, 25)
