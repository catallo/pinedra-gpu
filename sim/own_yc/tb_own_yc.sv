// tb_own_yc.sv - Bench of the colour encoder for composite and S-Video screens:
// fpga/own/yc_enc.sv with the analog path's two outputs behind it (analog_out.sv, dv_out.sv),
// wired as pinedra_top.sv wires them, against doc/FRAMEWORK_INTERFACE.md section 19.
//
// A video signal as the core's scanout makes it (480i, 240p, 576i, 288p: a pixel every second
// video clock; 480p: every clock; the picture's position moving the sync), with colours that
// are not black outside the picture. The pins are read the way a TV reads them, in floating
// point and from the section's formulas, not from the encoder's sums:
//
//   - a carrier of the bench's own: increment * video clocks / 2^40;
//   - every line's burst, gated a clock inside its place, as a sine and a cosine part of that
//     carrier (the mean, the sine's and the cosine's share solved together by least squares,
//     which is averaging over whole cycles for a cycle that is no whole number of samples);
//     this line's burst and the one before give the carrier's phase (their mean is 180
//     degrees) and, for PAL, the line's sign (which side of the mean this burst is);
//   - every sample of the line then has to be what the formulas say for the pixel that left
//     the overlay thirteen clocks earlier: Y on green, 128 + k (U sin + V cos) or the burst or
//     128 on red, or the mean of the two on green; within TOL of 255, the blank levels, blue
//     and composite's red exactly;
//   - every patch of one colour (80 pixels: 23 cycles of NTSC's carrier, 28 of PAL's) is
//     decoded: Y from green (composite: the mean beside the carrier's parts), U and V from the
//     sine's and cosine's parts with the colour gain a TV takes from the burst's height, R, G,
//     B from them, within 2 % of full scale of what the picture had.
//
// Beside it: the path as it was before the encoder (analog_out.sv and dv_out.sv from the
// repository's history, the Makefile's BEFORE), which the pins must equal clock for clock while
// the encoder is off; direct video against the analog pins; the carrier's phase register clock
// by clock; the sine's file against its formula.
//
// K is the encoder's k in 1024ths. The Makefile builds the bench a second time with k raised
// beyond what fits, where the strongest colours must stop at 0 and 255 (`hot`).
//
// +dump=DIR writes what the pins carry for two frames of 480i NTSC and of 576i PAL with colour
// bars, as S-Video and as composite, a line a video clock (section 19.6's last paragraph).
// +pins leaves the phase register unread: what the carrier does is then judged by the pins
// alone (faults.py asks for it).

