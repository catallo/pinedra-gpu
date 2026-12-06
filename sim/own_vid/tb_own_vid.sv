// tb_own_vid.sv - Bench of the HDMI picture: fpga/own/vid_geom.sv, vid_fetch.sv, vid_scale.sv
//
// A framebuffer in a memory behind the video port, the mode's timing, main's settings; the
// three blocks wired as the top level wires them, each on its own clock. Every pixel that
// leaves is compared with a reference worked out here from doc/FRAMEWORK_INTERFACE.md section
// 9.3 and 24.4 (sim/own_flt/model24.svh, with the tables' power-up content, which this bench
// writes as ctl_system.sv does at power-up): the picture's place and size, nearest pixels, the
// table where the picture is no smaller and between-two sampling where it is smaller, across and
// down, rows that begin anywhere in a beat, pixel repetition, a framebuffer that changes between
// frames (never two in one frame), black. (sim/own_flt has the other tables and the mask.)
// The timing itself is measured too: active size, porches, sync widths, where the vertical
// sync changes; and every clock's de, hs and vs are compared with the mode counted here.
//
// Waiting for a frame (section 17): the core's wait held to any pixel of any line, for no
// line more to more than 2,048 and for ever. The front porch grows by whole lines and by
// the number the rule gives, nothing else of the frame moves, and after 4,095 lines of front
// porch the frame goes on. The blank level rises once a frame, where the front porch ends,
// and falls with the first active line. The framebuffer is the one the core holds from then
// on: one it changed while the stage waited is shown by the frame after the wait, and for
// the 99 ns after every rise the blocks are shown another, which they must never take.
//
// The model's places for the table are checked first against the plain definition (u =
// (i + 1/2) S / D - 1/2 in floating point, away from the phases' edges), so that the reference
// is not only integer arithmetic of the same kind as the blocks'.

