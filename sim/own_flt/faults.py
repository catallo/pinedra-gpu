#!/usr/bin/env python3
"""faults.py [-j N] [--work DIR] [--list] [number ...] - faults put into copies of section 24's
sources, one at a time, and sim/own_flt's bench (tb_own_flt.sv) run against each: it has to fail.

Every fault gets a copy of fpga/own's sources of its own, one or more pieces of text in it
replaced (each piece has to be there exactly once: a fault that no longer fits the source is an
error here, not a fault "not caught"), and the bench built against the copy and run with one
seed and +first (it ends at its first error). A fault marked OSD (the HDMI overlay's own: the
menu's bits, which this bench checks only as the two lanes against each other) is run against
sim/own_osd's bench instead (one seed). A fault counts as caught when the bench was built, ran
and ended with its own FAIL. The bench has to pass on the sources as they are first
(make -C sim/own_flt). DIR (default $PND_WORK/tmp/flt_faults) takes the
copies, the builds (removed after their run unless --keep) and a log a fault. Three at a time by
default. (The way of sim/own_ar/faults.py.)"""
import argparse
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

WORK = None                             # $PND_WORK, the directory of work files outside the repository
WORK = os.environ.get('PND_WORK', WORK)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
VS, VF, VM, CS, OL = 'vid_scale.sv', 'vid_fetch.sv', 'vid_mask.sv', 'ctl_system.sv', 'osd_layer.sv'

OSD = 'own_osd'

