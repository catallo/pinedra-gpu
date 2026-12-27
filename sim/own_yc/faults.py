#!/usr/bin/env python3
"""faults.py [-j N] [--work DIR] [--list] [number ...] - doc/FRAMEWORK_INTERFACE.md section
19.6, point 8: faults put into copies of the sources, one at a time, and the bench that has to
fail for each.

Every fault gets a copy of fpga/own's sources of its own, one or more pieces of text in it
replaced (each piece has to be there exactly once: a fault that no longer fits the source is an
error here, not a fault "not caught"), and the bench named with it built against the copy:

    yc    make -C sim/own_yc main    (the encoder with its two outputs, k as it is)
    ycp   the same with +pins        (the carrier judged by the pins alone)
    hot   make -C sim/own_yc hot     (the same with k beyond what fits)
    ctl   make -C sim/own_ctl        (the word bus and the command parts)
    top   make -C sim/own_top        (the whole framework)

A fault counts as caught when the bench was built, ran and ended with its own FAIL. The benches
have to pass on the sources as they are first (make -C sim/own_yc, own_ctl, own_top). Run from
anywhere; DIR (default $PND_WORK/tmp/yc_faults) takes the copies, the
builds (removed after their run unless --keep) and a log a fault. Three at a time by default:
a build takes a gigabyte of memory or more."""
import argparse
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

WORK = None                             # $PND_WORK, the directory of work files outside the repository
WORK = os.environ.get('PND_WORK', WORK)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
YC, DV, CS, CC, TOP, PY = 'yc_enc.sv', 'dv_out.sv', 'ctl_system.sv', 'ctl_core.sv', 'pinedra_top.sv', 'mk_yc_sin.py'

