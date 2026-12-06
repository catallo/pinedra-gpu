#!/usr/bin/env python3
"""Runs on the MiSTer: physical memory access for the Pinedra bring-up core.

    mister_mem.py load BLOB                 write an image blob (u32 addr, u32 len, bytes)*, .gz too
    mister_mem.py ring DESC FRAME           write the doorbell (control block + 0)
    mister_mem.py wait ADDR VALUE [SEC]     poll a 32-bit word until it equals VALUE
    mister_mem.py dump BASE W H STRIDE OUT  read a 32bpp framebuffer into a raw file
    mister_mem.py status                    print the core's status and identity words
    mister_mem.py poke ADDR VALUE           write a 32-bit word
    mister_mem.py read ADDR LEN OUT         read LEN bytes into a raw file
    mister_mem.py peek ADDR                 print a 64-bit word
    mister_mem.py start TAIL FENCE V,V.. S  write the ring's tail word (control block + 0x30) and
                                            time the fence word's values V.. from that store

All addresses are physical byte addresses inside 0x2000_0000 .. 0x3FFF_FFFF.
"""
import gzip
import mmap
import os
import struct
import sys
import time

CTRL = 0x31000000
LO, HI = 0x20000000, 0x40000000
PAGE = mmap.PAGESIZE


class Phys:
    def __init__(self):
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.maps = {}

    def _map(self, addr, n):
        assert LO <= addr and addr + n <= HI, "address outside the FPGA window: %x" % addr
        base = addr & ~(PAGE - 1)
        span = ((addr + n - base + PAGE - 1) // PAGE) * PAGE
        m = mmap.mmap(self.fd, span, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        return m, addr - base

    def write(self, addr, data):
        m, off = self._map(addr, len(data))
        m[off:off + len(data)] = data
        m.close()

    def read(self, addr, n):
        m, off = self._map(addr, n)
        d = bytes(m[off:off + n])
        m.close()
        return d

    def r32(self, addr):
        return struct.unpack("<I", self.read(addr, 4))[0]


def main():
    p = Phys()
    cmd = sys.argv[1]
    if cmd == "load":
        n = 0
        t0 = time.time()
        with (gzip.open if sys.argv[2].endswith(".gz") else open)(sys.argv[2], "rb") as f:
            while True:
                hdr = f.read(8)
                if len(hdr) < 8:
                    break
                addr, ln = struct.unpack("<II", hdr)
                p.write(addr, f.read(ln))
                n += ln
        print("loaded %d bytes in %.1f s" % (n, time.time() - t0))
    elif cmd == "ring":
        desc, frame = int(sys.argv[2], 0), int(sys.argv[3], 0)
        p.write(CTRL, struct.pack("<II", desc, frame))
        print("doorbell: desc %x frame %d" % (desc, frame))
    elif cmd == "wait":
        addr, val = int(sys.argv[2], 0), int(sys.argv[3], 0)
        limit = float(sys.argv[4]) if len(sys.argv) > 4 else 5.0
        t0 = time.time()
        while p.r32(addr) != val:
            if time.time() - t0 > limit:
                print("timeout: %x = %x" % (addr, p.r32(addr)))
                sys.exit(1)
            time.sleep(0.001)
        print("fence after %.1f ms" % (1000 * (time.time() - t0)))
    elif cmd == "dump":
        base, w, h, stride = (int(v, 0) for v in sys.argv[2:6])
        with open(sys.argv[6], "wb") as f:
            for y in range(h):
                f.write(p.read(base + y * stride, 4 * w))
        print("dumped %dx%d" % (w, h))
    elif cmd == "status":
        st = struct.unpack("<IIIIII", p.read(CTRL, 24))
        print("doorbell desc %x frame %d | frames %d last-frame cycles %d | id %08x version %d"
              % (st[0], st[1], st[2], st[3], st[4], st[5]))
    elif cmd == "poke":
        p.write(int(sys.argv[2], 0), struct.pack("<I", int(sys.argv[3], 0)))
    elif cmd == "read":
        addr, n = int(sys.argv[2], 0), int(sys.argv[3], 0)
        with open(sys.argv[4], "wb") as f:
            for a in range(addr, addr + n, 1 << 20):
                f.write(p.read(a, min(1 << 20, addr + n - a)))
        print("read %d bytes" % n)
    elif cmd == "start":
        # one mapping each and a busy loop: the times are those of the stores the CPU sees,
        # a few microseconds late at most
        tail, fa = int(sys.argv[2], 0), int(sys.argv[3], 0)
        want = [int(v, 0) for v in sys.argv[4].split(",")]
        limit = float(sys.argv[5])
        mc, oc = p._map(CTRL + 0x30, 4)
        mf, of = p._map(fa, 4)
        last = struct.unpack_from("<I", mf, of)[0]
        got = []
        mc[oc:oc + 4] = struct.pack("<I", tail)
        t0 = time.perf_counter()
        while len(got) < len(want):
            v = struct.unpack_from("<I", mf, of)[0]
            t = time.perf_counter() - t0
            if v != last:
                got.append((v, t))
                last = v
            elif t > limit:
                break
        for v, t in got:
            print("fence %08x after %.1f us" % (v, 1e6 * t))
        if [v for v, _ in got] != want:
            print("timeout: fence values %s, expected %s" % ([hex(v) for v, _ in got], [hex(v) for v in want]))
            sys.exit(1)
    elif cmd == "peek":
        print("%016x" % struct.unpack("<Q", p.read(int(sys.argv[2], 0), 8))[0])
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
