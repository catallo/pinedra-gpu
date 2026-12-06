#!/usr/bin/env python3
"""Runs on the MiSTer: the core's input ring (doc/CORE.md §6, rtl/core/input_bridge.sv).

    input_ring.py count               the number of events written so far
    input_ring.py show FROM [TO]      events FROM .. TO-1 (default: up to the count), decoded

Exits 1 when an entry's sequence number does not match its index (not written, or lost)."""
import mmap
import os
import struct
import sys

CTRL = 0x31000000
KEYS = {0x1C: "A", 0x32: "B", 0x21: "C", 0x23: "D", 0x24: "E", 0x76: "Esc", 0x5A: "Enter", 0x29: "Space",
        0x66: "Backspace", 0x0D: "Tab", 0x12: "LShift", 0x14: "LCtrl", 0x11: "LAlt", 0x0E: "`"}
KEYS_E0 = {0x75: "Up", 0x72: "Down", 0x6B: "Left", 0x74: "Right", 0x14: "RCtrl", 0x11: "RAlt"}


def decode(t, p):
    if t == 1:
        code, ext, pressed = p & 0xFF, (p >> 8) & 1, (p >> 9) & 1
        name = (KEYS_E0 if ext else KEYS).get(code, "%s%02x" % ("e0 " if ext else "", code))
        return "key %s %s" % (name, "down" if pressed else "up")
    if t == 2:
        s = p & 0xFF
        dx = ((p >> 8) & 0xFF) - (256 if s & 0x10 else 0)
        dy = ((p >> 16) & 0xFF) - (256 if s & 0x20 else 0)
        w = (p >> 24) & 0xFF
        w -= 256 if w & 0x80 else 0
        return "mouse dx %d dy %d buttons %d%d%d wheel %d" % (dx, dy, s & 1, (s >> 1) & 1, (s >> 2) & 1, w)
    if t == 3:
        return "joystick buttons %08x" % p
    if t == 4:
        b = [(p >> s) & 0xFF for s in (0, 8, 16, 24)]
        b = [v - 256 if v & 0x80 else v for v in b]
        return "sticks left %d,%d right %d,%d" % tuple(b)
    return "type %d payload %08x" % (t, p)


def main():
    fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=CTRL + 0x2000)
    count = struct.unpack_from("<I", m, 0)[0]
    if sys.argv[1] == "count":
        print(count)
        return 0
    lo = int(sys.argv[2])
    hi = int(sys.argv[3]) if len(sys.argv) > 3 else count
    bad = 0
    for i in range(max(lo, hi - 256), hi):
        p, h = struct.unpack_from("<II", m, 0x800 + 8 * (i & 255))
        ok = (h >> 16) == (i & 0xFFFF)
        bad += not ok
        print("%6d %s%s" % (i, decode((h >> 12) & 15, p), "" if ok else "  (sequence %d)" % (h >> 16)))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
