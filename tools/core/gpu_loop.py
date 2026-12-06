#!/usr/bin/env python3
"""Keep the core rendering a packed game frame for a while, as load on the DDR3.

Runs on the MiSTer (python3, standard library only), after tools/core/mister_mem.py has
loaded the frame's device.blob.gz (tools/core/pack_ring_frame.py, --frames 40 or so):

    ssh mister-fpga python3 - RING_WORDS FENCE_ADDR LAST_FENCE SECONDS [CPU] < tools/core/gpu_loop.py

RING_WORDS, FENCE_ADDR and LAST_FENCE (the last of "fences") are the frame's device.json. Every
session runs the packed copies of the frame; at its last fence the next session starts (a new
epoch, doc/CORE.md section 6), until SECONDS have passed. The fence word is polled every
millisecond from CPU (default 1), so the CPU stays almost free. Prints the frames rendered and the
frame period between the fences within the sessions (the first frame of a session, binned
without a frame before it, left out). RING_WORDS 0 only polls, as the control for what the
polling itself costs a benchmark beside it.
"""
import mmap
import os
import struct
import sys
import time

CTRL = 0x3100_0000


def main():
    words, fa, last, secs = int(sys.argv[1], 0), int(sys.argv[2], 0), int(sys.argv[3], 0), float(sys.argv[4])
    os.sched_setaffinity(0, {int(sys.argv[5]) if len(sys.argv) > 5 else 1})
    fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
    mc = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=CTRL)
    mf = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=fa & ~0xFFF)
    off = fa & 0xFFF

    def fence():
        return struct.unpack_from("<I", mf, off)[0]

    frames = sessions = 0
    inner = 0.0
    n_inner = 0
    t_start = time.monotonic()
    if words == 0:
        while time.monotonic() - t_start < secs:
            fence()
            time.sleep(0.001)
        print("polled only, %.1f s" % (time.monotonic() - t_start))
        return
    while time.monotonic() - t_start < secs:
        epoch = ((struct.unpack_from("<I", mc, 0x30)[0] >> 20) & 0xFFF) % 0xFFF + 1
        c = fence()
        struct.pack_into("<I", mc, 0x30, (epoch << 20) | words)
        times = []
        t0 = time.monotonic()
        while True:
            d = fence()
            if d != c:
                times.append(time.monotonic())
                c = d
                if d == last:
                    break
            if time.monotonic() - t0 > 10:
                st08, st18, st38 = (struct.unpack_from("<Q", mc, o)[0] for o in (0x08, 0x18, 0x38))
                print("timeout %.1f s after the start, in session %d after %d of its fences: fence %08x | "
                      "frames %d, renderer %d cycles | packets %d, overflow %d, bad opcode %d | head %d epoch %d"
                      % (t0 - t_start, sessions + 1, len(times), d, st08 & 0xFFFFFFFF, st08 >> 32,
                         st18 & 0xFFFFFFFF, (st18 >> 32) & 1, (st18 >> 33) & 1, st38 & 0xFFFFFFFF, st38 >> 32))
                sys.exit(1)
            time.sleep(0.001)
        sessions += 1
        frames += len(times)
        inner += times[-1] - times[0]
        n_inner += len(times) - 1
    t = time.monotonic() - t_start
    print("%d frames in %d sessions, %.1f s: %.1f fps overall, frame period %.3f ms (%.1f fps) within the sessions"
          % (frames, sessions, t, frames / t, 1e3 * inner / n_inner, n_inner / inner))


if __name__ == "__main__":
    main()
