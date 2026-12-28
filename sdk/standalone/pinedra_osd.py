#!/usr/bin/env python3
"""pinedra_osd.py - a game's own lines in MiSTer's OSD, on a Pinedra core.

    pinedra_osd.py put  osd.txt [--rest FILE]   put the game's lines into the core's menu, print the values
    pinedra_osd.py env  osd.txt                 print the values alone, as NAME=number lines
    pinedra_osd.py wait osd.txt [SECONDS]       wait for a change: prints "name=number", "name" for an action,
                                                "name=/path" for a file
    pinedra_osd.py text osd.txt [--rest FILE]   print the menu text the file makes, and its length (runs anywhere)
    pinedra_osd.py clear [--rest FILE]          take the game's lines out again

The file, one line each:

    detail   = Detail: Low, Medium, High     an option: its name, what the OSD shows, its choices (the first
                                             is the one a new player has)
    coin     = Insert coin                   an action: the OSD closes and the game is told once
    game     = Load game: *.iso, *.zip       a file: the player picks one in MiSTer's file browser
    [Sound]                                  the lines after this one on a page of their own, called Sound
    -                                        a separating line
    # ...                                    a comment

A name is letters, digits and _ . "put" and "env" print PND_OSD_<NAME>=<number of the choice, from 0> for every
option, which a start script takes with export, and PND_OSD_MAP and PND_OSD_PULSED, by which the driver's
pnd_gl_osd_value and pnd_gl_osd_pressed find the lines while the program runs. MiSTer keeps the choices when the player picks
"Save settings" in the OSD (its own settings file for the game's name), and they are there at the game's next start before any line is.

A file: MiSTer's browser starts in games/<the game's name>, on the card or a USB drive, and shows the files with these
extensions (up to three characters each). MiSTer keeps the path of the file picked in config/<the game's name>.s0
(.s1 for the file's second such line, up to .s3). "put" and "env" print it as PND_OSD_<NAME>=/path, with nothing
behind the = when none was picked or the file is gone. The file itself is not read, by MiSTer or by the core. MiSTer
keeps the last pick without "Save settings".

Options and actions take the option word's bits from 25 up in the file's order (38 in all): add new lines at
the end of the file and the choices players saved keep their meaning.

--rest FILE: menu text that follows the game's lines as it is (the core's own Video page for a port shipped on
its own, the buttons' names and the version, which come with the core as a text file). The game's lines and
the rest together: 927 characters. Main finds the item of a chosen line by counting every item that begins with
a letter, drawn or not, so the items it does not draw (J, jn, V) stand behind every line: in the rest, at its end.

The core: the lines go to the control block at +0x3000, one character a word ([7:0]), and a new number, never
0, to +0x60 [23:16]; the option word is at +0x2010 and the pressed lines' at +0x2018 (doc/CORE.md section 6). A core
without the ability shows no lines: "put" then prints every option's first choice and says so on stderr, and
the game runs as it does for a new player.
"""
import mmap
import os
import re
import struct
import sys
import time

CTRL = 0x31000000
SPAN = 0x5000
LINES = 0x3000            # the lines' text: 928 words, a character each
ROOM = 927                # characters, and a zero after them
DRAWN = 'PFSTRtrOo'       # the kinds of item main's menu draws as a line one can choose
HIDE = 0x45444948         # +0x60 [63:32]: the tag that makes the word count
FIRST_BIT, LAST_BIT = 25, 62
WIDTH = 28                # the OSD's line: a blank, the label, a colon, blanks, the choice (main's menu.cpp)
FILES = 4                 # lines that pick a file: main's image slots 0 to 3
BASE = os.environ.get('PINEDRA_OSD_BASE', '')      # a test's folder in place of /
CARD = BASE + '/media/fat'                         # what a path main keeps is relative to
NEED = 22                 # the interface level that takes a program's lines
RESERVED = ('map', 'pulsed', 'file', 'mem', 'force')


class Bad(Exception):
    pass


