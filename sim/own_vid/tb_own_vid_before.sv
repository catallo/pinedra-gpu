// tb_own_vid_before.sv - The HDMI picture with no wait asked, beside the stage as it was before
// it could wait for a frame (doc/FRAMEWORK_INTERFACE.md section 17.4, the first point)
//
// Two outputs side by side on the same clocks, with the same mode, the same reset and the same
// framebuffer: vid_geom.sv, vid_fetch.sv and vid_scale.sv as they were in the commit the
// Makefile names (taken from the repository's history, their modules renamed `_before`), and as
// they are, with `fwait` at 0. From the reset's end on, every clock's de, hs and vs must be the
// same, and from the second frame on every clock's colour of a frame with nearest pixels (main's
// filter choice 0): the framebuffer is taken later in the blank now, and nothing else of the
// picture or the mode has changed. (A filtered frame's colours are section 24's since
// 2026-11-24, and sim/own_flt's to check.) The framebuffer changes in the middle of pictures,
// where both take the new one for the next frame.
//
// The modes: those of tb_own_vid.sv and of tb_own_top.sv, 1280 x 720, and the mode section 17
// names. The small ones run on a slower clock here than in tb_own_vid.sv: the stage as it was
// took the picture's place half a line into the blank, and a line has to last 3 us or more
// for the place to be worked out by then (the least a mode of main's has is more than 6).

