"""Command stream encoder (SPEC §7).  The decoder lives in gpu.py."""

from ..commands import header

(OP_NOP, OP_SET_REG, OP_DRAW, OP_CLEAR, OP_FRAME_END, OP_FENCE, OP_BIND_TEXTURE, OP_SET_FB, OP_SET_DEPTH,
 OP_SET_CLEAR_MAP, OP_VERTS) = range(11)

PACKET_WORDS = {
    OP_NOP: 1,
    OP_SET_REG: 2,
    OP_DRAW: 4,
    OP_CLEAR: 1,
    OP_FRAME_END: 1,
    OP_FENCE: 3,
    OP_BIND_TEXTURE: 9,
    OP_SET_FB: 4,
    OP_SET_DEPTH: 2,
    OP_SET_CLEAR_MAP: 3,
    OP_VERTS: 7,
}
FORGET = 1  # SET_CLEAR_MAP word 1 bit 0: the map's bits are not valid (for one frame)
SIGS = 2  # SET_CLEAR_MAP word 1 bit 1 (level 6): the map has the tiles' signatures after its bits
SIG_WORDS = 1024  # the signatures: 2,048 x 32 bits, after the 256 bytes of bits


def crc32c(data, crc=0xFFFFFFFF):
    """CRC-32C (reflected, 0x82F63B78) of bytes, without the final inversion"""
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = crc >> 1 ^ (0x82F63B78 if crc & 1 else 0)
    return crc


def tile_signature(rows):
    """A tile's signature (ES2 §7): CRC-32C of its colour as stored, row by row, in 64-bit words (a row of odd width
    ends with a pixel 0), bit 0 set (0 is "none")"""
    data = bytearray()
    for row in rows:
        for v in list(row) + [0] * (len(row) & 1):
            data += (v & 0xFFFFFFFF).to_bytes(4, "little")
    return crc32c(data) | 1

VARYINGS = 0x10  # DRAW field A: this plus the number of varyings. 0 and 1 are the GL core's vertex formats
DISCARD, OFFSCREEN, KEEP_DEPTH, LOAD_DEPTH = 1, 2, 4, 8  # FRAME_END field A


class CommandWriter:
    """Accumulates packets as a list of 32-bit words."""

    def __init__(self):
        self.words = []

    def nop(self):
        self.words.append(header(OP_NOP))

    def set_reg(self, idx, value):
        self.words += [header(OP_SET_REG, 0, idx), value & 0xFFFFFFFF]

    def draw(self, vertex_base, count, varyings=0, index_base=0):
        assert 0 <= varyings <= 8
        self.words += [header(OP_DRAW, VARYINGS + varyings), vertex_base, count, index_base]

    def verts(self, prog, size, uniforms, source, target, count, inputs, varyings):
        """Vertices through a program (level 11, ES2 §4.1). size: as SHADER_SIZE. inputs: the components of each input
        register. varyings: how many the program writes; VARYING_SIZE has their components"""
        assert 1 <= len(inputs) <= 8 and 0 <= varyings <= 8 and not (prog | uniforms) & 15 and not (source | target) & 7
        a = sum(n - 1 << 2 * k for k, n in enumerate(inputs))
        w0 = OP_VERTS << 24 | a << 8 | len(inputs) - 1 << 4 | varyings
        self.words += [w0, prog, size, uniforms, source, target, count]

    def clear(self, color=True, depth=True, stencil=True):
        mask = (1 if color else 0) | (2 if depth else 0) | (4 if stencil else 0)
        self.words.append(header(OP_CLEAR, mask))

    def frame_end(self, flags=0):
        """DISCARD: tiles start with colour 0, not the target's. OFFSCREEN: not shown.

        KEEP_DEPTH: store depth and stencil. LOAD_DEPTH: start with the stored ones (ES2 §7)."""
        self.words.append(header(OP_FRAME_END, flags))

    def fence(self, addr, value):
        self.words += [header(OP_FENCE), addr, value & 0xFFFFFFFF]

    def bind_texture(self, stage, desc):
        self.words += [header(OP_BIND_TEXTURE, stage)] + list(desc.to_words())

    def set_fb(self, base, width, height, stride, depth_base=0):
        assert base % 64 == 0 and stride % 64 == 0 and depth_base % 64 == 0
        self.words += [header(OP_SET_FB), base, (width & 0xFFFF) | (height << 16), stride]
        if depth_base:
            self.words += [header(OP_SET_DEPTH), depth_base]

    def set_clear_map(self, addr, color, forget=False, sigs=False):
        """The clear map of the target that SET_FB named last (ES2 §7): 256 bytes at `addr`, for tiles in `color`
        (0xAARRGGBB as stored); with `sigs` (level 6) 8 KB of signatures follow"""
        assert addr % 8 == 0
        word = addr | (FORGET if forget else 0) | (SIGS if sigs else 0)
        self.words += [header(OP_SET_CLEAR_MAP), word, color & 0xFFFFFFFF]
