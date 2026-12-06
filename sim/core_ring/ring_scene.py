"""A golden scene as a command ring for the whole core (doc/CORE.md §6).

The scene runs on the reference model; its command words and the memory it
starts from are captured, then moved from the model's low addresses into the
FPGA's half of the SDRAM by adding OFF to every address in memory and in the
packets (SET_FB, DRAW, FENCE, BIND_TEXTURE). The ring goes to RING, the bin
heap to HEAP. Used by gen.py (Verilator) and tools/core/run_ring.py (device).
"""
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, os.path.join(ROOT, "tests"))
sys.path.insert(0, os.path.join(ROOT, "tests", "scenes"))
sys.path.insert(0, os.path.join(ROOT, "model"))

import helpers                                    # noqa: E402
import scenes                                     # noqa: E402
from pinedra.commands import CommandWriter, PACKET_WORDS   # noqa: E402

CTRL = 0x3100_0000
OFF = 0x3100_0000                    # model address 0 -> 0x3100_0000 (model memory is 4 MB)
RING = 0x3180_0000
# the driver's bin heap in the window (doc/CORE.md §5); PND_SIM_HEAP and PND_SIM_HEAP_MB place
# it elsewhere (from identity level 14 below the window, 0x2800_0000 and 128 MB)
HEAP = int(os.environ.get("PND_SIM_HEAP", "0x34000000"), 0)
HEAP_SIZE = int(os.environ.get("PND_SIM_HEAP_KB", "0")) << 10 or int(os.environ.get("PND_SIM_HEAP_MB", "16")) << 20


def relocate(words, off):
    """Moves the addresses in the packets: off is added, or called on each address."""
    f = off if callable(off) else (lambda a: a + off)
    out = list(words)
    i = 0
    while i < len(out):
        op = out[i] >> 24
        n = PACKET_WORDS[op]
        if op == 0x02:                                   # DRAW
            out[i + 1] = f(out[i + 1])
            if out[i + 3]:
                out[i + 3] = f(out[i + 3])
        elif op == 0x05:                                 # FENCE
            out[i + 1] = f(out[i + 1])
        elif op == 0x06:                                 # BIND_TEXTURE
            out[i + 1] = f(out[i + 1])
            if out[i + 3]:
                out[i + 3] = f(out[i + 3])
        elif op == 0x07:                                 # SET_FB
            out[i + 1] = f(out[i + 1])
        i += n
    return [w & 0xFFFFFFFF for w in out]


def capture(name):
    """Runs the scene; returns dict(words, mem0, mem1, bins, fb, fbs, fence, regions).
    A scene of several frames becomes one ring: the frames' command words in order,
    and `mem0` holds what the scene wrote before each of them (vertices, textures),
    all present before the first, as a host that has written them ahead. `regions`
    are the (address, length) blocks the scene wrote: they go to the device whole,
    zeros included, because DDR is never clean. `bins` and `fb` are the last
    frame's, `fbs` every framebuffer a frame used, `fence` the last FENCE."""
    fn = dict(scenes.SCENES)[name]
    cap = {"regions": [], "words": [], "fbs": []}
    orig_run = helpers.Scene.run
    from pinedra.memory import Memory
    orig_write = Memory.write
    running = [False]

    def write(self, addr, blob):
        if not running[0]:
            cap["regions"].append((addr, len(blob)))
            if "mem0" in cap:
                cap["mem0"][addr:addr + len(blob)] = blob
        return orig_write(self, addr, blob)

    def run(self, discard=False, fences=((helpers.FENCE_ADDR, 0xC0FFEE),)):
        def c(bins, fb):
            cap["bins"] = {k: list(v) for k, v in bins.items()}
            cap["fb"] = fb
            if fb.base not in [f.base for f in cap["fbs"]]:
                cap["fbs"].append(fb)
        self.gpu.capture = c
        self.cw.frame_end(discard=discard)
        for addr, value in fences:
            self.cw.fence(addr, value)
        cap["fence"] = fences[-1]
        cap["words"] += list(self.cw.words)
        cap.setdefault("mem0", bytearray(self.mem.data))
        running[0] = True
        self.gpu.execute(self.cw.words)
        running[0] = False
        cap["mem1"] = bytes(self.mem.data)
        self.cw = CommandWriter()
        return self.gpu.read_framebuffer()

    helpers.Scene.run = run
    Memory.write = write
    try:
        fn()
    finally:
        helpers.Scene.run = orig_run
        Memory.write = orig_write
    return cap


