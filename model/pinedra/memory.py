"""Flat byte-addressable memory model (SPEC §4.2)."""

import struct


class Memory:
    def __init__(self, size):
        self.size = size
        self.data = bytearray(size)

    def read32(self, addr):
        assert addr % 4 == 0 and 0 <= addr < self.size - 3, hex(addr)
        return struct.unpack_from("<I", self.data, addr)[0]

    def write32(self, addr, value):
        assert addr % 4 == 0 and 0 <= addr < self.size - 3, hex(addr)
        struct.pack_into("<I", self.data, addr, value & 0xFFFFFFFF)

    def read16(self, addr):
        return struct.unpack_from("<H", self.data, addr)[0]

    def read8(self, addr):
        return self.data[addr]

    def write(self, addr, blob):
        assert 0 <= addr and addr + len(blob) <= self.size
        self.data[addr:addr + len(blob)] = blob

    def read(self, addr, n):
        return bytes(self.data[addr:addr + n])
