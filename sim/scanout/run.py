#!/usr/bin/env python3
"""Run tb_scanout over a set of modes and framebuffer sizes and compare the
output with a reference written from doc/CORE.md §7: every pixel clock's
syncs, data enable, field and colour, run-length encoded.

The reference computes source pixels directly (floor(X * w / 640),
floor(Y * h / lines)), independent of the RTL's stepping; with blend= it
mixes each interlaced line with the output line under it the same way.

  python3 run.py            all cases
  python3 run.py NAME ...   only these

PIX=5 (make PIX=5): the 125 MHz core's scanout, 5 core clocks a 25 MHz period (obj_dir5).
"""
import os
import subprocess
import sys

M = 0xFFFFFFFF
PIX = int(os.environ.get('PIX', '4'))      # core clocks a 25 MHz period
OBJ = 'obj_dir' if PIX == 4 else f'obj_dir{PIX}'

# H: total, sync begin, sync end, half line; V per field: active, total of the
# field of the upper lines (or of every progressive field), sync begin, sync end;
# long lines (one pixel more, at the first pixel of the front porch): k of every
# m lines, counted from the line after a field's active lines, none since
# 2026-11-07 (they made a 15 kHz CRT's vertical edges jagged); pixel clock,
# the refresh expected (Hz, to 0.001)
MODES = {
    '480p':  dict(h=(794, 653, 749, 400), v=(480, 525, 490, 492), il=False, long=(0, 525), clk=25e6, hz=59.974),
    '480i':  dict(h=(794, 664, 722, 397), v=(240, 263, 243, 246), il=True, long=(0, 262), clk=12.5e6, hz=59.974),
    '240p':  dict(h=(796, 664, 722, 397), v=(240, 262, 243, 246), il=False, long=(0, 262), clk=12.5e6, hz=59.937),
    '576i':  dict(h=(800, 666, 725, 400), v=(288, 313, 290, 293), il=True, long=(0, 312), clk=12.5e6, hz=50.000),
    '288p':  dict(h=(801, 666, 725, 400), v=(288, 312, 290, 293), il=False, long=(0, 312), clk=12.5e6, hz=50.018),
}


ORDER = ('480p', '480i', '240p', '576i', '288p')     # the refresh table's entries (cfg_scan)


def scan_entry(ld, nd):
    return ((nd & 0x7F) << 9) | (ld & 0x1FF)


def scanned(mode, args):
    """The mode as a program's refresh table (args['scan'][mode] = (ld, nd)) makes it: ld periods of
    the 25 MHz video clock a line (a pixel at 31 kHz, half of one at 15 kHz, the half waited at the
    line's end), nd lines a field; time added before the syncs, time taken from the front porches
    first, then the back porches."""
    md = dict(MODES[mode])
    ld, nd = args.get('scan', {}).get(mode, (0, 0))
    m31 = md['clk'] == 25e6
    lp = ld if m31 else ld >> 1
    htot, hsb, hse, hhalf = md['h']
    vact, vtot, vsb, vse = md['v']
    # the syncs move by what the front porches give or take: time added all before them, time taken
    # from the front porches as far as they have room (480p 8 pixels and 7 lines, 15 kHz 16 pixels or
    # 18 at 50 Hz and no lines), the rest from the back porches
    hfp = 8 if m31 else (18 if md['v'][0] == 288 else 16)
    vfp = 7 if m31 else 0
    hsh, vsh = max(lp, -hfp), max(nd, -vfp)
    md['h'] = (htot + lp, hsb + hsh, hse + hsh, hhalf if m31 else (htot + lp) >> 1)
    md['v'] = (vact, vtot + nd, vsb + vsh, vse + vsh)
    md['half'] = (not m31) and (ld & 1)
    return md


def timing_key(m31, pal, lines, h, scan):
    """What the scanout's retimed pulse compares from field to field: the mode's line and field
    lengths, the half pixel, 31 kHz, interlace (the reset state is 480p's)."""
    if m31:
        mode = '480p'
    else:
        vact = 288 if pal else 240
        il = lines == 1 or (lines != 2 and h > vact)
        mode = ('576i' if il else '288p') if pal else ('480i' if il else '240p')
    md = scanned(mode, {'scan': scan})
    return (md['h'][0], md['v'][1], bool(md.get('half')), bool(m31), md['il'])


