"""The core's version is one number: the OSD's V line (fpga/confstr/pinedra.txt) and what the core
writes into its control block (rtl/core/core_top.sv's VER_* parameters, doc/CORE.md §6, 0x58). The
compile refuses a mismatch (fpga/mkconfstr.py); this finds it before one starts."""
import os
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "fpga"))

import mkconfstr                                  # noqa: E402


def test_osd_version_is_the_cores():
    core = mkconfstr.rtl_version()
    assert core is not None, "rtl/core/core_top.sv has no VER_MAJOR/MINOR/PATCH"
    osd = [l.strip()[3:] for l in open(os.path.join(ROOT, "fpga", "confstr", "pinedra.txt"), encoding="utf-8")
           if l.startswith("V,v")]
    assert osd == [core], "the OSD says %s, the core writes %s" % (osd, core)
