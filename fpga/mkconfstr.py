#!/usr/bin/env python3
"""mkconfstr.py IN.txt OUT.mif [LEN] [--name NAME] [--es2] [--rest FILE] - hps_io's CONF_STR (the core's name and OSD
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
new compile (and a seed sweep), never a swap of this string alone.

--rest FILE writes the part behind the line @lines (the lines a program's own go over, cmd_proc.sv) an
item a line into FILE: the SDK's standalone/osd_video.txt.

--es2 is for the core with the OpenGL ES 2.0 profile (the macro PND_ES2, doc/SPEC_ES2.md §8): the same
lines, but the name is "Pinedra ES2" (--name still goes over it) and the V line has the profile's own
version, which fpga/own/pinedra_top.sv gives the core (ES2_VER_MAJOR, ES2_VER_MINOR, ES2_VER_PATCH)."""
import os
import re
import sys


ES2_NAME = 'Pinedra ES2'


def rtl_version(es2=False):
    """The version core_top.sv's parameters give the core, "MAJOR.MINOR.PATCH", or None where the
    file or a parameter is not there. es2: the ES2 profile's, from pinedra_top.sv."""
    here = os.path.dirname(os.path.abspath(__file__))
    p = os.path.join(here, 'own', 'pinedra_top.sv') if es2 else os.path.join(here, '..', 'rtl', 'core', 'core_top.sv')
    try:
        s = open(p, encoding='utf-8').read()
    except OSError:
        return None
    v = []
    for k in ('MAJOR', 'MINOR', 'PATCH'):
        m = re.search(r"\b%sVER_%s\s*=\s*16'd(\d+)" % ('ES2_' if es2 else '', k), s)
        if not m:
            return None
        v.append(int(m.group(1)))
    return '%d.%d.%d' % tuple(v)


LINES_AT = 96       # the first character a program's own lines go over (rtl/core/cmd_proc.sv)

DRAWN = 'PFSTRtrOo'  # the kinds of item main's menu draws as a line one can choose (menu.cpp, MENU_GENERIC_MAIN2)


def kind(item):
    """An item's kind as main's menu takes it: its first character behind the hide and disable marks
    (H0, h1, D2, d3) and a page's mark (P1), or 'P,' for the line that opens a page."""
    p = item
    while p[:1] in ('H', 'h', 'D', 'd') and len(p) > 2 and not p.startswith('DIP') and not p.startswith('DEFMRA,'):
        p = p[2:]
    if p[:1] == 'P' and p[2:3] != ',':
        p = p[2:]
    return p[:1]


def order_fault(text):
    """None, or what is wrong with the items' order for main's menu. Main draws the items of the kinds it knows
    and counts those lines; for the line one chooses it counts again, this time every item that begins with a
    letter. An item it does not draw (J, jn, V, I) before one it draws would put every line behind it out of
    step, so such items stand at the string's end. An empty item ends main's reading."""
    items = text.split(';')
    if items[-1] == '':
        items = items[:-1]
    late = None
    for n, item in enumerate(items):
        if n < 2:
            continue
        if not item:
            return 'an empty item (;;) at item %d: main stops reading there' % n
        k = kind(item)
        if k in DRAWN:
            if late is not None:
                return ('"%s" stands before "%s": an item main does not draw must not stand before a line of the '
                        'menu' % (late[:20], item[:20]))
        elif k >= 'A':
            late = late or item
    return None


def main():
    args = sys.argv[1:]
    name = None
    if '--name' in args:
        i = args.index('--name')
        name = args[i + 1]
        del args[i:i + 2]
    rest_out = None
    if '--rest' in args:
        i = args.index('--rest')
        rest_out = args[i + 1]
        del args[i:i + 2]
    es2 = '--es2' in args
    if es2:
        args.remove('--es2')
        name = name or ES2_NAME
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
    if es2:
        own = rtl_version(True)
        if own is None or not osd or t.count('V,v' + osd[0]) != 1:
            sys.exit('%s: no version of the ES2 profile for its V line (fpga/own/pinedra_top.sv, ES2_VER_*)' % src)
    if osd and core and osd[0] != core:
        sys.exit('%s: the OSD says v%s, the core writes %s (rtl/core/core_top.sv, VER_MAJOR/MINOR/PATCH): '
                 'one version for both' % (src, osd[0], core))
    if es2:
        t = t.replace('V,v' + osd[0], 'V,v' + own)
    if '@lines;' in t or '@lines' in [l for l in lines]:
        # A program's own OSD lines (doc/CORE.md section 6): the line "@lines" parts the string. What stands before it
        # is the core's alone and ends with a separator line (-;), which is filled up to character LINES_AT: main
        # draws a separator as an empty line whatever stands between its - and a comma. What stands behind it is
        # the part a program's lines go over (cmd_proc.sv), from character LINES_AT on.
        # No item main does not draw may stand before one it draws (order_fault): main finds the item of a chosen
        # line by counting every item that begins with a letter, and draws only the kinds it knows. That is why
        # the J, jn and V lines stay behind the program's lines, at the string's end, as in MiSTer's own cores
        head, rest = t.split('@lines', 1)
        if not head.endswith('-;'):
            sys.exit('%s: the part before @lines ends with a separator line (-;), which carries the filling' % src)
        if len(head) > LINES_AT:
            sys.exit('%s: %d characters before @lines, at most %d' % (src, len(head), LINES_AT))
        head = head[:-1] + '.' * (LINES_AT - len(head)) + ';'
        assert len(head) == LINES_AT
        t = head + rest
        if rest_out:
            # the part behind @lines an item a line, as pinedra_osd.py --rest takes it: the SDK's
            # standalone/osd_video.txt, with which a port keeps the core's own lines behind its own
            with open(rest_out, 'w') as f:
                f.write('# The lines of the Pinedra SDK core\'s own OSD that a game\'s lines stand before (the Video page, the\n'
                        '# buttons\' names and the version), for pinedra_osd.py --rest and the launcher (docs/08-shipping.md,\n'
                        '# "The game\'s own lines in the OSD"). They belong to the core file of this SDK (%s): take both\n'
                        '# from the same SDK. %d of the %d characters a core\'s menu has for a game.\n'
                        % (osd[0], len(rest), 1024 - LINES_AT - 1))
                f.writelines(i + ';\n' for i in rest.split(';') if i)
    elif rest_out:
        sys.exit('%s: --rest, but no line @lines' % src)
    fault = order_fault(t)
    if fault:
        sys.exit('%s: %s' % (src, fault))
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