IDX_AREA = 0x300004                  # model address of rebuilt vertex buffers: 4 bytes past a beat


def make_indexed(words, mem0):
    """Turn every non-indexed DRAW into an indexed one over a deduplicated vertex
    buffer placed 4 bytes past a beat boundary (vertex reads start in the upper
    word) with 16-bit indices. Same triangles, same result. Returns (words, mem)."""
    mem = bytearray(mem0)
    out = list(words)
    regions = []
    ptr = IDX_AREA
    i = 0
    while i < len(out):
        op = out[i] >> 24
        n = PACKET_WORDS[op]
        if op == 0x02 and out[i + 3] == 0:
            fmt = (out[i] >> 16) & 0xFF
            stride = 40 if fmt == 1 else 32
            vbase, count = out[i + 1], out[i + 2]
            uniq, idx = {}, []
            for k in range(count):
                v = bytes(mem0[vbase + stride * k: vbase + stride * (k + 1)])
                if v not in uniq:
                    uniq[v] = len(uniq)
                idx.append(uniq[v])
            nb = ptr
            for v, j in uniq.items():
                mem[nb + stride * j: nb + stride * (j + 1)] = v
            ib = (nb + stride * len(uniq) + 7) & ~7
            ib += 2                          # indices start in the middle of a beat
            for k, j in enumerate(idx):
                struct.pack_into("<H", mem, ib + 2 * k, j)
            regions.append((nb, stride * len(uniq)))
            regions.append((ib, 2 * len(idx)))
            ptr = ((ib + 2 * len(idx) + 63) & ~63) + 4
            out[i + 1], out[i + 3] = nb, ib
        i += n
    return out, bytes(mem), regions


def ring_image(name, indexed=False):
    """Returns (words {word address: u64}, ring length in words, expected [(word address, u64)],
    fence (address, value), cap)."""
    cap = capture(name)
    if indexed:
        cap["words"], cap["mem0"], extra = make_indexed(cap["words"], cap["mem0"])
        cap["regions"] += extra
    ring = relocate(cap["words"], OFF)
    words = {}
    m0 = cap["mem0"]
    for addr, n in cap["regions"]:
        for a in range(addr & ~7, addr + n, 8):
            words[(a + OFF) // 8] = struct.unpack_from("<Q", m0, a)[0]
    # the framebuffers as the model had them before the first frame (zero unless the scene wrote
    # them), zero fence words
    for fb in cap["fbs"]:
        for y in range(fb.height):
            for x in range(0, fb.width, 2):
                a = fb.base + y * fb.stride + 4 * x
                words[(a + OFF) // 8] = struct.unpack_from("<Q", m0, a)[0]
    k = 0
    while k < len(ring):
        if ring[k] >> 24 == 0x05:                       # FENCE
            words[ring[k + 1] // 8] = 0
        k += PACKET_WORDS[ring[k] >> 24]
    for i in range(0, len(ring), 2):
        lo = ring[i]
        hi = ring[i + 1] if i + 1 < len(ring) else 0
        words[(RING + 4 * i) // 8] = lo | (hi << 32)
    exp = []
    m1 = cap["mem1"]
    for fb in cap["fbs"]:
        for y in range(fb.height):
            for x in range(0, fb.width, 2):
                a = fb.base + y * fb.stride + 4 * x
                exp.append(((a + OFF) // 8, struct.unpack_from("<Q", m1, a)[0]))
    fa, fv = cap["fence"]
    return words, len(ring), exp, (fa + OFF, fv), cap


def ring_size(n):
    s = 16
    while s < n + 1:
        s *= 2
    return s