RESET_KEY = (794, 525, False, True, False)


def expected_retimes(args):
    """Pulses over a run: one at each field whose timing differs from the field before, from reset."""
    scan, pal, lines, h = args.get('scan', {}), args.get('pal', 0), args.get('lines', 0), args.get('h', 480)
    m31 = args.get('m31', 1)
    keys = [RESET_KEY]
    if args.get('pre'):
        keys.append(timing_key(1 - m31, pal, lines, h, scan))
    keys.append(timing_key(m31, pal, lines, h, scan))
    return sum(1 for a, b in zip(keys, keys[1:]) if a != b)


def line_clocks(md):
    """A line in core clocks (25 MHz x PIX): PIX a pixel at 31 kHz, 2 PIX at 15 kHz, and the half pixel."""
    k = PIX if md['clk'] == 25e6 else 2 * PIX
    return md['h'][0] * k + (PIX if md.get('half') else 0)


def is_long(md, j):
    k, m = md['long']
    return ((j + 1) * k) // m > (j * k) // m


def field_lines(md, f):
    return md['v'][1] - (1 if md['il'] and f else 0)


def refresh(md):
    """Fields a second: pixels of a frame (both fields when interlaced) over the pixel clock."""
    vact = md['v'][0]
    fields = (0, 1) if md['il'] else (0,)
    px = 0
    for f in fields:
        n = field_lines(md, 1 - f if md['il'] else 0)   # lines from the take that ends field 1 - f
        px += sum(md['h'][0] + is_long(md, j) for j in range(n))
    return md['clk'] * len(fields) / px


def check_rates():
    ok = True
    for name, md in MODES.items():
        hz = refresh(md)
        good = abs(hz - md['hz']) < 0.0005
        ok &= good
        print(f'{name}  {hz:.5f} Hz  {"PASS" if good else "FAIL: not " + str(md["hz"])}')
    return ok

