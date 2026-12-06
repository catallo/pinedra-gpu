#!/usr/bin/env python3
"""faults.py [-j N] [--work DIR] [--list] [number ...] - doc/FRAMEWORK_INTERFACE.md section
20.2's last point: faults put into copies of the sources, one at a time, and the bench that has
to fail for each. Since 2026-11-30 also faults of section 26 ("Full screen": no ratio reported).

Every fault gets a copy of fpga/own's sources of its own, one or more pieces of text in it
replaced (each piece has to be there exactly once: a fault that no longer fits the source is an
error here, not a fault "not caught"), and the bench named with it built against the copy:

    vid   make -C sim/own_ar vid    (the HDMI picture's stages: three outputs side by side)
    top   make -C sim/own_ar top    (the whole framework: main's question, the pins)

A fault counts as caught when the bench was built, ran and ended with its own FAIL. The benches
have to pass on the sources as they are first (make -C sim/own_ar). Run from anywhere; DIR
(default $PND_WORK/tmp/ar_faults) takes the copies, the builds (removed
after their run unless --keep) and a log a fault. Three at a time by default: a build takes a
gigabyte of memory or more. (The way of sim/own_yc/faults.py.)"""
import argparse
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

WORK = None                             # $PND_WORK, the directory of work files outside the repository
WORK = os.environ.get('PND_WORK', WORK)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
VG, TOP = 'vid_geom.sv', 'pinedra_top.sv'

# the pieces of text more than one fault changes
HALF = "wire half = {1'b0, w} > {h, 1'b0};"
TAKE = "            ry <= ay;                                // register of its own before anything is made of it"
# the fit made with twice the width to the height: width = ah * 2w / h, height = aw * h / 2w
WIDE = [
    (VG, "            d_num <= {8'd0, prod};\n            d_den <= {1'b0, ry};",
         "            d_num <= (ry != f_h) ? {7'd0, prod, 1'b0} : {8'd0, prod};\n            d_den <= {1'b0, f_h};"),
    (VG, "            mb    <= ry;", "            mb    <= f_h;"),
    (VG, "            d_num <= {8'd0, prod};                   // aw * ay\n            d_den <= {1'b0, f_w};",
         "            d_num <= {8'd0, prod};\n            d_den <= (ry != f_h) ? {f_w, 1'b0} : {1'b0, f_w};"),
    (TOP, ".ar_x(i_ax), .ar_y(i_ay),", ".ar_x(i_ay != i_h ? {i_w[10:0], 1'b0} : i_w), .ar_y(i_h),"),
]
# section 26: the top level's ratio for main, and where the level goes
AX = "        i_ax   <= q_fill ? 12'd0 : q_w;"
AY = "        i_ay   <= q_fill ? 12'd0 : c_ay;"