# (what is wrong, bench, [(file, text as it is, text with the fault), ...])
FAULTS = [
    # ---- the encoder: section 19.6's own list
    ("V with the wrong sign", 'yc', [(YC,
        "cos4 <= (q2[1] ^ q2[0] ^ (pal_r & sw3)) ?",
        "cos4 <= (~q2[1] ^ q2[0] ^ (pal_r & sw3)) ?")]),
    ("NTSC's burst a quarter cycle off (on the V axis)", 'yc', [(YC,
        "u4   <= bst3 ? (pal_r ? UB_P : UB_N) : p_u[23:11];\n        v4   <= bst3 ? (pal_r ? VB_P : 13'sd0) : p_v[23:11];",
        "u4   <= bst3 ? (pal_r ? UB_P : 13'sd0) : p_u[23:11];\n        v4   <= bst3 ? (pal_r ? VB_P : UB_N) : p_v[23:11];")]),
    ("PAL's sign changing every second line", 'yc', [
        (YC, "logic        sw, sw2, sw3;", "logic        sw, sw2, sw3, swx;"),
        (YC, "if (i_hs && !hs_d[0]) sw <= ~sw;", "if (i_hs && !hs_d[0]) begin swx <= ~swx; if (swx) sw <= ~sw; end")]),
    ("the carrier's phase set back at every horizontal sync", 'yc', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) ph <= (i_hs && !hs_d[0]) ? 40'd0 : ph + inc_r;")]),
    ("the carrier's phase set back at every vertical sync", 'yc', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) ph <= (i_vs && !vs_d[0]) ? 40'd0 : ph + inc_r;")]),
    ("k for the burst but not for the picture's colour", 'yc', [
        (YC, "KU_B = 18'((K * U_B + 512) / 1024);", "KU_B = 18'(U_B);"),
        (YC, "KU_R = 18'((K * U_R + 512) / 1024);", "KU_R = 18'(U_R);"),
        (YC, "KV_R = 18'((K * V_R + 512) / 1024);", "KV_R = 18'(V_R);"),
        (YC, "KV_B = 18'((K * V_B + 512) / 1024);", "KV_B = 18'(V_B);")]),
    ("red and green swapped (S-Video)", 'yc', [(YC,
        ": {lim(c_s[25:15]), y_r[12] ? 8'd255 : y_r[11:4], 8'd0};",
        ": {y_r[12] ? 8'd255 : y_r[11:4], lim(c_s[25:15]), 8'd0};")]),
    # ---- the encoder: what the design invites
    ("NTSC's burst the carrier itself, not turned round", 'yc', [(YC,
        "UB_N = 13'(-BN);", "UB_N = 13'(BN);")]),
    ("PAL's burst swinging against the line's sign", 'yc', [(YC,
        "VB_P = 13'(BP);", "VB_P = 13'(-BP);")]),
    ("PAL's burst with NTSC's height", 'yc', [(YC,
        "localparam int BP = (K * BURST_P * 11585 / 512 + 511) / 1023;",
        "localparam int BP = (K * BURST_N * 11585 / 512 + 511) / 1023;")]),
    ("PAL's sign set back at the vertical sync", 'yc', [(YC,
        "if (i_hs && !hs_d[0]) sw <= ~sw;",
        "if (i_vs && !vs_d[0]) sw <= 1'b0; else if (i_hs && !hs_d[0]) sw <= ~sw;")]),
    ("the burst a clock early (the count from 1)", 'yc', [(YC,
        "if (hs_d[0]) n <= 11'd0;", "if (hs_d[0]) n <= 11'd1;")]),
    ("the burst not cut at the picture", 'yc', [(YC,
        "wire in_burst = !hs_d[0] && !de_d[0] && !n[10]", "wire in_burst = !hs_d[0] && !n[10]")]),
    ("the burst without its end", 'yc', [(YC,
        "&& n[9:0] >= {3'd0, first_r} && n[9:0] <= last_r;", "&& n[9:0] >= {3'd0, first_r};")]),
    ("the burst's first clock taken from the low bits of its place", 'yc', [(YC,
        "first_r <= burst[16:10];", "first_r <= burst[6:0];")]),
    ("the increment's low byte left out", 'yc', [(YC,
        "inc_r   <= inc;", "inc_r   <= {inc[39:8], 8'd0};")]),
    ("the carrier standing while the encoder is off", 'yc', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) if (on_r) ph <= ph + inc_r;")]),
    ("sine and cosine swapped", 'yc', [
        (YC, "wire signed [23:0] m_us = u4 * sin4;", "wire signed [23:0] m_us = u4 * cos4;"),
        (YC, "wire signed [23:0] m_vc = v4 * cos4;", "wire signed [23:0] m_vc = v4 * sin4;")]),
    ("the cosine running the wrong way down the table", 'yc', [(YC,
        ".addr_b(ph[38] ? ph[37:28] : ~ph[37:28]), .q_b(c_mag)",
        ".addr_b(ph[38] ? ~ph[37:28] : ph[37:28]), .q_b(c_mag)")]),
    ("the sine's sign a clock early", 'yc', [(YC,
        "sin4 <= q2[1] ? -$signed({1'b0, s_mag}) : $signed({1'b0, s_mag});",
        "sin4 <= q1[1] ? -$signed({1'b0, s_mag}) : $signed({1'b0, s_mag});")]),
    ("the horizontal sync a clock ahead of the colours", 'yc', [(YC,
        "assign o_hs  = on_r ? hs_d[5] : i_hs;", "assign o_hs  = on_r ? hs_d[4] : i_hs;")]),
    ("the data enable not waiting with the colours", 'yc', [(YC,
        "assign o_de  = on_r ? de_d[5] : i_de;", "assign o_de  = i_de;")]),
    ("the luma a clock behind the colour", 'yc', [
        (YC, "logic [11:0] y4, y5;", "logic [11:0] y4, y5, y5x;"),
        (YC, "y5  <= y4;", "y5x <= y4; y5 <= y5x;")]),
    ("colours outside the picture not taken for black", 'yc', [(YC,
        "{r1, g1, b1} <= i_de ? i_rgb : 24'd0;", "{r1, g1, b1} <= i_rgb;")]),
    ("composite not halved", 'yc', [(YC,
        "lim({c_c[25], c_c[25:16]})", "lim(c_c[25:15])")]),
    ("composite without the rounding's half", 'yc', [(YC,
        "+ 26'd4227072;", "+ 26'd4194304;")]),
    ("S-Video's colour signal without the rounding's half", 'yc', [(YC,
        "wire [25:0] c_s = {mix[24], mix} + 26'd4210688;", "wire [25:0] c_s = {mix[24], mix} + 26'd4194304;")]),
    ("S-Video's luma without the rounding's half", 'yc', [(YC,
        "wire [12:0] y_r = {1'b0, y5} + 13'd8;", "wire [12:0] y_r = {1'b0, y5};")]),
    ("composite's red not still", 'yc', [(YC,
        "e6 <= cvbs_r ? {8'd0, lim({c_c[25], c_c[25:16]}), 8'd0}",
        "e6 <= cvbs_r ? {lim(c_s[25:15]), lim({c_c[25], c_c[25:16]}), 8'd0}")]),
    ("off: the vertical sync still through the encoder's six clocks", 'yc', [(YC,
        "assign o_vs  = on_r ? vs_d[5] : i_vs;", "assign o_vs  = vs_d[5];")]),
    ("off: the colours black outside the picture", 'yc', [(YC,
        "assign o_rgb = on_r ? e6 : i_rgb;", "assign o_rgb = on_r ? e6 : i_de ? i_rgb : 24'd0;")]),
    ("on with composite's bit alone (P0 bit 0 clear)", 'yc', [(YC,
        "on_r    <= on;", "on_r    <= on | cvbs;")]),
    ("the strongest colours wrapping where k does not fit", 'hot', [(YC,
        "lim = v[10] ? 8'd0 : (v[9:8] != 2'd0) ? 8'd255 : v[7:0];", "lim = v[7:0];")]),
    ("the sine's table without its half step", 'yc', [(PY,
        "math.sin((i + 0.5) * math.pi / (2 * WORDS))", "math.sin(i * math.pi / (2 * WORDS))")]),
    # ---- the carrier by the pins alone (the phase register not looked at)
    ("the carrier's phase set back at every horizontal sync, by the pins alone", 'ycp', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) ph <= (i_hs && !hs_d[0]) ? 40'd0 : ph + inc_r;")]),
    ("the carrier's phase set back at every vertical sync, by the pins alone", 'ycp', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) ph <= (i_vs && !vs_d[0]) ? 40'd0 : ph + inc_r;")]),
    ("the carrier standing while the encoder is off, by the pins alone", 'ycp', [(YC,
        "always_ff @(posedge clk) ph <= ph + inc_r;",
        "always_ff @(posedge clk) if (on_r) ph <= ph + inc_r;")]),
    ("the sum of the two products without its sign", 'yc', [(YC,
        "mix <= {m_us[23], m_us} + {m_vc[23], m_vc};", "mix <= {1'b0, m_us} + {1'b0, m_vc};")]),
    # ---- direct video
    ("off: direct video's colours through the encoder's register", 'yc', [(DV,
        "else if (ce) o_rgb <= de ? rgb : 24'd0;", "else if (ce) o_rgb <= de ? rgb_q : 24'd0;")]),
    ("direct video with the encoder on: black where data enable is low", 'yc', [(DV,
        "if (enc)     o_rgb <= (ce && ce_q) ? rgb : rgb_q;",
        "if (enc)     o_rgb <= !de ? 24'd0 : (ce && ce_q) ? rgb : rgb_q;")]),
    ("direct video with the encoder on: a sample a pixel", 'yc', [(DV,
        "if (enc)     o_rgb <= (ce && ce_q) ? rgb : rgb_q;",
        "if (enc)     begin if (ce) o_rgb <= rgb; end")]),
    ("direct video with the encoder on: the colours a clock ahead of the syncs at 15 kHz", 'yc', [(DV,
        "if (enc)     o_rgb <= (ce && ce_q) ? rgb : rgb_q;",
        "if (enc)     o_rgb <= rgb;")]),
    # ---- the command
    ("0x41: the increment's top byte from P3's high byte", 'ctl', [(CS,
        "11'd4: yc_inc[39:32] <= w[7:0];", "11'd4: yc_inc[39:32] <= w[15:8];")]),
    ("0x41: the increment's two low words the other way round", 'ctl', [
        (CS, "11'd2: yc_inc[15:0]  <= w;", "11'd2: yc_inc[31:16] <= w;"),
        (CS, "11'd3: yc_inc[31:16] <= w;", "11'd3: yc_inc[15:0]  <= w;")]),
    ("0x41: P0 = 0 clearing the increment", 'ctl', [(CS,
        "11'd1: yc_p0 <= w[2:0];", "11'd1: begin yc_p0 <= w[2:0]; if (!w[0]) yc_inc <= 40'd0; end")]),
    ("0x41: the burst's top bit from P6", 'ctl', [(CS,
        "11'd6: yc_bst[16]    <= w[0];", "11'd7: yc_bst[16]    <= w[0];")]),
    ("0x41: the burst's place only with all of P4 and P5 (P5's high bits not ignored)", 'ctl', [(CS,
        "11'd6: yc_bst[16]    <= w[0];", "11'd6: yc_bst[16]    <= |w;")]),
    ("0x41: P0's bit 3 taken for the encoder's switch", 'ctl', [(CS,
        "11'd1: yc_p0 <= w[2:0];", "11'd1: yc_p0 <= {w[2:1], w[0] | w[3]};")]),
    ("0x41: the encoder on after a reset of the link", 'ctl', [(CS,
        "            yc_p0 <= 3'd0;\n", "")]),
    ("0x41 taken by the whole command word (a high byte: not this command)", 'ctl', [(CS,
        "8'h41: case (ctl_idx)", "8'h41: if (ctl_cmd[15:8] == 8'd0) case (ctl_idx)")]),
    ("the measurements' W19 and W20 answering the field's time", 'ctl', [
        (CC, "wire       v_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd18;", "wire       v_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd20;"),
        (CC, "wire [511:0] vm = {224'd0, vmeas};", "wire [511:0] vm = {192'd0, vmeas[143:112], vmeas};")]),
    ("the measurements' W19 and W20 answering the field's time (the whole framework)", 'top', [
        (CC, "wire       v_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd18;", "wire       v_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd20;"),
        (CC, "wire [511:0] vm = {224'd0, vmeas};", "wire [511:0] vm = {192'd0, vmeas[143:112], vmeas};")]),
    # ---- the top level's wiring
    ("the encoder on while the analog pins show the scaler's picture", 'top', [(TOP,
        "yc_on   <= yc_p0[0] & ~(cfg[2] | cfg[12]);", "yc_on   <= yc_p0[0];")]),
    ("YPbPr not giving way to the encoder", 'top', [(TOP,
        "ypbpr_a <= cfg[5] & ~(yc_p0[0] & ~(cfg[2] | cfg[12]));", "ypbpr_a <= cfg[5];")]),
    ("composite's and PAL's bits crossed", 'top', [(TOP,
        ".cvbs(yc_p0[1]), .pal(yc_p0[2])", ".cvbs(yc_p0[2]), .pal(yc_p0[1])")]),
    ("the increment's top byte not connected", 'top', [(TOP,
        ".inc(yc_inc), .burst(yc_bst),", ".inc({8'd0, yc_inc[31:0]}), .burst(yc_bst),")]),
    ("the burst's place a bit off", 'top', [(TOP,
        ".inc(yc_inc), .burst(yc_bst),", ".inc(yc_inc), .burst({yc_bst[15:0], 1'b0}),")]),
    ("direct video not told of the encoder", 'top', [(TOP,
        ".enc(y_enc), .o_rgb(d_rgb)", ".enc(1'b0), .o_rgb(d_rgb)")]),
    ("direct video taken ahead of the encoder", 'top', [(TOP,
        "dv_out u_dv (.clk(clk_vid), .ce(ce_vid), .rgb(y_rgb), .hs(y_hs), .vs(y_vs), .de(y_de), .csync(cfg[3]),",
        "dv_out u_dv (.clk(clk_vid), .ce(ce_vid), .rgb(a_rgb), .hs(a_hs), .vs(a_vs), .de(a_de), .csync(cfg[3]),")]),
    ("the analog pins' syncs taken ahead of the encoder", 'top', [(TOP,
        "analog_out u_ana_a (.clk(clk_vid), .sel_h(1'b0), .a_rgb(y_rgb), .a_hs(y_hs), .a_vs(y_vs), .a_de(y_de),",
        "analog_out u_ana_a (.clk(clk_vid), .sel_h(1'b0), .a_rgb(y_rgb), .a_hs(a_hs), .a_vs(a_vs), .a_de(a_de),")]),
    ("the encoder ahead of the overlay (the core's video as it comes)", 'top', [(TOP,
        ".i_rgb(a_rgb), .i_hs(a_hs), .i_vs(a_vs), .i_de(a_de),\n        .o_rgb(y_rgb)",
        ".i_rgb({vid_r, vid_g, vid_b}), .i_hs(vid_hs), .i_vs(vid_vs), .i_de(vid_de),\n        .o_rgb(y_rgb)")]),
    # ---- the colour carrier on the vertical sync pin (section 32)
    ("0x41: P6 not taken", 'ctl', [(CS, "                11'd7: yc_sub        <= w[0];\n", "")]),
    ("0x41: P6 taken as a whole word", 'ctl', [(CS, "yc_sub        <= w[0];", "yc_sub        <= |w;")]),
    ("0x41: P0 = 0 alone clearing P6's bit", 'ctl', [(CS,
        "11'd1: yc_p0 <= w[2:0];", "11'd1: begin yc_p0 <= w[2:0]; if (!w[0]) yc_sub <= 1'b0; end")]),
    ("0x41: the carrier on after a reset of the link", 'ctl', [(CS, "            yc_sub <= 1'b0;\n", "")]),
    ("the carrier not on the pin", 'top', [(TOP, "va_vs & sc_out;", "va_vs;")]),
    ("the carrier at twice its rate", 'top', [(YC, "assign o_ph  = ph[39];", "assign o_ph  = ph[38];")]),
    ("the carrier with separate syncs", 'top', [(TOP, "~(yc_sub & cfg[3] & ~cfg[4] & ~cfg[5])", "~(yc_sub & ~cfg[4] & ~cfg[5])")]),
    ("the carrier with the forced scan doubler", 'top', [(TOP, "~(yc_sub & cfg[3] & ~cfg[4] & ~cfg[5])", "~(yc_sub & cfg[3] & ~cfg[5])")]),
    ("the carrier with YPbPr", 'top', [(TOP, "~(yc_sub & cfg[3] & ~cfg[4] & ~cfg[5])", "~(yc_sub & cfg[3] & ~cfg[4])")]),
    ("the carrier without P6", 'top', [(TOP, "~(yc_sub & cfg[3] & ~cfg[4] & ~cfg[5])", "~(cfg[3] & ~cfg[4] & ~cfg[5])")]),
]

