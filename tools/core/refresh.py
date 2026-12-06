#!/usr/bin/env python3
"""Refresh rate of the screen the driver's VSync follows, to a few ppm.

Runs on the MiSTer (python3, standard library only):

    ssh mister-fpga python3 - [SECONDS] < tools/core/refresh.py

Reads the core's display word (CTRL + 0x2008, doc/CORE.md section 6: [15:0]
the blanks or fields counted, [16] 1 = HDMI, 0 = the scanout) through
/dev/mem and times it between two changes of the count SECONDS apart (5 by
default), against CLOCK_MONOTONIC_RAW (the HPS crystal) and CLOCK_MONOTONIC
(adjusted by NTP when it runs). hdmi_check.py's refresh has 0.01 Hz; this
one tells 59.9999 from 60.0000 (doc/TIMING_LOG.md, 2026-11-06). Polls
without sleeping, one CPU core busy meanwhile.
"""
import mmap
import os
import struct
import sys
import time

CTRL = 0x3100_0000


def main():
    secs = float(sys.argv[1]) if len(sys.argv) > 1 else 5.0
    fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=CTRL + 0x2000)

    def word():
        return struct.unpack_from("<I", m, 8)[0]

    def change(c):
        while True:
            d = word()
            if (d ^ c) & 0xFFFF:
                return time.clock_gettime(time.CLOCK_MONOTONIC_RAW), time.clock_gettime(time.CLOCK_MONOTONIC), d

    r0, t0, c = change(word())
    n = 0
    while True:
        r, t, d = change(c)
        n += (d - c) & 0xFFFF
        c = d
        if r - r0 >= secs:
            break
    print("%.4f Hz (HPS crystal) %.4f Hz (monotonic clock) over %d %s" %
          (n / (r - r0), n / (t - t0), n, "HDMI blanks" if c >> 16 & 1 else "scanout fields"))


if __name__ == "__main__":
    main()