# (what is wrong, bench, [(file, text as it is, text with the fault), ...])
FAULTS = [
    # ---- section 20.2's own list
    ("the limit one off: from w >= 2 * h on", 'vid', [(VG, HALF, "wire half = {1'b0, w} >= {h, 1'b0};")]),
    ("the limit one off: from w >= 2 * h on", 'top', [(VG, HALF, "wire half = {1'b0, w} >= {h, 1'b0};")]),
    ("the limit one off: only from w > 2 * h + 1 on", 'vid', [(VG, HALF, "wire half = {1'b0, w} > {h, 1'b1};")]),
    ("the limit one off: only from w > 2 * h + 1 on", 'top', [(VG, HALF, "wire half = {1'b0, w} > {h, 1'b1};")]),
    ("the ratio by the rule in main's answer alone: the fit by the framebuffer's own shape", 'vid',
        [(VG, "ry <= ay;", "ry <= f_h;")]),
    ("the ratio by the rule in main's answer alone: the fit by the framebuffer's own shape", 'top',
        [(VG, "ry <= ay;", "ry <= f_h;")]),
    ("the ratio by the rule in the fit alone: main told the framebuffer's own shape", 'top',
        [(TOP, AY, "        i_ay   <= q_fill ? 12'd0 : q_h;")]),
    ("the width doubled instead of the height (1280 : 240), in the fit and in main's answer", 'vid', WIDE),
    ("the width doubled instead of the height (1280 : 240), in the fit and in main's answer", 'top', WIDE),
    ("the reader given the doubled height for the framebuffer's (the top level's wiring)", 'top', [(TOP,
        "vid_fetch u_fetch (.clk(clk_user), .rst(g0_rst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,",
        "vid_fetch u_fetch (.clk(clk_user), .rst(g0_rst), .f_base, .f_stride, .f_w, .f_h(i_ay), .fl, .want, .wt,")]),
    ("the frame's height itself doubled, for the reader and the steps down", 'vid', [(VG, TAKE, "            ry <= ay; f_h <= ay;")]),
    ("the frame's height itself doubled, for the reader and the steps down", 'top', [(VG, TAKE, "            ry <= ay; f_h <= ay;")]),
    # ---- what the design invites
    ("the steps down made from the doubled height (the reader has the framebuffer's)", 'vid', [
        (VG, "                d_num <= {15'd0, f_h, 6'd0};", "                d_num <= {15'd0, ry, 6'd0};"),
        (VG, "                d_num <= {1'b0, f_h, 20'd0};", "                d_num <= {1'b0, ry, 20'd0};")]),
    ("the ratio's height halved where it is to be doubled (640 : 120, the shape of 1280 : 240)", 'vid',
        [(VG, "assign ay = half ? {h[10:0], 1'b0} : h;", "assign ay = half ? {1'b0, h[11:1]} : h;")]),
    ("the ratio's height halved where it is to be doubled (640 : 120, the shape of 1280 : 240)", 'top',
        [(VG, "assign ay = half ? {h[10:0], 1'b0} : h;", "assign ay = half ? {1'b0, h[11:1]} : h;")]),
    ("twice the height for every framebuffer", 'vid', [(VG, HALF, "wire half = 1'b1;")]),
    ("twice the height for every framebuffer", 'top', [(VG, HALF, "wire half = 1'b1;")]),
    ("the fit's ratio taken with the frame's set, from the framebuffer of the frame before", 'vid', [
        (VG, TAKE, ""),
        (VG, "            ok       <= 1'b0;\n            f_base   <= fb_base;",
             "            ok       <= 1'b0;\n            ry       <= ay;\n            f_base   <= fb_base;")]),
    ("the fit's ratio taken with the frame's set, from the framebuffer of the frame before", 'top', [
        (VG, TAKE, ""),
        (VG, "            ok       <= 1'b0;\n            f_base   <= fb_base;",
             "            ok       <= 1'b0;\n            ry       <= ay;\n            f_base   <= fb_base;")]),
    ("main told the ratio's height as the framebuffer's (P4)", 'top', [(TOP,
        ".fb_w(i_w), .fb_h(i_h), .fb_base", ".fb_w(i_w), .fb_h(i_ay), .fb_base")]),
    # ---- section 26: "Full screen", no ratio reported
    ("\"Full screen\": P0 still the width", 'top', [(TOP, AX, "        i_ax   <= q_w;")]),
    ("\"Full screen\": P1 still the ratio's height", 'top', [(TOP, AY, "        i_ay   <= c_ay;")]),
    ("\"Full screen\": the \"size in pixels\" bit set with it", 'top', [(TOP, ".ar_px(1'b0)", ".ar_px(q_fill)")]),
    ("\"Full screen\": the size (P3, P4) given as 0 too", 'top', [
        (TOP, "        i_w    <= q_w;\n        i_h    <= q_h;",
              "        i_w    <= q_fill ? 12'd0 : q_w;\n        i_h    <= q_fill ? 12'd0 : q_h;")]),
    ("\"Full screen\": the fit not told (main told no ratio, the picture by the ratio)", 'top',
        [(TOP, ".free_scale, .fill(q_fill), .flt(", ".free_scale, .fill(1'b0), .flt(")]),
    ("\"Full screen\": the fit ignores it", 'vid', [(VG, "fr       <= free_scale | fill;", "fr       <= free_scale;")]),
    ("\"Full screen\": the fit ignores it", 'top', [(VG, "fr       <= free_scale | fill;", "fr       <= free_scale;")]),
    ("\"Full screen\": the fit by it, from the frame before", 'vid', [
        (VG, "fr       <= free_scale | fill;", "fr       <= free_scale | fr_n;\n            fr_n     <= fill;"),
        (VG, "    logic        rep, fr, fl;", "    logic        rep, fr, fl, fr_n;")]),
    ("\"Full screen\": its change no new mode for main", 'top', [(TOP, ".fill(q_fill), .hold(sel_ctl)", ".fill(1'b0), .hold(sel_ctl)")]),
]