KEEP = False

BENCH = {
    'yc':  ('sim/own_yc',  ['main', 'SEEDS=1'], 'Vtb_own_yc'),
    'ycp': ('sim/own_yc',  ['main', 'SEEDS=1', 'ARGS=+pins'], 'Vtb_own_yc'),
    'hot': ('sim/own_yc',  ['hot'], 'hot/Vtb_own_yc'),
    'ctl': ('sim/own_ctl', ['run', 'SEEDS=1 2 3'], 'Vtb_own_ctl'),
    'top': ('sim/own_top', ['run', '-o', 'yc_sin.hex', '-o', 'cfgstr.hex'], 'Vtb_own_top'),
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
    sim, args, binary = BENCH[bench]
    simdir = os.path.join(ROOT, sim)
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
    first = [l for l in out.splitlines() if l.startswith('ERROR') or l.startswith('FAIL at')]
    return idx, 'caught: ' + (first[0][:150] if first else 'FAIL')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-j', type=int, default=3)
    ap.add_argument('--work', default=os.path.join(WORK, 'tmp', 'yc_faults') if WORK else None,
                    help='the directory of the copies and builds (default $PND_WORK/tmp/yc_faults)')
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
    # the two files the whole framework's bench reads where it runs: made once, not by the runs
    subprocess.run(['make', '-C', os.path.join(ROOT, 'sim/own_top'), 'yc_sin.hex', 'cfgstr.hex'], check=True,
                   stdout=subprocess.DEVNULL)
    subprocess.run(['make', '-C', os.path.join(ROOT, 'sim/own_ctl'), 'cfgstr.hex'], check=True, stdout=subprocess.DEVNULL)
    bad = 0
    with ThreadPoolExecutor(a.j) as ex:
        for idx, res in ex.map(lambda i: one(i, a.work), which):
            print('%2d  %-4s %-70s %s' % (idx + 1, FAULTS[idx][1], FAULTS[idx][0], res), flush=True)
            if not res.startswith('caught'):
                bad += 1
    print('%d faults, %d not caught' % (len(which), bad))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