# name: plusargs (m31, pal, lines, w, h, stride, lat, busy), mode expected
CASES = {
    'p480_640x480':   (dict(m31=1, w=640, h=480), '480p'),
    'p480_320x240':   (dict(m31=1, w=320, h=240, stride=1280), '480p'),
    'p480_1024x768':  (dict(m31=1, w=1024, h=768, stride=4096), '480p'),
    'p480_2048_busy': (dict(m31=1, w=2048, h=1536, stride=8192, lat=40, busy=50), '480p'),
    'i480_640x480':   (dict(m31=0, w=640, h=480), '480i'),
    'p240_320x240':   (dict(m31=0, w=320, h=240, stride=1280), '240p'),
    'p240_forced':    (dict(m31=0, lines=2, w=640, h=480), '240p'),
    'i480_forced':    (dict(m31=0, lines=1, w=256, h=192, stride=1024), '480i'),
    'i480_1920x1080': (dict(m31=0, w=1920, h=1080, stride=7680, lat=30, busy=40), '480i'),
    'i576_640x480':   (dict(m31=0, pal=1, w=640, h=480), '576i'),
    'p288_256x192':   (dict(m31=0, pal=1, w=256, h=192, stride=1024), '288p'),
    'p480_odd':       (dict(m31=1, w=333, h=197, stride=1344, base=0x30123440), '480p'),
    'i480_blank':     (dict(m31=0, w=0, h=480), '480i'),
    'switch_to_480i': (dict(m31=0, pre=1), '480i'),
    'switch_to_480p': (dict(m31=1, pre=1), '480p'),
    # the position (steps: 2 pixels right, 1 line down), its ends in every mode
    'p480_pos_rd':    (dict(m31=1, hpos=15, vpos=15), '480p'),
    'p480_pos_lu':    (dict(m31=1, hpos=-16, vpos=-16), '480p'),
    'i480_pos_rd':    (dict(m31=0, hpos=15, vpos=15), '480i'),
    'i480_pos_lu':    (dict(m31=0, hpos=-16, vpos=-16), '480i'),
    'p240_pos_ru':    (dict(m31=0, lines=2, hpos=15, vpos=-16), '240p'),
    'p240_pos_ld':    (dict(m31=0, lines=2, hpos=-16, vpos=15), '240p'),
    'i576_pos_lu':    (dict(m31=0, pal=1, hpos=-16, vpos=-16), '576i'),
    'p288_pos_rd':    (dict(m31=0, pal=1, w=256, h=192, stride=1024, hpos=15, vpos=15), '288p'),
    'i480_pos_small': (dict(m31=0, hpos=-3, vpos=2), '480i'),
    # the interlaced modes' lines mixed with the output line under them (blend 1: three parts to
    # one, 2: half and half): the plain size, other sizes through both steppings, the widest
    # framebuffer it holds for and one too wide (shown unmixed), a slow memory, the position
    # with it; and no mixing where no field alternates
    'i480_mix2':       (dict(m31=0, blend=2), '480i'),
    'i480_mix1':       (dict(m31=0, blend=1), '480i'),
    'i576_mix2':       (dict(m31=0, pal=1, blend=2), '576i'),
    'i576_mix1_small': (dict(m31=0, pal=1, lines=1, w=256, h=192, stride=1024, blend=1), '576i'),
    'i480_mix2_small': (dict(m31=0, lines=1, w=320, h=240, stride=1280, blend=2), '480i'),
    'i480_mix2_odd':   (dict(m31=0, lines=1, w=333, h=197, stride=1344, base=0x30123440, blend=2), '480i'),
    'i480_mix1_tall':  (dict(m31=0, w=800, h=600, stride=3200, blend=1), '480i'),
    'i480_mix2_1024':  (dict(m31=0, w=1024, h=768, stride=4096, blend=2, lat=30, busy=40), '480i'),
    'i480_mix2_wide':  (dict(m31=0, w=1280, h=720, stride=5120, blend=2), '480i'),
    'i480_mix2_busy':  (dict(m31=0, blend=2, lat=40, busy=60), '480i'),
    'i480_mix2_pos':   (dict(m31=0, blend=2, hpos=-7, vpos=5), '480i'),
    'i480_mix3':       (dict(m31=0, blend=3), '480i'),
    'p480_mix2':       (dict(m31=1, blend=2), '480p'),
    'p240_mix2':       (dict(m31=0, lines=2, blend=2), '240p'),
    'switch_480i_mix': (dict(m31=0, pre=1, blend=2), '480i'),
    # a program's refresh (CTRL + 0x70/0x78, cfg_scan; per mode ld video clock periods a line and nd
    # lines a field): every mode with lines longer, shorter, by half pixels at 15 kHz, more and
    # fewer lines; the other modes' entries set to something else each time, so a wrong entry shows
    'scan_p480_5994':  (dict(m31=1, scan={'480p': (5, -3), '480i': (9, 7), '240p': (-11, 13), '576i': (3, 5), '288p': (7, -9)}), '480p'),
    'scan_p480_long':  (dict(m31=1, scan={'480p': (19, 40), '480i': (1, 1)}), '480p'),
    'scan_i480_half':  (dict(m31=0, scan={'480i': (3, 0), '480p': (8, 8), '240p': (2, 2)}), '480i'),
    'scan_i480_neg':   (dict(m31=0, scan={'480i': (-5, -6), '240p': (4, 4)}), '480i'),
    'scan_p240_mk':    (dict(m31=0, lines=2, scan={'240p': (-7, 25), '480i': (6, -6)}), '240p'),
    'scan_p240_ntsc':  (dict(m31=0, lines=2, scan={'240p': (3, -1)}), '240p'),
    'scan_i576':       (dict(m31=0, pal=1, scan={'576i': (2, -4), '288p': (-3, 3)}), '576i'),
    'scan_p288':       (dict(m31=0, pal=1, w=256, h=192, stride=1024, scan={'288p': (-1, 3), '576i': (5, 5)}), '288p'),
    'scan_i480_mixpos': (dict(m31=0, blend=2, hpos=-7, vpos=5, scan={'480i': (7, 4)}), '480i'),
    'scan_p480_pos':   (dict(m31=1, hpos=15, vpos=-16, scan={'480p': (-6, -10)}), '480p'),
    'scan_others_only': (dict(m31=1, scan={'480i': (9, 7), '240p': (-11, 13), '576i': (3, 5), '288p': (7, -9)}), '480p'),
    'scan_switch':     (dict(m31=0, pre=1, scan={'480i': (3, 2), '480p': (5, -3)}), '480i'),
    # lines shortened beyond what the front porch gives (480p: 8 pixels, 15 kHz: 16): the rest from the back porch
    'scan_p480_short': (dict(m31=1, scan={'480p': (-20, -12)}), '480p'),
    'scan_p240_short': (dict(m31=0, lines=2, scan={'240p': (-41, -5)}), '240p'),
}