`timescale 1ns/1ps
module tb_own_vid_before;
    logic clk = 0, uclk = 0, pclk = 0;
    real  pper = 9.3;
    always #5 clk = ~clk;
    always #5.07 uclk = ~uclk;
    always #(pper / 2.0) pclk = ~pclk;

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 30) $display("ERROR %0t: %s", $time, s);
    endtask

    logic        rst = 1, prst = 1, urst = 1;
    logic [31:0] fb_base = 32'h3000_0000;
    logic [11:0] fb_w = 160, fb_h = 120;
    logic [13:0] fb_stride = 640;
    logic [11:0] m_w = 160, m_h = 120;
    logic        m_rep = 0, flt = 1;
    logic [12:0] t_hact = 160, t_hfp = 8, t_hs = 12, t_hbp = 20;
    logic [11:0] t_vact = 120, t_vfp = 3, t_vs = 2, t_vbp = 5;

    function automatic logic [31:0] mem_px(input longint unsigned byte_addr);
        longint unsigned h = (byte_addr >> 2) * 64'h9E3779B97F4A7C15;
        h ^= h >> 29; h *= 64'hBF58476D1CE4E5B9; h ^= h >> 32;
        return h[31:0];
    endfunction

    // one output: the place, the reader with its memory, the stage. BEFORE = 1: as it was.
    logic [23:0] rgb [2];
    logic        hs [2], vs [2], de [2], vbl [2];
    for (genvar g = 0; g < 2; g++) begin : o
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
        if (g == 0) begin : was
            logic [3:0]  lb_we;
            logic [8:0]  lb_wa;
            logic [119:0] lb_wd;
            vid_geom_before u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base, .fb_w, .fb_h, .fb_stride, .m_w, .m_h, .m_rep,
                .set_w(12'd0), .set_h(12'd0), .free_scale(1'b0), .flt, .f_base, .f_stride, .f_w, .f_h,
                .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
            vid_scale_before u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
                .f_boff(f_base[3:2]), .f_soff(f_stride[3:2]), .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
                .g_hstep, .g_vstep, .black(1'b0), .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd,
                .rgb(rgb[g]), .hs(hs[g]), .vs(vs[g]), .de(de[g]), .vbl(vbl[g]));
            vid_fetch_before u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
                .m_rd, .m_addr, .m_bcnt, .m_busy(1'b0), .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd);
        end else begin : now
            logic [4:0]  lb_we;
            logic [8:0]  lb_wa;
            logic [95:0] lb_wd;
            logic [9:0]  lb_off;
            vid_geom u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base, .fb_w, .fb_h, .fb_stride, .m_w, .m_h, .m_rep,
                .set_w(12'd0), .set_h(12'd0), .free_scale(1'b0), .fill(1'b0), .flt, .f_base, .f_stride, .f_w, .f_h,
                .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
            vid_scale u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
                .f_w, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
                .g_hstep, .g_vstep, .black(1'b0), .fwait(1'b0), .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd, .lb_off,
                .tclk(clk), .t_we(1'b0), .t_wa(9'd0), .t_wd(10'd0),
                .rgb(rgb[g]), .rgb_m(), .hs(hs[g]), .vs(vs[g]), .de(de[g]), .de_e(), .vs_e(), .vbl(vbl[g]));
            vid_fetch u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
                .m_rd, .m_addr, .m_bcnt, .m_busy(1'b0), .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd, .lb_off);
        end
        // the memory: a beat a clock, four clocks after it was asked for
        longint unsigned dq_addr [$];
        int     dq_time [$];
        int     unow = 0;
        always @(posedge uclk) begin
            unow <= unow + 1;
            if (m_rd && !urst)
                for (int i = 0; i < int'(m_bcnt); i++) begin
                    dq_addr.push_back((longint'(m_addr) + longint'(i)) * 16);
                    dq_time.push_back(unow + 4);
                end
            m_dout_ready <= 0;
            if (dq_addr.size() != 0 && dq_time[0] <= unow) begin
                longint unsigned a = dq_addr.pop_front();
                void'(dq_time.pop_front());
                m_dout_ready <= 1;
                m_dout <= {mem_px(a + 12), mem_px(a + 8), mem_px(a + 4), mem_px(a)};
            end
        end
    end

    // ---- the two, compared ----
    // the frame's filter choice, as both take it where the front porch ends
    bit     f_flt = 1;
    always @(posedge vbl[1]) begin #150 f_flt = flt; end
    longint n_ck = 0, n_px = 0, n_colour = 0, n_flt = 0;
    int     n_vs = 0, n_modes = 0;                   // vertical syncs since the reset
    logic   vs_q = 0;
    always @(posedge pclk) if (prst) begin
        n_vs <= 0; vs_q <= 0;
    end else begin
        n_ck++;
        vs_q <= vs[1];
        if (vs[1] && !vs_q) n_vs <= n_vs + 1;
        if ({de[0], hs[0], vs[0]} !== {de[1], hs[1], vs[1]})
            err($sformatf("de, hs, vs %b%b%b; before the change %b%b%b", de[1], hs[1], vs[1], de[0], hs[0], vs[0]));
        if (n_vs >= 2 && f_flt) begin
            if (de[1]) n_flt++;
        end else if (n_vs >= 2) begin
            if (de[1]) begin
                n_px++;
                if (rgb[1] != 0) n_colour++;
            end
            if (rgb[0] !== rgb[1]) err($sformatf("colour %06x; before the change %06x", rgb[1], rgb[0]));
        end
    end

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
        n_modes++;
    endtask
    // a framebuffer and main's filter choice, changed in the middle of a picture
    task automatic fbuf(input int unsigned base, input int w, input int h, input int stride, input bit filter);
        @(negedge de[1]);
        repeat (int'(t_vact) / 2) @(negedge de[1]);
        repeat ($urandom_range(1, 200)) @(negedge clk);
        fb_base = base; fb_w = 12'(w); fb_h = 12'(h); fb_stride = 14'(stride);
        flt = filter;
    endtask
    task automatic frames(input int n);
        repeat (n) @(posedge vs[1]);
    endtask
    // a mode with a few framebuffers: as large as the mode, an odd one, twice the mode's size or
    // 640 x 480, with nearest pixels; a small one filtered (its timing alone compared). None
    // more than three times the picture's height: beyond that lines are missing, and which ones
    // is not the same from run to run; and none more than twice as wide as tall: the picture of
    // such a one has another shape since section 20 and is no longer what the stage of that
    // commit shows, so the first is 240 x 120 where the screen is 320 x 120.
    task automatic run(input int hact, input int hfp, input int hsw, input int hbp,
                       input int vact, input int vfp, input int vsw, input int vbp, input bit rep, input real per, input int n);
        fb_base = 32'h3000_0000; fb_w = 12'(rep ? 2 * hact : hact); fb_h = 12'(vact);
        if (fb_w > 12'(2 * vact)) fb_w = 12'(2 * vact);
        fb_stride = 14'(4 * int'(fb_w));
        flt = 0;
        mode(hact, hfp, hsw, hbp, vact, vfp, vsw, vbp, rep, per);
        frames(2 + n);
        fbuf(32'h3080_0004, 161, 97, 652, 0);   frames(1 + n);
        if (vact < 400) fbuf(32'h3000_0000, 2 * hact, 2 * vact, 8 * hact, 0);
        else            fbuf(32'h3000_0000, 640, 480, 2560, 0);
        frames(1 + n);
        fbuf(32'h3080_0000, 80, 60, 320, 1); frames(1 + n);
    endtask

    initial begin
        repeat (10) @(posedge clk);
        rst = 0; urst = 0;
        run(160, 8, 12, 20, 120, 3, 2, 5, 0, 20.3, 2);
        run(320, 16, 24, 30, 240, 2, 3, 6, 0, 12.1, 2);
        run(400, 11, 17, 23, 300, 1, 4, 9, 0, 10.3, 2);
        run(320, 16, 24, 30, 200, 2, 3, 6, 0, 12.9, 2);
        run(320, 1, 10, 4, 240, 1, 1, 3, 0, 13.3, 2);
        run(134, 9, 9, 9, 100, 3, 2, 5, 0, 25.9, 2);
        run(160, 8, 12, 20, 120, 3, 2, 5, 1, 20.3, 2);
        run(640, 16, 96, 48, 480, 10, 2, 33, 0, 6.734, 1);
        run(1280, 110, 40, 220, 720, 5, 5, 20, 0, 13.468, 0);
        run(960, 4, 22, 74, 1080, 4, 5, 36, 1, 8.386, 0);
        run(1920, 88, 44, 148, 1080, 4, 5, 36, 0, 6.734, 0);
        $display("tb_own_vid_before: %0d modes, %0d clocks with the same de, hs and vs, %0d pixels of nearest frames with the same colour (%0d not black), %0d of filtered ones not compared, %0d errors",
                 n_modes, n_ck, n_px, n_colour, n_flt, errors);
        if (errors == 0 && n_modes == 11 && n_px > 10000000 && n_colour > 7000000 && n_flt > 1000000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #20s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