# (what is wrong, [(file, text as it is, text with the fault), ...][, the bench if not this one])
FAULTS = [
    ("the table across read a phase on", [(VS, "hph8 <= hsel[7];", "hph8 <= hsel[7] + 6'd1;")]),
    ("the weights across taken from the table a clock early (not from its register)", [(VS,
        "wh[t] <= h3 ? dbl(htr[t])", "wh[t] <= h3 ? dbl(htab[t])")]),
    ("down the frame not kept within 0 to 255 before across", [(VS, "va[c] <= lim(sA[c]);", "va[c] <= sA[c][15:8] + {7'd0, sA[c][7]};")]),
    ("the rounding's half left out", [(VS, "s[15:8] + {7'd0, s[7]};", "s[15:8];")]),
    ("the place across without the remainder's carry", [(VS,
        "phs   = {2'd0, t_ph} + {1'b0, h_a} + {7'd0, !rbm[14]};", "phs   = {2'd0, t_ph} + {1'b0, h_a};")]),
    ("columns beyond the right edge not kept at the last", [(VS,
        "xs <= !h3 ? {1'b0, p_idx} : (x_t > {1'b0, sw1}) ? sw1 : x_t[11:0];", "xs <= !h3 ? {1'b0, p_idx} : x_t[11:0];")]),
    ("the window not filled at a line's start (shifted in like the others)", [(VS,
        "else if (fill9) begin", "else if (1'b0) begin")]),
    ("down the frame: a frame's first weights begun a clock before their line's memory is known", [(VS,
        "if (fw_n == 6'd5) wk <= 3'd0;", "if (fw_n == 6'd4) wk <= 3'd0;")]),
    ("the five memories' weights one memory round", [(VS, "            wi <= nj5;", "            wi <= (nj5 == 3'd4) ? 3'd0 : nj5 + 3'd1;")]),
    ("between two down the frame: the two lines' weights the other way round", [(VS,
        ": (wka == 3'd0) ? $signed({2'd0, 9'd256 - {1'b0, vw}}) : (wka == 3'd1) ? $signed({3'd0, vw}) : 11'sd0;",
        ": (wka == 3'd1) ? $signed({2'd0, 9'd256 - {1'b0, vw}}) : (wka == 3'd0) ? $signed({3'd0, vw}) : 11'sd0;")]),
    ("nearest and between two down the frame: the weights' memories counted from the line before the place", [(VS,
        "+ {3'd0, uw[10:8]} + 6'd2;", "+ {3'd0, uw[10:8]} + 6'd1;")]),
    ("the menu's bits read the other way round in their byte", [(OL,
        ": {oy[6:3], 8'd0, oy[2:0]};", ": {oy[6:3], 8'd0, ~oy[2:0]};")], OSD),
    ("the menu's memory read at the pixel counter, not at its next value", [(OL,
        ".rce(ce), .ra, .q(q_lit)", ".rce(ce), .ra(ra_q), .q(q_lit)")], OSD),
    ("a window's first place put into the address counter at a line's first pixel, too late for a window that begins there", [(OL,
        "ra_q <= i_de ? ra : ra_l;", "ra_q <= (i_de && !de_q) ? ra_l : ra;")], OSD),
    ("the overlay's turn: the way (the word's bit 1) not taken", [(OL,
        "3'd4: n_rot <= word[1:0];", "3'd4: n_rot <= {1'b0, word[0]};")], OSD),
    ("the overlay's turn kept by a show that does not send it", [(OL,
        "                n_rot  <= 2'd0;\n", "")], OSD),
    ("the turned overlay's lines counted the other way along a video line", [(OL,
        "+ {{6{trn & ~dir}}, trn};", "+ {{6{trn & dir}}, trn};")], OSD),
    ("the turned overlay's columns not counted from the far end where they run up the frame", [(OL,
        "{frr, oy ^ {8{dir}}, {3{~dir}}}", "{frr, oy, {3{~dir}}}")], OSD),
    ("the turned menu on 240 lines: the columns above the frame not gone through", [(OL,
        "gk <= (v_show && trn && ax[15] && y0 == 12'd0) ? 4'd11 : 4'd15;", "gk <= 4'd15;")], OSD),
    ("a turned info box counted from the far edge without its own width", [(OL,
        "c_x <= {1'b0, n_x} + ((n_rot == 2'd3) ? {4'd0, n_iw} : 13'd0);", "c_x <= {1'b0, n_x};")], OSD),
    ("a turned info box counted from the far edge without its own height", [(OL,
        "c_y <= {1'b0, n_y} + ((n_rot == 2'd1) ? {4'd0, n_ih} : 13'd0);", "c_y <= {1'b0, n_y};")], OSD),
    ("the turned overlay on a 15 kHz picture: 2 pixels a line of it, as square pixels would have", [(OL,
        "fh_n = !trn ? hm : flat ? 3'd4 :", "fh_n = !trn ? hm : flat ? 3'd2 :")], OSD),
    ("the turned overlay's two sizes not changed over", [(OL,
        "+ {2'd0, vn[0]} : vn;", "+ {2'd0, vn[0]} : hm;")], OSD),
    ("the turned overlay on a picture of doubled pixels: as many lines as on square ones", [(OL,
        "slim ? (hm[2] ? 3'd7 : {hm[1:0], 1'b0}) : hm;", "hm;")], OSD),
    ("the second lane's lit bit a clock late", [(OL, "lit <= q_lit; litx <= q_lit;", "lit <= q_lit; litx <= lit;")], OSD),
    ("the second lane's window flag a pixel early", [(OL, "w2 <= w1; w2x <= w1;", "w2 <= w1; w2x <= win;")]),
    ("the reader: the row's offset not given", [(VF, "lb_off[slot * 2 +: 2] <= acc[3:2];", "lb_off[slot * 2 +: 2] <= 2'd0;")]),
    ("the scaler: one memory's row offset taken for all", [(VS,
        "ra[s] <= xs[10:0] + {9'd0, lb_off[s * 2 +: 2]};", "ra[s] <= xs[10:0] + {9'd0, lb_off[1:0]};")]),
    ("the reader: the lines not counted from two above", [(VF,
        "(cand[11:1] == 11'd0) ? 12'd0 : (cand >= h2) ? h1 : cand - 12'd2;", "(cand > h1) ? h1 : cand;")]),
    ("the tables' power-up content: taps 1 and 2 the other way round", [(CS,
        "t_wd  <= ((ti_n[1:0] == 2'd1 && !ti_n[7]) || (ti_n[1:0] == 2'd2 && ti_n[7])) ? 10'd128 : 10'd0;",
        "t_wd  <= ((ti_n[1:0] == 2'd2 && !ti_n[7]) || (ti_n[1:0] == 2'd1 && ti_n[7])) ? 10'd128 : 10'd0;")]),
    ("0x2A: the address's bits one off", [(CS, "t_wa <= ta[8:0];", "t_wa <= ta[9:1];")]),
    ("0x3E: the entries not counted from 0 in each transaction", [(CS, "if (ctl_idx == 11'd0) m_n <= 9'd0;", "if (1'b0) m_n <= 9'd0;")]),
    ("the mask turned the other way (column x, row y)", [(VM, "ma <= turn ? {nx, ny} : {ny, nx};", "ma <= {ny, nx};")]),
    ("the mask doubled down the frame only", [(VM, "if (!dbl || hx) nx = (ux == lx) ? 4'd0 : ux + 4'd1;", "nx = (ux == lx) ? 4'd0 : ux + 4'd1;")]),
    ("the mask rounding up", [(VM, "div16 = (x[12] != 1'b0) ? 8'd255 : x[11:4];", "div16 = (x[12] != 1'b0 || x[11:4] == 8'hFF) ? 8'd255 : x[11:4] + {7'd0, x[3:0] != 4'd0};")]),
    ("the menu over the masked picture: the picture itself in the second lane", [(OL, "o_rgbx <= !w2x ? i_rgbx", "o_rgbx <= !w2x ? rgb2")]),
]

