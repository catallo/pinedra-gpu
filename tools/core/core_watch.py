#!/usr/bin/env python3
"""Runs on the MiSTer: what bounds the game that runs now, read from outside (no restart, no
statistics switch of the driver's).

    core_watch.py [SECONDS] [PROCESS]

For SECONDS (4) it samples the core's status word (CORE.md, control block + 0x08: frames rendered,
the last frame's clocks; 100 MHz) every 4 ms and, at the start and the end, the CPU time of every
thread of PROCESS (the first process with Pinedra's libGL mapped without the name). Prints the
frames a second, the core's time a frame (mean and largest of the frames seen) and how much of
the time the core was drawing, and each thread's share of a CPU core.

The core drawing nearly all the time: the GPU is the limit. The game's busiest thread near 100 %
of a CPU core while the core idles part of the time: the CPU is. Reading costs the game a little
(a login and a small process on its two CPU cores)."""
import mmap
import os
import struct
import sys
import time

CTRL = 0x31000000


def threads(pid):
    out = {}
    try:
        for t in os.listdir("/proc/%d/task" % pid):
            f = open("/proc/%d/task/%s/stat" % (pid, t)).read()
            name = f[f.index("(") + 1:f.rindex(")")]
            v = f[f.rindex(")") + 2:].split()
            out[int(t)] = (name, int(v[11]) + int(v[12]), int(v[36]))  # utime + stime, the CPU it ran on last
    except OSError:
        pass
    return out


def find(name):
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            if name:
                if open("/proc/%s/comm" % p).read().strip() == name:
                    return int(p)
            elif "pinedra/lib/libGL" in open("/proc/%s/maps" % p).read():
                return int(p)
        except OSError:
            pass
    return 0


def main():
    secs = float(sys.argv[1]) if len(sys.argv) > 1 else 4.0
    pid = find(sys.argv[2] if len(sys.argv) > 2 else "")
    fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    m = mmap.mmap(fd, mmap.PAGESIZE, mmap.MAP_SHARED, mmap.PROT_READ, offset=CTRL)
    hz = os.sysconf("SC_CLK_TCK")
    t0 = time.monotonic()
    th0 = threads(pid) if pid else {}
    f0, _ = struct.unpack_from("<II", m, 8)
    last, cyc, missed = f0, [], 0
    while time.monotonic() - t0 < secs:
        f, c = struct.unpack_from("<II", m, 8)
        if f != last:
            cyc.append(c)
            missed += (f - last - 1) & 0xFFFFFFFF
            last = f
        time.sleep(0.004)
    t1 = time.monotonic()
    th1 = threads(pid) if pid else {}
    n = (last - f0) & 0xFFFFFFFF
    el = t1 - t0
    if not n:
        print("the core rendered no frame in %.1f s" % el)
    else:
        mean = sum(cyc) / len(cyc) / 1e5
        print("core: %.1f frames a second, %.2f ms a frame (largest %.2f; %d of %d frames seen), drawing %.0f %% of the time"
              % (n / el, mean, max(cyc) / 1e5, len(cyc), n, 100 * n * mean / 1e3 / el))
    if pid:
        print("process %d (%s):" % (pid, open("/proc/%d/comm" % pid).read().strip()))
        rows = []
        for t, (name, ticks, cpu) in th1.items():
            d = ticks - th0.get(t, (name, ticks, cpu))[1]
            rows.append((100.0 * d / hz / el, t, name, cpu))
        for share, t, name, cpu in sorted(rows, reverse=True):
            if share >= 1:
                print("  thread %d %-16s %5.1f %% of a CPU core (last on core %d)" % (t, name, share, cpu))
    try:
        a = open("/proc/stat").readline().split()
    except OSError:
        a = None


main()
