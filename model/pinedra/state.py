"""Register file, state snapshot and texture descriptors (SPEC §7.3, §8.1)."""

from dataclasses import dataclass

# Register indices (SPEC §7.3)
SCISSOR_MIN = 0x00
SCISSOR_MAX = 0x01
CULL = 0x02
DEPTH = 0x03
POLY_OFFSET_FACTOR = 0x04
POLY_OFFSET_UNITS = 0x05
STENCIL_FUNC = 0x06
STENCIL_OP = 0x07
ALPHA_TEST = 0x08
BLEND = 0x09
BLEND_COLOR = 0x0A
LOGIC_OP = 0x0B
COLOR_MASK = 0x0C
FOG = 0x0D
FOG_COLOR = 0x0E
MULTISAMPLE = 0x0F
TEXENV0 = 0x10
TEXENV0_COMBINE_RGB = 0x11
TEXENV0_COMBINE_A = 0x12
TEXENV0_COLOR = 0x13
TEXENV1 = 0x14
TEXENV1_COMBINE_RGB = 0x15
TEXENV1_COMBINE_A = 0x16
TEXENV1_COLOR = 0x17
CLEAR_COLOR = 0x18
CLEAR_DEPTH = 0x19
CLEAR_STENCIL = 0x1A
FB_CONFIG = 0x1B
BLEND_ALPHA = 0x1C          # alpha's own blend factors and equation (D58)
NUM_REGS = 0x20

RESET_VALUES = {
    SCISSOR_MIN: 0,
    SCISSOR_MAX: 0xFFFFFFFF,
    CULL: 0,
    DEPTH: 0x10,
    POLY_OFFSET_FACTOR: 0,
    POLY_OFFSET_UNITS: 0,
    STENCIL_FUNC: 0xFFFF0000,
    STENCIL_OP: 0,
    ALPHA_TEST: 0,
    BLEND: 0x22,
    BLEND_COLOR: 0,
    LOGIC_OP: 0x06,
    COLOR_MASK: 0xF,
    FOG: 0,
    FOG_COLOR: 0,
    MULTISAMPLE: 0,
    TEXENV0: 0, TEXENV0_COMBINE_RGB: 0, TEXENV0_COMBINE_A: 0, TEXENV0_COLOR: 0,
    TEXENV1: 0, TEXENV1_COMBINE_RGB: 0, TEXENV1_COMBINE_A: 0, TEXENV1_COLOR: 0,
    CLEAR_COLOR: 0,
    CLEAR_DEPTH: 0xFFFFFF,
    CLEAR_STENCIL: 0,
    FB_CONFIG: 1,
    BLEND_ALPHA: 0,
}

# Format codes (SPEC §8.3)
FMT_RGBA8888, FMT_RGB565, FMT_RGBA5551, FMT_RGBA4444, FMT_L8, FMT_A8, FMT_LA88, FMT_P8 = range(8)
FMT_RGBA8888_ROWS = 8       # a framebuffer as a texture: 0xAARRGGBB words stored in rows (§8.2, §8.3, D25)
FMT_BPP = {FMT_RGBA8888: 32, FMT_RGB565: 16, FMT_RGBA5551: 16, FMT_RGBA4444: 16,
           FMT_L8: 8, FMT_A8: 8, FMT_LA88: 16, FMT_P8: 8, FMT_RGBA8888_ROWS: 32}

# Base-format class codes (descriptor word 1 [26:24], SPEC §8.1)
CLASS_RGBA, CLASS_RGB, CLASS_L, CLASS_LA, CLASS_A = range(5)

WRAP_REPEAT, WRAP_CLAMP, WRAP_MIRROR = range(3)
MIN_NEAREST, MIN_LINEAR, MIN_NMN, MIN_LMN, MIN_NML, MIN_LML = range(6)


@dataclass(frozen=True)
class TextureDescriptor:
    base: int
    log2w: int
    log2h: int
    levels: int           # number of levels (1..12)
    fmt: int
    wrap_s: int
    wrap_t: int
    min_filter: int
    mag_filter: int       # 0 nearest, 1 linear
    palette: int
    lod_bias: int         # S8.8 as signed int
    base_class: int
    three_point: bool = False

    @staticmethod
    def from_words(w):
        assert len(w) == 8
        w1 = w[1]
        bias = w[3] & 0xFFFF
        if bias & 0x8000:
            bias -= 0x10000
        return TextureDescriptor(
            base=w[0],
            log2w=w1 & 0xF,
            log2h=(w1 >> 4) & 0xF,
            levels=((w1 >> 8) & 0xF) + 1,
            fmt=(w1 >> 12) & 0xF,
            wrap_s=(w1 >> 16) & 3,
            wrap_t=(w1 >> 18) & 3,
            min_filter=(w1 >> 20) & 7,
            mag_filter=(w1 >> 23) & 1,
            base_class=(w1 >> 24) & 7,
            three_point=bool(w1 & (1 << 27)),
            palette=w[2],
            lod_bias=bias,
        )

    def to_words(self):
        w1 = (self.log2w | (self.log2h << 4) | ((self.levels - 1) << 8) | (self.fmt << 12)
              | (self.wrap_s << 16) | (self.wrap_t << 18) | (self.min_filter << 20)
              | (self.mag_filter << 23) | (self.base_class << 24) | (self.three_point << 27))
        return [self.base, w1, self.palette, self.lod_bias & 0xFFFF, 0, 0, 0, 0]

    @property
    def width(self):
        return 1 << self.log2w

    @property
    def height(self):
        return 1 << self.log2h


@dataclass(frozen=True)
class FramebufferConfig:
    base: int = 0
    width: int = 0
    height: int = 0
    stride: int = 0


def rgba_unpack(word):
    return (word & 0xFF, (word >> 8) & 0xFF, (word >> 16) & 0xFF, (word >> 24) & 0xFF)


def rgba_pack(r, g, b, a):
    return (r & 0xFF) | ((g & 0xFF) << 8) | ((b & 0xFF) << 16) | ((a & 0xFF) << 24)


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

    @property
    def multisample(self):
        return self.regs[FB_CONFIG] & 1

    def depth(self):
        d = self.regs[DEPTH]
        return (d & 1, (d >> 1) & 7, (d >> 4) & 1)

    def stencil(self):
        f, o = self.regs[STENCIL_FUNC], self.regs[STENCIL_OP]
        return (f & 1, (f >> 1) & 7, (f >> 8) & 0xFF, (f >> 16) & 0xFF, (f >> 24) & 0xFF,
                o & 7, (o >> 3) & 7, (o >> 6) & 7)

    def alpha_test(self):
        a = self.regs[ALPHA_TEST]
        return (a & 1, (a >> 1) & 7, (a >> 8) & 0xFF)

    def blend(self):
        b = self.regs[BLEND]
        return (b & 1, (b >> 1) & 0xF, (b >> 5) & 0xF, (b >> 9) & 3)

    def blend_alpha(self):
        """The alpha channel's source factor, destination factor and equation: BLEND_ALPHA's when its
        bit 0 is set, else BLEND's (§9.10.5)."""
        a = self.regs[BLEND_ALPHA]
        b = a if a & 1 else self.regs[BLEND]
        return ((b >> 1) & 0xF, (b >> 5) & 0xF, (b >> 9) & 3)

    def logic_op(self):
        l = self.regs[LOGIC_OP]
        return (l & 1, (l >> 1) & 0xF)

    def texenv(self, stage):
        base = TEXENV0 + 4 * stage
        return (self.regs[base], self.regs[base + 1], self.regs[base + 2], self.regs[base + 3])