KEEP = False


def one(idx, work):
    what, edits = FAULTS[idx][:2]
    bench = FAULTS[idx][2] if len(FAULTS[idx]) > 2 else 'own_flt'
    tb = 'Vtb_' + bench
    d = os.path.join(work, '%02d' % (idx + 1))
    shutil.rmtree(d, ignore_errors=True)
    own = os.path.join(d, 'own')
    os.makedirs(own)
    src = os.path.join(ROOT, 'fpga', 'own')
    for f in os.listdir(src):
        if f.endswith('.sv'):
            shutil.copy(os.path.join(src, f), own)
    for f, old, new in edits:
        p = os.path.join(own, f)
        t = open(p).read()
        if t.count(old) != 1:
            return idx, 'THE FAULT DOES NOT FIT THE SOURCE (%s: %d places)' % (f, t.count(old))
        open(p, 'w').write(t.replace(old, new))
    simdir = os.path.join(ROOT, 'sim', bench)
    obj = os.path.join(d, 'obj')
    cmd = ['make', '-C', simdir, 'run', 'SEEDS=1', 'OWN=' + own, 'OBJ=' + os.path.relpath(obj, simdir)]
    if bench == 'own_flt':
        cmd.insert(5, 'ARGS=+first')
    with open(os.path.join(d, 'log.txt'), 'w') as log:
        log.write('%s\n%s\n' % (what, ' '.join(cmd)))
        log.flush()
        r = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT)
    out = open(os.path.join(d, 'log.txt'), errors='replace').read()
    built = os.path.exists(os.path.join(obj, tb))
    if not KEEP:
        shutil.rmtree(obj, ignore_errors=True)
    if not built:
        return idx, 'NOT BUILT (see %s/log.txt)' % d
    if r.returncode == 0:
        return idx, 'NOT CAUGHT'
    if 'FAIL' not in out:
        return idx, 'ended with an error that is not the bench\'s FAIL (see %s/log.txt)' % d
    first = [l for l in out.splitlines() if l.startswith('ERROR')]
    return idx, 'caught: ' + (first[0][:150] if first else 'FAIL')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-j', type=int, default=3)
    ap.add_argument('--work', default=os.path.join(WORK, 'tmp', 'flt_faults') if WORK else None,
                    help='the directory of the copies and builds (default $PND_WORK/tmp/flt_faults)')
    ap.add_argument('--list', action='store_true')
    ap.add_argument('--keep', action='store_true', help='keep every build')
    ap.add_argument('numbers', nargs='*', type=int)
    a = ap.parse_args()
    global KEEP
    KEEP = a.keep
    which = [n - 1 for n in a.numbers] or list(range(len(FAULTS)))
    if a.list:
        for i in which:
            print('%2d  %s%s' % (i + 1, FAULTS[i][0], ' (own_osd)' if len(FAULTS[i]) > 2 else ''))
        return
    if not a.work:
        ap.error('give --work DIR or set PND_WORK')
    os.makedirs(a.work, exist_ok=True)
    bad = 0
    with ThreadPoolExecutor(a.j) as ex:
        for idx, res in ex.map(lambda i: one(i, a.work), which):
            print('%2d  %-72s %s' % (idx + 1, FAULTS[idx][0], res), flush=True)
            if not res.startswith('caught'):
                bad += 1
    print('%d faults, %d not caught' % (len(which), bad))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