def hsh(a):
    x = (a * 0x9E3779B1) & M
    x ^= x >> 16
    x = (x * 0x85EBCA6B) & M
    x ^= x >> 13
    return x


def reference(mode, args, nfields, first):
    md = scanned(mode, args)
    htot, hsb, hse, hhalf = md['h']
    vact, vtot, vsb, vse = md['v']
    il = md['il']
    m31 = args.get('m31', 1)
    # the position (doc/CORE.md section 7): the syncs move against the picture; pixels nearer
    # than 2 before or 24 (31 kHz: 16) after the line sync blank, the line before the field
    # sync and the lines after it, and the first lines of a field that follow the field sync
    # by fewer than 8 (31 kHz: 16) lines (counted in the shorter field; interlaced, the sync
    # ends inside its last line, which is not counted)
    dx, dy = 2 * args.get('hpos', 0), args.get('vpos', 0)
    hsb, hse, vsb, vse = hsb - dx, hse - dx, vsb - dy, vse - dy
    hg_b = hsb - 2
    hg_w = max(0, hse + (16 if m31 else 24) - htot)
    vg_b = vsb - 1
    vg_t = max(0, (16 if m31 else 8) - ((vtot - 2 if il else vtot) - vse))
    w, h = args.get('w', 640), args.get('h', 480)
    stride, base = args.get('stride', 2560), args.get('base', 0x30000000)
    blank = w == 0 or h == 0
    vout = 2 * vact if il else vact
    # the mixing: interlaced only, framebuffers up to 1024 wide, 3 is no setting
    blend = args.get('blend', 0)
    if not il or w > 1024 or blend == 3:
        blend = 0
    sxs = [x * w // 640 for x in range(640)]
    runs = []

    def emit(val, n=1):
        if runs and runs[-1][1] == val:
            runs[-1][0] += n
        else:
            runs.append([n, val])

    # the dump runs from a field's first shown pixel to the next one's after nfields fields
    started = False
    f = first
    for fi in range(nfields + 1):
        lines = field_lines(md, f)
        before = field_lines(md, 1 - f if il else 0) - vact   # blank lines of the field before
        for v in range(lines):
            if v < vact and not blank:
                y = (2 * v + f) if il else v
                sy = y * h // vout
                row = base + sy * stride
                # the output line under it, the other field's; the picture's last line has none
                row2 = base + ((y + 1) * h // vout) * stride if y + 1 < vout else row
            xs = list(range(htot))
            if is_long(md, v - vact if v >= vact else before + v):
                xs.insert(641, 640)
            for x in xs:
                de = x < 640 and v < vact and hg_w <= x < hg_b and vg_t <= v < vg_b
                if de and not started:
                    started = True
                if de and fi == nfields:
                    return runs
                if not started:
                    continue
                hs = hsb <= x < hse
                if il:
                    # interlaced (core 1.6.5): the field sync begins and ends with a line sync's
                    # beginning, in the field of the lower lines half a line before that place
                    vsx = hsb - hhalf if f else hsb
                    vs = (v == vsb and x >= vsx) or (vsb < v < vse) or (v == vse and x < vsx)
                else:
                    vs = vsb <= v < vse
                rgb = hsh((row + 4 * sxs[x]) & M) & 0xFFFFFF if de and not blank else 0
                if blend and de and not blank:
                    a, b = hsh((row + 4 * sxs[x]) & M) & 0xFFFFFF, hsh((row2 + 4 * sxs[x]) & M) & 0xFFFFFF
                    wa, wb = (3, 1) if blend == 1 else (2, 2)
                    rgb = sum((((a >> s & 255) * wa + (b >> s & 255) * wb + 2) >> 2) << s for s in (0, 8, 16))
                emit((hs << 27) | (vs << 26) | (de << 25) | ((f if il else 0) << 24) | rgb)
        f = (1 - f) if il else 0
    return runs


def run_case(name, fields=3):
    args, mode = CASES[name]
    out = f'dump_{name}.txt'
    plus = [f'+{k}={v:x}' if k == 'base' else f'+{k}={v}' for k, v in args.items() if k != 'scan']
    plus += [f'+scan{i}={scan_entry(*args["scan"][m]):x}' for i, m in enumerate(ORDER) if m in args.get('scan', {})]
    subprocess.run([f'{OBJ}/Vtb_scanout', f'+out={out}', f'+fields={fields}'] + plus,
                   check=True, stdout=subprocess.DEVNULL)
    got, first, under, hper, vper, retimes, fper = [], None, None, None, None, None, {}
    for line in open(out):
        p = line.split()
        if p[0] == 'first_field':
            first = int(p[1])
        elif p[0] == 'underruns':
            under = int(p[1])
        elif p[0] == 'hper':
            hper = (int(p[1]), int(p[2]))
        elif p[0] == 'vper':
            vper = (int(p[1]), int(p[2]))
        elif p[0] == 'fper':
            fper[int(p[1])] = (int(p[2]), int(p[3]))
        elif p[0] == 'retimed':
            retimes = int(p[1])
        else:
            got.append([int(p[0]), int(p[1], 16)])
    exp = reference(mode, args, fields, first)
    ok = got == exp
    msg = ''
    if not ok:
        for i, (g, e) in enumerate(zip(got, exp)):
            if g != e:
                msg = f'first difference at run {i}: got {g[0]} x {g[1]:07x}, expected {e[0]} x {e[1]:07x}'
                break
        else:
            msg = f'{len(got)} runs, expected {len(exp)}'
    if under:
        ok = False
        msg += f' {under} underruns'
    # the timing in core clocks: every line as long as the mode's, the fields a frame between them
    # (interlaced: two field syncs half a line apart within a line's rounding)
    md = scanned(mode, args)
    lc = line_clocks(md)
    frame = (2 * md['v'][1] - 1 if md['il'] else md['v'][1]) * lc
    t_ok = hper == (lc, lc) and (vper[0] + vper[1] == frame if md['il'] else vper == (frame, frame))
    if md['il']:
        t_ok = t_ok and vper[1] - vper[0] <= 4 * PIX + (PIX if md.get('half') else 0)
    if not t_ok:
        ok = False
        msg += f' timing: lines {hper} clocks (expected {lc}), fields {vper} (frame {frame})'
    # the lines as the framework's analog path takes them (vid_pe, core 1.6.3), at each of the video
    # clock's PIX phases: as long as the scanout's, a half pixel at 15 kHz too
    bad = {p: f for p, f in sorted(fper.items()) if f != (lc, lc)}
    if len(fper) != PIX or bad:
        ok = False
        msg += f' the framework takes lines of {bad or fper} clocks (expected {lc})'
    if retimes != expected_retimes(args):
        ok = False
        msg += f' retimed {retimes} times, expected {expected_retimes(args)}'
    hz = 25e6 * PIX / (frame / (2 if md['il'] else 1))
    print(f'{name:16s} {mode}  first field {first}  {len(got):7d} runs  {hz:8.4f} Hz  {"PASS" if ok else "FAIL " + msg}')
    os.remove(out) if ok else None
    return ok


def main():
    os.chdir(os.path.dirname(os.path.abspath(__file__)))
    names = sys.argv[1:] or list(CASES)
    ok = check_rates()
    ok = all([run_case(n) for n in names]) and ok
    print('ALL PASS' if ok else 'FAILURES')
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
