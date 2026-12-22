"""Register file, state snapshot and texture descriptors (ES2 §3.3, 5, 6, 7)."""

from dataclasses import dataclass
from ..state import (
    BLEND,
    BLEND_COLOR,
    CLEAR_COLOR,
    CLEAR_DEPTH,
    CLEAR_STENCIL,
    COLOR_MASK,
    CULL,
    DEPTH,
    FMT_RGBA8888_ROWS,
    MIN_LINEAR,
    MIN_LML,
    MIN_LMN,
    MIN_NEAREST,
    MIN_NML,
    MIN_NMN,
    POLY_OFFSET_FACTOR,
    POLY_OFFSET_UNITS,
    SCISSOR_MAX,
    SCISSOR_MIN,
    STENCIL_FUNC,
    STENCIL_OP,
    WRAP_CLAMP,
    WRAP_MIRROR,
    WRAP_REPEAT,
    rgba_pack,
    rgba_unpack,
)

SHADER_PROG = 0x40  # address
# [9:0] instructions - 1, [16:10] uniform slots, [21] uses KILL, [22] gl_FragCoord, [23] gl_FrontFacing
SHADER_SIZE = 0x41
SHADER_UNI = 0x42  # address
VARYING_SIZE = 0x43  # components - 1 of each varying, 2 bits each; from bit 16 two EARLY fetches, see early()
WINDOW = 0x44  # x | y << 16: added to gl_FragCoord, for a target drawn in pieces
STENCIL_FUNC_BACK = 0x45
STENCIL_OP_BACK = 0x46
BLEND_ALPHA = 0x47  # as BLEND, for the alpha channel; [0] clear: alpha uses BLEND's
NUM_REGS = 0x48

RESET_VALUES = {
    SCISSOR_MIN: 0,
    SCISSOR_MAX: 0xFFFFFFFF,
    CULL: 0,
    DEPTH: 0x10,
    POLY_OFFSET_FACTOR: 0,
    POLY_OFFSET_UNITS: 0,
    STENCIL_FUNC: 0xFFFF0000,
    STENCIL_OP: 0,
    STENCIL_FUNC_BACK: 0xFFFF0000,
    BLEND: 0x22,
    BLEND_COLOR: 0,
    STENCIL_OP_BACK: 0,
    COLOR_MASK: 0xF,
    WINDOW: 0,
    BLEND_ALPHA: 0,
    CLEAR_COLOR: 0,
    CLEAR_DEPTH: 0xFFFFFF,
    CLEAR_STENCIL: 0,
}

# Format codes (SPEC §8.3)
FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444, FMT_L8, FMT_A8, FMT_LA88 = range(7)
FMT_BPP = {
    FMT_RGBA8888: 32,
    FMT_RGB565: 16,
    FMT_RGBA5551: 16,
    FMT_RGBA4444: 16,
    FMT_L8: 8,
    FMT_A8: 8,
    FMT_LA88: 16,
    FMT_RGBA8888_ROWS: 32,
}