def parse(path):
    """-> list of entries: ('opt', name, label, [choices], lo, hi, page) | ('act', name, label, bit, page) |
    ('file', name, label, [extensions], slot, page) | ('sep', page) | ('page', number, title)"""
    out, names, bit, page, pages, slot = [], set(), FIRST_BIT, 0, 1, 0
    for n, raw in enumerate(open(path, encoding='ascii', errors='strict'), 1):
        line = raw.strip()
        where = '%s line %d' % (os.path.basename(path), n)
        if not line or line.startswith('#'):
            continue
        if any(c in line for c in ';"') or any(ord(c) < 32 or ord(c) > 126 for c in line):
            raise Bad('%s: no ; or " and plain characters only' % where)
        if line == '-':
            out.append(('sep', page))
            continue
        m = re.fullmatch(r'\[(.+)\]', line)
        if m:
            title = m.group(1).strip()
            if ',' in title or len(title) > WIDTH - 4:
                raise Bad('%s: a page\'s name has no comma and at most %d characters' % (where, WIDTH - 4))
            pages += 1
            if pages > 9:
                raise Bad('%s: at most eight pages' % where)
            page = pages
            out.append(('page', page, title))
            continue
        m = re.fullmatch(r'([A-Za-z0-9_]+)\s*=\s*(.+)', line)
        if not m:
            raise Bad('%s: not "name = Label: Choice, Choice", "name = Label", "[Page]" or "-"' % where)
        name, text = m.group(1).lower(), m.group(2).strip()
        if name in names:
            raise Bad('%s: the name %s is there twice' % (where, name))
        if name in RESERVED:
            raise Bad('%s: the name %s is taken (PND_OSD_%s is the tool\'s own)' % (where, name, name.upper()))
        names.add(name)
        if ':' in text:
            label, rest = (s.strip() for s in text.split(':', 1))
            choices = [c.strip() for c in rest.split(',')]
            if label and ',' not in label and any(c.startswith('*.') for c in choices):
                if not all(re.fullmatch(r'\*\.[A-Za-z0-9]{1,3}', c) for c in choices):
                    raise Bad('%s: a file is "Label: *.iso, *.zip", extensions of up to three letters or digits' % where)
                exts = [c[2:].upper() for c in choices]
                if len(' %s *.%s' % (label, ','.join(exts))) > WIDTH:
                    raise Bad('%s: "%s" and its extensions are longer than the OSD\'s line' % (where, label))
                if slot >= FILES:
                    raise Bad('%s: at most %d lines that pick a file' % (where, FILES))
                out.append(('file', name, label, exts, slot, page))
                slot += 1
                continue
            if not label or ',' in label or len(choices) < 2 or not all(choices):
                raise Bad('%s: an option is "Label: Choice, Choice" with two choices or more' % where)
            if max(len(label) + len(c) for c in choices) > WIDTH - 2:
                raise Bad('%s: "%s" and "%s" are longer than the OSD\'s line (%d characters for a label and '
                          'a choice together)' % (where, label, max(choices, key=len), WIDTH - 2))
            bits = max(1, (len(choices) - 1).bit_length())
            if bit + bits - 1 > LAST_BIT:
                raise Bad('%s: no bits left (the options and actions of one game share %d)'
                          % (where, LAST_BIT - FIRST_BIT + 1))
            out.append(('opt', name, label, choices, bit, bit + bits - 1, page))
            bit += bits
        else:
            if ',' in text or len(text) > WIDTH - 1:
                raise Bad('%s: an action\'s text has no comma and at most %d characters' % (where, WIDTH - 1))
            if bit > LAST_BIT:
                raise Bad('%s: no bits left (the options and actions of one game share %d)'
                          % (where, LAST_BIT - FIRST_BIT + 1))
            out.append(('act', name, text, bit, page))
            bit += 1
    return out


def order_fault(text):
    """None, or what is wrong with the items' order: an item main does not draw (J, jn, V, I) before a line it
    draws puts every line behind it out of step with the item main takes for it, and an empty item ends
    main's reading (fpga/mkconfstr.py has the same check for the core's own text)."""
    late = None
    for item in text.split(';')[:-1]:
        if not item:
            return 'the menu text has an empty item (;;): main stops reading there'
        p = item
        while p[:1] in ('H', 'h', 'D', 'd') and len(p) > 2:
            p = p[2:]
        if p[:1] == 'P' and p[2:3] != ',':
            p = p[2:]
        if p[:1] in DRAWN:
            if late:
                return ('the rest has "%s" before the line "%s": what main does not draw stands at the end'
                        % (late[:20], item[:20]))
        elif p[:1] >= 'A':
            late = late or item
    return None


