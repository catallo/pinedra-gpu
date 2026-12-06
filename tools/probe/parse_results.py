#!/usr/bin/env python3
"""Parse the DDR probe's result table (32-bit words, one per line, as devmem prints
them) and print throughput per test. Layout: rtl/probe/ddr_probe.sv."""
import sys

MODES = {0: "write seq", 1: "read seq", 2: "alt W/R", 3: "alt W/Rrnd", 4: "read rnd"}


def main():
    words = [int(l.strip(), 16) for l in sys.stdin if l.strip()]
    if len(words) < 8 or words[1] != 0x50494E45:
        print("no result table (magic %08x)" % (words[1] if len(words) > 1 else 0))
        sys.exit(1)
    clk_hz, passes = words[2], words[3]
    test_clocks, ntests = words[4], words[5]
    last = words[7]
    seconds = test_clocks / clk_hz
    print("DDR probe: %d passes, %d tests of %.3f s at %d MHz, last completed test %d"
          % (passes, ntests, seconds, clk_hz // 1_000_000, last))
    print("%-4s %-11s %4s %4s %4s | %9s %9s %9s | %7s | %s" %
          ("test", "mode", "wlen", "rlen", "pipe", "W MB/s", "R MB/s", "total", "busy %", "idle read latency"))
    for i in range(ntests):
        r = words[8 + 8 * i: 16 + 8 * i]
        if len(r) < 8:
            break
        beats_r, beats_w = r[0], r[1]
        busy, cmd = r[2], r[3]
        lat_cnt, lat_sum = r[4], r[5]
        desc = r[7]
        mode, wlen, rlen, pipe = (desc >> 17) & 7, (desc >> 9) & 0xFF, (desc >> 1) & 0xFF, desc & 1
        mbs_w = beats_w * 8 / seconds / 1e6
        mbs_r = beats_r * 8 / seconds / 1e6
        lat = "%.1f clk (n=%d)" % (lat_sum / lat_cnt, lat_cnt) if lat_cnt else "-"
        print("%-4d %-11s %4d %4d %4d | %9.1f %9.1f %9.1f | %6.1f%% | %s" %
              (i, MODES.get(mode, "?"), wlen, rlen, pipe, mbs_w, mbs_r, mbs_w + mbs_r,
               100.0 * busy / cmd if cmd else 0.0, lat))


if __name__ == "__main__":
    main()