@dataclass(frozen=True)
class TextureDescriptor:
    base: int
    width: int
    height: int
    levels: int = 1  # 1..13
    fmt: int = FMT_RGBA8888
    wrap_s: int = WRAP_REPEAT
    wrap_t: int = WRAP_REPEAT
    min_filter: int = MIN_NEAREST
    mag_filter: int = 0  # 0 nearest, 1 linear
    cube: bool = False
    lod_bias: int = 0  # S8.8

    def __post_init__(self):
        assert 1 <= self.width <= 4096 and 1 <= self.height <= 4096
        if self.npot:
            assert self.levels == 1 and not self.cube and self.wrap_s == self.wrap_t == WRAP_CLAMP, "ES2 §5"
        if self.cube:
            assert self.width == self.height

    @property
    def npot(self):
        return bool(self.width & self.width - 1 or self.height & self.height - 1)

    @staticmethod
    def from_words(w):
        a, e = w[1], w[4]
        bias = w[3] & 0xFFFF
        npot = e >> 31
        d = TextureDescriptor(
            base=w[0],
            width=(e & 0xFFF) + 1 if npot else 1 << (a & 15),
            height=(e >> 16 & 0xFFF) + 1 if npot else 1 << (a >> 4 & 15),
            levels=(a >> 8 & 15) + 1,
            fmt=a >> 12 & 15,
            wrap_s=a >> 16 & 3,
            wrap_t=a >> 18 & 3,
            min_filter=a >> 20 & 7,
            mag_filter=a >> 23 & 1,
            cube=bool(e >> 30 & 1),
            lod_bias=bias - (bias >> 15 << 16),
        )
        assert d.npot == bool(npot)
        return d

    def to_words(self):
        size = 0 if self.npot else self.width.bit_length() - 1 | self.height.bit_length() - 1 << 4
        a = (
            size
            | self.levels - 1 << 8
            | self.fmt << 12
            | self.wrap_s << 16
            | self.wrap_t << 18
            | self.min_filter << 20
            | self.mag_filter << 23
        )
        e = int(self.cube) << 30 | (1 << 31 | self.width - 1 | self.height - 1 << 16 if self.npot else 0)
        return [self.base, a, 0, self.lod_bias & 0xFFFF, e, 0, 0, 0]


@dataclass(frozen=True)
class FramebufferConfig:
    base: int = 0
    width: int = 0
    height: int = 0
    stride: int = 0
    depth_base: int = 0


class StateSnapshot:
    """Immutable copy of the register file plus bound textures and fb config,
    captured per primitive at binning time (SPEC §7.3)."""

    __slots__ = ("regs", "tex", "fb")

    def __init__(self, regs, tex, fb):
        self.regs = tuple(regs)
        self.tex = tuple(tex)
        self.fb = fb

    def r(self, idx):
        return self.regs[idx]

    # --- decoded views -------------------------------------------------
    @property
    def scissor(self):
        a, b = self.regs[SCISSOR_MIN], self.regs[SCISSOR_MAX]
        return (a & 0xFFFF, a >> 16, b & 0xFFFF, b >> 16)

    def depth(self):
        d = self.regs[DEPTH]
        return (d & 1, (d >> 1) & 7, (d >> 4) & 1)

    def stencil(self, front=True):
        f, o = (
            (self.regs[STENCIL_FUNC], self.regs[STENCIL_OP])
            if front
            else (self.regs[STENCIL_FUNC_BACK], self.regs[STENCIL_OP_BACK])
        )
        return (
            f & 1,
            (f >> 1) & 7,
            (f >> 8) & 0xFF,
            (f >> 16) & 0xFF,
            (f >> 24) & 0xFF,
            o & 7,
            (o >> 3) & 7,
            (o >> 6) & 7,
        )

    def blend(self):
        """enable, then factor of source, of target and equation for colour, then the same for alpha"""
        b, a = self.regs[BLEND], self.regs[BLEND_ALPHA]
        f = lambda w: (w >> 1 & 15, w >> 5 & 15, w >> 9 & 3)
        return b & 1, f(b), f(a if a & 1 else b)

    def shader(self):
        n = self.regs[SHADER_SIZE]
        return dict(
            prog=self.regs[SHADER_PROG],
            n=(n & 1023) + 1,
            uni=self.regs[SHADER_UNI],
            slots=n >> 10 & 127,
            kill=n >> 21 & 1,
            coord=n >> 22 & 1,
            face=n >> 23 & 1,
        )

    def early(self):
        """The texels before the program: (varying, unit, None for the varying's register or 0 or 1 for that one behind the
        inputs) (ES2 §3.4)"""
        e = [self.regs[VARYING_SIZE] >> 16 + 8 * k & 255 for k in range(2)]
        return [(b & 7, b >> 3 & 7, k if b >> 7 else None) for k, b in enumerate(e) if b >> 6 & 1]


def blend_word(src=1, dst=0, eq=0):
    """BLEND, or BLEND_ALPHA. Equation 3: MIN for src 0, MAX for src 1 (level 4)"""
    return 1 | src << 1 | dst << 5 | eq << 9
