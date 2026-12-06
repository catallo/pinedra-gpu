// tb_own_ar.sv - A framebuffer of half the lines on HDMI (doc/FRAMEWORK_INTERFACE.md section
// 20): fpga/own/vid_geom.sv with the rule of its vid_ratio, vid_fetch.sv, vid_scale.sv
//
// Three outputs side by side on the same clocks, with the same mode and main's same settings,
// each with a reader and a memory of its own:
//
//   was   vid_geom.sv without the rule: the file as it is with vid_ratio's height made the
//         framebuffer's own (the Makefile makes it, its modules renamed `_was`), showing the
//         framebuffer. (Until 2026-11-24 the file as it stood before the rule, from commit
//         89175a2; section 24 has changed the steps vid_geom.sv hands on for a filtered picture
//         since, and the comparison is of the rule alone.)
//   now   the stages as they are, showing the framebuffer
//   two   the stages as they are, showing a framebuffer of twice the lines that holds every
//         line of the first twice (when the first is more than twice as wide as tall;
//         otherwise the same framebuffer once more)
//
// A scene is a framebuffer and main's settings, set in a front porch (where the core changes
// its framebuffer), and the whole frame that follows. Of that frame:
//
//   - the picture's place and size, measured on the pins of `now`: the memory holds no black
//     pixel, so every pixel that is not black is the picture's. Against section 9.3's rules
//     with section 20.1's ratio, worked out here, and for the section's table against the
//     numbers written there;
//   - `was` against `now`, every clock of the frame: the same de, hs, vs and colour for every
//     framebuffer that is no more than twice as wide as tall, and with "free scale" for any;
//     another picture where the rule applies. And for those framebuffers vid_geom.sv has the
//     frame's set and the picture's place ready in the very clock in which it had them before
//     the rule, every output the same;
//   - `two` against `now`, every clock: with nearest pixels the same colour, pixel for pixel;
//   - with the filter, the lines' pace: the memory then holds lines of one colour each which
//     say what line they are (three ramps over eight lines, each wrapping elsewhere), and
//     every picture line's place in the framebuffer is read from its colour on the pins. It
//     begins at the first line and ends at the last, never goes back, leaves no line out, and
//     a framebuffer of 640 x 240 is gone through half as fast as one of 640 x 480 in the same
//     picture.
//
// Every read of a memory has to lie within the framebuffer's own lines: h of them, whatever
// the ratio says.
//
// The modes: 1920 x 1080, 1280 x 720, and 1080p at 100 Hz with pixel repetition (the mode of
// section 17: 960 pixels a line on the pins, each twice on the screen).
//
// And "Full screen" (section 26): while the core reports no ratio for the picture (vid_geom's
// `fill`, which the top level gives it with main's ratio of 0 : 0) the picture fills the area
// to fill, the mode's or main's sizes (section 9.3), whatever the framebuffer's shape: 640 x 480
// and 640 x 240 in 1920 x 1080, in main's 1600 x 900, filtered, in 1280 x 720 and with pixel
// repetition; the frame after it has the ratio again. `was` shows those frames as `now` does.
//
// +first ends the run at its first error (faults.py: a run with a fault need not go on).