`timescale 1ns/1ps
module tb_own_yc #(
    parameter int K = 768
);
    localparam real PI  = 3.14159265358979323846;
    localparam real TOL = 1.5;                       // a sample against the formulas, of 255
    localparam real RGB_TOL = 0.02 * 255.0;          // a decoded patch against the picture
    localparam int  D_ON = 13;                       // clocks to the pins with the encoder on: its 6 and the stage's 7

    logic vclk = 0;
    always #20 vclk = ~vclk;

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 40) $display("ERROR %0t: %s", $time, s);
        if (errors == 2000) begin
            $display("FAIL: 2000 errors, no further");
            $fatal(1);
        end
    endtask

    // ================================================================ the core's video behind its overlay
    int   PL = 2, HT = 794, HA = 640, HS0 = 664, HS1 = 722, LF0 = 263, LF1 = 262, VA = 240, VS0 = 243, VS1 = 246;
    bit   IL = 1;
    int   HSH = 0;                                   // the picture's position: the sync that many pixels later
    int   pat = 0;                                   // 0 the test picture, 1 colour bars on every line
    bit   junk = 1;                                  // colours outside the picture that are not black
    int   px = 0, ln = 0;
    bit   f1 = 0;
    logic ce = 1;
    logic [23:0] g_rgb = 0;
    logic        g_hs = 0, g_vs = 0, g_de = 0, g_f = 0;
    logic [9:0]  g_x = 0, g_y = 0;

    localparam logic [23:0] CK = 24'h000000, CW = 24'hFFFFFF, CR = 24'hFF0000, CG = 24'h00FF00,
                            CB = 24'h0000FF, CC = 24'h00FFFF, CM = 24'hFF00FF, CY = 24'hFFFF00;
    function automatic logic [23:0] bar(input int i);
        case (i)
        0: return CW;  1: return CY;  2: return CC;  3: return CG;
        4: return CM;  5: return CR;  6: return CB;  default: return CK;
        endcase
    endfunction
    function automatic logic [23:0] four(input int i);   // the strongest: full red and cyan, yellow and blue
        case (i & 3)
        0: return CR;  1: return CC;  2: return CY;  default: return CB;
        endcase
    endfunction
    // The test picture, down a field in sixteenths: bars at 100 % (4) and at 75 % (4), a grey
    // stair (2), single strong colours on black and on white (4), the four strongest next to
    // each other (1), and the worst changes from pixel to pixel (1): the four in turn, pairs
    // of them, single-pixel stripes of them on black and on white.
    function automatic logic [23:0] col(input int x, input int y);
        int p, q;
        logic [23:0] c;
        logic [7:0]  g;
        p = x / 80;
        q = (y * 16) / VA;
        if (pat == 1) return bar(p);
        case (q)
        0, 1, 2, 3: c = bar(p);
        4, 5, 6, 7: c = bar(p) & 24'hBFBFBF;
        8, 9: begin g = 8'((p * 255 + 3) / 7); c = {g, g, g}; end
        10: c = (p == 1) ? CR : (p == 3) ? CG : (p == 5) ? CB : CK;
        11: c = (p == 1) ? CR : (p == 3) ? CG : (p == 5) ? CB : CW;
        12: c = (p == 1) ? CC : (p == 3) ? CM : (p == 5) ? CY : CK;
        13: c = (p == 1) ? CC : (p == 3) ? CM : (p == 5) ? CY : CW;
        14: c = four(p);
        default:
            case (y % 6)
            0: c = four(x);
            1: c = x[0] ? CC : CR;
            2: c = x[0] ? CB : CY;
            3: c = x[0] ? CY : CR;
            4: c = x[0] ? CK : four(x / 2);
            default: c = x[0] ? CW : four(x / 2);
            endcase
        endcase
        return c;
    endfunction
    function automatic logic [23:0] noise(input int x, input int y);
        int unsigned h;
        h = 32'(x) * 32'h9E3779B1 + 32'(y) * 32'h85EBCA6B;
        h ^= h >> 15; h *= 32'h2C1B3C6D; h ^= h >> 13;
        return h[23:0];
    endfunction

    // registers of the video clock that move with a pixel, as the overlay's are
    always @(posedge vclk) begin
        int  lines;
        bit  act;
        ce <= (PL == 2) ? ~ce : 1'b1;
        if (ce) begin
            lines = (IL && f1) ? LF1 : LF0;
            // (the core blanks what comes too near a sync: from two pixels before it)
            act   = px < HA && px < HS0 + HSH - 2 && ln < VA;
            g_de  <= act;
            g_hs  <= px >= HS0 + HSH && px < HS1 + HSH;
            // the field of the lower lines: its vertical sync half a line earlier
            if (IL && f1) g_vs <= (ln == VS0 - 1 && px >= HT / 2) || (ln >= VS0 && ln < VS1 - 1) || (ln == VS1 - 1 && px < HT / 2);
            else          g_vs <= ln >= VS0 && ln < VS1;
            g_rgb <= act ? col(px, ln) : junk ? noise(px, ln) : 24'd0;
            g_x   <= 10'(px);
            g_y   <= 10'(ln);
            g_f   <= f1;
            px <= (px == HT - 1) ? 0 : px + 1;
            if (px == HT - 1) begin
                if (ln >= lines - 1) begin
                    ln <= 0;
                    f1 <= IL ? ~f1 : 1'b0;
                end else
                    ln <= ln + 1;
            end
        end
    end

    localparam int M480I = 0, M240P = 1, M576I = 2, M288P = 3, M480P = 4;
    string mname = "480i";
    task automatic mode(input int m);
        @(negedge vclk);
        case (m)
        M480I: begin PL = 2; HT = 794; HS0 = 664; HS1 = 722; LF0 = 263; LF1 = 262; IL = 1; VA = 240; VS0 = 243; VS1 = 246; mname = "480i"; end
        M240P: begin PL = 2; HT = 796; HS0 = 664; HS1 = 722; LF0 = 262; LF1 = 262; IL = 0; VA = 240; VS0 = 243; VS1 = 246; mname = "240p"; end
        M576I: begin PL = 2; HT = 800; HS0 = 666; HS1 = 725; LF0 = 313; LF1 = 312; IL = 1; VA = 288; VS0 = 290; VS1 = 293; mname = "576i"; end
        M288P: begin PL = 2; HT = 801; HS0 = 666; HS1 = 725; LF0 = 312; LF1 = 312; IL = 0; VA = 288; VS0 = 290; VS1 = 293; mname = "288p"; end
        default: begin PL = 1; HT = 794; HS0 = 653; HS1 = 749; LF0 = 525; LF1 = 525; IL = 0; VA = 480; VS0 = 490; VS1 = 492; mname = "480p"; end
        endcase
        px = 0; ln = 0; f1 = 0;
    endtask
    task automatic fields(input int n);
        repeat (n) @(posedge g_vs);
        repeat (40) @(posedge vclk);
    endtask

    // ================================================================ the path
    logic        on = 0, cvbs = 0, pal = 0, csync = 0, ypbpr = 0;
    logic [39:0] inc = 40'h24A7900000;
    logic [6:0]  b_first = 7'd25;
    logic [9:0]  b_last = 10'd87;

    logic [23:0] y_rgb, vga_rgb, d_rgb;
    logic        y_hs, y_vs, y_de, y_enc, y_ph, vga_hs, vga_vs, vga_de, vga_cs, d_hs, d_vs, d_de;
    yc_enc #(.K(K)) u_yc (.clk(vclk), .on, .cvbs, .pal, .inc, .burst({b_first, b_last}),
        .i_rgb(g_rgb), .i_hs(g_hs), .i_vs(g_vs), .i_de(g_de),
        .o_rgb(y_rgb), .o_hs(y_hs), .o_vs(y_vs), .o_de(y_de), .o_enc(y_enc), .o_ph(y_ph));
    // (pinedra_top.sv: YPbPr gives way to the encoder)
    analog_out u_ana (.clk(vclk), .sel_h(1'b0), .a_rgb(y_rgb), .a_hs(y_hs), .a_vs(y_vs), .a_de(y_de),
        .h_rgb(24'd0), .h_hs(1'b0), .h_vs(1'b0), .h_de(1'b0),
        .csync, .ypbpr(ypbpr & ~on), .pol_h(1'b0), .pol_v(1'b0),
        .vga_rgb, .vga_hs, .vga_vs, .vga_de, .vga_cs);
    dv_out u_dv (.clk(vclk), .ce, .rgb(y_rgb), .hs(y_hs), .vs(y_vs), .de(y_de), .csync, .enc(y_enc),
        .o_rgb(d_rgb), .o_hs(d_hs), .o_vs(d_vs), .o_de(d_de));

    // as it was before the encoder
    logic [23:0] b_rgb, bd_rgb;
    logic        b_hs, b_vs, b_de, b_cs, bd_hs, bd_vs, bd_de;
    analog_out_before u_ana0 (.clk(vclk), .sel_h(1'b0), .a_rgb(g_rgb), .a_hs(g_hs), .a_vs(g_vs), .a_de(g_de),
        .h_rgb(24'd0), .h_hs(1'b0), .h_vs(1'b0), .h_de(1'b0),
        .csync, .ypbpr, .pol_h(1'b0), .pol_v(1'b0),
        .vga_rgb(b_rgb), .vga_hs(b_hs), .vga_vs(b_vs), .vga_de(b_de), .vga_cs(b_cs));
    dv_out_before u_dv0 (.clk(vclk), .ce, .rgb(g_rgb), .hs(g_hs), .vs(g_vs), .de(g_de), .csync,
        .o_rgb(bd_rgb), .o_hs(bd_hs), .o_vs(bd_vs), .o_de(bd_de));

    localparam int SYS_NTSC = 0, SYS_PAL = 1, SYS_PALM = 2;
    task automatic colour(input int sys, input logic c);
        @(negedge vclk);
        case (sys)
        SYS_NTSC: begin inc = 40'h24A7900000; b_first = 7'd25; b_last = 10'd87; pal = 0; end
        SYS_PAL:  begin inc = 40'h2D66770A3D; b_first = 7'd20; b_last = 10'd70; pal = 1; end
        default:  begin inc = 40'h249D400000; b_first = 7'd25; b_last = 10'd87; pal = 1; end
        endcase
        cvbs = c;
    endtask

    // ================================================================ off: the pins as they were
    bit     cmp = 0;
    longint n_cmp = 0;
    always @(posedge vclk) if (cmp) begin
        n_cmp++;
        if ({vga_rgb, vga_hs, vga_vs, vga_de, vga_cs} !== {b_rgb, b_hs, b_vs, b_de, b_cs})
            err($sformatf("off: the analog pins %06x %b%b%b%b, before the encoder %06x %b%b%b%b",
                vga_rgb, vga_hs, vga_vs, vga_de, vga_cs, b_rgb, b_hs, b_vs, b_de, b_cs));
        if ({d_rgb, d_hs, d_vs, d_de} !== {bd_rgb, bd_hs, bd_vs, bd_de})
            err($sformatf("off: direct video %06x %b%b%b, before the encoder %06x %b%b%b",
                d_rgb, d_hs, d_vs, d_de, bd_rgb, bd_hs, bd_vs, bd_de));
    end

    // ================================================================ direct video with the encoder on
    bit     dvc = 0;
    longint n_dv = 0;
    logic [26:0] ddl [8];                            // direct video's pins, the clocks before
    logic [2:0]  bdl [8];                            // the syncs of the stage as it was
    always @(posedge vclk) begin
        int lag;
        ddl[0] <= {d_rgb, d_hs, d_vs, d_de};
        bdl[0] <= {bd_hs, bd_vs, bd_de};
        for (int i = 1; i < 8; i++) begin
            ddl[i] <= ddl[i - 1];
            bdl[i] <= bdl[i - 1];
        end
        if (dvc) begin
            // the pins' stage takes seven clocks, direct video a pixel: the same values, as far
            // behind their own sync
            lag = 7 - PL;
            n_dv++;
            if (ddl[lag - 1][26:3] !== vga_rgb)
                err($sformatf("direct video carried %06x where the analog pins carry %06x", ddl[lag - 1][26:3], vga_rgb));
            if (!csync && (vga_hs !== ~ddl[lag - 1][2] || vga_vs !== ~ddl[lag - 1][1]))
                err("direct video: the values are not as far behind the sync as on the analog pins");
            // syncs and data enable by 9.4's rules: the stage as it was, the encoder's six clocks later
            if ({d_hs, d_vs, d_de} !== bdl[5])
                err($sformatf("direct video: hs, vs, de %b%b%b, by the rules %b", d_hs, d_vs, d_de, bdl[5]));
        end
    end

    // ================================================================ the carrier's phase, clock by clock
    logic [39:0] ph_q = 0, inc_q = 0, inc_qq = 0;
    int          ph_run = 0;
    longint      n_ph = 0;
    bit          by_pins = 0;                        // +pins: the register is not looked at
    initial by_pins = $test$plusargs("pins");
    always @(posedge vclk) begin
        ph_q   <= u_yc.ph;
        inc_q  <= inc;
        inc_qq <= inc_q;
        ph_run <= ph_run + 1;
        if (ph_run > 4 && !by_pins) begin
            n_ph++;
            if (u_yc.ph !== 40'(ph_q + inc_qq))
                err($sformatf("the phase went on by %010x in a clock, the increment is %010x", 40'(u_yc.ph - ph_q), inc_qq));
        end
    end

    // ================================================================ the pins as a TV takes them
    typedef struct packed {
        logic [23:0] c;
        logic        hs, vs, de, f;
        logic [9:0]  x, y;
    } px_t;
    px_t dl [16];
    always @(posedge vclk) begin
        dl[0] <= '{c: g_rgb, hs: g_hs, vs: g_vs, de: g_de, f: g_f, x: g_x, y: g_y};
        for (int i = 1; i < 16; i++) dl[i] <= dl[i - 1];
    end
    wire px_t rf = dl[D_ON - 1];                     // what left the overlay D_ON clocks before the pins' sample

    logic [39:0] acc = 0;                            // the bench's carrier: increment * video clocks

    bit   tv = 0;                                    // read the pins
    bit   hot = 0;                                   // k beyond what fits: the limits alone
    bit   keep = 0;                                  // the carrier's phase has to stay what it was
    int   settle = 0;                                // lines not judged (after a change)
    localparam int MAXS = 4096;
    int   cnt = 0;
    logic [7:0]  pr [MAXS], pg [MAXS], pb [MAXS];
    px_t         ra [MAXS];
    logic [39:0] pa [MAXS];
    logic        sh [MAXS];
    real         sn [MAXS], cn [MAXS];
    logic        t_hs_q = 0;
    bit          have_prev = 0;
    real         pv_b = 0, pv_c = 0, pv_a = 0, pv_s = 1, amp_m = 0, rb_m = 0, rc_m = 0;
    int          n_amp = 0;

    // what a run saw
    longint n_lines = 0, n_patch = 0, n_smp = 0, n_alt = 0, n_clamp = 0, n_edge0 = 0, n_edge1 = 0;
    real    max_dev = 0, max_rgb = 0, k_lo = 9, k_hi = 0, th_lo = 0, th_hi = 0, th_ref = 0, max_swing = 0;
    real    r_n = 0, r_x = 0, r_y = 0, r_xx = 0, r_xy = 0;       // the phase against the line's number
    real    sum_e = 0, n_e = 0;                                  // the pins' mean distance from the formulas
    int     bst_lo = 9999, bst_hi = -1, cut_hi = -1;
    bit     have_ref = 0;

    function automatic real absr(input real x);
        return x < 0.0 ? -x : x;
    endfunction
    function automatic real wrap(input real x);
        return x - 2.0 * PI * $floor((x + PI) / (2.0 * PI));
    endfunction

    // the pin's samples i0 to i1 as a + b sin + c cos of the carrier, by least squares
    task automatic fit(input int i0, input int i1, input bit green, output real a, output real b, output real c);
        real n, s1, c1, ss, sc, cc, t0, ts, tc, v, det;
        n = 0; s1 = 0; c1 = 0; ss = 0; sc = 0; cc = 0; t0 = 0; ts = 0; tc = 0;
        for (int i = i0; i <= i1; i++) begin
            v = green ? real'(pg[i]) : real'(pr[i]);
            n += 1.0; s1 += sn[i]; c1 += cn[i];
            ss += sn[i] * sn[i]; sc += sn[i] * cn[i]; cc += cn[i] * cn[i];
            t0 += v; ts += v * sn[i]; tc += v * cn[i];
        end
        det = n * (ss * cc - sc * sc) - s1 * (s1 * cc - sc * c1) + c1 * (s1 * sc - ss * c1);
        a = (t0 * (ss * cc - sc * sc) - s1 * (ts * cc - sc * tc) + c1 * (ts * sc - ss * tc)) / det;
        b = (n * (ts * cc - sc * tc) - t0 * (s1 * cc - sc * c1) + c1 * (s1 * tc - ts * c1)) / det;
        c = (n * (ss * tc - ts * sc) - s1 * (s1 * tc - ts * c1) + t0 * (s1 * sc - ss * c1)) / det;
    endtask

    // a line is whole: from the first clock after a sync to the next sync's last
    task automatic line_done();
        int  i_de0, i_de1, i_hs, b0, b1, e0, e1, j0, j1;
        real a, b, c, amp, psi, psi_r, th0, dlt, s, kk, nom, half, bl, g, d;
        real yy, uu, vv, sig, want_r, want_g, rr, gg, bb, r0, g0, b0r, t, e, was_s, rb, rc, thd;
        bit  same, isb;
        if (cnt < 200) return;                       // not a line
        kk   = real'(K) / 1024.0;
        nom  = pal ? 55.0 : 51.0;
        half = cvbs ? 0.5 : 1.0;
        bl   = cvbs ? 64.0 : 128.0;
        i_de0 = -1; i_de1 = -1; i_hs = cnt;
        for (int i = 0; i < cnt; i++) begin
            if (ra[i].de) begin
                if (i_de0 < 0) i_de0 = i;
                i_de1 = i;
            end
            if (sh[i] && i_hs == cnt) i_hs = i;
        end
        // the burst as a TV gates it: a clock inside its place, and not in the picture
        b0 = int'(b_first) + 1;
        b1 = int'(b_last) - 1;
        if (i_de0 >= 0 && b1 >= i_de0) b1 = i_de0 - 1;
        if (b1 >= i_hs) b1 = i_hs - 1;
        if (b1 - b0 < 14) begin
            if (settle == 0) err($sformatf("a line with %0d clocks for a burst", b1 - b0 + 1));
            have_prev = 0;
            return;
        end
        for (int i = 0; i < cnt; i++) begin
            t = 2.0 * PI * real'(pa[i]) / 1099511627776.0;
            sn[i] = $sin(t);
            cn[i] = $cos(t);
        end
        fit(b0, b1, cvbs, a, b, c);
        amp = $hypot(b, c);
        psi = $atan2(c, b);                          // the burst is amp * sin(carrier + psi)
        if (!have_prev) begin
            pv_b = b; pv_c = c; pv_a = amp; pv_s = 1; have_prev = 1;
            return;
        end
        // this burst and the one before: their mean is the carrier turned round (180 degrees);
        // PAL's line sign is the side of it this burst is on (135 degrees: +, 225: -)
        psi_r = $atan2(c + pv_c, b + pv_b);
        th0   = psi_r - PI;
        dlt   = wrap(psi - psi_r);
        s     = (pal && dlt > 0) ? -1.0 : 1.0;
        was_s = pv_s;
        rb = b + pv_b; rc = c + pv_c;
        pv_b = b; pv_c = c; pv_a = amp; pv_s = s;
        if (settle > 0) begin
            settle--;
            n_amp = 0;
            return;
        end
        // A TV's oscillator follows the bursts over many lines, and so does the colour gain it
        // sets by their height: the picture is decoded with the mean of the last eight lines.
        // (th0, of this line and the one before alone, is what the phase's steadiness is
        // judged by.)
        if (n_amp < 8) n_amp++;
        amp_m = amp_m + (amp - amp_m) / real'(n_amp);
        rb_m  = rb_m + (rb - rb_m) / real'(n_amp);
        rc_m  = rc_m + (rc - rc_m) / real'(n_amp);
        g     = nom / amp_m;
        thd   = $atan2(rc_m, rb_m) - PI;
        n_lines++;

        // ---- the burst: height, level, phase
        if (amp / (nom * half) < k_lo) k_lo = amp / (nom * half);
        if (amp / (nom * half) > k_hi) k_hi = amp / (nom * half);
        if (amp < kk * nom * half - 0.5 || amp > kk * nom * half + 0.5)
            err($sformatf("the burst's height is %0.2f, k * %0.0f * %0.1f is %0.2f", amp, nom, half, kk * nom * half));
        if (a < bl - 0.3 || a > bl + 0.3) err($sformatf("the burst swings about %0.2f, not %0.0f", a, bl));
        d = dlt * 180.0 / PI;
        if (!pal) begin
            if (d > 1.0 || d < -1.0) err($sformatf("NTSC: two bursts %0.2f degrees apart", 2.0 * d));
        end else begin
            if (absr(d) < 43.5 || absr(d) > 46.5)
                err($sformatf("PAL: the burst is %0.2f degrees from the mean of the two last, not 45 to one side", d));
            if (s == was_s) err("PAL: two lines running with the same sign");
            n_alt++;
            if (absr(absr(d) - 45.0) > max_swing) max_swing = absr(absr(d) - 45.0);
        end
        // ---- the carrier's phase against the bench's count
        if (!have_ref) begin
            th_ref = th0; have_ref = 1; th_lo = 0; th_hi = 0;
            r_n = 0; r_x = 0; r_y = 0; r_xx = 0; r_xy = 0;
        end
        d = wrap(th0 - th_ref) * 180.0 / PI;
        if (d < th_lo) th_lo = d;
        if (d > th_hi) th_hi = d;
        r_n += 1.0; r_x += r_n; r_y += d; r_xx += r_n * r_n; r_xy += r_n * d;
        if (keep && (d > 1.5 || d < -1.5))
            err($sformatf("the carrier's phase at the pins is %0.2f degrees from where the count of clocks puts it", d));

        // ---- every sample by the formulas
        for (int i = 0; i < cnt; i++) begin
            t = 2.0 * PI * real'(pa[i]) / 1099511627776.0 + thd;
            sn[i] = $sin(t);
            cn[i] = $cos(t);
        end
        e0 = -1; e1 = -1;
        for (int i = 0; i < cnt; i++) begin
            r0 = real'(ra[i].c[23:16]); g0 = real'(ra[i].c[15:8]); b0r = real'(ra[i].c[7:0]);
            isb = 0;
            if (ra[i].de) begin
                yy  = 0.299 * r0 + 0.587 * g0 + 0.114 * b0r;
                uu  = 0.492 * (b0r - yy);
                vv  = 0.877 * (r0 - yy);
                sig = 128.0 + kk * (uu * sn[i] + s * vv * cn[i]);
            end else begin
                yy = 0.0;
                if (!sh[i] && i < i_hs && i >= int'(b_first) && i <= int'(b_last)) begin
                    isb = 1;
                    if (pal) sig = 128.0 + kk * 55.0 * 0.70710678 * (-sn[i] + s * cn[i]);
                    else     sig = 128.0 - kk * 51.0 * sn[i];
                end else
                    sig = 128.0;
            end
            // kept within 0 to 255 (only a k that does not fit gets there; composite's mean
            // never does)
            want_r = cvbs ? 0.0 : sig;
            want_g = cvbs ? (yy + sig) / 2.0 : yy;
            if (want_r < 0.0)   begin want_r = 0.0;   n_clamp++; end
            if (want_r > 255.0) begin want_r = 255.0; n_clamp++; end
            if (want_g < 0.0)   begin want_g = 0.0;   n_clamp++; end
            if (want_g > 255.0) begin want_g = 255.0; n_clamp++; end
            n_smp++;
            if (pb[i] !== 8'd0) err($sformatf("blue carries %0d", pb[i]));
            if (cvbs && pr[i] !== 8'd0) err($sformatf("composite: red carries %0d", pr[i]));
            if (!ra[i].de && !isb) begin
                // blank: the levels themselves
                if (cvbs ? (pg[i] !== 8'd64) : (pr[i] !== 8'd128 || pg[i] !== 8'd0))
                    err($sformatf("blank, %0d clocks after the sync's end: red %0d, green %0d", i, pr[i], pg[i]));
            end else begin
                e = absr(real'(pr[i]) - want_r);
                if (absr(real'(pg[i]) - want_g) > e) e = absr(real'(pg[i]) - want_g);
                if (e > max_dev) max_dev = e;
                // rounded to the nearest: over a run the pin with the colour is as often above
                // the formula as below (but for what lies just between two values: a grey's
                // mean with 128 in composite, 191.5 for white, may go either way)
                t = cvbs ? want_g : want_r;
                if (absr(t - $floor(t) - 0.5) > 0.05) begin
                    sum_e += real'(cvbs ? pg[i] : pr[i]) - t;
                    n_e   += 1.0;
                end
                if (e > TOL)
                    err($sformatf("%s, %0d clocks after the sync's end, line %0d pixel %0d (%06x): red %0d green %0d, by the formulas %0.2f %0.2f",
                        isb ? "burst" : "picture", i, ra[i].y, ra[i].x, ra[i].c, pr[i], pg[i], want_r, want_g));
                // S-Video's luma is the rounded Y itself
                if (!cvbs && ra[i].de && absr(real'(pg[i]) - yy) > 0.56)
                    err($sformatf("Y of %06x is %0.2f, green carries %0d", ra[i].c, yy, pg[i]));
            end
            // where the burst is seen to begin and end
            if (!ra[i].de && !sh[i] && i < i_hs && (i_de0 < 0 || i < i_de0) &&
                absr(real'(cvbs ? pg[i] : pr[i]) - bl) > 1.5) begin
                if (e0 < 0) e0 = i;
                e1 = i;
            end
        end
        if (e0 >= 0) begin
            if (e0 < bst_lo) bst_lo = e0;
            if (e1 > bst_hi) bst_hi = e1;
            if (e0 == int'(b_first)) n_edge0++;
            if (i_de0 >= 0 && i_de0 <= int'(b_last)) begin
                if (e1 > cut_hi) cut_hi = e1;
                if (e1 == i_de0 - 1) n_edge1++;
            end else if (e1 == int'(b_last)) n_edge1++;
        end

        // ---- every patch of one colour, decoded
        if (PL == 2 && i_de0 >= 0 && !hot) begin
            for (int p = 0; p < 8; p++) begin
                j0 = i_de0 + p * 160;
                j1 = j0 + 159;
                if (j1 > i_de1) break;
                same = 1;
                for (int j = j0; j <= j1; j++) if (ra[j].c != ra[j0].c) same = 0;
                if (!same) break;
                fit(j0, j1, cvbs, a, b, c);
                if (cvbs) yy = 2.0 * a - 128.0;
                else begin
                    yy = 0.0;
                    for (int j = j0; j <= j1; j++) yy += real'(pg[j]);
                    yy = yy / 160.0;
                end
                uu = b * g;
                vv = s * c * g;
                rr = yy + vv / 0.877;
                bb = yy + uu / 0.492;
                gg = (yy - 0.299 * rr - 0.114 * bb) / 0.587;
                r0 = real'(ra[j0].c[23:16]); g0 = real'(ra[j0].c[15:8]); b0r = real'(ra[j0].c[7:0]);
                e = absr(rr - r0);
                if (absr(gg - g0) > e) e = absr(gg - g0);
                if (absr(bb - b0r) > e) e = absr(bb - b0r);
                n_patch++;
                if (e > max_rgb) max_rgb = e;
                if (e > RGB_TOL)
                    err($sformatf("line %0d, patch %0d: %06x came back as %0.1f %0.1f %0.1f", ra[j0].y, p, ra[j0].c, rr, gg, bb));
            end
        end
    endtask

    int  dfd = 0;                                    // the dump's file
    bit  darm = 0;
    longint dn = 0, dtotal = 0;
    logic   dfirst_q = 0;

    always @(posedge vclk) begin
        logic t_hs, dfirst;
        acc <= acc + inc;
        if (tv) begin
            t_hs = csync ? rf.hs : ~vga_hs;
            // the syncs wait with the colours
            if (vga_de !== rf.de) err("the data enable is not in step with the picture");
            if (!csync && (vga_hs !== ~rf.hs || vga_vs !== ~rf.vs)) err("the sync pins are not in step with the picture");
            if (csync && vga_vs !== 1'b1) err("the vertical pin is not high with composite sync");
            if (t_hs_q && !t_hs) begin
                line_done();
                cnt = 0;
            end
            if (cnt < MAXS) begin
                pr[cnt] = vga_rgb[23:16]; pg[cnt] = vga_rgb[15:8]; pb[cnt] = vga_rgb[7:0];
                ra[cnt] = rf; pa[cnt] = acc; sh[cnt] = t_hs;
                cnt++;
            end
            t_hs_q = t_hs;
        end else begin
            cnt = 0; t_hs_q = 0; have_prev = 0;
        end
        // the dump: from the first field's first pixel on
        dfirst = rf.de && !rf.f && rf.x == 10'd0 && rf.y == 10'd0;
        if (darm && dfirst && !dfirst_q) begin
            darm = 0;
            dn = 0;
        end
        if (dfd != 0 && !darm && dn < dtotal) begin
            $fwrite(dfd, "%0d %0d %0d %0d %0d %0d\n", vga_rgb[23:16], vga_rgb[15:8], vga_rgb[7:0], vga_hs, vga_vs, vga_de);
            dn++;
        end
        dfirst_q <= dfirst;
    end

    // ================================================================ the runs
    task automatic fresh();                          // a run's counts from nothing
        n_lines = 0; n_patch = 0; n_smp = 0; n_alt = 0; n_clamp = 0; n_edge0 = 0; n_edge1 = 0;
        max_dev = 0; max_rgb = 0; k_lo = 9; k_hi = 0; max_swing = 0; sum_e = 0; n_e = 0;
        bst_lo = 9999; bst_hi = -1; cut_hi = -1;
        if (!keep) have_ref = 0;
    endtask
    task automatic watch(input int lines_off);       // read the pins from now, judging after a few lines
        @(negedge vclk);
        tv = 0;
        repeat (40) @(negedge vclk);                 // what was under way has left the path
        fresh();
        settle = lines_off;
        tv = 1;
    endtask
    function automatic real drift();                 // the phase's slope over the run, in degrees
        real den;
        den = r_n * r_xx - r_x * r_x;
        if (r_n < 10.0 || den == 0.0) return 0.0;
        return (r_n * r_xy - r_x * r_y) / den * r_n;
    endfunction
    task automatic told(input string what);
        $display("  %-34s %5d lines, %5d patches within %0.2f, %8d samples within %0.2f (mean %0.3f), k %0.4f to %0.4f, burst %0d to %0d, phase %0.2f to %0.2f deg (drift %0.3f)",
                 what, n_lines, n_patch, max_rgb, n_smp, max_dev, n_e > 0.0 ? sum_e / n_e : 0.0, k_lo, k_hi, bst_lo, bst_hi, th_lo, th_hi, drift());
    endtask

    // ---- the sine's file: every word by its formula
    task automatic t_table();
        int bad;
        bad = 0;
        for (int i = 0; i < 1024; i++)
            // (one block read at two places since 2026-11-24: the sine and the cosine)
            if (int'(u_yc.u_sin.mem[i]) != int'($floor(1023.0 * $sin((real'(i) + 0.5) * PI / 2048.0) + 0.5))) bad++;
        if (bad != 0) err($sformatf("the sine's file: %0d of 1024 words are not round(1023 sin((i + 1/2) pi / 2048))", bad));
        $display("the sine's file: 1024 words, %0d wrong", bad);
    endtask

    // ---- 19.6, 4: off, every pin as before, clock for clock
    task automatic t_off();
        longint c0;
        c0 = n_cmp;
        // the settings there but for P0's bit 0
        @(negedge vclk); on = 0; cvbs = 1; pal = 1;
        for (int m = 0; m < 5; m++) begin
            mode(m);
            for (int c = 0; c < 4; c++) begin
                @(negedge vclk); csync = c[0]; ypbpr = c[1];
                fields(3);
                cmp = 1; fields(2); cmp = 0;
            end
        end
        // on for a while, and off again
        for (int m = 0; m < 5; m += 2) begin
            mode(m);
            for (int c = 0; c < 4; c++) begin
                @(negedge vclk); csync = c[0]; ypbpr = c[1]; cvbs = c[0]; pal = c[1];
                fields(1);
                @(negedge vclk); on = 1;
                repeat (100000 + 1777 * c) @(posedge vclk);
                @(negedge vclk); on = 0;
                fields(4);
                cmp = 1; fields(2); cmp = 0;
            end
        end
        @(negedge vclk); csync = 0; ypbpr = 0; cvbs = 0; pal = 0;
        $display("off: %0d clocks of the pins (analog and direct video) compared with the path before the encoder", n_cmp - c0);
        if (n_cmp - c0 < 20_000_000) err("off: too few clocks compared");
    endtask

    // ---- 19.6's first paragraph, with 2, 3 and 7: every sample and every patch
    // `cut`: where the burst is last seen on lines whose picture begins inside its place (-1: none)
    task automatic one(input string what, input int m, input int sys, input logic c, input logic cs, input int shift,
                       input int nf, input int cut);
        mode(m);
        colour(sys, c);
        @(negedge vclk); csync = cs; HSH = shift; on = 1;
        watch(4);
        fields(nf + 1);
        @(negedge vclk); tv = 0;
        told(what);
        if (n_lines < longint'(nf) * longint'(LF1) - 8) err({what, ": too few lines judged"});
        if (PL == 2 && n_patch < longint'(nf) * longint'(VA) * 7 && !hot) err({what, ": too few patches decoded"});
        if (pal && n_alt != n_lines) err({what, ": PAL's sign not seen on every line"});
        if (pal && nf >= 4 && n_alt < 4 * longint'(LF1) - 8) err({what, ": fewer than four fields of lines with the other sign each"});
        if (k_lo < real'(K) / 1024.0 - 0.015 || k_hi > real'(K) / 1024.0 + 0.015) err({what, ": the burst's height is not k's"});
        if (K == 768 && (k_lo < 0.70 || k_hi > 0.78)) err($sformatf("%s: k is %0.3f to %0.3f by the burst, 0.70 to 0.78 is asked", what, k_lo, k_hi));
        // (the phase of one line's burst is a measurement with noise, most of all at composite's
        // half height: the drift over the run is the finer figure)
        if (th_hi - th_lo > 2.0) err($sformatf("%s: the carrier's phase moved by %0.2f degrees", what, th_hi - th_lo));
        if (drift() > 0.15 || drift() < -0.15) err($sformatf("%s: the carrier's phase drifts, %0.3f degrees over the run", what, drift()));
        if (n_e < 1000.0 || sum_e / n_e > 0.1 || sum_e / n_e < -0.1)
            err($sformatf("%s: the pins are %0.3f from the formulas on average: not rounded to the nearest", what, n_e > 0.0 ? sum_e / n_e : 0.0));
        // the burst's place: first seen where it is said to begin and last where it is said to
        // end, both on most lines (a sample at the carrier's zero is not seen); on lines whose
        // picture begins inside it, last seen in the clock before the picture
        if (bst_lo != int'(b_first)) err($sformatf("%s: the burst is first seen %0d clocks after the sync's end, not %0d", what, bst_lo, b_first));
        if (bst_hi != int'(b_last)) err($sformatf("%s: the burst is last seen %0d clocks after the sync's end, not %0d", what, bst_hi, b_last));
        if (cut_hi != cut) err($sformatf("%s: before a picture that begins in the burst's place the burst is last seen at %0d, not %0d", what, cut_hi, cut));
        if (n_edge0 * 10 < n_lines * 8 || n_edge1 * 10 < n_lines * 8)
            err($sformatf("%s: the burst begins and ends in its place on %0d and %0d of %0d lines", what, n_edge0, n_edge1, n_lines));
        @(negedge vclk); HSH = 0;
    endtask

    // mode, colour system, composite, composite sync, the sync's shift in pixels, fields, cut.
    // PAL at 576i runs four fields: the line's sign through two frames of 625 lines. The
    // picture's position at both ends: with the sync 32 pixels later the picture begins 80
    // clocks after it (84 at 240p, whose line is two pixels longer) and cuts NTSC's burst.
    // 31 kHz: no rule is asked for it; it encodes as it would (the picture begins 45 clocks
    // after the sync).
    localparam int NRUN = 21;
    string r_what [NRUN] = '{
        "480i NTSC S-Video", "480i NTSC composite", "240p NTSC S-Video", "240p NTSC composite, csync",
        "576i PAL S-Video", "576i PAL composite", "288p PAL S-Video, csync", "288p PAL composite",
        "480i PAL at 60 Hz S-Video", "480i PAL at 60 Hz composite", "480i PAL-M S-Video", "480i PAL-M composite, csync",
        "480i NTSC S-Video, sync +32", "480i NTSC composite, sync +32", "576i PAL S-Video, sync +32",
        "480i NTSC S-Video, sync -30", "576i PAL composite, sync -30", "240p NTSC composite, sync +32, csync",
        "288p PAL S-Video, sync -30", "480p NTSC S-Video", "480p PAL composite"};
    int r_cfg [NRUN][7] = '{
        '{M480I, SYS_NTSC, 0, 0, 0, 2, -1}, '{M480I, SYS_NTSC, 1, 0, 0, 2, -1}, '{M240P, SYS_NTSC, 0, 0, 0, 2, -1}, '{M240P, SYS_NTSC, 1, 1, 0, 2, -1},
        '{M576I, SYS_PAL,  0, 0, 0, 4, -1}, '{M576I, SYS_PAL,  1, 0, 0, 4, -1}, '{M288P, SYS_PAL,  0, 1, 0, 2, -1}, '{M288P, SYS_PAL,  1, 0, 0, 2, -1},
        '{M480I, SYS_PAL,  0, 0, 0, 4, -1}, '{M480I, SYS_PAL,  1, 0, 0, 2, -1}, '{M480I, SYS_PALM, 0, 0, 0, 2, -1}, '{M480I, SYS_PALM, 1, 1, 0, 2, -1},
        '{M480I, SYS_NTSC, 0, 0, 32, 2, 79}, '{M480I, SYS_NTSC, 1, 0, 32, 2, 79}, '{M576I, SYS_PAL,  0, 0, 32, 2, -1},
        '{M480I, SYS_NTSC, 0, 0, -30, 2, -1}, '{M576I, SYS_PAL,  1, 0, -30, 2, -1}, '{M240P, SYS_NTSC, 1, 1, 32, 2, 83},
        '{M288P, SYS_PAL,  0, 0, -30, 2, -1}, '{M480P, SYS_NTSC, 0, 0, 0, 1, 44}, '{M480P, SYS_PAL,  1, 0, 0, 1, 44}};

    task automatic t_decode();
        $display("each sample by the formulas (within %0.1f of 255) and each patch decoded (within %0.1f):", TOL, RGB_TOL);
        for (int i = 0; i < NRUN; i++)
            one(r_what[i], r_cfg[i][0], r_cfg[i][1], 1'(r_cfg[i][2]), 1'(r_cfg[i][3]), r_cfg[i][4], r_cfg[i][5], r_cfg[i][6]);
    endtask

    // ---- 19.6, 1: the carrier's frequency, and no jump
    task automatic t_freq();
        // 19.2's three, and others between 2.7 and 5.3 MHz: every bit below the top ones set,
        // the lowest bit alone beside the top ones, and three of no pattern
        logic [39:0] incs [8] = '{40'h24A7900000, 40'h2D66770A3D, 40'h249D400000, 40'h35A1C2D3E5,
                                  40'h1FFFFFFFFF, 40'h3000000001, 40'h2B3C4D5E6F, 40'h1B4E81B4E9};
        $display("the carrier at the pins against increment * video clocks / 2^40:");
        mode(M480I);
        colour(SYS_NTSC, 0);
        @(negedge vclk); csync = 0; on = 1;
        foreach (incs[j]) begin
            @(negedge vclk); inc = incs[j];
            repeat (8) @(negedge vclk);
            watch(4);
            fields(4);
            @(negedge vclk); tv = 0;
            told($sformatf("increment %010x, two frames", incs[j]));
            if (n_lines < 1000) err("the carrier: too few lines judged");
            if (th_hi - th_lo > 2.0) err($sformatf("increment %010x: the phase at the pins moved by %0.2f degrees in two frames", incs[j], th_hi - th_lo));
            if (drift() > 0.1 || drift() < -0.1) err($sformatf("increment %010x: the phase drifts, %0.3f degrees in two frames", incs[j], drift()));
        end
        // no jump when P0 or the picture's mode changes: the phase found now has to stay
        colour(SYS_NTSC, 0);
        watch(4);
        fields(2);
        keep = 1;
        colour(SYS_NTSC, 1);  @(negedge vclk); settle = 3; fields(2);        // composite
        @(negedge vclk); pal = 1; settle = 3; fields(2);                     // PAL's rules, the same carrier
        @(negedge vclk); cvbs = 0; settle = 3; fields(2);
        @(negedge vclk); on = 0; tv = 0;                                     // off for a while
        repeat (777_777) @(posedge vclk);
        @(negedge vclk); on = 1;
        repeat (30) @(posedge vclk);
        watch(4);
        fields(2);
        @(negedge vclk); pal = 0; settle = 3; fields(2);
        mode(M240P); settle = 4; fields(2);                                  // the picture's mode
        mode(M576I); settle = 4; fields(2);
        mode(M288P); settle = 4; fields(2);
        mode(M480I); settle = 4; fields(3);
        @(negedge vclk); tv = 0;
        told("through P0 and the mode changing");
        if (th_hi - th_lo > 2.0) err($sformatf("the carrier's phase moved by %0.2f degrees while P0 and the mode changed", th_hi - th_lo));
        if (n_lines < 3000) err("P0 and the mode changing: too few lines judged");
        keep = 0;
        $display("  the phase register: %0d clocks, each on by the increment as it stood", n_ph);
    endtask

    // ---- 19.6, 6: direct video
    task automatic t_dv();
        longint c0;
        c0 = n_dv;
        for (int m = 0; m < 5; m += 2) begin
            mode(m);
            for (int c = 0; c < 4; c++) begin
                colour(m == M576I ? SYS_PAL : SYS_NTSC, c[0]);
                @(negedge vclk); csync = c[1]; on = 1;
                fields(4);
                dvc = 1; fields(2); dvc = 0;
            end
        end
        @(negedge vclk); csync = 0;
        $display("direct video: %0d clocks with the analog pins' values and the syncs of 9.4", n_dv - c0);
        if (n_dv - c0 < 10_000_000) err("direct video: too few clocks compared");
    endtask

    // ---- 19.6, 7 with k beyond what fits: the strongest colours stop at 0 and 255
    task automatic t_hot();
        hot = 1;
        $display("k = %0d / 1024, more than fits:", K);
        for (int i = 0; i < 3; i++) begin
            one(i == 1 ? "576i PAL S-Video" : i == 0 ? "480i NTSC S-Video" : "480i NTSC composite",
                i == 1 ? M576I : M480I, i == 1 ? SYS_PAL : SYS_NTSC, i == 2, 0, 0, 2, -1);
            $display("    %0d samples that the formulas put beyond 0 or 255", n_clamp);
            if (i < 2 && n_clamp < 1000) err($sformatf("only %0d samples at the limits", n_clamp));
            if (i == 2 && n_clamp != 0) err("composite beyond 0 or 255 by the formulas");
        end
    endtask

    // ---- the dump: two frames of colour bars, a line a video clock
    task automatic dump1(input string dir, input string name, input int m, input int sys, input logic c);
        string fn;
        fn = {dir, "/", name, ".txt"};
        mode(m);
        colour(sys, c);
        @(negedge vclk); csync = 0; ypbpr = 0; HSH = 0; pat = 1; junk = 0; on = 1;
        watch(4);
        fields(3);
        dfd = $fopen(fn, "w");
        if (dfd == 0) begin err({"cannot write ", fn}); return; end
        $fwrite(dfd, "# one line a video clock (25 MHz, 40 ns): red green blue hsync vsync de\n");
        $fwrite(dfd, "# red, green, blue: the eight bits a colour has at the analog pins' stage (the pins carry the top six of each, the low two go to boards with 8-bit converters); hsync, vsync: the two sync pins, low during a sync (separate syncs); de: the analog data enable, high in the picture\n");
        $fwrite(dfd, "# %s, %0d pixels a line of %0d video clocks each, sync from pixel %0d to %0d, %0d + %0d lines; ",
                mname, HT, PL, HS0, HS1, LF0, LF1);
        if (sys == SYS_NTSC) $fwrite(dfd, "NTSC; "); else $fwrite(dfd, "PAL; ");
        if (c) $fwrite(dfd, "composite\n"); else $fwrite(dfd, "S-Video\n");
        $fwrite(dfd, "# command 0x41: P0 = %0d, phase increment 0x%010x, START %0d, END %0d; the encoder's k = %0d/1024, bursts %0d (NTSC) and %0d (PAL)\n",
                {pal, cvbs, on}, inc, b_first, b_last, K, u_yc.BURST_N, u_yc.BURST_P);
        $fwrite(dfd, "# colour bars at 100 %% on every active line, 80 pixels each: white, yellow, cyan, green, magenta, red, blue, black\n");
        dtotal = 2 * longint'(LF0 + LF1) * longint'(HT) * longint'(PL);
        $fwrite(dfd, "# two frames, from the first field's first picture clock on: %0d lines follow\n", dtotal);
        darm = 1;
        wait (!darm);
        wait (dn == dtotal);
        @(negedge vclk);
        $fclose(dfd);
        dfd = 0;
        tv = 0;
        told({"dump ", name});
        $display("  wrote %s: %0d lines", fn, dn);
        @(negedge vclk); pat = 0; junk = 1;
    endtask
    task automatic t_dump(input string dir);
        dump1(dir, "480i_ntsc_svideo", M480I, SYS_NTSC, 0);
        dump1(dir, "480i_ntsc_cvbs",   M480I, SYS_NTSC, 1);
        dump1(dir, "576i_pal_svideo",  M576I, SYS_PAL,  0);
        dump1(dir, "576i_pal_cvbs",    M576I, SYS_PAL,  1);
    endtask

    string ddir;
    initial begin
        repeat (20) @(posedge vclk);
        t_table();
        if (K != 768) t_hot();
        else if ($value$plusargs("dump=%s", ddir)) t_dump(ddir);
        else begin
            t_off();
            t_decode();
            t_freq();
            t_dv();
        end
        $display("tb_own_yc (k = %0d/1024): %0d errors", K, errors);
        if (errors == 0) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #200s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
