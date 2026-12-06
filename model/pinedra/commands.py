"""Command stream encoder (SPEC §7).  The decoder lives in gpu.py."""

OP_NOP, OP_SET_REG, OP_DRAW, OP_CLEAR, OP_FRAME_END, OP_FENCE, OP_BIND_TEXTURE, OP_SET_FB = range(8)

PACKET_WORDS = {OP_NOP: 1, OP_SET_REG: 2, OP_DRAW: 4, OP_CLEAR: 1, OP_FRAME_END: 1,
                OP_FENCE: 3, OP_BIND_TEXTURE: 9, OP_SET_FB: 4}

DRAW_TEX0 = 1
DRAW_TEX1 = 2
DRAW_FLAT = 4


def header(op, a=0, b=0):
    assert 0 <= a < 256 and 0 <= b < 65536
    return (op << 24) | (a << 16) | b


class CommandWriter:
    """Accumulates packets as a list of 32-bit words."""

    def __init__(self):
        self.words = []

    def nop(self):
        self.words.append(header(OP_NOP))

    def set_reg(self, idx, value):
        self.words += [header(OP_SET_REG, 0, idx), value & 0xFFFFFFFF]

    def draw(self, vertex_base, count, fmt=0, flags=0, index_base=0):
        assert fmt in (0, 1)
        self.words += [header(OP_DRAW, fmt, flags), vertex_base, count, index_base]

    def clear(self, color=True, depth=True, stencil=True):
        mask = (1 if color else 0) | (2 if depth else 0) | (4 if stencil else 0)
        self.words.append(header(OP_CLEAR, mask))

    def frame_end(self, discard=False, offscreen=False):
        """discard: the frame's tiles start with color 0, not the framebuffer's (SPEC §4.3);
        offscreen: the frame is not shown (a render target, or a frame that goes on after it)."""
        self.words.append(header(OP_FRAME_END, (1 if discard else 0) | (2 if offscreen else 0)))

    def fence(self, addr, value):
        self.words += [header(OP_FENCE), addr, value & 0xFFFFFFFF]

    def bind_texture(self, stage, desc):
        self.words += [header(OP_BIND_TEXTURE, stage)] + list(desc.to_words())

    def set_fb(self, base, width, height, stride):
        assert base % 64 == 0 and stride % 64 == 0
        self.words += [header(OP_SET_FB), base, (width & 0xFFFF) | (height << 16), stride]