`timescale 1ns/1ps
module tb_own_ar;
    logic clk = 0, uclk = 0, pclk = 0;
    real  pper = 6.734;
    always #5 clk = ~clk;
    always #5.07 uclk = ~uclk;
    always #(pper / 2.0) pclk = ~pclk;

    int errors = 0;
    bit at_first = 0;                                // +first: the run ends at its first error (faults.py asks for it)
    initial at_first = $test$plusargs("first") != 0;
    task automatic err(input string s);
        errors++;
        if (errors < 40) $display("ERROR %0t: %s", $time, s);
        if (at_first) begin
            $display("FAIL");
            $fatal(1);
        end
    endtask

    // ---- the settings ----
    logic        rst = 1, prst = 1, urst = 1;
    logic [31:0] c_base = 32'h3000_0000;             // the framebuffer, as the core holds it
    logic [11:0] c_w = 640, c_h = 480;
    logic [13:0] c_stride = 2560;
    bit          dbl = 0;                            // `two` has twice the lines, each of the framebuffer's twice
    bit          code = 0;                           // the memory holds lines of one colour each
    logic [11:0] m_w = 1920, m_h = 1080, set_w = 0, set_h = 0;
    logic        m_rep = 0, free_scale = 0, flt = 0;
    logic        fill = 0;                           // no ratio for the picture: "Full screen" (section 26)
    // the filter tables' write side (section 24.3): their power-up content, nearest pixels, as
    // ctl_system.sv writes it
    logic        t_we = 0;
    logic [8:0]  t_wa = 0;
    logic [9:0]  t_wd = 0;
    task automatic tables_nearest();
        for (int i = 0; i < 512; i++) begin
            @(negedge clk);
            t_we = 1; t_wa = 9'(i); t_wd = ((i % 4 == 1 && ((i / 4) % 64) < 32) || (i % 4 == 2 && ((i / 4) % 64) >= 32)) ? 10'd128 : 10'd0;
        end
        @(negedge clk); t_we = 0;
    endtask
    logic [12:0] t_hact = 1920, t_hfp = 88, t_hs = 44, t_hbp = 148;
    logic [11:0] t_vact = 1080, t_vfp = 4, t_vs = 5, t_vbp = 36;

    // ---- the memory ----
    // A picture that depends on the address and has no black pixel. Or lines of one colour
    // each: red, green and blue go up by 32 a line over eight lines and fall back to 0 behind
    // line 7, 5 and 3 of the eight, so that between any two neighbours two of the three say how
    // far a blend has gone from one to the other. For `two`, a row is the framebuffer's row / 2.
    function automatic logic [31:0] mem_px(input longint unsigned a, input bit two);
        longint rel = longint'(a) - longint'(c_base), st = longint'(c_stride);
        longint row = (rel < 0) ? 0 : rel / st;
        longint off = rel - row * st;
        longint unsigned src, h;
        if (two) row = row / 2;
        if (code) return {8'd0, 8'(32 * (row % 8)), 8'(32 * ((row + 2) % 8)), 8'(32 * ((row + 4) % 8))};
        src = longint'(c_base) + row * st + off;
        h = (src >> 2) * 64'h9E3779B97F4A7C15;
        h ^= h >> 29; h *= 64'hBF58476D1CE4E5B9; h ^= h >> 32;
        return h[31:0] | 32'h0001_0101;
    endfunction
    // the framebuffer's first byte, and each output's last line's end (a framebuffer changes
    // where nothing of the one before is read any more)
    longint unsigned lo = 0;
    longint unsigned hi [3] = '{0, 0, 0};
    longint n_beats = 0, n_reads = 0;

    // ---- the three outputs ----
    logic [23:0] rgb [3];
    logic        hs [3], vs [3], de [3], vbl [3];
    for (genvar g = 0; g < 3; g++) begin : o
        wire  [11:0] fb_h = (g == 2 && dbl) ? {c_h[10:0], 1'b0} : c_h;
        logic [31:0] f_base;
        logic [13:0] f_stride;
        logic [11:0] f_w, f_h, g_y0, g_ph;
        logic [12:0] g_x0, g_pw;
        logic [1:0]  g_hmode, g_vmode;
        logic [25:0] g_hstep, g_vstep;
        logic        ok, fl, wt;
        logic [10:0] want;
        logic        m_rd, m_dout_ready = 0;
        logic [27:0] m_addr;
        logic [7:0]  m_bcnt;
        logic [127:0] m_dout = 0;
        logic [4:0]  lb_we;
        logic [8:0]  lb_wa;
        logic [95:0] lb_wd;
        logic [9:0]  lb_off;
        if (g == 0) begin : was
            vid_geom_was u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base(c_base), .fb_w(c_w), .fb_h, .fb_stride(c_stride),
                .m_w, .m_h, .m_rep, .set_w, .set_h, .free_scale, .fill, .flt, .f_base, .f_stride, .f_w, .f_h,
                .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
        end else begin : now
            vid_geom u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base(c_base), .fb_w(c_w), .fb_h, .fb_stride(c_stride),
                .m_w, .m_h, .m_rep, .set_w, .set_h, .free_scale, .fill, .flt, .f_base, .f_stride, .f_w, .f_h,
                .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
        end
        vid_fetch u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
            .m_rd, .m_addr, .m_bcnt, .m_busy(1'b0), .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd, .lb_off);
        // (the filter tables as at power-up: written by the bench before the reset's end)
        vid_scale u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
            .f_w, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
            .g_hstep, .g_vstep, .black(1'b0), .fwait(1'b0), .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd, .lb_off,
            .tclk(clk), .t_we, .t_wa, .t_wd,
            .rgb(rgb[g]), .rgb_m(), .hs(hs[g]), .vs(vs[g]), .de(de[g]), .de_e(), .vs_e(), .vbl(vbl[g]));
        // the memory: a beat a clock, four clocks after it was asked for; nothing is read
        // beyond the framebuffer's last line (the beat its last pixel is in ends it)
        longint unsigned dq_addr [$];
        int     dq_time [$];
        int     unow = 0;
        always @(posedge uclk) begin
            unow <= unow + 1;
            if (m_rd && !urst) begin
                longint unsigned a0, a1;
                a0 = longint'(m_addr) * 16; a1 = a0 + longint'(m_bcnt) * 16;
                n_reads++;
                if (a0 < (lo & ~64'd15) || a1 > ((hi[g] + 64'd15) & ~64'd15))
                    err($sformatf("%s: a read of %0d beats at %08x, outside the framebuffer's lines (%08x to %08x)",
                        g == 0 ? "was" : g == 1 ? "now" : "two", m_bcnt, a0, lo, hi[g]));
                for (int i = 0; i < int'(m_bcnt); i++) begin
                    dq_addr.push_back((longint'(m_addr) + longint'(i)) * 16);
                    dq_time.push_back(unow + 4);
                end
            end
            m_dout_ready <= 0;
            if (dq_addr.size() != 0 && dq_time[0] <= unow) begin
                longint unsigned a;
                bit two;
                a = dq_addr.pop_front(); two = g == 2 && dbl;
                void'(dq_time.pop_front());
                m_dout_ready <= 1;
                m_dout <= {mem_px(a + 12, two), mem_px(a + 8, two), mem_px(a + 4, two), mem_px(a, two)};
                n_beats++;
            end
        end
    end

    // ---- the frame's set and the picture's place, beside the stage before the rule ----
    // `now` has a frame's place ready (its `ok` rises): g_n. `was` has its own ready in that
    // very clock, and the set and the place are the same to the bit: g_same.
    wire [175:0] geo0 = {o[0].f_base, o[0].f_stride, o[0].f_w, o[0].f_h, o[0].g_x0, o[0].g_pw, o[0].g_y0, o[0].g_ph,
                         o[0].g_hmode, o[0].g_vmode, o[0].g_hstep, o[0].g_vstep};
    wire [175:0] geo1 = {o[1].f_base, o[1].f_stride, o[1].f_w, o[1].f_h, o[1].g_x0, o[1].g_pw, o[1].g_y0, o[1].g_ph,
                         o[1].g_hmode, o[1].g_vmode, o[1].g_hstep, o[1].g_vstep};
    logic   ok0_q = 0, ok1_q = 0;
    longint g_n = 0, g_same = 0;
    always @(posedge clk) begin
        ok0_q <= o[0].ok; ok1_q <= o[1].ok;
        if (o[1].ok && !ok1_q) begin
            g_n++;
            if (o[0].ok && !ok0_q && geo0 === geo1) g_same++;
        end
    end

    // ---- the pins, a frame at a time ----
    // A frame here is from the end of a picture's last line to the end of the next one's: the
    // blank and the picture behind it. Under way (c_*), and the last whole one's (f_*).
    longint n_done = 0;
    int     x = 0, y = 0;
    logic   de_q = 0;
    int     c_lit = 0, c_x0 = 99999, c_x1 = -1, c_y0 = 99999, c_y1 = -1;       // pixels of `now` that are not black; their bounds
    longint c_dwas = 0, c_dtwo = 0, c_ck = 0;        // clocks in which `was`, `two` did not show the colour `now` shows
    int     c_unflat = 0;                            // pixels of another colour than their line's first
    bit     c_has = 0;
    logic [23:0] c_first, c_col [4096];              // a line's first colour
    int     f_lit, f_x0, f_x1, f_y0, f_y1, f_unflat;
    longint f_dwas, f_dtwo, f_ck;
    logic [23:0] f_col [4096];
    always @(posedge pclk) if (prst) begin
        x = 0; y = 0; de_q <= 0; c_has = 0;
        c_lit = 0; c_x0 = 99999; c_x1 = -1; c_y0 = 99999; c_y1 = -1; c_dwas = 0; c_dtwo = 0; c_ck = 0; c_unflat = 0;
    end else begin
        c_ck++;
        // the mode's timing is every output's
        if ({de[0], hs[0], vs[0]} !== {de[1], hs[1], vs[1]} || {de[2], hs[2], vs[2]} !== {de[1], hs[1], vs[1]})
            err($sformatf("de, hs, vs: was %b%b%b, now %b%b%b, two %b%b%b", de[0], hs[0], vs[0], de[1], hs[1], vs[1], de[2], hs[2], vs[2]));
        if (rgb[0] !== rgb[1]) c_dwas++;
        if (rgb[2] !== rgb[1]) c_dtwo++;
        if (de[1]) begin
            if (rgb[1] !== 24'd0) begin
                c_lit++;
                if (x < c_x0) c_x0 = x;
                if (x > c_x1) c_x1 = x;
                if (y < c_y0) c_y0 = y;
                if (y > c_y1) c_y1 = y;
                if (!c_has) begin c_has = 1; c_first = rgb[1]; c_col[y] = rgb[1]; end
                else if (rgb[1] !== c_first) c_unflat++;
            end
            x++;
        end else if (rgb[1] !== 24'd0) err("colour outside the active picture");
        if (de_q && !de[1]) begin
            x = 0; y++; c_has = 0;
            if (y == int'(t_vact)) begin
                f_lit = c_lit; f_x0 = c_x0; f_x1 = c_x1; f_y0 = c_y0; f_y1 = c_y1; f_unflat = c_unflat;
                f_dwas = c_dwas; f_dtwo = c_dtwo; f_ck = c_ck;
                f_col = c_col;
                c_lit = 0; c_x0 = 99999; c_x1 = -1; c_y0 = 99999; c_y1 = -1; c_dwas = 0; c_dtwo = 0; c_ck = 0; c_unflat = 0;
                y = 0;
                n_done++;
            end
        end
        de_q <= de[1];
    end

    // ---- the scenes' tools ----
    int     n_scenes = 0, n_modes = 0, n_same = 0, n_ruled = 0, n_two = 0, n_table = 0, n_pace = 0, n_full = 0;
    longint n_same_ck = 0, n_two_px = 0;
    longint f_geo_n, f_geo_same;                     // the last frame's: places worked out, and as before the rule
    // the frame under way ends
    task automatic frame();
        longint d0 = n_done;
        longint left = 4 * longint'(t_hact + t_hfp + t_hs + t_hbp) * longint'(t_vact + t_vfp + t_vs + t_vbp);
        do begin @(negedge pclk); left--; end while (n_done == d0 && left > 0);
        if (left == 0) begin
            $display("tb_own_ar: no frame ends");
            $display("FAIL");
            $fatal(1);
        end
    endtask
    // a mode: the outputs stop, then begin with their blank; the first frame has no lines read yet
    task automatic mode(input int hact, input int hfp, input int hsw, input int hbp,
                        input int vact, input int vfp, input int vsw, input int vbp, input bit rep, input real per);
        @(negedge pclk); prst = 1;
        m_w = 12'(hact); m_h = 12'(vact); m_rep = rep;
        t_hact = 13'(hact); t_hfp = 13'(hfp);
        t_hs = 13'(hsw); t_hbp = 13'(hbp);
        t_vact = 12'(vact); t_vfp = 12'(vfp); t_vs = 12'(vsw); t_vbp = 12'(vbp);
        pper = per;
        repeat (20) @(negedge pclk);
        prst = 0;
        frame(); frame();
        n_modes++;
        if (rep) $display("the mode %0d x %0d, every pixel twice on the screen:", hact, vact);
        else     $display("the mode %0d x %0d:", hact, vact);
    endtask
    // a scene's name
    function automatic string scene(input int w, input int h);
        string s = $sformatf("%0d x %0d", w, h);
        if (set_w != 0 && set_h != 0) s = {s, $sformatf(" into main's %0d x %0d", set_w, set_h)};
        else if (set_w != 0)          s = {s, $sformatf(" into main's width of %0d", set_w)};
        else if (set_h != 0)          s = {s, $sformatf(" into main's height of %0d", set_h)};
        if (free_scale) s = {s, ", free scale"};
        if (fill)       s = {s, ", full screen"};
        if (flt)        s = {s, ", filtered"};
        return s;
    endfunction
    // A framebuffer of w x h (its rows 4 * w bytes apart) and main's settings, set in the front
    // porch behind the frame under way, where the core changes its framebuffer (the blank level
    // is low there); and the frame after it, whole. `lines`: the memory holds the lines' code.
    // `fi`: the core's "Full screen" (section 26), set with the rest.
    task automatic shot(input int w, input int h, input int sw = 0, input int sh = 0, input bit fs = 0,
                        input bit filter = 0, input bit lines = 0, input bit fi = 0);
        frame();
        if (vbl[1]) err("the bench: the blank level is up where the framebuffer changes");
        @(negedge clk);
        c_w = 12'(w); c_h = 12'(h); c_stride = 14'(4 * w);
        dbl = w > 2 * h; code = lines;
        set_w = 12'(sw); set_h = 12'(sh); free_scale = fs; flt = filter; fill = fi;
        lo = longint'(c_base);
        for (int g = 0; g < 3; g++) hi[g] = longint'(c_base) + longint'((g == 2 && dbl) ? 2 * h : h) * longint'(4 * w);
        f_geo_n = g_n; f_geo_same = g_same;
        frame();
        f_geo_n = g_n - f_geo_n; f_geo_same = g_same - f_geo_same;
        n_scenes++;
    endtask
    // Section 9.3's fit with section 20.1's ratio, in the mode's pixels (with pixel repetition
    // the screen is twice as wide as the mode: the fit is made there and its width halved).
    // With free scale, or with no ratio reported ("Full screen", section 26), the area itself.
    task automatic fit(input int w, input int h, output int x0, output int y0, output int pw, output int ph);
        int W = int'(m_w), H = int'(m_h), aw, ah, ay, k, t;
        ay = (w > 2 * h) ? 2 * h : h;                // the ratio is w : ay
        aw = (set_w != 0 && int'(set_w) < W) ? int'(set_w) : W;
        ah = (set_h != 0 && int'(set_h) < H) ? int'(set_h) : H;
        if (free_scale || fill) begin pw = aw; ph = ah; end
        else begin
            k = m_rep ? 2 : 1;
            t = ah * w / ay;
            if (t <= k * aw) begin pw = t / k; ph = ah; end
            else begin pw = aw; ph = k * aw * ay / w; end
        end
        x0 = (W - pw) / 2; y0 = (H - ph) / 2;
    endtask
    // The frame just shown. The picture's place and size on the pins (ew x eh: what the
    // section's table gives for it, as the pins have it; 0: the table has no such row); the
    // stages before the change; the framebuffer of twice the lines.
    task automatic check(input int w, input int h, input int ew = 0, input int eh = 0);
        int  x0, y0, pw, ph;
        bit  same = w <= 2 * h || free_scale || fill;
        string what = scene(w, h);
        fit(w, h, x0, y0, pw, ph);
        if (same) $display("  %s: %0d x %0d at (%0d, %0d) on the pins", what, f_x1 - f_x0 + 1, f_y1 - f_y0 + 1, f_x0, f_y0);
        else      $display("  %s: %0d x %0d at (%0d, %0d) on the pins; before the rule another colour in %0d clocks",
                           what, f_x1 - f_x0 + 1, f_y1 - f_y0 + 1, f_x0, f_y0, f_dwas);
        if (ew != 0) begin
            n_table++;
            if (pw != ew || ph != eh) err($sformatf("%s: the bench's fit gives %0d x %0d, the section's table %0d x %0d", what, pw, ph, ew, eh));
        end
        if (f_lit != pw * ph || f_x0 != x0 || f_x1 != x0 + pw - 1 || f_y0 != y0 || f_y1 != y0 + ph - 1)
            err($sformatf("%s: the picture on the pins is %0d x %0d at (%0d, %0d), %0d pixels of it not black; expected %0d x %0d at (%0d, %0d)",
                what, f_x1 - f_x0 + 1, f_y1 - f_y0 + 1, f_x0, f_y0, f_lit, pw, ph, x0, y0));
        if (f_geo_n != 1) err($sformatf("%s: the picture's place was worked out %0d times for the frame", what, f_geo_n));
        if (same) begin
            n_same++; n_same_ck += f_ck;
            if (f_dwas != 0) err($sformatf("%s: %0d clocks of the frame's %0d with another colour than the stages before the rule show", what, f_dwas, f_ck));
            if (f_geo_same != 1) err($sformatf("%s: the frame's set and the picture's place are not what vid_geom.sv gave before the rule, or not in the clock it gave them in", what));
        end else begin
            n_ruled++;
            if (f_dwas == 0) err($sformatf("%s: the frame is the one the stages before the rule show", what));
            if (f_geo_same != 0) err($sformatf("%s: the picture's place is the one of before the rule", what));
        end
        if (!dbl) begin
            if (f_dtwo != 0) err($sformatf("%s: the bench: the same framebuffer shown twice differs in %0d clocks", what, f_dtwo));
        end else if (!flt) begin
            n_two++; n_two_px += longint'(pw) * longint'(ph);
            if (f_dtwo != 0)
                err($sformatf("%s: a framebuffer of %0d x %0d that holds every line twice gives another colour in %0d clocks", what, w, 2 * h, f_dtwo));
        end else
            // (with the filter the two need not agree to the last bit: where a picture line lies
            // across two of the framebuffer's, its weights are rounded from other steps)
            $display("    (a framebuffer of %0d x %0d that holds every line twice: another colour in %0d clocks)", w, 2 * h, f_dtwo);
    endtask
    task automatic row(input int w, input int h, input int ew = 0, input int eh = 0);
        shot(w, h);
        check(w, h, ew, eh);
    endtask
    // "Full screen" (section 26): a framebuffer of w x h with no ratio reported, main's sizes
    // sw x sh (0: none), filtered or not. The picture has to fill the area to fill, ew x eh as
    // written here (in the mode's pixels), centred: check() measures it on the pins against
    // fit(), and fit() has to give these figures.
    task automatic full(input int w, input int h, input int sw, input int sh, input bit filter, input int ew, input int eh);
        int x0, y0, pw, ph;
        shot(w, h, sw, sh, 0, filter, 0, 1);
        check(w, h);
        fit(w, h, x0, y0, pw, ph);
        n_full++;
        if (pw != ew || ph != eh || x0 != (int'(m_w) - ew) / 2 || y0 != (int'(m_h) - eh) / 2)
            err($sformatf("%s: the bench's fit gives %0d x %0d at (%0d, %0d), the area to fill is %0d x %0d", scene(w, h), pw, ph, x0, y0, ew, eh));
    endtask

    // ---- the lines' pace, read from the pins ----
    function automatic bit near8(input real a, input real b);
        real d = a - b;
        if (d < 0.0) d = -d;
        if (d > 4.0) d = 8.0 - d;
        return d < 0.07;
    endfunction
    // where in its eight lines a colour of the lines' code lies: each ramp says it, and two of
    // the three agree (the third may be on its way back to 0)
    function automatic real place8(input logic [23:0] c, output bit good);
        real p [3];
        p[0] = real'(c[23:16]) / 32.0;
        p[1] = real'(c[15:8]) / 32.0 - 2.0;
        p[2] = real'(c[7:0]) / 32.0 - 4.0;
        for (int i = 0; i < 3; i++) if (p[i] < 0.0) p[i] += 8.0;
        good = 1;
        if (near8(p[0], p[1])) return p[0];
        if (near8(p[0], p[2])) return p[0];
        if (near8(p[1], p[2])) return p[1];
        good = 0;
        return 0.0;
    endfunction
    // The frame just shown, of a framebuffer that holds the lines' code: the place of every
    // picture line in the framebuffer. `adv`: lines of the framebuffer from the picture's first
    // line to its last; `lmin`, `lmax`: the fewest and the most picture lines that one line of
    // the framebuffer is the nearest of.
    task automatic pace(input int w, input int h, output real adv, output int lmin, output int lmax);
        int  x0, y0, pw, ph, own [4096], j, n, missing;
        bit  seen [4096], good;
        real p, p8, q8, d, first, step, fr;
        string what = {scene(w, h), ", the lines' pace"};
        fit(w, h, x0, y0, pw, ph);
        step = real'(h) / real'(ph);
        adv = 0.0; lmin = 0; lmax = 0;
        n_pace++;
        if (f_unflat != 0) err($sformatf("%s: %0d pixels of another colour than their line's first, from lines of one colour", what, f_unflat));
        for (int i = 0; i < h; i++) begin own[i] = 0; seen[i] = 0; end
        for (int l = 0; l < ph; l++) begin
            p8 = place8(f_col[y0 + l], good);
            if (!good) begin err($sformatf("%s: picture line %0d has the colour %06x, which is no line's and lies between no two", what, l, f_col[y0 + l])); return; end
            if (l == 0) begin
                p = p8; first = p8;
                if (p >= 1.0) err($sformatf("%s: the picture's first line is at line %0.2f of the framebuffer's eight", what, p));
            end else begin
                d = p8 - q8;
                if (d < -4.0) d += 8.0; else if (d > 4.0) d -= 8.0;
                if (d < -0.04) err($sformatf("%s: picture line %0d goes back by %0.2f lines", what, l, -d));
                if (d > (step > 1.0 ? step : 1.0) + 0.07) err($sformatf("%s: picture line %0d is %0.2f lines on from the one before", what, l, d));
                p += d;
            end
            q8 = p8;
            // the lines this picture line has something of, and the nearest
            j  = int'($floor(p + 0.03));
            fr = p - real'(j);
            if (j >= 0 && j < h && fr < 0.97) seen[j] = 1;
            if (fr > 0.03 && j + 1 < h) seen[j + 1] = 1;
            n = int'($floor(p + 0.5));
            if (n >= 0 && n < h) own[n]++;
            else err($sformatf("%s: picture line %0d is at line %0.2f, the framebuffer has %0d", what, l, p, h));
        end
        if (p < real'(h) - 2.0 || p > real'(h) - 0.96) err($sformatf("%s: the picture's last line is at line %0.2f, the framebuffer's last is %0d", what, p, h - 1));
        adv = p - first;
        missing = 0; lmin = 99999; lmax = 0;
        for (int i = 0; i < h; i++) begin
            if (!seen[i]) missing++;
            if (own[i] < lmin) lmin = own[i];
            if (own[i] > lmax) lmax = own[i];
        end
        if (missing != 0) err($sformatf("%s: %0d of the framebuffer's %0d lines are in no picture line", what, missing, h));
        // no smaller than the framebuffer: every line is the nearest of ph / h picture lines,
        // rounded down or up, and the picture ends on the last line itself
        if (ph >= h) begin
            if (lmin < ph / h || lmax > (ph + h - 1) / h) err($sformatf("%s: a line of the framebuffer is the nearest of %0d to %0d picture lines, by the sizes %0d to %0d", what, lmin, lmax, ph / h, (ph + h - 1) / h));
            if (adv < real'(h - 1) - 0.04 || adv > real'(h - 1) + 0.04) err($sformatf("%s: %0.2f lines from the picture's first line to its last, the framebuffer has %0d", what, adv, h));
        end else if (adv < real'(ph - 1) * step - 0.1 || adv > real'(ph - 1) * step + 0.1)
            err($sformatf("%s: %0.2f lines from the picture's first line to its last, by the sizes %0.2f", what, adv, real'(ph - 1) * step));
        $display("    %0d picture lines go through %0.2f lines of the framebuffer's %0d, each of those the nearest of %0d to %0d",
                 ph, adv, h, lmin, lmax);
    endtask
    // a framebuffer of 640 x 240 and one of 640 x 480 with the filter, in the same picture: half the pace
    task automatic pace_pair();
        real a1, a2;
        int  n1, x1, n2, x2;
        shot(640, 240, 0, 0, 0, 1, 1); check(640, 240); pace(640, 240, a1, n1, x1);
        shot(640, 480, 0, 0, 0, 1, 1); check(640, 480); pace(640, 480, a2, n2, x2);
        if (a2 - 2.0 * a1 < 0.9 || a2 - 2.0 * a1 > 1.1)
            err($sformatf("640 x 240 goes through %0.2f lines where 640 x 480 goes through %0.2f: not half the pace", a1, a2));
        if (n1 < 2 * n2 || x1 > 2 * x2) err($sformatf("a line of 640 x 240 is the nearest of %0d to %0d picture lines, one of 640 x 480 of %0d to %0d: not twice as many", n1, x1, n2, x2));
    endtask

    // the section's table and the two rows beside its limit; as the pins of the mode have them
    task automatic table_rows(input int w240, input int w288, input int w319, input int w641, input int w2, input int h2,
                              input int wfull, input int hfull);
        row(640, 240, w240, hfull);
        row(640, 480, w240, hfull);                  // then 640 x 480, then 640 x 240 again: a frame each, each of its own ratio
        row(640, 240, w240, hfull);
        row(640, 288, w288, hfull);
        row(640, 319, w319, hfull);
        row(640, 320, w2, h2);                       // twice as wide as tall, no more: as before
        row(641, 320, w641, hfull);                  // (not in the table: the least that is more)
        row(2048, 1024, w2, h2);
        row(1280, 720, wfull, hfull);
        row(1920, 1080, wfull, hfull);
    endtask

    real a_, b_;
    int  n_, x_;
    initial begin
        lo = longint'(c_base);                       // (640 x 480 until the first scene)
        for (int g = 0; g < 3; g++) hi[g] = longint'(c_base) + 480 * 2560;
        tables_nearest();
        repeat (10) @(posedge clk);
        rst = 0; urst = 0;

        // ---- 1920 x 1080 ----
        mode(1920, 88, 44, 148, 1080, 4, 5, 36, 0, 6.734);
        table_rows(1440, 1200, 1083, 1081, 1920, 960, 1920, 1080);
        // main's sizes smaller than the mode: the height limits, the width limits; free scale
        shot(640, 240, 1600, 900); check(640, 240);
        shot(640, 240, 800, 900);  check(640, 240);
        shot(640, 288, 1600, 900); check(640, 288);
        shot(640, 240, 1600, 900, 1); check(640, 240);
        shot(640, 240, 0, 0, 1);   check(640, 240);
        // "Full screen" (section 26): no ratio, the area filled; then the ratio again
        full(640, 480, 0, 0, 0, 1920, 1080);
        full(640, 240, 0, 0, 0, 1920, 1080);
        full(640, 240, 1600, 900, 0, 1600, 900);
        full(640, 480, 0, 0, 1, 1920, 1080);
        shot(640, 240); check(640, 240);
        // the filter: the lines' pace; and other sizes against the stages before the rule
        pace_pair();
        shot(640, 288, 0, 0, 0, 1, 1); check(640, 288); pace(640, 288, a_, n_, x_);
        shot(640, 480, 0, 0, 0, 1); check(640, 480);
        shot(1280, 720, 0, 0, 0, 1); check(1280, 720);
        shot(800, 600, 0, 0, 0, 1); check(800, 600);
        shot(640, 320, 0, 0, 0, 1); check(640, 320);
        shot(161, 97, 0, 0, 0, 1); check(161, 97);
        shot(320, 240, 1000, 700, 0, 1); check(320, 240);

        // ---- 1280 x 720 ----
        mode(1280, 110, 40, 220, 720, 5, 5, 20, 0, 13.468);
        table_rows(960, 800, 722, 721, 1280, 640, 1280, 720);
        shot(640, 240, 1000, 600); check(640, 240);
        shot(640, 240, 1000, 600, 1); check(640, 240);
        full(640, 240, 0, 0, 0, 1280, 720);
        pace_pair();
        // smaller than the framebuffer down the frame: between two lines
        shot(640, 240, 0, 200, 0, 1, 1); check(640, 240); pace(640, 240, a_, n_, x_);
        shot(640, 480, 0, 0, 0, 1); check(640, 480);
        shot(1920, 1080, 0, 0, 0, 1); check(1920, 1080);
        shot(1024, 768, 0, 0, 0, 1); check(1024, 768);

        // ---- 1080p at 100 Hz, every pixel twice ----
        mode(960, 4, 22, 74, 1080, 4, 5, 36, 1, 8.386);
        table_rows(720, 600, 541, 540, 960, 960, 960, 1080);
        shot(640, 240, 800, 900); check(640, 240);
        shot(640, 240, 800, 900, 1); check(640, 240);
        full(640, 480, 0, 0, 0, 960, 1080);
        shot(640, 240, 0, 0, 0, 1, 1); check(640, 240); pace(640, 240, a_, n_, x_);
        shot(640, 480, 0, 0, 0, 1); check(640, 480);
        shot(1280, 720, 0, 0, 0, 1); check(1280, 720);

        $display("tb_own_ar: %0d frames in %0d modes, %0d of them with the table's figures; %0d as the stages before the rule show them (%0d clocks), %0d where the rule applies;",
                 n_scenes, n_modes, n_table, n_same, n_same_ck, n_ruled);
        $display("           %0d with nearest pixels as a framebuffer of twice the lines shows them (%0d pixels); the lines' pace read %0d times; %0d with \"Full screen\"; %0d beats in %0d reads; %0d errors",
                 n_two, n_two_px, n_pace, n_full, n_beats, n_reads, errors);
        if (errors == 0 && n_modes == 3 && n_scenes == 64 && n_table == 30 && n_same == 38 && n_ruled == 26 && n_two == 28 && n_pace == 7 && n_full == 6)
            $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    // nothing more is learnt from a run that is this wrong
    always @(posedge clk) if (errors > 60) begin
        $display("tb_own_ar: more than 60 errors, the run ends here");
        $display("FAIL");
        $fatal(1);
    end
    initial begin
        #3s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
