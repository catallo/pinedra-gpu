#!/usr/bin/env python3
"""Pack a game frame's whole-core test (sim/core_ring/gen_trace_ring.py) for the MiSTer.

    pack_ring_frame.py DIR [OUTDIR] [--frames N]

DIR holds the files tb_core_ring reads (mem.txt, ring.txt, info.txt, expect.txt).
OUTDIR (default DIR) receives what tools/core/run_ring.py loads onto the device:

    device.blob.gz   memory image for mister_mem.py load (u32 addr, u32 len, bytes)*
    expect.raw.gz    the model's framebuffer (base, width, height, stride in device.json)
    device.json      ring length, fence address and values, framebuffer geometry

The testbench's memory reads 0 where the image has no word; the device's memory
holds whatever earlier sessions left. So the regions a frame reads are written
whole, zeros included: framebuffer, vertex data, texture heap (up to their last
word) and the fence page. As with tb_core_ring +frames=N, the ring goes N times
into one session (default 3), every copy but the last fencing with 0xF00000nn,
so the device's fence times give the frame period.
"""
import argparse
import gzip
import json
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "sim", "core_ring"))
import ring_scene as R                            # noqa: E402
from pinedra.commands import PACKET_WORDS, OP_FENCE, OP_SET_FB   # noqa: E402

VTX_DEV = 0x3101_0000                             # gen_trace_ring.py
FENCE_PAGE = R.CTRL + 0x1000
# regions written whole: (first byte, end of the region)
DENSE = [(0x3000_0000, 0x3100_0000), (VTX_DEV, R.RING), (0x3500_0000, 0x4000_0000)]
RUN = 1 << 20                                     # bytes per blob run


def text(path):
    return gzip.open(path + ".gz", "rt") if os.path.exists(path + ".gz") else open(path)


def ring_copies(rw, n):
    """The ring n times; every FENCE but those of the last copy writes 0xF0000000 + copy + 1."""
    out = []
    for c in range(n):
        i = 0
        while i < len(rw):
            op = rw[i] >> 24
            ln = PACKET_WORDS.get(op, 1)
            for j in range(ln):
                out.append(0xF000_0000 + c + 1 if op == OP_FENCE and j == 2 and c < n - 1 else rw[i + j])
            i += ln
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("outdir", nargs="?")
    ap.add_argument("--frames", type=int, default=3)
    a = ap.parse_args()
    out = a.outdir or a.dir
    os.makedirs(out, exist_ok=True)
    ntail, fa, fv = open(os.path.join(a.dir, "info.txt")).read().split()
    ntail, fa, fv = int(ntail), int(fa, 16), int(fv, 16)
    rw = [int(l, 16) for l in text(os.path.join(a.dir, "ring.txt"))]
    assert len(rw) == ntail

    # expected framebuffer: dense rows
    exp = {}
    for line in text(os.path.join(a.dir, "expect.txt")):
        exp[int(line[:7], 16)] = int(line[8:24], 16)
    lo, hi = min(exp) * 8, max(exp) * 8 + 8
    assert len(exp) == (hi - lo) // 8, "framebuffer rows with gaps"
    eraw = bytearray(hi - lo)
    for wa, v in exp.items():
        struct.pack_into("<Q", eraw, wa * 8 - lo, v)

    # memory image
    dense = [bytearray() for _ in DENSE]
    sparse = {}
    for line in text(os.path.join(a.dir, "mem.txt")):
        ba = int(line[:7], 16) * 8
        v = int(line[8:24], 16)
        for k, (b0, b1) in enumerate(DENSE):
            if b0 <= ba < b1:
                d = dense[k]
                if len(d) < ba + 8 - b0:
                    d.extend(bytes(ba + 8 - b0 - len(d)))
                struct.pack_into("<Q", d, ba - b0, v)
                break
        else:
            sparse[ba] = v
    if len(dense[0]) < hi - DENSE[0][0]:                       # the framebuffer as far as the frame shows it
        dense[0].extend(bytes(hi - DENSE[0][0] - len(dense[0])))
    ring = ring_copies(rw, a.frames)
    for ba in [b for b in sparse if R.RING <= b < R.RING + 4 * len(ring) + 8]:
        del sparse[ba]
    for i in range(0, len(ring), 2):
        sparse[R.RING + 4 * i] = ring[i] | ((ring[i + 1] if i + 1 < len(ring) else 0) << 32)
    sparse[R.CTRL + 0x20] = R.RING | (R.ring_size(len(ring)) << 32)
    assert R.CTRL + 0x28 in sparse, "no bin heap in the image"
    assert not any(FENCE_PAGE <= b < FENCE_PAGE + 0x1000 for b in sparse)

    nbytes = 0
    with gzip.open(os.path.join(out, "device.blob.gz"), "wb", compresslevel=6) as f:
        def put(addr, data):
            nonlocal nbytes
            for o in range(0, len(data), RUN):
                chunk = data[o:o + RUN]
                f.write(struct.pack("<II", addr + o, len(chunk)))
                f.write(chunk)
                nbytes += len(chunk)
        for (b0, _), d in zip(DENSE, dense):
            put(b0, bytes(d))
        put(FENCE_PAGE, bytes(0x1000))
        addrs = sorted(sparse)
        i = 0
        while i < len(addrs):
            j = i
            while j + 1 < len(addrs) and addrs[j + 1] == addrs[j] + 8:
                j += 1
            put(addrs[i], b"".join(struct.pack("<Q", sparse[addrs[k]]) for k in range(i, j + 1)))
            i = j + 1
    with gzip.open(os.path.join(out, "expect.raw.gz"), "wb", compresslevel=6) as f:
        f.write(eraw)
    # the framebuffer the frame draws into: its last SET_FB
    i = 0
    while i < len(rw):
        if rw[i] >> 24 == OP_SET_FB:
            fb = [rw[i + 1], rw[i + 2] & 0xFFFF, rw[i + 2] >> 16, rw[i + 3]]
        i += PACKET_WORDS.get(rw[i] >> 24, 1)
    assert fb[0] == lo and fb[2] * fb[3] == hi - lo and fb[1] * 4 == fb[3], fb
    meta = {"frames": a.frames, "ring_words": len(ring), "fence_addr": fa,
            "fences": [0xF000_0000 + c + 1 for c in range(a.frames - 1)] + [fv],
            "fb": fb, "image_bytes": nbytes}
    json.dump(meta, open(os.path.join(out, "device.json"), "w"))
    print("%s: %d ring words (%d frames), image %.1f MB, framebuffer %d words at %08x"
          % (a.dir, len(ring), a.frames, nbytes / 1e6, len(exp), lo))


if __name__ == "__main__":
    main()