KEEP = False

BENCH = {
    'vid': (['vid', 'ARGS=+first'], 'Vtb_own_ar'),
    'top': (['top'], 'top/Vtb_own_ar_top'),
}


def one(idx, work):
    what, bench, edits = FAULTS[idx]
    d = os.path.join(work, '%02d' % (idx + 1))
    shutil.rmtree(d, ignore_errors=True)
    own = os.path.join(d, 'own')
    os.makedirs(own)
    src = os.path.join(ROOT, 'fpga', 'own')
    for f in os.listdir(src):
        if f.endswith('.sv') or f.endswith('.py'):
            shutil.copy(os.path.join(src, f), own)
    for f, old, new in edits:
        p = os.path.join(own, f)
        t = open(p).read()
        if t.count(old) != 1:
            return idx, 'THE FAULT DOES NOT FIT THE SOURCE (%s: %d places)' % (f, t.count(old))
        open(p, 'w').write(t.replace(old, new))
    args, binary = BENCH[bench]
    simdir = os.path.join(ROOT, 'sim', 'own_ar')
    obj = os.path.join(d, 'obj')
    cmd = ['make', '-C', simdir] + args + ['OWN=' + own, 'OBJ=' + os.path.relpath(obj, simdir)]
    with open(os.path.join(d, 'log.txt'), 'w') as log:
        log.write('%s\n%s\n' % (what, ' '.join(cmd)))
        log.flush()
        r = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT)
    out = open(os.path.join(d, 'log.txt'), errors='replace').read()
    built = os.path.exists(os.path.join(obj, binary))
    if not KEEP:
        shutil.rmtree(obj, ignore_errors=True)       # a build is 50 MB and more; the log stays
    if not built:
        return idx, 'NOT BUILT (see %s/log.txt)' % d
    if r.returncode == 0:
        return idx, 'NOT CAUGHT'
    if 'FAIL' not in out:
        return idx, 'ended with an error that is not the bench\'s FAIL (see %s/log.txt)' % d
    first = [l for l in out.splitlines() if l.startswith('ERROR')]
    return idx, 'caught: ' + (first[0][:170] if first else 'FAIL')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-j', type=int, default=3)
    ap.add_argument('--work', default=os.path.join(WORK, 'tmp', 'ar_faults') if WORK else None,
                    help='the directory of the copies and builds (default $PND_WORK/tmp/ar_faults)')
    ap.add_argument('--list', action='store_true')
    ap.add_argument('--keep', action='store_true', help='keep every build')
    ap.add_argument('numbers', nargs='*', type=int)
    a = ap.parse_args()
    global KEEP
    KEEP = a.keep
    which = [n - 1 for n in a.numbers] or list(range(len(FAULTS)))
    if a.list:
        for i in which:
            print('%2d  %-4s %s' % (i + 1, FAULTS[i][1], FAULTS[i][0]))
        return
    if not a.work:
        ap.error('give --work DIR or set PND_WORK')
    os.makedirs(a.work, exist_ok=True)
    bad = 0
    with ThreadPoolExecutor(a.j) as ex:
        for idx, res in ex.map(lambda i: one(i, a.work), which):
            print('%2d  %-4s %-88s %s' % (idx + 1, FAULTS[idx][1], FAULTS[idx][0], res), flush=True)
            if not res.startswith('caught'):
                bad += 1
    print('%d faults, %d not caught' % (len(which), bad))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
