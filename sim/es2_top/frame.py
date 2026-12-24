"""A frame that the driver wrote (PND_ES2_DUMP), COUNT times one after the other, for tb_es2_top.sv +frame: frame.py DUMP COUNT

ring.hex: the commands, a fence with the frame's number behind each and a last one. frame.bin: big-endian words of address and
bytes, then the data as 8-byte words, the highest byte first. The targets are left out: the first frame finds zeros there."""
import struct
import sys

LENGTH = [1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7]
d = open(sys.argv[1], "rb").read()
magic, n = struct.unpack_from("<2I", d)
assert magic == 0x3247464D
words = list(struct.unpack_from("<%dI" % n, d, 8))
targets, i = set(), 0
while i < n:
    if words[i] >> 24 in (7, 8):  # colour, depth
        targets.add(words[i + 1])
    if words[i] >> 24 == 9:  # no signatures: a frame like the one before would leave out all its tiles
        words[i + 1] &= ~2
    i += LENGTH[words[i] >> 24]
ring = []
for k in range(int(sys.argv[2])):
    ring += [*words, 5 << 24, 0x31001000, k + 1]
ring += [5 << 24, 0x31001000, 0x600D]
fence = len(ring)
with open("ring.hex", "w") as f:
    f.writelines("%08x\n" % x for x in ring)
with open("info.txt", "w") as f:
    f.write("%d %s\n" % (len(ring), sys.argv[2]))
with open("frame.bin", "wb") as f:
    o, seen = 8 + 4 * n, set()
    while o < len(d):
        a, size = struct.unpack_from("<2I", d, o)
        o += 8
        if a not in targets and (a, size) not in seen:
            pad = -size % 8
            x = d[o : o + size] + bytes(pad)
            f.write(struct.pack(">2I", a, len(x)) + struct.pack(">%dQ" % (len(x) // 8), *struct.unpack("<%dQ" % (len(x) // 8), x)))
        seen.add((a, size))
        o += size
