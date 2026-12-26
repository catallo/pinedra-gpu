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


def test_es2_string_has_the_profiles_name_and_version():
    """fpga/mkconfstr.py --es2: the ES2 profile's own version (fpga/own/pinedra_top.sv's ES2_VER_*) and name, and
    nothing else different from the GL core's string."""
    import subprocess
    import tempfile
    es2 = mkconfstr.rtl_version(True)
    assert es2 is not None, "fpga/own/pinedra_top.sv has no ES2_VER_MAJOR/MINOR/PATCH"
    strings = []
    with tempfile.TemporaryDirectory() as d:
        for args in ([], ["--es2"]):
            out = os.path.join(d, "s.hex")
            subprocess.run([sys.executable, os.path.join(ROOT, "fpga", "mkconfstr.py"),
                            os.path.join(ROOT, "fpga", "confstr", "pinedra.txt"), out] + args,
                           check=True, stdout=subprocess.DEVNULL)
            strings.append(bytes(int(x, 16) for x in open(out).read().split()).split(b"\0")[0].decode())
    gl, own = strings
    assert own.startswith("Pinedra ES2;;"), own[:40]
    assert own.endswith("V,v" + es2) and own.count("V,v") == 1, own[-200:]
    # the separator line that ends the core's own part is filled up to character 96 (a program's OSD lines go over
    # the string from there, doc/CORE.md section 6): as long as the name leaves it
    import re
    fill = re.compile(r"-\.+;")
    assert len(fill.findall(gl)) == 1 and len(fill.findall(own)) == 1
    assert fill.sub("-;", own) == fill.sub("-;", gl).replace("Pinedra;;", "Pinedra ES2;;", 1).replace(
        "V,v" + mkconfstr.rtl_version(), "V,v" + es2)
