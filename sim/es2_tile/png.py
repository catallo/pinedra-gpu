"""got.hex, the framebuffer a bench wrote, as a picture: png.py FILE"""

import struct
import sys
import zlib

w, h, stride = [int(x) for x in open("info.txt").read().split()[2:5]]
words = [int(x, 16) for x in open("got.hex")]


def pixel(x, y):
    p = words[y * stride // 8 + x // 2] >> 32 * (x & 1)
    return bytes([p >> 16 & 255, p >> 8 & 255, p & 255])


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


rows = b"".join(b"\0" + b"".join(pixel(x, y) for x in range(w)) for y in range(h))
with open(sys.argv[1], "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", w, h, 8, 2, 0, 0, 0)))
    f.write(chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