`timescale 1ns/1ps
module tb_own_vid;
    localparam int F = 20;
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

    // ---- the settings ----
    logic        rst = 1, prst = 1, urst = 1;
    // The framebuffer as the core holds it (c_*) and as the blocks see it (fb_*): for 99 ns after
    // the blank level has risen they see another, as if the core changed its framebuffer as late
    // as that (it may for 40 ns). They may take it no earlier than after 100 ns (section 17.3).
    logic [31:0] c_base = 32'h3000_0000;
    logic [11:0] c_w = 160, c_h = 120;
    logic [13:0] c_stride = 640;
    logic        early = 0;
    wire  [31:0] fb_base   = early ? (c_base ^ 32'h0140_0010) : c_base;
    wire  [11:0] fb_w      = early ? c_w + 12'd8 : c_w;
    wire  [11:0] fb_h      = early ? c_h + 12'd3 : c_h;
    wire  [13:0] fb_stride = early ? c_stride + 14'd16 : c_stride;
    logic        fwait = 0;                          // the core's wait for a frame
    logic [11:0] m_w = 160, m_h = 120, set_w = 0, set_h = 0;
    logic        m_rep = 0, free_scale = 0, flt = 1, black = 0;
    logic [12:0] t_hact = 160, t_hfp = 8, t_hs = 12, t_hbp = 20;
    logic [11:0] t_vact = 120, t_vfp = 3, t_vs = 2, t_vbp = 5;

    // ---- the blocks ----
    logic [31:0] f_base;
    logic [13:0] f_stride;
    logic [11:0] f_w, f_h, g_y0, g_ph;
    logic [12:0] g_x0, g_pw;
    logic [1:0]  g_hmode, g_vmode;
    logic [25:0] g_hstep, g_vstep;
    logic        ok, vbl, fl, wt;
    logic [10:0] want;
    logic        m_rd, m_busy, m_dout_ready = 0;
    logic [27:0] m_addr;
    logic [7:0]  m_bcnt;
    logic [127:0] m_dout = 0;
    logic [4:0]  lb_we;
    logic [8:0]  lb_wa;
    logic [95:0] lb_wd;
    logic [9:0]  lb_off;
    logic [23:0] rgb;
    logic        hs, vs, de;
    // the tables' write side, as ctl_system.sv drives it at power-up: nearest pixels
    logic        t_we = 0;
    logic [8:0]  t_wa = 0;
    logic [9:0]  t_wd = 0;

    vid_geom u_geom (.clk, .rst, .vbl, .fb_base, .fb_w, .fb_h, .fb_stride, .m_w, .m_h, .m_rep, .set_w, .set_h,
        .free_scale, .fill(1'b0), .flt, .f_base, .f_stride, .f_w, .f_h, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
        .g_hstep, .g_vstep, .ok);
    vid_fetch u_fetch (.clk(uclk), .rst(urst), .f_base, .f_stride, .f_w, .f_h, .fl, .want, .wt,
        .m_rd, .m_addr, .m_bcnt, .m_busy, .m_dout, .m_dout_ready, .lb_we, .lb_wa, .lb_wd, .lb_off);
    vid_scale u_scale (.clk(pclk), .rst(prst), .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp,
        .f_w, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode,
        .g_hstep, .g_vstep, .black, .fwait, .fl, .want, .wt, .wclk(uclk), .lb_we, .lb_wa, .lb_wd, .lb_off,
        .tclk(clk), .t_we, .t_wa, .t_wd, .rgb, .rgb_m(), .hs, .vs, .de, .de_e(), .vs_e(), .vbl);

    // ---- the memory: a picture that depends on the address and on `paint` ----
    int unsigned paint = 1;
    function automatic logic [31:0] mem_px(input longint unsigned byte_addr, input int unsigned p);
        longint unsigned h = (byte_addr >> 2) * 64'h9E3779B97F4A7C15 + longint'(p) * 64'hC2B2AE3D27D4EB4F;
        h ^= h >> 29; h *= 64'hBF58476D1CE4E5B9; h ^= h >> 32;
        return h[31:0];
    endfunction
    int          busy_pct = 25, lat = 6, gap_pct = 10;
    logic        busy_r = 0;
    assign m_busy = busy_r;
    always @(negedge uclk) busy_r = int'($urandom_range(0, 99)) < busy_pct;
    longint unsigned dq_addr [$];                    // beats owed, as byte addresses
    int          dq_time [$];
    int          unow = 0;
    longint      n_beats = 0, n_cmds = 0;
    longint unsigned lo [2] = '{0, 0}, hi [2] = '{0, 0};      // the framebuffers of this frame and the one before
    int          max_burst = 0;
    always @(posedge uclk) begin
        unow <= unow + 1;
        if (m_rd && !m_busy && !urst) begin
            n_cmds++;
            if (int'(m_bcnt) > max_burst) max_burst = int'(m_bcnt);
            if (m_bcnt == 0) err("a read of no beats");
            // within the framebuffer of this frame or the one before (a beat beyond its end at most)
            begin
                longint unsigned a0 = longint'(m_addr) * 16, a1 = a0 + longint'(m_bcnt) * 16;
                if (!((a0 + 16 > lo[0] && a1 <= hi[0] + 32) || (a0 + 16 > lo[1] && a1 <= hi[1] + 32)))
                    err($sformatf("a read of %0d beats at %08x, outside the framebuffer %08x to %08x", m_bcnt, a0, lo[0], hi[0]));
            end
            for (int i = 0; i < int'(m_bcnt); i++) begin
                dq_addr.push_back((longint'(m_addr) + longint'(i)) * 16);
                dq_time.push_back(unow + lat);
            end
        end
        m_dout_ready <= 0;
        if (dq_addr.size() != 0 && dq_time[0] <= unow && int'($urandom_range(0, 99)) >= gap_pct) begin
            longint unsigned a = dq_addr.pop_front();
            void'(dq_time.pop_front());
            m_dout_ready <= 1;
            m_dout <= {mem_px(a + 12, paint), mem_px(a + 8, paint), mem_px(a + 4, paint), mem_px(a, paint)};
            n_beats++;
        end
    end

    // ---- the reference ----
    // a frame's set, taken when the front porch before it ends
    int unsigned r_base, r_stride, r_paint;
    int r_w, r_h, r_x0, r_y0, r_pw, r_ph, r_hmode, r_vmode;
    longint r_hstep, r_vstep;
    bit r_black, r_valid = 0;
    function automatic logic [23:0] src_px(input int line, input int col);
        logic [31:0] v = mem_px(longint'(r_base) + longint'(line) * longint'(r_stride) + longint'(col) * 4, r_paint);
        return v[23:0];
    endfunction
    `include "../own_flt/model24.svh"

    // the picture's place by section 9.3, the steps by vid_geom.sv's head
    task automatic take_frame();
        int W = int'(m_w), H = int'(m_h);
        int aw, ah, sw, sh, pw, ph, t, pwt, ay;
        sw = (c_w == 0) ? 1 : int'(c_w); sh = (c_h == 0) ? 1 : int'(c_h);
        // the picture's ratio is sw : ay: the framebuffer's own shape, or twice as tall when it
        // is more than twice as wide as tall (section 20.1; sim/own_ar is that section's bench)
        ay = (sw > 2 * sh) ? 2 * sh : sh;
        aw = (set_w != 0 && int'(set_w) < W) ? int'(set_w) : W;
        ah = (set_h != 0 && int'(set_h) < H) ? int'(set_h) : H;
        // with pixel repetition the screen is twice as wide as the mode: the fit is made there,
        // and the width it gives is halved (section 15, 9)
        if (free_scale) begin pw = aw; ph = ah; end
        else begin
            int k = m_rep ? 2 : 1;
            t = ah * sw / ay;
            if (t <= k * aw) begin pw = t / k; ph = ah; end
            else begin pw = aw; ph = k * aw * ay / sw; end
        end
        r_x0 = (W - pw) / 2; r_y0 = (H - ph) / 2;
        if (pw == 0) pw = 1;
        if (ph == 0) ph = 1;
        pwt = pw;
        r_pw = pwt; r_ph = ph; r_w = sw; r_h = sh;
        // the steps vid_geom.sv hands on: the table's 64 S / D as whole part and remainder (13
        // bits each), the others S / D with 20 bits behind the point
        r_hmode = (flt && pwt >= sw) ? 3 : 0;
        r_vmode = !flt ? 0 : (ph >= sh) ? 3 : (sh <= 2 * ph) ? 2 : 0;
        r_hstep = (r_hmode == 3) ? ((longint'(64 * sw / pwt) << 13) | longint'(64 * sw % pwt)) : (longint'(sw) << F) / pwt;
        r_vstep = (r_vmode == 3) ? ((longint'(64 * sh / ph) << 13) | longint'(64 * sh % ph)) : (longint'(sh) << F) / ph;
        if (r_hstep >= (64'd1 << 26)) r_hstep = (64'd1 << 26) - 1;
        if (r_vstep >= (64'd1 << 26)) r_vstep = (64'd1 << 26) - 1;
        m24_frame(flt, sw, sh, pwt, ph);
        if (m24_mode[0] != r_hmode || m24_mode[1] != r_vmode) err("the bench: its two readings of the rules differ");
        r_base = c_base; r_stride = int'(c_stride); r_paint = paint;
        lo[1] = lo[0]; hi[1] = hi[0];
        lo[0] = longint'(c_base); hi[0] = longint'(c_base) + longint'(sh - 1) * longint'(c_stride) + longint'(sw) * 4;
        r_valid = 1;
    endtask

    int n_edge = 0;
    function automatic logic [23:0] expect_px(input int x, input int y);
        int px = x - r_x0, py = y - r_y0;
        if (r_black || px < 0 || px >= r_pw || py < 0 || py >= r_ph) return 24'd0;
        for (int d = 0; d < 2; d++) begin
            int i = (d == 0) ? px : py, lim = (d == 0) ? r_w : r_h;
            for (int t = 0; t < m24_n[d][i]; t++)
                if (m24_i[d][i][t] >= lim && m24_w[d][i][t] != 0) begin
                    n_edge++;
                    if (n_edge < 5) err($sformatf("reference: a weight on a %s beyond the framebuffer", d == 0 ? "pixel" : "line"));
                end
        end
        return m24_pixel(px, py);
    endfunction

    // ---- the output, measured and compared ----
    // The mode, counted here from the first pixel of the first picture after a reset: the active
    // lines, the front porch and the lines a wait adds to it, the sync, the back porch, every line
    // of the mode's clocks, the vertical sync changing where the horizontal sync begins and
    // beginning in the front porch's last line. Every clock's de, hs and vs are compared with it.
    //
    // Where the stage looks at the wait (section 17.2): the level it finds at the vertical sync's
    // would-be start is the one that stood LOOK clocks before that pixel was seen here (19: 18
    // before it left the stage). A level that changed within a clock of that is taken either way,
    // as the stage took it; everywhere else the frame must go on, or not, as the level says.
    localparam int LOOK = 19;
    localparam int LEAD = 15;                        // clocks the blank level is ahead of the pixels that leave
    bit     tm_on = 0, tm_vs = 0, tm_more = 0, tm_stay = 0, tm_vbl = 0;
    int     tm_x = 0, tm_y = 0;                      // the pixel about to leave: its place in the line, its line by the mode's count
    int     tm_xl = 0;                               // lines added to the front porch under way
    int     xl_done = 0;                             // and to the last one that ended
    int unsigned n_go = 0, n_top = 0;                // front porches ended; frames begun
    logic [31:0] wh = 0, vh = 0;                     // the wait and the blank level at the clocks before, the newest lowest
    int     vbl_rises = 0, vbl_off = 0, n_either = 0, xl_max = 0;
    longint ck = 0, ck_vs = 0, vs_per = 0;           // clocks; at the last vertical sync's start; from the one before to it
    longint n_xl_frames = 0, n_xl_lines = 0;

    logic   de_q = 0, hs_q = 0, vs_q = 0, vbl_q = 0;
    int     x = 0, y = 0, line_n = 0, since_de = 0, hs_len = 0, vs_lines = 0, lines_tot = 0, vfp_seen = -1;
    int     de_len = 0, line_len = 0;
    bit     chk = 0, timing_chk = 0;
    longint n_px = 0, n_pic = 0, n_frames = 0;
    int     frame_px_errs = 0;
    bit     seen_vs;
    always @(posedge pclk) if (prst) begin
        tm_on = 0; tm_vs = 0; tm_more = 0; tm_stay = 0; tm_vbl = 0; tm_xl = 0;
        vbl_rises = 0; vbl_off = 0; wh = 0; vh = 0;
        de_q <= 0; hs_q <= 0; vs_q <= 0; vbl_q <= 0;
    end else begin
        int hss = int'(t_hact + t_hfp), htot = int'(t_hact + t_hfp + t_hs + t_hbp);
        int vss = int'(t_vact + t_vfp), vtot = int'(t_vact + t_vfp + t_vs + t_vbp);
        ck = ck + 1;
        if (vbl && !vh[0]) vbl_rises++;
        if (!tm_on && de) begin                      // the first pixel of the first picture
            tm_on = 1; tm_x = 0; tm_y = 0; tm_vs = 0; tm_more = 0; tm_stay = 0; tm_xl = 0; tm_vbl = 1;
            n_top = 0;
        end
        if (tm_on) begin
            bit e_de, e_hs;
            if (tm_x == 0 && tm_y == 0 && !tm_more) begin
                // a frame begins: the blank level has risen once since the one before
                if (n_top != 0 && vbl_rises != 1) err($sformatf("the blank level rose %0d times in a frame", vbl_rises));
                vbl_rises = 0;
                n_top++;
            end
            if (tm_x == hss) begin
                if (tm_y == vss - 1) begin
                    // the front porch's last line, or one added to it: here the stage has looked
                    bit w0 = wh[LOOK - 1], go;
                    if (int'(t_vfp) + tm_xl >= 4095) go = 1;                 // the limit
                    else if (wh[LOOK] != w0 || wh[LOOK - 2] != w0) begin go = vs; n_either++; end
                    else go = !w0;
                    if (go) begin
                        tm_vs = t_vs != 0; tm_vbl = 1;
                        xl_done = tm_xl; n_go++;
                        if (tm_xl != 0) begin n_xl_frames++; n_xl_lines += longint'(tm_xl); end
                        if (tm_xl > xl_max) xl_max = tm_xl;
                    end else
                        tm_stay = 1;
                end else if (tm_y == vss - 1 + int'(t_vs))
                    tm_vs = 0;
            end
            e_de = !tm_more && tm_y < int'(t_vact) && tm_x < int'(t_hact);
            e_hs = tm_x >= hss && tm_x < hss + int'(t_hs);
            if ({de, hs, vs} !== {e_de, e_hs, tm_vs})
                err($sformatf("pixel %0d of line %0d (%0d lines added to the front porch): de, hs, vs %b%b%b, the mode gives %b%b%b",
                    tm_x, tm_y, tm_xl, de, hs, vs, e_de, e_hs, tm_vs));
            // the blank level: up from where the front porch ends to the first active line, and
            // nowhere else (it is LEAD clocks ahead of the pixels; two clocks' grace at its edges)
            if (vh[LEAD - 1] !== tm_vbl) begin
                vbl_off++;
                if (vbl_off == 3) err($sformatf("the blank level is %b at pixel %0d of line %0d: it rises where the front porch ends and falls with the first active line", vh[LEAD - 1], tm_x, tm_y));
            end else vbl_off = 0;
            if (tm_x == 0 && tm_y == 0 && !tm_more) tm_vbl = 0;
            // the next pixel
            if (tm_x == htot - 1) begin
                tm_x = 0;
                if (tm_stay) begin tm_more = 1; tm_xl++; end
                else begin
                    tm_more = 0;
                    tm_y = (tm_y == vtot - 1) ? 0 : tm_y + 1;
                    if (tm_y == 0) tm_xl = 0;
                end
                tm_stay = 0;
            end else tm_x++;
        end
        wh = {wh[30:0], fwait};
        vh = {vh[30:0], vbl};

        de_q <= de; hs_q <= hs; vs_q <= vs; vbl_q <= vbl;
        line_len <= line_len + 1;
        // a pixel
        if (de) begin
            if (chk && r_valid) begin
                logic [23:0] e = expect_px(x, y);
                n_px++;
                if (e != 0) n_pic++;
                if (rgb !== e) begin
                    frame_px_errs++;
                    if (frame_px_errs == 1) $display("  framebuffer %0d x %0d at %08x, %0d bytes a row; picture (%0d, %0d) %0d x %0d; across mode %0d step %0d, down mode %0d step %0d",
                        r_w, r_h, r_base, r_stride, r_x0, r_y0, r_pw, r_ph, r_hmode, r_hstep, r_vmode, r_vstep);
                    if (frame_px_errs < 6) err($sformatf("frame %0d pixel (%0d, %0d): %06x, expected %06x (source pixel %0d, line %0d; %0d and %0d taps)", n_frames, x, y, rgb, e,
                        m24_i[0][x - r_x0][0], m24_i[1][y - r_y0][0], m24_n[0][x - r_x0], m24_n[1][y - r_y0]));
                    else errors++;
                end
            end
            x <= x + 1;
            de_len <= de_len + 1;
        end else if (rgb !== 0 && chk) err("colour outside the active picture");
        // a line's end
        if (de_q && !de) begin
            if (timing_chk && de_len != int'(t_hact)) err($sformatf("%0d active pixels, the mode has %0d", de_len, t_hact));
            x <= 0; y <= y + 1; de_len <= 0; since_de <= 0;
        end else since_de <= since_de + 1;
        if (!de_q && de) begin
            if (timing_chk && y > 0 && line_len != htot)
                err($sformatf("a line of %0d clocks, the mode has %0d", line_len, htot));
            line_len <= 1;
        end
        // the syncs
        if (hs && !hs_q) begin
            if (timing_chk && y > 0 && y < int'(t_vact) && since_de != int'(t_hfp) - 1)
                err($sformatf("horizontal sync %0d clocks after the picture, the mode has %0d", since_de, t_hfp));
            hs_len <= 1;
            if (vs) vs_lines <= vs_lines + 1;
            if (!de_q && y == int'(t_vact) && !seen_vs) vfp_seen <= vfp_seen + 1;
        end else if (hs) hs_len <= hs_len + 1;
        if (!hs && hs_q && timing_chk && hs_len != int'(t_hs)) err($sformatf("horizontal sync %0d clocks, the mode has %0d", hs_len, t_hs));
        if (vs !== vs_q) begin
            if (!(hs && !hs_q)) err("the vertical sync changes away from the horizontal sync's start");
            if (vs) begin seen_vs <= 1; vs_lines <= 1; vs_per = ck - ck_vs; ck_vs = ck; end
            if (vs && timing_chk && y != int'(t_vact)) err($sformatf("%0d active lines, the mode has %0d", y, t_vact));
            else if (timing_chk && vs_lines != int'(t_vs)) err($sformatf("vertical sync %0d lines, the mode has %0d", vs_lines, t_vs));
            // (the lines a wait added are the front porch's too)
            if (vs && timing_chk && vfp_seen != int'(t_vfp) + xl_done)
                err($sformatf("vertical sync %0d lines after the picture, the mode has %0d and the wait added %0d", vfp_seen, t_vfp, xl_done));
        end
        // a frame's end: its front porch has ended
        if (vbl && !vbl_q) begin
            n_frames++;
            frame_px_errs = 0;
        end
        if (!vbl && vbl_q) begin y <= 0; x <= 0; seen_vs <= 0; vfp_seen <= 0; end
    end
    // The frame's set, as the blocks may take it: what the core holds from 100 ns after the level's
    // rise. Until 99 ns after it they are shown another framebuffer (`early`). (The reference is
    // filled in a little later, when the blocks have let go of the set before.)
    always @(posedge vbl) begin
        early = 1;
        #99 early = 0;
        #51 take_frame();
        r_black = black;
    end
    always @(posedge clk) if (ok && r_valid && !rst) begin
        if (f_base !== r_base || int'(f_stride) != r_stride || int'(f_w) != r_w || int'(f_h) != r_h)
            err($sformatf("the framebuffer taken is %0d x %0d at %08x, %0d bytes a row; the core's is %0d x %0d at %08x, %0d",
                f_w, f_h, f_base, f_stride, r_w, r_h, r_base, r_stride));
        if (int'(g_x0) != r_x0 || int'(g_y0) != r_y0 || int'(g_pw) != r_pw || int'(g_ph) != r_ph)
            err($sformatf("the picture at (%0d, %0d) %0d x %0d, expected (%0d, %0d) %0d x %0d", g_x0, g_y0, g_pw, g_ph, r_x0, r_y0, r_pw, r_ph));
        if (int'(g_hmode) != r_hmode || int'(g_vmode) != r_vmode || longint'(g_hstep) != r_hstep || longint'(g_vstep) != r_vstep)
            err($sformatf("stepping %0d %0d, %0d %0d; expected %0d %0d, %0d %0d", g_hmode, g_hstep, g_vmode, g_vstep, r_hmode, r_hstep, r_vmode, r_vstep));
    end

    // ---- the scenes ----
    task automatic frames(input int n);
        repeat (n) @(negedge vbl);
    endtask
    // a mode: the output stops, then begins with its blank
    task automatic mode(input int hact, input int hfp, input int hsw, input int hbp,
                        input int vact, input int vfp, input int vsw, input int vbp, input bit rep, input real per);
        chk = 0; timing_chk = 0;
        @(negedge pclk); prst = 1;
        m_w = 12'(hact); m_h = 12'(vact); m_rep = rep;
        t_hact = 13'(hact); t_hfp = 13'(hfp);
        t_hs = 13'(hsw); t_hbp = 13'(hbp);
        t_vact = 12'(vact); t_vfp = 12'(vfp); t_vs = 12'(vsw); t_vbp = 12'(vbp);
        pper = per;
        repeat (20) @(negedge pclk);
        prst = 0;
        frames(2);                                   // the first frame has no lines read yet
        timing_chk = 1;
    endtask
    // a framebuffer, changed where the core changes it: while the blank level is low
    // (`repaint`: the memory's content changes too; not while a frame of it is compared, as the core
    // does not draw into a framebuffer that is on screen)
    task automatic fbuf(input int unsigned base, input int w, input int h, input int stride, input bit repaint = 1);
        wait (!vbl);
        repeat ($urandom_range(3, 40)) @(posedge clk);
        if (vbl) wait (!vbl);
        @(negedge clk);
        c_base = base; c_w = 12'(w); c_h = 12'(h); c_stride = 14'(stride);
        if (repaint) paint++;
    endtask
    task automatic show(input int n);
        chk = 0;
        frames(2);                                   // the frame under way, and one for the lines
        chk = 1;
        frames(n);
        chk = 0;
    endtask
    task automatic sizes(input int sw, input int sh, input int fl_, input bit fs);
        set_w = 12'(sw); set_h = 12'(sh); flt = 1'(fl_); free_scale = fs;
    endtask

    // ---- waiting for a frame: the scenes' tools ----
    // (the place of the pixel about to leave is the count above's; a level changed here before a
    // clock's edge is the one the stage's first flip-flop takes at that edge)
    longint n_holds = 0, n_swaps = 0;
    int     look_first = -1, look_last = -1;         // where a fall was still in time, and no longer (clocks before the sync's first pixel)
    // until pixel `at` of the front porch's last line (n = 0) or of the n-th line added to it is about to leave
    task automatic to_point(input int n, input int at);
        int vss = int'(t_vact + t_vfp);
        longint left = longint'(2 * int'(t_vact + t_vfp + t_vs + t_vbp) + 4200) * longint'(t_hact + t_hfp + t_hs + t_hbp);
        do begin @(negedge pclk); left--; end while (!(tm_on && tm_y == vss - 1 && tm_xl == n && tm_x == at) && left > 0);
        if (left == 0) err($sformatf("the output never came to pixel %0d of line %0d of those added to a front porch", at, n));
    endtask
    // the front porch that is under way, or the next, has ended: what the wait added, and the frame's
    // length by the vertical syncs, which is the mode's and those lines
    // (the count is looked at every clock: a `wait` on it made the whole run four times slower)
    task automatic porch_end(input int unsigned go0, output int added);
        int htot = int'(t_hact + t_hfp + t_hs + t_hbp), vtot = int'(t_vact + t_vfp + t_vs + t_vbp);
        longint left = longint'(2 * vtot + 4200) * longint'(htot);
        do begin @(negedge pclk); left--; end while (n_go == go0 && left > 0);
        if (left == 0) begin
            err("the front porch has not ended after 4,200 lines");
            fwait = 0;
            do @(negedge pclk); while (n_go == go0);
        end
        added = xl_done;
        if (vs_per != longint'(vtot + added) * longint'(htot))
            err($sformatf("%0d clocks from one vertical sync to the next, with %0d lines added: the mode's %0d lines and those are %0d",
                vs_per, added, vtot, longint'(vtot + added) * longint'(htot)));
    endtask
    // The core's wait, from somewhere in a picture until pixel `at` of the front porch's last line
    // (n = 0) or of the n-th line added to it. The stage looks where the vertical sync would begin:
    // a wait that fell before, ends in this line; one that falls later, a line later; no other way.
    task automatic hold(input int n, input int at, input bit from_start = 0);
        int hss = int'(t_hact + t_hfp), added, ahead = hss - at;
        int unsigned go0;
        @(negedge vbl);
        if (!from_start) repeat ($urandom_range(1, int'(t_hact) * 20)) @(negedge pclk);
        #($urandom_range(0, 30) * 0.1);
        go0 = n_go;
        fwait = 1;
        to_point(n, at);
        #($urandom_range(0, 30) * 0.1);
        fwait = 0;
        porch_end(go0, added);
        n_holds++;
        if (ahead > LOOK) begin
            if (added != n) err($sformatf("a wait that fell %0d clocks before the vertical sync's place in line %0d of those added: %0d lines added", ahead, n, added));
        end else if (ahead < LOOK - 1) begin
            if (added != n + 1) err($sformatf("a wait that fell %0d clocks before the vertical sync's place in line %0d of those added (too late for it): %0d lines added", ahead, n, added));
        end else if (added != n && added != n + 1)
            err($sformatf("a wait that fell where the stage looks in line %0d of those added: %0d lines added", n, added));
        // where the stage looks, as this run shows it
        if (added == n && ahead >= 0 && ahead < 2 * LOOK && (look_first < 0 || ahead < look_first)) look_first = ahead;
        if (added == n + 1 && ahead >= 0 && ahead < 2 * LOOK && ahead > look_last) look_last = ahead;
    endtask
    // a wait that is there for the pixels x0 to x1 of the front porch's last line only (or from line
    // n0's x0 to line n1's x1): `expect_n` lines are added
    task automatic pulse(input int n0, input int x0, input int n1, input int x1, input int expect_n);
        int added;
        int unsigned go0;
        @(negedge vbl);
        go0 = n_go;
        to_point(n0, x0);
        fwait = 1;
        to_point(n1, x1);
        fwait = 0;
        porch_end(go0, added);
        n_holds++;
        if (added != expect_n) err($sformatf("a wait from pixel %0d of line %0d to pixel %0d of line %0d: %0d lines added, expected %0d", x0, n0, x1, n1, added, expect_n));
    endtask
    // The framebuffer changes while the stage waits (at pixel `at` of the n-th line added; the wait
    // ends lines later): the frame after the wait is of the new one, every pixel of it.
    task automatic hold_swap(input int n, input int at, input int lines, input int unsigned base, input int w, input int h, input int stride);
        int added;
        int unsigned go0;
        longint px0;
        chk = 1;
        @(negedge vbl);
        repeat ($urandom_range(1, int'(t_hact) * 20)) @(negedge pclk);
        go0 = n_go;
        fwait = 1;
        to_point(n, at);
        #($urandom_range(0, 30) * 0.1);
        c_base = base; c_w = 12'(w); c_h = 12'(h); c_stride = 14'(stride);
        paint++;                                     // (the picture before is over: nothing of it is read any more)
        // (the fall in front of where the stage looks in that line: behind it, the line after is
        // added too, as `hold` has it. Until 2026-11-15 the fall was at any pixel of the picture's
        // width, ten of whose 160 are too late: seeds 8 and 9 found them)
        to_point(n + lines, $urandom_range(0, int'(t_hact + t_hfp) - LOOK - 2));
        fwait = 0;
        porch_end(go0, added);
        if (added != n + lines) err($sformatf("%0d lines added, expected %0d", added, n + lines));
        px0 = n_px;
        frames(2);                                   // the frame after the wait, whole
        if (n_px - px0 != longint'(t_hact) * longint'(t_vact)) err("the frame after the wait was not compared whole");
        if (r_base != base) err("the frame after the wait is not of the framebuffer the core changed to while the stage waited");
        n_swaps++;
        chk = 0;
    endtask
    // the wait never falls: the frame goes on with 4,095 lines of front porch behind it, each time
    task automatic hold_for_ever(input int n_frames_);
        int added;
        int unsigned go0;
        @(negedge vbl);
        fwait = 1;
        repeat (n_frames_) begin
            go0 = n_go;
            porch_end(go0, added);
            n_holds++;
            if (added != 4095 - int'(t_vfp)) err($sformatf("the wait never fell: %0d lines added to a front porch of %0d, expected %0d", added, t_vfp, 4095 - int'(t_vfp)));
        end
        fwait = 0;
        frames(1);
    endtask
    // the scenes of section 17.4 in the mode that runs (`sweep`: a fall at every pixel of a line)
    task automatic wait_scenes(input bit sweep, input int big);
        int htot = int'(t_hact + t_hfp + t_hs + t_hbp), hss = int'(t_hact + t_hfp);
        int ns [7] = '{0, 1, 2, 3, 17, 300, big};
        chk = 1;
        // N lines, for a few N: the fall somewhere in the line, away from where the stage looks
        foreach (ns[i]) hold(ns[i], $urandom_range(0, hss - LOOK - 2));
        foreach (ns[i]) if (ns[i] < 20) hold(ns[i], $urandom_range(hss - LOOK + 2, htot - 1));
        hold(1, 0, 1);                               // held from the picture's first line on
        // a fall at any point of a line: before the place, at it, behind it
        if (sweep) begin
            for (int at = 0; at < htot; at++) hold(1, at);
            for (int at = hss - LOOK - 3; at <= hss - LOOK + 4; at++) begin hold(0, at); hold(2, at); end
        end else begin
            repeat (6) hold($urandom_range(0, 2), $urandom_range(0, htot - 1));
            for (int at = hss - LOOK - 2; at <= hss - LOOK + 3; at++) hold(1, at);
        end
        // a wait that is over before the stage looks, or begins behind it, adds nothing; one that
        // is there for those clocks only, a line; one that falls and rises again between two looks
        // goes on
        pulse(0, 0, 0, hss - LOOK - 2, 0);
        pulse(0, hss - LOOK + 2, 0, htot - 1, 0);
        pulse(0, hss - LOOK - 2, 0, hss - LOOK + 2, 1);
        begin
            int added;
            int unsigned go0;
            @(negedge vbl);
            go0 = n_go; fwait = 1;
            to_point(1, hss - LOOK + 2); fwait = 0;
            to_point(2, hss - LOOK - 2); fwait = 1;
            to_point(4, 3); fwait = 0;
            porch_end(go0, added);
            if (added != 4) err($sformatf("a wait that fell and rose again between two looks: %0d lines added, expected 4", added));
        end
        chk = 0;
    endtask

    // the model's places for the table against their plain meaning
    task automatic check_steps();
        int pairs [8][2] = '{'{160, 160}, '{160, 320}, '{160, 400}, '{640, 1440}, '{1024, 1440}, '{1279, 1920}, '{3, 1000}, '{2047, 2048}};
        int n = 0;
        m24_tab_nearest(0);
        for (int ph = 0; ph < 64; ph++) for (int t = 0; t < 4; t++) m24_tab[0][ph][t] = ph * 4 + t;    // the phase, read back
        foreach (pairs[k]) begin
            int sw = pairs[k][0], pw = pairs[k][1];
            m24_steps(0, 3, sw, pw);
            for (int p = 0; p < pw; p++) begin
                // (the true place is a fraction of 2D-ths: within a millionth of a whole number
                // it is that number, which floating point may miss by a little either way)
                real u = (real'(p) + 0.5) * real'(sw) / real'(pw) - 0.5;
                real kf = ($floor(u + 0.5) - u < 1e-6 && u - $floor(u + 0.5) < 1e-6) ? $floor(u + 0.5) : $floor(u);
                real f = 64.0 * (u - kf);
                int  k0 = int'(kf);
                int  ph = int'(($floor(f + 0.5) - f < 1e-6 && f - $floor(f + 0.5) < 1e-6) ? $floor(f + 0.5) : $floor(f));
                n++;
                if (m24_w[0][p][0] != ph * 4 || m24_i[0][p][1] != ((k0 < 0) ? 0 : (k0 > sw - 1) ? sw - 1 : k0)
                    || m24_i[0][p][2] != ((k0 + 1 < 0) ? 0 : (k0 + 1 > sw - 1) ? sw - 1 : k0 + 1))
                    err($sformatf("the model's table places, %0d to %0d, pixel %0d: phase %0d, pixel %0d; by their meaning %0d, %0d",
                        sw, pw, p, m24_w[0][p][0] / 4, m24_i[0][p][1], ph, k0));
            end
        end
        m24_tab_nearest(0); m24_tab_nearest(1);
        if (n != 8728) err($sformatf("the model's places: %0d checked, not 8,728", n));
    endtask
    // the tables' power-up content, as ctl_system.sv writes it
    task automatic tables_nearest();
        for (int i = 0; i < 512; i++) begin
            @(negedge clk);
            t_we = 1; t_wa = 9'(i); t_wd = ((i % 4 == 1 && ((i / 4) % 64) < 32) || (i % 4 == 2 && ((i / 4) % 64) >= 32)) ? 10'd128 : 10'd0;
        end
        @(negedge clk); t_we = 0;
    endtask

    initial begin
        check_steps();
        tables_nearest();
        repeat (10) @(posedge clk);
        rst = 0; urst = 0;

        // 1:1, twice, two and a half times; nearest and the table
        mode(160, 8, 12, 20, 120, 3, 2, 5, 0, 9.3);
        fbuf(32'h3000_0000, 160, 120, 640);   sizes(0, 0, 1, 0); show(2);
        sizes(0, 0, 0, 0); show(1);
        mode(320, 16, 24, 30, 240, 2, 3, 6, 0, 7.1);
        sizes(0, 0, 1, 0); show(2);
        sizes(0, 0, 0, 0); show(1);
        mode(400, 11, 17, 23, 300, 1, 4, 9, 0, 6.3);
        sizes(0, 0, 1, 0); show(2);
        sizes(0, 0, 0, 0); show(1);
        // main's sizes: a smaller area; free scale
        sizes(300, 200, 1, 0); show(1);
        sizes(300, 200, 1, 1); show(1);
        sizes(4000, 100, 1, 0); show(1);
        sizes(100, 4000, 1, 0); show(1);
        // another shape: bars at the sides, bars above and below
        mode(320, 16, 24, 30, 200, 2, 3, 6, 0, 8.9);
        sizes(0, 0, 1, 0); show(1);
        sizes(0, 0, 1, 1); show(1);
        fbuf(32'h3080_0000, 200, 60, 800); show(1);
        // rows that begin anywhere in a beat, an odd width
        fbuf(32'h3080_0004, 161, 97, 652); sizes(0, 0, 1, 0); show(2);
        fbuf(32'h3380_000C, 163, 99, 660); show(1);
        sizes(0, 0, 0, 0); show(1);
        // smaller than the source: between two; much smaller: lines picked
        mode(320, 16, 24, 30, 240, 2, 3, 6, 0, 10.7);
        fbuf(32'h3000_0000, 400, 300, 1600); sizes(0, 0, 1, 0); show(2);
        sizes(0, 0, 0, 0); show(1);
        fbuf(32'h3000_0000, 640, 480, 2560); sizes(0, 0, 1, 0); show(1);
        fbuf(32'h3000_0000, 960, 720, 3840); show(1);          // three lines of the framebuffer a line: the most
        sizes(0, 0, 0, 0); show(1);
        fbuf(32'h3000_0000, 1024, 768, 4096); frames(3);       // more: lines are missing, nothing may stop
        sizes(0, 0, 1, 0);
        // a front porch of one clock: the line's last pixels are still on their way when the sync begins
        mode(320, 1, 10, 4, 240, 1, 1, 3, 0, 8.3);
        fbuf(32'h3080_0000, 200, 150, 800); sizes(0, 0, 1, 0); show(1);
        fbuf(32'h3080_0000, 320, 240, 1280); show(1);
        // a width that fits to the pixel: the height stays the area's
        mode(134, 9, 9, 9, 100, 3, 2, 5, 0, 9.9);
        fbuf(32'h3000_0000, 160, 119, 640); show(1);
        // pixel repetition: the screen is twice as wide as the mode. Pictures the height
        // limits (half as many of the mode's pixels across), pictures the screen's width
        // limits, one that just fits; nearest pixels; free scale
        mode(160, 8, 12, 20, 120, 3, 2, 5, 1, 9.3);
        fbuf(32'h3000_0000, 160, 120, 640); sizes(0, 0, 1, 0); show(1);
        fbuf(32'h3000_0000, 120, 120, 480); show(1);
        fbuf(32'h3000_0000, 400, 120, 1600); show(1);
        fbuf(32'h3000_0000, 321, 120, 1284); show(1);
        fbuf(32'h3000_0000, 320, 120, 1280); show(1);
        sizes(0, 0, 0, 0);
        fbuf(32'h3000_0000, 120, 120, 480); show(1);
        fbuf(32'h3000_0000, 400, 120, 1600); show(1);
        sizes(0, 0, 1, 1);
        fbuf(32'h3000_0000, 160, 120, 640); show(1);
        sizes(0, 0, 1, 0);
        // the framebuffer changes every frame: each frame is of one framebuffer
        mode(320, 16, 24, 30, 240, 2, 3, 6, 0, 7.7);
        sizes(0, 0, 1, 0);
        fbuf(32'h3000_0000, 160, 120, 640); show(1);
        chk = 1;
        repeat (6) begin
            fbuf(32'h3000_0000 + 32'h0080_0000 * $urandom_range(0, 1), $urandom_range(8, 80) * 4, $urandom_range(20, 300), 2048 + 4 * $urandom_range(0, 3), 0);
            frames(1);
        end
        chk = 0;
        // black
        black = 1; show(1); black = 0; show(1);
        // a slow memory: lines come late; nothing is compared, nothing may stop
        busy_pct = 97; lat = 60; frames(3); busy_pct = 25; lat = 6;
        show(1);
        // the port's user reset while lines are read: it goes on with the next frame
        repeat (3) begin
            repeat ($urandom_range(100, 3000)) @(posedge uclk);
            @(negedge uclk); urst = 1; dq_addr.delete(); dq_time.delete();
            repeat (3) @(negedge uclk); urst = 0;
        end
        show(1);
        // ---- waiting for a frame (section 17) ----
        // a small mode: every scene, a fall at every pixel of a line, more than 2,048 lines, for ever
        mode(160, 8, 12, 20, 120, 3, 2, 5, 0, 9.3);
        fbuf(32'h3000_0000, 160, 120, 640); sizes(0, 0, 1, 0); show(1);
        wait_scenes(1, 2100);
        hold_for_ever(2);
        show(1);
        // the framebuffer changes while the stage waits; and as late as the core may, 35 ns after
        // the level's rise
        hold_swap(1, 5, 1, 32'h3080_0000, 160, 120, 640);
        hold_swap(40, 100, 7, 32'h3000_0004, 200, 60, 808);
        hold_swap(0, 190, 3, 32'h3380_000C, 161, 97, 652);
        chk = 1;
        repeat (4) begin
            @(posedge vbl);
            #35;
            c_base = c_base ^ 32'h0080_0000;
            frames(1);
        end
        frames(1);
        chk = 0;
        // waits of any length at any time, the framebuffer changing between two that are painted
        chk = 1;
        fork
            begin
                repeat (40) begin
                    repeat ($urandom_range(1, 30000)) @(negedge pclk);
                    #($urandom_range(0, 30) * 0.1);
                    fwait = 1;
                    repeat ($urandom_range(1, 2500)) @(negedge pclk);
                    #($urandom_range(0, 30) * 0.1);
                    fwait = 0;
                end
            end
            begin
                repeat (24) begin
                    fbuf(32'h3000_0000 + 32'h0080_0000 * $urandom_range(0, 1), $urandom_range(8, 50) * 4, $urandom_range(20, 150), 2048 + 4 * $urandom_range(0, 3), 0);
                    frames(1);
                end
            end
        join
        frames(1);
        chk = 0;
        // other shapes of a frame: a front porch of one line with a sync of one clock's porch; none
        // at all (the lines added follow the last active line); a line of sync and one of back
        // porch, the least the picture's first lines are ready with
        mode(320, 1, 10, 4, 240, 1, 1, 3, 0, 8.3);
        fbuf(32'h3080_0000, 320, 240, 1280); sizes(0, 0, 1, 0); show(1);
        wait_scenes(0, 2060);
        hold_for_ever(1);
        mode(160, 8, 12, 20, 120, 0, 2, 5, 0, 9.3);
        fbuf(32'h3000_0000, 160, 120, 640); show(1);
        wait_scenes(0, 2049);
        hold_for_ever(1);
        hold_swap(2, 30, 2, 32'h3080_0000, 160, 120, 640);
        mode(160, 8, 12, 20, 120, 3, 1, 1, 0, 9.3);
        fbuf(32'h3000_0000, 160, 120, 640); show(1);
        wait_scenes(0, 2049);
        hold_swap(3, 30, 2, 32'h3080_0000, 160, 120, 640);
        // pixel repetition, the mode the TV was seen on (section 17): 1080p at 100 Hz, 119.25 MHz;
        // the core's longest wait is 2,400 of its lines
        mode(960, 4, 22, 74, 1080, 4, 5, 36, 1, 8.386);
        fbuf(32'h3000_0000, 640, 480, 2560); sizes(0, 0, 1, 0); show(1);
        chk = 1;
        hold(1, 500);
        hold(2400, 77);
        hold_swap(700, 900, 50, 32'h3080_0000, 1280, 720, 5120);
        hold_swap(0, 1000, 1, 32'h3000_0000, 1920, 1080, 7680);
        chk = 0;
        // full size: 640 x 480 into 1920 x 1080, and 1920 x 1080 as it is
        mode(1920, 88, 44, 148, 1080, 4, 5, 36, 0, 6.7);
        fbuf(32'h3000_0000, 640, 480, 2560); sizes(0, 0, 1, 0); show(1);
        fbuf(32'h3080_0000, 1920, 1080, 7680); show(1);

        $display("tb_own_vid: %0d frames, %0d pixels compared (%0d of a picture), %0d beats in %0d reads (%0d at most), %0d errors",
                 n_frames, n_px, n_pic, n_beats, n_cmds, max_burst, errors);
        $display("            %0d waits (%0d with a new framebuffer), %0d frames with %0d lines added (%0d at most); a fall %0d clocks before the vertical sync's place was in time, one %0d clocks before was not; %0d looks at a level just changing",
                 n_holds, n_swaps, n_xl_frames, n_xl_lines, xl_max, look_first, look_last, n_either);
        // (where the stage looks: LOOK clocks before the pixel is seen here, give or take one)
        if (look_first < LOOK - 1 || look_first > LOOK + 1 || look_last != look_first - 1) begin
            errors++;
            $display("ERROR: the stage looks at the wait elsewhere than %0d clocks before the vertical sync's place", LOOK);
        end
        if (n_holds < 300 || n_swaps < 7 || xl_max != 4095 || n_xl_frames < 300) begin
            errors++;
            $display("ERROR: the waiting scenes did not all run");
        end
        if (errors == 0 && n_px > 3000000 && n_pic > 2000000 && max_burst == 128) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    // nothing more is learnt from a run that is this wrong
    always @(posedge clk) if (errors > 20000) begin
        $display("tb_own_vid: more than 20000 errors, the run ends here");
        $display("FAIL");
        $fatal(1);
    end
    initial begin
        #40s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