def compose(entries, rest=''):
    """The menu text main reads: its items for the entries, then rest as it is."""
    t = ''
    for e in entries:
        if e[0] == 'page':
            t += 'P%d,%s;' % (e[1], e[2])
            continue
        p = 'P%d' % e[-1] if e[-1] else ''
        if e[0] == 'sep':
            t += p + '-;'
        elif e[0] == 'opt':
            rng = '%d' % e[4] if e[4] == e[5] else '%d:%d' % (e[5], e[4])
            t += '%sO[%s],%s,%s;' % (p, rng, e[2], ','.join(e[3]))
        elif e[0] == 'file':                      # main reads the extensions in threes
            t += '%sSC%d,%s,%s;' % (p, e[4], ''.join(x.ljust(3) for x in e[3]).rstrip(), e[2])
        else:
            t += '%sR[%d],%s;' % (p, e[3], e[2])
    t += rest
    fault = order_fault(t)
    if fault:
        raise Bad(fault)
    if len(t) > ROOM:
        raise Bad('the menu text has %d characters, %d fit%s'
                  % (len(t), ROOM, ' (%d of them are the rest given)' % len(rest) if rest else ''))
    return t


def table(entries):
    """PND_OSD_MAP for the driver's calls: name:bit:bits:choices of every option, name:bit:0:0 of every action."""
    out = []
    for e in entries:
        if e[0] == 'opt':
            out.append('%s:%d:%d:%d' % (e[1], e[4], e[5] - e[4] + 1, len(e[3])))
        elif e[0] == 'act':
            out.append('%s:%d:0:0' % (e[1], e[3]))
    return ','.join(out)


def values(entries, word):
    """-> [(name, number)] of the options, a number past the choices taken as 0 (a file that got shorter)."""
    out = []
    for e in entries:
        if e[0] == 'opt':
            v = word >> e[4] & ((1 << (e[5] - e[4] + 1)) - 1)
            out.append((e[1], v if v < len(e[3]) else 0))
    return out


def config_file(slot):
    """Where main keeps the path picked on image slot `slot`: by the name the core runs under."""
    try:
        name = open(BASE + '/tmp/CORENAME', encoding='utf-8', errors='surrogateescape').read()
    except OSError:
        return None
    name = name.strip('\0\r\n')
    return '%s/config/%s.s%d' % (CARD, name, slot) if name and '/' not in name else None


def picked(slot):
    """-> (the file's time, the path): what main keeps for the slot. '' : nothing picked, or the file is gone.
    None in place of both while main is writing."""
    path = config_file(slot)
    try:
        with open(path or '', 'rb') as f:
            raw, when = f.read(), os.fstat(f.fileno()).st_mtime_ns
    except OSError:
        return 0, ''
    if not raw:
        return None
    p = raw.split(b'\0')[0].decode('utf-8', 'surrogateescape')
    if not p or '\n' in p or '\r' in p:
        return when, ''
    p = os.path.normpath(os.path.join(CARD, p))
    return when, p if there(p) else ''


def there(p):
    """The file, or the .zip that main's browser went into (its path then goes on behind the .zip)."""
    if os.path.isfile(p):
        return True
    i = p.lower().find('.zip/')
    return i > 0 and os.path.isfile(p[:i + 4])


def say(line):
    """A line to stdout, its bytes as the card has them (a file's name may be in any encoding)."""
    sys.stdout.buffer.write(line.encode('utf-8', 'surrogateescape') + b'\n')
    sys.stdout.buffer.flush()


