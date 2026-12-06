#!/usr/bin/env python3
"""mkconfstr.py IN.txt OUT.mif [LEN] [--name NAME] - hps_io's CONF_STR (the core's name and OSD
lines) as the memory initialization file of its ROM (fpga/sys/hps_io.sv, confstr_rom): the lines
of IN.txt joined as they are (blank lines and lines starting with # left out; \\n in a line is a
line break, for the info box of an I line), a zero byte after them, zeros up to LEN bytes (1024,
the core's STRLEN). --name puts NAME in place of the string's
first field, the core's name (build.sh cores). quartus_cdb --update_mif puts a new one into a
finished compile (build.sh confstr). Prints the core's name (the string up to its first ';').
An OUT ending in .hex gets the same bytes one a line for $readmemh instead (the simulation of
fpga/own/conf_rom.sv).

The string's V line (the version the OSD shows) must be the version the core itself writes into
its control block (rtl/core/core_top.sv, VER_MAJOR, VER_MINOR, VER_PATCH; doc/CORE.md §6, 0x58):
one number for both, or no MIF. The core's is part of the compiled design, so a new number is a
new compile (and a seed sweep), never a swap of this string alone."""
import os
import re
import sys


def rtl_version():
    """The version core_top.sv's parameters give the core, "MAJOR.MINOR.PATCH", or None where the
    file or a parameter is not there."""
    p = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'rtl', 'core', 'core_top.sv')
    try:
        s = open(p, encoding='utf-8').read()
    except OSError:
        return None
    v = []
    for k in ('MAJOR', 'MINOR', 'PATCH'):
        m = re.search(r"VER_%s\s*=\s*16'd(\d+)" % k, s)
        if not m:
            return None
        v.append(int(m.group(1)))
    return '%d.%d.%d' % tuple(v)


def main():
    args = sys.argv[1:]
    name = None
    if '--name' in args:
        i = args.index('--name')
        name = args[i + 1]
        del args[i:i + 2]
    src, out = args[0], args[1]
    n = int(args[2]) if len(args) > 2 else 1024
    lines = [l.strip() for l in open(src, encoding='utf-8')]
    t = ''.join(l for l in lines if l and not l.startswith('#')).replace('\\n', '\n')
    if name is not None:
        # a core's name (doc/DISTRIBUTION.md, "The menu"): at most 20 characters (the game's name 18,
        # and the games' cores' p_; the menu shows the shortcut's name, not the core's), a safe file name
        if not name or len(name) > 20 or any(c in name for c in ':?*"<>|/\\;,') or name != name.strip():
            sys.exit('%r: not a core name (at most 20 characters, no : ? * " < > | / \\ ; ,)' % name)
        t = name + t[t.index(';'):]
    osd = [l[3:] for l in lines if l.startswith('V,v')]
    core = rtl_version()
    if osd and core and osd[0] != core:
        sys.exit('%s: the OSD says v%s, the core writes %s (rtl/core/core_top.sv, VER_MAJOR/MINOR/PATCH): '
                 'one version for both' % (src, osd[0], core))
    s = t.encode('ascii')
    if len(s) + 1 > n:
        sys.exit('%s: %d bytes, the ROM holds %d' % (src, len(s) + 1, n))
    b = (s + b'\0').ljust(n, b'\0')
    with open(out, 'w') as f:
        if out.endswith('.hex'):
            f.writelines('%02x\n' % v for v in b)
        else:
            f.write('WIDTH=8;\nDEPTH=%d;\nADDRESS_RADIX=HEX;\nDATA_RADIX=HEX;\nCONTENT BEGIN\n' % n)
            f.writelines('%x : %02x;\n' % (i, v) for i, v in enumerate(b))
            f.write('END;\n')
    print(s.split(b';')[0].decode())


if __name__ == '__main__':
    main()
