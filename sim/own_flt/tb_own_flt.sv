// tb_own_flt.sv - Bench of section 24: main's filter tables and the shadow mask on HDMI
// (doc/FRAMEWORK_INTERFACE.md 24.6, "In simulation")
//
// The HDMI path as the top level wires it, from main's commands to the overlay: ctl_system.sv
// (0x2A, 0x2B, 0x3E as main sends them, and the tables' power-up content), vid_geom.sv,
// vid_fetch.sv and vid_scale.sv with a framebuffer in a memory behind the video port,
// vid_mask.sv, and osd_layer.sv with the masked picture in its second lane (the HDMI pins').
// Beside it, on the same clocks and with the same mode, framebuffer and menu, the path as it
// was before section 24 (commit TODAY of the Makefile, its modules renamed `_today`).
//
// Checked every clock of every frame the scenes mark:
//
//   - every picture pixel of the scaler against the model of 24.4 (model24.svh: the table's
//     place by exact integers, the taps looked up, down the frame first, each pass rounded and
//     kept within 0 to 255; where the picture is smaller, the rules the README names);
//   - every pixel of the masked picture against the model of 24.5 at its place on the screen
//     (the whole active screen, the black around the picture included);
//   - the overlay over both: where the menu is, its lit pixels Pinedra's yellow in both lanes
//     (never masked), the rest the masked picture dimmed;
//   - with the filter's number 0 and the mask off, the HDMI pins' values (the overlay's second
//     lane) and the syncs clock for clock those of the path before section 24; with any setting,
//     de, hs and vs clock for clock.
//
// Scenes: the power-up tables (they give nearest pixels: counted where they differ from the
// stage before, whose steps are rounded down to 20 bits), a sharp table with negative weights
// (and one phase with the weights at the ends of their range), a soft one, a scanline table
// down the frame only; 640 x 480 to 1920 x 1080 (2.25 times), 1280 x 720 to 1920 x 1080
// (1.5), 1024 x 768 to 1440 x 1080 (1.40625), 1920 x 1080 as it is, 640 x 240 to 1440 x 1080;
// pictures smaller than the framebuffer (both ways, and across only); the mask off, on,
// doubled, turned, doubled and turned, cells from 1 x 1 to 16 x 16, all levels at their ends,
// and the menu over a masked picture.
//
// Smaller runs, to find what a failing run found: +maskonly (the mask's scenes alone), +dbg=N
// (one mode of 320 x 240: N 0 to 15 one tap at 128 across (N mod 4) and down (N / 4), 16 the
// sharp tables, 17 sharp across, 18 sharp down, 19 soft), +dbgm=N (+vga: on 640 x 480) a mask
// alone, +trace and +mtrace (the scaler's and the mask's first pixels of a line, printed), +first
// (the run ends at its first error: faults.py).

