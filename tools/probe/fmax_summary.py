#!/usr/bin/env python3
"""Tabulate the Fmax probe results in fpga/probe/results/<dut>/."""
import glob
import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "fpga", "probe", "results")


def grab(path, pattern, default="-"):
    try:
        text = open(path, errors="replace").read()
    except OSError:
        return default
    m = re.search(pattern, text, re.M)
    return m.group(1).strip() if m else default


def main():
    duts = sys.argv[1:] or sorted(os.path.basename(p) for p in glob.glob(os.path.join(ROOT, "dut_*")))
    print("%-20s %9s %9s %7s %6s %5s %6s %6s  %s" % ("dut", "Fmax MHz", "restr.", "ALMs", "regs", "DSP", "M10K", "MLAB", "worst path"))
    for d in duts:
        r = os.path.join(ROOT, d)
        fm = grab(os.path.join(r, "fmax.txt"), r"^;\s*([0-9.]+) MHz\s*;")
        fr = grab(os.path.join(r, "fmax.txt"), r"^;\s*[0-9.]+ MHz\s*;\s*([0-9.]+) MHz")
        alms = grab(os.path.join(r, "Probe.fit.summary"), r"Logic utilization \(in ALMs\) : ([0-9,]+)")
        regs = grab(os.path.join(r, "Probe.fit.summary"), r"Total registers : ([0-9,]+)")
        dsp = grab(os.path.join(r, "Probe.fit.summary"), r"Total DSP Blocks : ([0-9,]+)")
        m10k = grab(os.path.join(r, "Probe.fit.rpt"), r"^;\s*M10K blocks\s*;\s*([0-9,]+)")
        mlab = grab(os.path.join(r, "Probe.fit.rpt"), r"^;\s*Total MLAB memory bits\s*;\s*([0-9,]+)")
        # worst path: logic levels, data delay and its cell / interconnect split
        levels, ddelay, cell, ic = "-", "-", "-", "-"
        try:
            w = open(os.path.join(r, "worst.txt"), errors="replace").read()
            first = w.split("Path #2:")[0] if "Path #2:" in w else w
            m = re.search(r"Number of Logic Levels\s*;\s*;\s*([0-9]+)", first)
            levels = m.group(1) if m else "-"
            m = re.search(r"Data Delay\s*;\s*([0-9.]+)", first)
            ddelay = m.group(1) if m else "-"
            m = re.search(r"^;\s*Cell\s*;\s*;\s*[0-9]+\s*;\s*([0-9.]+)", first, re.M)
            cell = m.group(1) if m else "-"
            m = re.search(r"^;\s*IC\s*;\s*;\s*[0-9]+\s*;\s*([0-9.]+)", first, re.M)
            ic = m.group(1) if m else "-"
        except OSError:
            pass
        ok = "" if os.path.exists(os.path.join(r, "fmax.txt")) else "  (no result)"
        print("%-20s %9s %9s %7s %6s %5s %6s %6s  %3s levels, %s ns (cell %s + route %s)%s" % (d, fm, fr, alms, regs, dsp, m10k, mlab, levels, ddelay, cell, ic, ok))


if __name__ == "__main__":
    main()