class Core:
    """The control block: /dev/mem, or the file PND_OSD_MEM names (a test's stand-in, SPAN bytes)."""

    def __init__(self):
        path = os.environ.get('PND_OSD_MEM')
        self.fd = os.open(path or '/dev/mem', os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(self.fd, SPAN, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE,
                           offset=0 if path else CTRL)

    def r32(self, off):
        return struct.unpack_from('<I', self.m, off)[0]

    def w32(self, off, v):
        struct.pack_into('<I', self.m, off, v & 0xFFFFFFFF)

    def r64(self, off):
        return struct.unpack_from('<Q', self.m, off)[0]

    def interface(self):
        """The core's interface level (doc/CORE.md section 6, "Levels"): the word at +0xC0 while it repeats
        the identity's tag and level, else by the tag (the GL core its own level, the ES2 profile 21)."""
        tag, level = self.r32(0x10), self.r32(0x14)
        w = self.r32(0xC0)
        if tag and self.r32(0xC4) == tag and w >> 16 == level & 0xFFFF:
            return w & 0xFFFF
        return level if tag == 0x52444E50 else 21 if tag == 0x32534550 else 0

    def able(self):
        """Does this core take a program's lines? From interface level 22. PND_OSD_FORCE=1: yes."""
        return os.environ.get('PND_OSD_FORCE') == '1' or self.interface() >= NEED

    def put(self, text):
        """The text into the lines' words, then a number the core has not seen. The number is this tool's own
        count, kept above the first character ([15:8] of the first word: the core takes a word's [7:0]), so
        one who writes the mask alone and leaves [23:16] zero costs no put its number (0 is no number)."""
        b = text.encode('ascii') + b'\0'
        b = b.ljust(ROOM + 1, b'\0')              # nothing of older lines behind the end
        num = (self.r64(LINES) >> 8 & 0xFF) % 255 + 1
        for i, c in enumerate(b):
            struct.pack_into('<Q', self.m, LINES + 8 * i, c | (num << 8 if i == 0 else 0))
        for _ in range(3):
            low = self.r32(0x60) if self.r32(0x64) == HIDE else 0      # no tag: another word's leftovers
            self.w32(0x60, (low & 0xFF00FFFF) | num << 16)
            if self.r32(0x64) != HIDE:
                self.w32(0x64, HIDE)
            time.sleep(0.02)                       # a core that only now leaves its reset clears the word
            if self.r32(0x64) == HIDE and self.r32(0x60) >> 16 & 0xFF == num:
                return
        raise OSError('the core keeps clearing the word at +0x60')


def rest_of(args):
    if '--rest' in args:
        i = args.index('--rest')
        t = open(args[i + 1], encoding='ascii').read().strip()
        del args[i:i + 2]
        return ''.join(l.strip() for l in t.splitlines() if l.strip() and not l.startswith('#'))
    return ''


def main():
    args = sys.argv[1:]
    try:
        rest = rest_of(args)
        cmd = args[0] if args else ''
        if cmd == 'clear' and len(args) == 1:
            Core().put(rest)
            return 0
        if cmd not in ('put', 'env', 'wait', 'text') or len(args) < 2:
            sys.stderr.write(__doc__)
            return 2
        entries = parse(args[1])
        text = compose(entries, rest)
        if cmd == 'text':
            print(text)
            print('%d of %d characters' % (len(text), ROOM), file=sys.stderr)
            return 0
        core = Core()
        if cmd == 'put':
            if core.able():
                core.put(text)
            else:
                print('this core shows no lines of a game: every option at its first choice', file=sys.stderr)
                for name, _ in values(entries, 0):
                    print('PND_OSD_%s=0' % name.upper())
                for e in entries:
                    if e[0] == 'file':
                        print('PND_OSD_%s=' % e[1].upper())
                return 0
        if cmd in ('put', 'env'):
            able = core.able()
            for name, v in values(entries, core.r64(0x2010) if able else 0):
                print('PND_OSD_%s=%d' % (name.upper(), v))
            sys.stdout.flush()
            for e in entries:
                if e[0] == 'file':
                    say('PND_OSD_%s=%s' % (e[1].upper(), (picked(e[4]) or (0, ''))[1] if able else ''))
            if able:
                print('PND_OSD_MAP=%s' % table(entries))
                print('PND_OSD_PULSED=0x%016x' % core.r64(0x2018))
            return 0
        # wait: the first change of an option, or an action pressed
        end = time.time() + float(args[2]) if len(args) > 2 else None
        w0, p0 = core.r64(0x2010), core.r64(0x2018)
        v0 = dict(values(entries, w0))
        files = {e[1]: e[4] for e in entries if e[0] == 'file'}
        f0 = {name: picked(slot) or (0, '') for name, slot in files.items()}
        while end is None or time.time() < end:
            w, p = core.r64(0x2010), core.r64(0x2018)
            for e in entries:
                if e[0] == 'act' and (p ^ p0) >> e[3] & 1:
                    print(e[1])
                    return 0
            for name, v in values(entries, w):
                if v != v0[name]:
                    print('%s=%d' % (name, v))
                    return 0
            for name, slot in files.items():
                f = picked(slot)
                if f and f != f0[name]:           # a new pick, also of the same file
                    say('%s=%s' % (name, f[1]))
                    return 0
            time.sleep(0.05)
        return 1
    except Bad as e:
        print('pinedra_osd: %s' % e, file=sys.stderr)
        return 3
    except (OSError, ValueError, UnicodeError) as e:
        print('pinedra_osd: %s' % e, file=sys.stderr)
        return 4


if __name__ == '__main__':
    sys.exit(main())