`timescale 1ns/1ps
module tb_own_flt;
    logic clk = 0, uclk = 0, pclk = 0;
    real  pper = 9.3;
    always #5 clk = ~clk;
    always #5.07 uclk = ~uclk;
    always #(pper / 2.0) pclk = ~pclk;

    int errors = 0;
    bit at_first = 0;                                // +first: the run ends at its first error (faults.py)
    initial at_first = $test$plusargs("first") != 0;
    task automatic err(input string s);
        errors++;
        if (errors < 40) $display("ERROR %0t: %s", $time, s);
        if (at_first) begin
            $display("FAIL");
            $fatal(1);
        end
    endtask

    // ================================================================ main's side
    logic        rst = 1;
    bit          count_near = 0;                     // the path before at its number 0 (the pixels that differ counted)
    logic        ctl_stb = 0, ctl_end = 0;
    logic [15:0] ctl_cmd = 0, ctl_word = 0;
    logic [10:0] ctl_idx = 0;
    logic [2:0]  filter;
    logic        t_we, m_we, mk_on, mk_turn, mk_dbl;
    logic [8:0]  t_wa;
    logic [9:0]  t_wd;
    logic [7:0]  m_wa;
    logic [10:0] m_wd;
    logic [3:0]  mk_rows, mk_cols;
    /* verilator lint_off PINCONNECTEMPTY */
    ctl_system #(.VS_WAIT_MAX(3000)) u_sys (.clk, .rst, .ctl_stb, .ctl_cmd, .ctl_idx, .ctl_word, .ctl_end,
        .ans(), .hold(), .cfg(), .cfg_set(), .vm_w(), .vm_hfp(), .vm_hs(), .vm_hbp(), .vm_h(), .vm_vfp(), .vm_vs(),
        .vm_vbp(), .vm_rep(), .vm_vrr(), .vm_hpol(), .vm_vpol(), .vm_lowlat(), .vm_start(), .vm_done(), .pll_wr(),
        .pll_addr(), .pll_data(), .led_take(), .led_state(), .volume(), .set_w(), .set_h(), .free_scale(), .filter,
        .t_we, .t_wa, .t_wd, .mk_on, .mk_turn, .mk_dbl, .mk_rows, .mk_cols, .m_we, .m_wa, .m_wd,
        .lfb_en(), .lfb_flt(), .lfb_fmt(), .lfb_base(), .lfb_w(), .lfb_h(), .lfb_l(), .lfb_r(), .lfb_t(), .lfb_b(),
        .lfb_stride(), .lfb_busy(), .yc_p0(), .yc_inc(), .yc_bst(), .yc_sub(),
        .fb_en(1'b1), .fb_fmt(6'h16), .fb_w(12'd0), .fb_h(12'd0), .fb_base(32'd0), .fb_stride(14'd0),
        .ar_x(12'd0), .ar_y(12'd0), .ar_px(1'b0), .core_vs(1'b0), .hdmi_vs(1'b0));
    /* verilator lint_on PINCONNECTEMPTY */

    // a control transaction as main_link hands it over: a word every 110 ns, the command first
    int n_tr = 0;
    task automatic ctl(input logic [15:0] cmd, input logic [15:0] w [$]);
        for (int i = 0; i <= w.size(); i++) begin
            @(posedge clk); #1;
            ctl_stb = 1; ctl_cmd = cmd; ctl_idx = 11'(i); ctl_word = (i == 0) ? cmd : w[i - 1];
            @(posedge clk); #1;
            ctl_stb = 0;
            repeat (9) @(posedge clk);
        end
        @(posedge clk); #1; ctl_end = 1;
        @(posedge clk); #1; ctl_end = 0;
        repeat (3) @(posedge clk);
        n_tr++;
    endtask

    // the OSD's words (osd_layer.sv's head): the menu's picture, shown or hidden
    logic        o_stb = 0, o_sel = 0;
    logic [15:0] o_word = 0;
    task automatic osd(input logic [15:0] w [$]);
        @(posedge clk); #1; o_sel = 1;
        foreach (w[i]) begin
            @(posedge clk); #1; o_stb = 1; o_word = w[i];
            @(posedge clk); #1; o_stb = 0;
            repeat (3) @(posedge clk);
        end
        @(posedge clk); #1; o_sel = 0;
        repeat (4) @(posedge clk);
    endtask

    // ================================================================ the framebuffer
    logic [31:0] c_base = 32'h3000_0000;
    logic [11:0] c_w = 160, c_h = 120;
    logic [13:0] c_stride = 640;
    int unsigned paint = 1;
    logic [11:0] m_w = 160, m_h = 120;
    logic [12:0] t_hact = 160, t_hfp = 8, t_hs = 12, t_hbp = 20;
    logic [11:0] t_vact = 120, t_vfp = 3, t_vs = 2, t_vbp = 5;
    logic        prst = 1, urst = 1;

    function automatic logic [31:0] mem_px(input longint unsigned byte_addr, input int unsigned p);
        longint unsigned h = (byte_addr >> 2) * 64'h9E3779B97F4A7C15 + longint'(p) * 64'hC2B2AE3D27D4EB4F;
        h ^= h >> 29; h *= 64'hBF58476D1CE4E5B9; h ^= h >> 32;
        // a picture with flat parts and edges besides the noise: the clamps at 0 and 255 are
        // reached by the sharp tables there
        case (h[63:62])
        2'd0: return {8'd0, h[13] ? 24'hFFFFFF : 24'h000000};
        2'd1: return {8'd0, h[23:16], 8'hFF, 8'h00};
        default: return h[31:0];
        endcase
    endfunction

    // ================================================================ the two paths
    // [1] as it is; [0] before section 24
    logic [23:0] s_rgb [2], h_rgb [2];
    logic        s_de [2], s_hs [2], s_vs [2], h_de [2], h_hs [2], h_vs [2], vbl [2];
    logic [23:0] k_rgb, hk_rgb;
    for (genvar g = 0; g < 2; g++) begin : p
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
        if (g == 1) begin : now
            logic        de_e, vs_e;
            logic [23:0] rgb_m;
            logic [4:0]  lb_we;
            logic [8:0]  lb_wa;
            logic [95:0] lb_wd;
            logic [9:0]  lb_off;
            vid_geom u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base(c_base), .fb_w(c_w), .fb_h(c_h), .fb_stride(c_stride),
                .m_w, .m_h, .m_rep(1'b0), .set_w(12'd0), .set_h(12'd0), .free_scale(1'b0), .fill(1'b0), .flt(filter != 3'd0),
                .f_base, .f_stride, .f_w, .f_h, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
            vid_fetch u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
                .m_rd, .m_addr, .m_bcnt, .m_busy(1'b0), .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd, .lb_off);
            vid_scale u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
                .f_w, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .black(1'b0), .fwait(1'b0),
                .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd, .lb_off, .tclk(clk), .t_we, .t_wa, .t_wd,
                .rgb(s_rgb[g]), .rgb_m, .hs(s_hs[g]), .vs(s_vs[g]), .de(s_de[g]), .de_e, .vs_e, .vbl(vbl[g]));
            vid_mask u_mask (.clk, .m_we, .m_wa, .m_wd, .mk_on, .mk_turn, .mk_dbl, .mk_rows, .mk_cols,
                .vclk(pclk), .i_rgb(rgb_m), .i_de_e(de_e), .i_vs_e(vs_e), .o_rgb(k_rgb));
            /* verilator lint_off PINCONNECTEMPTY */
            osd_layer u_osd (.clk, .rst, .stb(o_stb), .word(o_word), .sel(o_sel), .menu_open(),
                .vclk(pclk), .ce(1'b1), .i_rgb(s_rgb[g]), .i_hs(s_hs[g]), .i_vs(s_vs[g]), .i_de(s_de[g]),
                .i_rgbx(k_rgb), .o_rgbx(hk_rgb), .o_rgb(h_rgb[g]), .o_hs(h_hs[g]), .o_vs(h_vs[g]), .o_de(h_de[g]));
            /* verilator lint_on PINCONNECTEMPTY */
        end else begin : was
            logic [3:0]  lb_we;
            logic [8:0]  lb_wa;
            logic [119:0] lb_wd;
            vid_geom_today u_geom (.clk, .rst, .vbl(vbl[g]), .fb_base(c_base), .fb_w(c_w), .fb_h(c_h), .fb_stride(c_stride),
                .m_w, .m_h, .m_rep(1'b0), .set_w(12'd0), .set_h(12'd0), .free_scale(1'b0), .flt(filter != 3'd0 && !count_near),
                .f_base, .f_stride, .f_w, .f_h, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
            vid_fetch_today u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
                .m_rd, .m_addr, .m_bcnt, .m_busy(1'b0), .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd);
            vid_scale_today u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
                .f_boff(f_base[3:2]), .f_soff(f_stride[3:2]), .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
                .g_hstep, .g_vstep, .black(1'b0), .fwait(1'b0), .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd,
                .rgb(s_rgb[g]), .hs(s_hs[g]), .vs(s_vs[g]), .de(s_de[g]), .vbl(vbl[g]));
            /* verilator lint_off PINCONNECTEMPTY */
            osd_layer_today u_osd (.clk, .rst, .stb(o_stb), .word(o_word), .sel(o_sel), .menu_open(),
                .vclk(pclk), .ce(1'b1), .i_rgb(s_rgb[g]), .i_hs(s_hs[g]), .i_vs(s_vs[g]), .i_de(s_de[g]),
                .o_rgb(h_rgb[g]), .o_hs(h_hs[g]), .o_vs(h_vs[g]), .o_de(h_de[g]));
            /* verilator lint_on PINCONNECTEMPTY */
        end
        // the memory: a beat a clock, six clocks after it was asked for
        longint unsigned dq_addr [$];
        int     dq_time [$];
        int     unow = 0;
        always @(posedge uclk) begin
            unow <= unow + 1;
            if (m_rd && !urst)
                for (int i = 0; i < int'(m_bcnt); i++) begin
                    dq_addr.push_back((longint'(m_addr) + longint'(i)) * 16);
                    dq_time.push_back(unow + 6);
                end
            m_dout_ready <= 0;
            if (dq_addr.size() != 0 && dq_time[0] <= unow) begin
                longint unsigned a = dq_addr.pop_front();
                void'(dq_time.pop_front());
                m_dout_ready <= 1;
                m_dout <= {mem_px(a + 12, paint), mem_px(a + 8, paint), mem_px(a + 4, paint), mem_px(a, paint)};
            end
        end
    end

    // ================================================================ the model
    int unsigned r_base, r_stride, r_paint;
    int r_w, r_h, r_x0, r_y0, r_pw, r_ph;
    bit r_valid = 0, r_filter = 0;
    function automatic logic [23:0] src_px(input int line, input int col);
        logic [31:0] v = mem_px(longint'(r_base) + longint'(line) * longint'(r_stride) + longint'(col) * 4, r_paint);
        return v[23:0];
    endfunction
    `include "model24.svh"

    // the frame's set, as the blocks take it when the front porch ends (section 9.3's fit, no
    // sizes of main's, no free scale); and each direction's taps
    task automatic take_frame();
        int W = int'(m_w), H = int'(m_h), sw, sh, ay, t, pw, ph;
        sw = (c_w == 0) ? 1 : int'(c_w); sh = (c_h == 0) ? 1 : int'(c_h);
        ay = (sw > 2 * sh) ? 2 * sh : sh;
        t = H * sw / ay;
        if (t <= W) begin pw = t; ph = H; end
        else begin pw = W; ph = W * ay / sw; end
        r_x0 = (W - pw) / 2; r_y0 = (H - ph) / 2;
        if (pw == 0) pw = 1;
        if (ph == 0) ph = 1;
        r_pw = pw; r_ph = ph; r_w = sw; r_h = sh;
        r_filter = filter != 3'd0;
        m24_frame(r_filter, sw, sh, pw, ph);
        r_base = c_base; r_stride = int'(c_stride); r_paint = paint;
        r_valid = 1;
    endtask
    always @(posedge vbl[1]) begin
        #150 take_frame();
    end

    // ================================================================ the checks
    // what the scenes ask for
    bit     chk_pic = 0;                             // the scaler's picture against the model
    bit     chk_mask = 0;                            // the masked picture against the model
    bit     chk_today = 0;                           // the pins' values those of the path before
    longint n_pic = 0, n_px = 0, n_mask = 0, n_lane = 0, n_today = 0, n_ck = 0, n_near_diff = 0, n_clamp0 = 0, n_clamp255 = 0;
    longint n_lit = 0, n_dim = 0, n_masked = 0, n_near_model = 0;
    int     frame_errs = 0, n_frames = 0;

    // the scaler's output: x, y on the screen
    int     x = 0, y = 0;
    logic   de_q = 0, vbl_q = 0;
    // four clocks of the masked picture's expectation, the overlay's lanes five
    logic [23:0] mq [4], mi [4];
    logic        mv [4];
    logic [63:0] mxy [4];
    // the path before's overlay left a clock earlier than now (core 1.6.0's timing: a stage more for its
    // bit, the mask's address a clock later): its outputs a clock later, for the comparisons
    logic [23:0] h0_rgb;
    logic        h0_de, h0_hs, h0_vs;
    always @(posedge pclk) {h0_rgb, h0_de, h0_hs, h0_vs} <= {h_rgb[0], h_de[0], h_hs[0], h_vs[0]};
    always @(posedge pclk) if (prst) begin
        x <= 0; y <= 0; de_q <= 0; vbl_q <= 0;
        for (int i = 0; i < 4; i++) mv[i] <= 0;
    end else begin
        n_ck++;
        de_q <= s_de[1]; vbl_q <= vbl[1];
        if (vbl[1] && !vbl_q) begin n_frames++; frame_errs = 0; end
        if (!vbl[1] && vbl_q) begin y <= 0; x <= 0; end
        // de, hs, vs: the two paths' alike, always
        if ({s_de[0], s_hs[0], s_vs[0]} !== {s_de[1], s_hs[1], s_vs[1]} || {h0_de, h0_hs, h0_vs} !== {h_de[1], h_hs[1], h_vs[1]})
            err("de, hs, vs differ from the path before section 24");
        if (s_de[1]) begin
            // the picture
            if (chk_pic && r_valid) begin
                int px = x - r_x0, py = y - r_y0;
                logic [23:0] e = 24'd0;
                if (px >= 0 && px < r_pw && py >= 0 && py < r_ph) begin
                    e = m24_pixel(px, py);
                    n_pic++;
                    for (int c = 0; c < 3; c++) begin
                        if (e[c*8 +: 8] == 8'd0) n_clamp0++;
                        if (e[c*8 +: 8] == 8'd255) n_clamp255++;
                    end
                end
                n_px++;
                if (s_rgb[1] !== e) begin
                    frame_errs++;
                    if ($test$plusargs("trace") && frame_errs == 1) begin
                        $display("model: line taps %0d: %0d/%0d %0d/%0d %0d/%0d %0d/%0d", m24_n[1][py], m24_i[1][py][0], m24_w[1][py][0], m24_i[1][py][1], m24_w[1][py][1], m24_i[1][py][2], m24_w[1][py][2], m24_i[1][py][3], m24_w[1][py][3]);
                        $display("model: col taps %0d: %0d/%0d %0d/%0d %0d/%0d %0d/%0d", m24_n[0][px], m24_i[0][px][0], m24_w[0][px][0], m24_i[0][px][1], m24_w[0][px][1], m24_i[0][px][2], m24_w[0][px][2], m24_i[0][px][3], m24_w[0][px][3]);
                        for (int cc = 0; cc < 8; cc++) $display("model: src line 0 col %0d = %06x", cc, src_px(0, cc));
                    end
                    if (frame_errs < 4) err($sformatf("frame %0d pixel (%0d, %0d) of the picture at (%0d, %0d): %06x, the model %06x (%0d x %0d into %0d x %0d, modes %0d %0d)",
                        n_frames, px, py, r_x0, r_y0, s_rgb[1], e, r_w, r_h, r_pw, r_ph, m24_mode[0], m24_mode[1]));
                    else errors++;
                end
            end
            // the power-up tables against the path before at its number 0: they differ only where
            // two framebuffer pixels (or lines) are equally near ((i + 1/2) S / D whole)
            if (count_near && chk_pic && x >= r_x0 && x < r_x0 + r_pw && y >= r_y0 && y < r_y0 + r_ph) begin
                int px = x - r_x0, py = y - r_y0;
                // number 0's pixel: the steps of 20 bits behind the point, rounded down
                longint sh = (longint'(r_w) << 20) / longint'(r_pw), sv = (longint'(r_h) << 20) / longint'(r_ph);
                logic [23:0] near = src_px(int'(((sv >> 1) + longint'(py) * sv) >> 20), int'(((sh >> 1) + longint'(px) * sh) >> 20));
                if (m24_pixel(px, py) !== near) n_near_model++;
                if (s_rgb[1] !== s_rgb[0]) begin
                    n_near_diff++;
                    if (!((2 * px + 1) * r_w % (2 * r_pw) == 0 || (2 * py + 1) * r_h % (2 * r_ph) == 0))
                        err($sformatf("the power-up tables: pixel (%0d, %0d) differs from the path before away from a tie", px, py));
                end
            end
            x <= x + 1;
        end else if (s_rgb[1] !== 24'd0) err("colour outside the active picture");
        if (de_q && !s_de[1]) begin x <= 0; y <= y + 1; end
        // the masked picture, four clocks after the scaler's
        mq[0] <= m24_mask(s_rgb[1], x, y);
        mv[0] <= s_de[1] && chk_mask;
        mxy[0] <= {x, y};
        mi[0] <= s_rgb[1];
        for (int i = 1; i < 4; i++) begin mq[i] <= mq[i - 1]; mv[i] <= mv[i - 1]; mxy[i] <= mxy[i - 1]; mi[i] <= mi[i - 1]; end
        if (mv[3]) begin
            n_mask++;
            if (mq[3] != s_rgb[1]) n_masked++;
            if (k_rgb !== mq[3]) begin
                frame_errs++;
                if (frame_errs < 4) err($sformatf("frame %0d (%0d, %0d) of %06x: the masked pixel %06x, the model %06x (the model's mask %b%b%b %0d x %0d; the block's %b%b%b %0d %0d)", n_frames, mxy[3][63:32], mxy[3][31:0], mi[3], k_rgb, mq[3],
                    m24_mk_on, m24_mk_turn, m24_mk_dbl, m24_mk_w, m24_mk_h, p[1].now.u_mask.on, p[1].now.u_mask.turn, p[1].now.u_mask.dbl, p[1].now.u_mask.lx, p[1].now.u_mask.ly));
                else errors++;
            end
        end
        // the overlay: the second lane is the first's menu over the masked picture, which comes
        // in where the overlay has the same pixel in its fourth register (w3, lit beside it)
        lane_v <= chk_mask;
        if (chk_mask) begin
            n_lane++;
            if (p[1].now.u_osd.w3) begin if (p[1].now.u_osd.lit) n_lit++; else n_dim++; end
            lane_q <= !p[1].now.u_osd.w3 ? k_rgb : p[1].now.u_osd.lit ? 24'hFEF100 : dimx(k_rgb);
            lane_p <= !p[1].now.u_osd.w3 ? p[1].now.u_osd.rgb3 : p[1].now.u_osd.lit ? 24'hFEF100 : dimx(p[1].now.u_osd.rgb3);
        end
        if (lane_v && chk_mask && (hk_rgb !== lane_q || h_rgb[1] !== lane_p))
            err($sformatf("the overlay: over the masked picture %06x, expected %06x; over the picture %06x, expected %06x", hk_rgb, lane_q, h_rgb[1], lane_p));
        // the pins' values: with the number 0 and the mask off, those of the path before
        if (chk_today) begin
            n_today++;
            if (hk_rgb !== h0_rgb) begin
                frame_errs++;
                if (frame_errs < 4) err($sformatf("frame %0d (%0d, %0d): the pins' value %06x, before section 24 %06x", n_frames, x, y, hk_rgb, h0_rgb));
                else errors++;
            end
            if (s_rgb[1] !== s_rgb[0]) err("the scaler's picture differs from the path before section 24");
        end
    end
    logic [23:0] lane_q, lane_p;
    bit          lane_v = 0;
    // the menu's dimming (osd_layer.sv): an eighth of each colour, 16 added
    function automatic logic [23:0] dimx(input logic [23:0] c);
        return {8'(c[23:19]) + 8'h10, 8'(c[15:11]) + 8'h10, 8'(c[7:3]) + 8'h10};
    endfunction

    // the mask's first pixels of a checked frame (+mtrace)
    int mt_n = 0;
    always @(posedge pclk) if ($test$plusargs("mtrace") && chk_mask && mt_n < 12 && s_de[1] && y == 0 && n_frames >= 10) begin
        mt_n++;
        $display("mt x %0d y %0d | ma %02x e %03x ux %0d uy %0d hx %b | turn %b lx %0d ly %0d | model cell[0..3] %03x %03x %03x %03x cell[16] %03x",
            x, y, p[1].now.u_mask.ma, p[1].now.u_mask.e, p[1].now.u_mask.ux, p[1].now.u_mask.uy, p[1].now.u_mask.hx,
            p[1].now.u_mask.turn, p[1].now.u_mask.lx, p[1].now.u_mask.ly, m24_cell[0], m24_cell[1], m24_cell[2], m24_cell[3], m24_cell[16]);
    end
    // a trace of the scaler's stages at the first picture line of a checked frame (+trace)
    int tr_n = 0;
    always @(posedge pclk) if ($test$plusargs("trace") && chk_pic && tr_n < 40 && (p[1].now.u_scale.a_pre || tr_n > 0) && y == 0) begin
        tr_n++;
        $display("tr pre %b pic %b ls %0d x_t %0d add %b fill %b xs %0d | M %02x %02x %02x %02x %02x wv %0d %0d %0d %0d %0d | va %02x | win %02x %02x %02x %02x wh %0d %0d %0d %0d | hA %0d hB %0d sH %0d mix %02x",
            p[1].now.u_scale.a_pre, p[1].now.u_scale.a_pic, p[1].now.u_scale.ls, p[1].now.u_scale.x_t, p[1].now.u_scale.x_add, p[1].now.u_scale.x_fill, p[1].now.u_scale.xs,
            p[1].now.u_scale.M[0][0], p[1].now.u_scale.M[1][0], p[1].now.u_scale.M[2][0], p[1].now.u_scale.M[3][0], p[1].now.u_scale.M[4][0],
            p[1].now.u_scale.wv[0][0], p[1].now.u_scale.wv[0][1], p[1].now.u_scale.wv[0][2], p[1].now.u_scale.wv[0][3], p[1].now.u_scale.wv[0][4],
            p[1].now.u_scale.va[0],
            p[1].now.u_scale.win[0][0], p[1].now.u_scale.win[1][0], p[1].now.u_scale.win[2][0], p[1].now.u_scale.win[3][0],
            p[1].now.u_scale.wh[0], p[1].now.u_scale.wh[1], p[1].now.u_scale.wh[2], p[1].now.u_scale.wh[3],
            p[1].now.u_scale.hA[0], p[1].now.u_scale.hB[0], p[1].now.u_scale.sH[0], p[1].now.u_scale.mix[7:0]);
    end
    // ================================================================ the scenes' tools
    task automatic frames(input int n);
        repeat (n) @(negedge vbl[1]);
    endtask
    task automatic mode(input int hact, input int hfp, input int hsw, input int hbp,
                        input int vact, input int vfp, input int vsw, input int vbp, input real per);
        chk_pic = 0; chk_mask = 0; chk_today = 0;
        @(negedge pclk); prst = 1;
        m_w = 12'(hact); m_h = 12'(vact);
        t_hact = 13'(hact); t_hfp = 13'(hfp); t_hs = 13'(hsw); t_hbp = 13'(hbp);
        t_vact = 12'(vact); t_vfp = 12'(vfp); t_vs = 12'(vsw); t_vbp = 12'(vbp);
        pper = per;
        repeat (20) @(negedge pclk);
        prst = 0;
        frames(2);
    endtask
    // a framebuffer, changed while the blank level is low (as the core changes it)
    task automatic fbuf(input int unsigned base, input int w, input int h, input int stride);
        wait (!vbl[1]);
        repeat ($urandom_range(3, 40)) @(posedge clk);
        if (vbl[1]) wait (!vbl[1]);
        @(negedge clk);
        c_base = base; c_w = 12'(w); c_h = 12'(h); c_stride = 14'(stride);
        paint++;
    endtask
    // n frames compared whole, after the one under way and one for the lines
    task automatic show(input int n, input bit pic = 1, input bit msk = 0, input bit today = 0);
        chk_pic = 0; chk_mask = 0; chk_today = 0;
        frames(2);
        chk_pic = pic; chk_mask = msk; chk_today = today;
        frames(n);
        chk_pic = 0; chk_mask = 0; chk_today = 0;
    endtask

    // main's filter choice (0x2B: the number)
    task automatic number(input int n);
        logic [15:0] w [$] = '{16'(n)};
        ctl(16'h002B, w);
    endtask
    // a table through 0x2A as main sends it: address and value words in pairs, in transactions
    // of `per` pairs; the model's table with it
    task automatic table_send(input int d, input int t [64][4], input int per);
        logic [15:0] w [$];
        int n;
        w.delete(); n = 0;                           // (Verilator keeps a task's queue from call to call)
        for (int ph = 0; ph < 64; ph++)
            for (int tap = 0; tap < 4; tap++) begin
                w.push_back(16'(d * 256 + ph * 4 + tap));
                w.push_back(16'(t[ph][tap]) & 16'h03FF);
                m24_tab[d][ph][tap] = t[ph][tap];
                n++;
                if (n == per) begin ctl(16'h002A, w); w.delete(); n = 0; end
            end
        if (w.size() != 0) ctl(16'h002A, w);
        w.delete();
    endtask

    // the tables
    int t_near [64][4], t_sharp [64][4], t_soft [64][4], t_scan [64][4];
    task automatic make_tables();
        for (int ph = 0; ph < 64; ph++) begin
            real f = real'(ph) / 64.0;
            int a, b, c, d;
            // nearest (the power-up content)
            for (int t = 0; t < 4; t++) t_near[ph][t] = ((ph < 32 && t == 1) || (ph >= 32 && t == 2)) ? 128 : 0;
            // sharp: strong negative side lobes, the four adding up to 128
            a = -int'(48.0 * (1.0 - f) + 8.0);
            d = -int'(48.0 * f + 8.0);
            b = int'(184.0 * (1.0 - f) + 0.5) + 28;
            c = 128 - a - b - d;
            t_sharp[ph] = '{a, b, c, d};
            // soft: all four positive
            a = int'(24.0 * (1.0 - f) * (1.0 - f) + 0.5);
            d = int'(24.0 * f * f + 0.5);
            b = int'(80.0 * (1.0 - f) + 0.5) + 2;
            c = 128 - a - b - d;
            t_soft[ph] = '{a, b, c, d};
            // scanlines down the frame: the line's own weight falling away from its middle, and
            // nothing of the neighbours (dark between the lines; the weights need not add up)
            a = 0; d = 0;
            b = (ph < 32) ? 128 - 3 * ph : 0;
            c = (ph >= 32) ? 128 - 3 * (63 - ph) : 0;
            t_scan[ph] = '{a, b, c, d};
        end
        // the weights at the ends of their range, in two phases of the sharp table
        t_sharp[5]  = '{-512, 511, 511, -382};
        t_sharp[40] = '{511, -512, 511, -382};
    endtask

    // the mask: settings, sizes, entries as main sends them (the settings first, the entries,
    // then the two sizes); the model's with it
    task automatic mask_send(input bit on, input bit turn, input bit dbl, input int wd, input int ht, input int mc [256]);
        logic [15:0] w [$];
        w.delete();                                  // (Verilator keeps a task's queue from call to call)
        w.push_back({13'd0, on, turn, dbl, 1'b0});
        for (int r = 0; r < ht; r++)
            for (int c = 0; c < 16; c++) w.push_back({5'b01100, 11'(mc[r * 16 + c])});
        w.push_back({3'd1, 9'd0, 4'(ht - 1)});
        w.push_back({3'd2, 9'd0, 4'(wd - 1)});
        ctl(16'h003E, w);
        m24_mk_on = on; m24_mk_turn = turn; m24_mk_dbl = dbl; m24_mk_w = wd; m24_mk_h = ht;
        for (int i = 0; i < 256; i++) m24_cell[i] = (i / 16 < ht) ? mc[i] : m24_cell[i];
    endtask
    task automatic mask_off();
        logic [15:0] w [$] = '{16'h0000};
        ctl(16'h003E, w);
        m24_mk_on = 0;
    endtask

    // ================================================================ the scenes
    int mc [256];
    initial begin
        int nd;
        make_tables();
        m24_tab_nearest(0); m24_tab_nearest(1);
        for (int i = 0; i < 256; i++) m24_cell[i] = 0;
        repeat (10) @(posedge clk);
        rst = 0; urst = 0;
        repeat (600) @(posedge clk);                 // the tables' power-up content is written
        if ($test$plusargs("dbgm")) begin : dbgm
            int dv = 0;
            void'($value$plusargs("dbgm=%d", dv));
            if ($test$plusargs("vga")) begin
                mode(640, 16, 96, 48, 480, 10, 2, 33, 39.72);
                number(1);
                fbuf(32'h3000_0000, 320, 240, 1280);
            end else begin
                mode(160, 8, 12, 20, 120, 3, 2, 5, 9.3);
                number(1);
                fbuf(32'h3000_0000, 80, 60, 320);
            end
            for (int i = 0; i < 256; i++) mc[i] = int'($urandom_range(0, 2047));
            if (dv == 0) mask_send(1, 0, 0, 1, 1, mc);
            if (dv == 1) mask_send(1, 0, 0, 2, 1, mc);
            if (dv == 2) mask_send(1, 0, 0, 1, 2, mc);
            if (dv == 3) mask_send(1, 0, 1, 3, 2, mc);
            if (dv == 4) mask_send(1, 1, 0, 3, 2, mc);
            if (dv >= 100) mask_send(1, (dv / 1000) % 2, (dv / 10000) % 2, (dv / 10) % 100 % 17, dv % 10 + 1, mc);
            show(1, 1, 1, 0);
            $display("dbgm %0d: %0d errors (entry 0 %03x)", dv, errors, mc[0]);
            $finish;
        end
        if ($test$plusargs("dbg")) begin : dbg
            int tt [64][4];
            int dv = 0;
            void'($value$plusargs("dbg=%d", dv));
            mode(320, 16, 24, 30, 240, 2, 3, 6, 7.1);
            number(1);
            // one tap at 128 across (dv % 4) and down (dv / 4); 16: the sharp tables; 17: sharp
            // across only; 18: sharp down only; 19: soft both
            make_tables();
            for (int ph = 0; ph < 64; ph++) for (int t = 0; t < 4; t++) tt[ph][t] = (t == dv % 4) ? 128 : 0;
            table_send(0, (dv == 16 || dv == 17) ? t_sharp : (dv == 19) ? t_soft : (dv == 18) ? t_near : tt, 256);
            for (int ph = 0; ph < 64; ph++) for (int t = 0; t < 4; t++) tt[ph][t] = (t == dv / 4) ? 128 : 0;
            table_send(1, (dv == 16 || dv == 18) ? t_sharp : (dv == 19) ? t_soft : (dv == 17) ? t_near : tt, 256);
            fbuf(32'h3000_0000, 160, 120, 640);
            show(1);
            fbuf(32'h3000_0000, 120, 120, 480);
            show(1);
            $display("dbg %0d: %0d errors", dv, errors);
            $finish;
        end

        // ---- 1920 x 1080 at 148.5 MHz ----
        if (!$test$plusargs("maskonly")) begin : big
        mode(1920, 88, 44, 148, 1080, 4, 5, 36, 6.734);
        // number 0, mask off: the pins as before, nearest pixels at 2.25, 1.5, 1.40625, 1, 4.5 down
        fbuf(32'h3000_0000, 640, 480, 2560);  show(1, 1, 1, 1);
        fbuf(32'h3080_0004, 1280, 720, 5124); show(1, 1, 0, 1);
        fbuf(32'h3000_0008, 1024, 768, 4104); show(1, 1, 0, 1);
        fbuf(32'h3080_000C, 1920, 1080, 7680); show(1, 1, 0, 1);
        fbuf(32'h3000_0000, 640, 240, 2560);  show(1, 1, 0, 1);
        $display("number 0, mask off: %0d clocks with the pins' values of the path before", n_today);
        // the power-up tables with a number other than 0: nearest pixels by exact places
        number(1);
        count_near = 1;
        fbuf(32'h3000_0000, 640, 480, 2560);
        show(1, 1, 0, 0);
        count_near = 0;
        nd = int'(n_near_diff);
        $display("the power-up tables, 640 x 480 in 1440 x 1080: %0d pixels of a frame differ from the path before at its number 0 (its steps rounded down), all where two pixels or lines are equally near; the model has %0d", nd, n_near_model);
        if (longint'(nd) != n_near_model || nd < 100000) err($sformatf("the power-up tables: %0d pixels differ from the path before, the model %0d", nd, n_near_model));
        fbuf(32'h3080_0004, 1280, 720, 5124); show(1);
        fbuf(32'h3000_0000, 640, 240, 2560);  show(1);
        // the sharp table both ways, through 0x2A in pairs, then the soft one; the five sizes each
        table_send(0, t_sharp, 256);
        table_send(1, t_sharp, 37);
        frames(1);
        fbuf(32'h3000_0000, 640, 480, 2560);  show(1);
        fbuf(32'h3080_0004, 1280, 720, 5124); show(1);
        fbuf(32'h3000_0008, 1024, 768, 4104); show(1);
        fbuf(32'h3080_000C, 1920, 1080, 7680); show(1);
        fbuf(32'h3000_0000, 640, 240, 2560);  show(1);
        table_send(0, t_soft, 64);
        table_send(1, t_soft, 256);
        frames(1);
        fbuf(32'h3000_0000, 640, 480, 2560);  show(1);
        fbuf(32'h3080_0004, 1280, 720, 5124); show(1);
        fbuf(32'h3000_0008, 1024, 768, 4104); show(1);
        fbuf(32'h3080_000C, 1920, 1080, 7680); show(1);
        fbuf(32'h3000_0000, 640, 240, 2560);  show(1);
        // scanlines down the frame only (across the soft table stays)
        table_send(1, t_scan, 256);
        frames(1);
        fbuf(32'h3000_0000, 640, 480, 2560);  show(1);
        fbuf(32'h3000_0000, 640, 240, 2560);  show(1);
        fbuf(32'h3080_0004, 1280, 720, 5124); show(1);
        // an address of 512 or more is not written
        begin
            logic [15:0] w [$] = '{16'd512, 16'h0155, 16'd700, 16'h0155, 16'd1023, 16'h0155};
            ctl(16'h002A, w);
        end
        fbuf(32'h3000_0000, 640, 480, 2560);  show(1);

        // ---- 1280 x 720: pictures smaller than the framebuffer ----
        table_send(0, t_sharp, 256);
        table_send(1, t_sharp, 256);
        mode(1280, 110, 40, 220, 720, 5, 5, 20, 13.468);
        fbuf(32'h3000_0000, 1920, 1080, 7680); show(1);          // smaller both ways (two thirds)
        fbuf(32'h3080_0004, 1024, 768, 4100);  show(1);          // 960 x 720: smaller both ways, little
        fbuf(32'h3000_0000, 1920, 480, 7680);  show(1);          // 1280 x 640: across smaller, down larger
        fbuf(32'h3000_0000, 640, 480, 2560);   show(1);          // larger both ways
        number(0);
        fbuf(32'h3000_0000, 1920, 1080, 7680); show(1, 1, 0, 1);
        fbuf(32'h3080_0004, 1024, 768, 4100);  show(1, 1, 0, 1);
        end

        // ---- the mask: 640 x 480 ----
        mode(640, 16, 96, 48, 480, 10, 2, 33, 39.72);
        number(1);
        fbuf(32'h3000_0000, 320, 240, 1280);
        show(1, 1, 1, 0);                                        // off
        // cells of every size from 1 x 1 to 16 x 16, plain, doubled, turned, both
        for (int k = 0; k < 8; k++) begin
            int wd = (k == 0) ? 1 : (k == 7) ? 16 : $urandom_range(1, 16);
            int ht = (k == 0) ? 1 : (k == 7) ? 16 : $urandom_range(1, 16);
            for (int i = 0; i < 256; i++) mc[i] = int'($urandom_range(0, 2047));
            mask_send(1, k[0], k[1], wd, ht, mc);
            show(1, 1, 1, 0);
        end
        for (int s = 2; s <= 16; s += 3) begin
            for (int i = 0; i < 256; i++) mc[i] = int'($urandom_range(0, 2047));
            mask_send(1, s % 2 == 0, s % 3 == 0, s, 17 - s, mc);
            show(1, 1, 1, 0);
        end
        // all levels at their ends: passing at 31/16 (most clamp at 255) and blocked at 0 and 15/16
        for (int i = 0; i < 256; i++) mc[i] = int'({3'(i % 8), 4'hF, (i % 2 == 0) ? 4'h0 : 4'hF});
        mask_send(1, 0, 0, 8, 2, mc);
        show(1, 1, 1, 0);
        for (int i = 0; i < 256; i++) mc[i] = int'({3'b111, 4'hF, 4'hF});
        mask_send(1, 1, 1, 3, 3, mc);
        show(1, 1, 1, 0);
        for (int i = 0; i < 256; i++) mc[i] = 0;
        mask_send(1, 0, 0, 2, 2, mc);
        show(1, 1, 1, 0);
        // the menu over a masked picture: its lit pixels unmasked, the rest dimmed masked
        for (int i = 0; i < 256; i++) mc[i] = int'($urandom_range(0, 2047));
        mask_send(1, 0, 1, 5, 4, mc);
        begin
            logic [15:0] w [$];
            w.push_back(16'h0020);                   // write from text row 0
            for (int i = 0; i < 2048; i++) w.push_back(16'($urandom_range(0, 255)));
            osd(w);
            w.delete();
            w.push_back(16'h0041);                   // show the menu
            osd(w);
        end
        show(2, 1, 1, 0);
        begin
            logic [15:0] w [$] = '{16'h0040};
            osd(w);
        end
        // with the mask's settings word of 0 at the end (main could not use the file): off
        mask_off();
        show(1, 1, 1, 0);
        // the mask on, the number 0: the picture as before, masked
        number(0);
        mask_send(1, 0, 0, 3, 2, mc);
        show(1, 1, 1, 0);
        mask_off();
        show(1, 1, 1, 1);

        $display("tb_own_flt: %0d frames; %0d picture pixels against the model (%0d colours at 0, %0d at 255); %0d masked pixels against it (%0d changed); %0d clocks of the overlay's lanes (%0d lit, %0d dimmed); %0d clocks as before section 24; %0d transactions; %0d errors",
            n_frames, n_pic, n_clamp0, n_clamp255, n_mask, n_masked, n_lane, n_lit, n_dim, n_today, n_tr, errors);
        if (errors == 0 && n_pic > 20_000_000 && n_clamp0 > 1000 && n_clamp255 > 1000 && n_mask > 3_000_000 && n_masked > 1_000_000
            && n_lit > 1000 && n_dim > 1000 && n_today > 15_000_000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    always @(posedge clk) if (errors > 20000) begin
        $display("tb_own_flt: more than 20000 errors, the run ends here");
        $display("FAIL");
        $fatal(1);
    end
    initial begin
        #60s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
