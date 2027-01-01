// tb_core_ring: the whole core runs a golden scene from a command ring.
// DDR model with 14-clock read latency and random waitrequest; the control
// block is set up as a host would (ring and heap configuration, then a new
// epoch with the ring tail after the core's first poll). The test waits for
// the scene's fence, compares the framebuffer with the model's and dumps the
// memory for check.py (hardware bins against the model's bins).
//
// +frames=N puts the ring N times into one session (the fences of all but the
// last copy write 0xF0000001, 0xF0000002, ...): from the second frame on, a
// frame is binned while the one before renders (SPEC §4.3, D19), and the
// clocks between the last two fences are the frame period. Every write into
// the fence page (CTRL + 0x1000) is reported; a fence 0xF00000nn written
// before n frames of the session have finished rendering is an error.
//
// +input sends keyboard, mouse and joystick events through the input bridge
// while the scene runs and checks the event ring afterwards, and changes the
// OSD's status now and then (the last must be at CTRL + 0x2010). +abandon starts
// with a session that stops in the middle of the frame. +restart starts a new
// session (tail 0) as soon as the scene's frame starts rendering, as a program
// that closes and opens the GPU at once does: the core must run nothing past
// the old session's tail until it acknowledges the new session, which then
// runs the scene again.
//
// +pace (with +frames and +vbl or +vsync_analog) moves the tail one copy of the ring at a time,
// each once the display word (CTRL + 0x2008) has counted a refresh since the last move, as the
// driver's vertical sync does, and watches the screen the display word follows: at each of its
// takes the frame shown is the last finished one that became fb_base. A finished frame never
// taken while a later one was is skipped, an error with +inorder (CTRL + 0x30 [32]: frames shown
// in order). +pace=J moves it a random 0 to J clocks after the refresh, +pace_at=D D clocks
// later still (the driver's time to return from its wait and publish: D close to a refresh less
// the frame's time puts its end where the device's Quake II frames ended, at the next refresh).
// +rotate=N (N >= 2) lets consecutive frames differ in their framebuffer. The scanout's fields
// take 1.67 M clocks (60 Hz) and hold their framebuffer as long: at shorter HDMI periods (+vbl)
// frames wait for it.
`timescale 1ns/1ps
// the texture cache the profile looks into: path 0's (two caches), or the one read twice a clock
`ifdef PND_TEX_DP
`define TXC dut.u_render.u_tex.u_cdp
`define TXSKV dut.u_render.u_tex.gk_v
`define TXCIR dut.u_render.u_tex.cd_in_ready
`else
`define TXC dut.u_render.u_tex.g_path[0].u_cache
`define TXSKV dut.u_render.u_tex.g_path[0].sk_v
`define TXCIR dut.u_render.u_tex.g_path[0].c_in_ready
`endif
module tb_core_ring;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    // twice clk, its rising edges on every rising edge of clk and between them (core_top's
    // clk_2x: the texture cache's RAMs read twice a clock when built with -DPND_TEX_DP)
    logic clk_2x = 1;
    always #2.5 clk_2x = ~clk_2x;
    logic        ddr_rd, ddr_we, ddr_busy = 0, ddr_dout_ready = 0;
    logic [28:0] ddr_addr;
    logic [7:0]  ddr_burstcnt, ddr_be;
    logic [63:0] ddr_din, ddr_dout = 0;
    logic [31:0] fb_base;
    logic [11:0] fb_w, fb_h;
    logic [13:0] fb_stride;
    logic        rendering;
    logic        alive, shown;
    logic        hdmi_vbl;             // the HDMI scaler's blank (+vbl=N), else none
    logic        hdmi_wait;            // the core's: do not end the front porch yet (+wait=M)
    logic        hdmi_waits;           // the output stage obeys it (+wait=M)
    logic        vid_31k = 1'b1, vid_50hz = 1'b0;          // the scanout reads DDR as on the device
    logic        vsync_analog;                             // +vsync_analog: the display word follows the scanout
    initial vsync_analog = $test$plusargs("vsync_analog");
    logic [1:0]  vid_lines = 2'd0;
    logic [7:0]  vid_r, vid_g, vid_b;
    logic        vid_hs, vid_vs, vid_de, vid_f1, vid_15k, vid_pe, vid_retimed;
    logic [10:0] ps2_key = '0;
    logic [24:0] ps2_mouse = '0;
    logic [15:0] ps2_mouse_ext = '0;
    logic [31:0] joy = '0;
    logic [15:0] joy_l = '0, joy_r = '0;
    logic [36:0] pad_ev = '0;
    logic [63:0] status = '0;
    logic [15:0] osd_hide;                 // identity level 16: nothing hidden or held here
    logic        str_we;                 // a program's OSD lines for the framework's string
    logic [9:0]  str_wa;
    logic [7:0]  str_wd;
    logic        pic_fill;                 // core 1.5.0: Full screen (option bit 7), not used here
    logic        opt_set;
    logic [63:0] opt_new;
    logic        tx_rd, tx_busy = 1, tx_dout_ready = 0; logic [28:0] tx_addr; logic [7:0] tx_burstcnt; logic [63:0] tx_dout = '0;  // not used: TEXPORT is 0
    core_top #(.POLL(64)) dut (.*);

    logic [63:0] mem [logic [28:0]];
    function automatic logic [63:0] rd64(input logic [28:0] a);
        return mem.exists(a) ? mem[a] : 64'd0;
    endfunction
    logic        wib = 0;
    logic [28:0] wa;
    logic [7:0]  wl;
    typedef struct { logic [28:0] a; logic [7:0] n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int busy_pct = 25;
    int lat = 14;                           // read latency (+lat=N)
    initial void'($value$plusargs("lat=%d", lat));
    always_ff @(posedge clk) begin cyc <= cyc + 1; ddr_busy <= (($urandom % 100) < busy_pct); end
    wire acc = (ddr_rd || ddr_we) && !ddr_busy && !rst;      // the memory model ignores the bus during reset
    // fences: when they are written, and not before their frames
    longint f_t0 = 0, f_times [$];
    int     f_frames0 = 0, f_last = 0, f_err = 0;
    always_ff @(posedge clk) begin
        if (acc && ddr_we) begin
            logic [28:0] a; logic [63:0] n;
            a = wib ? wa : ddr_addr; n = rd64(a);
            for (int b = 0; b < 8; b++) if (ddr_be[b]) n[8*b +: 8] = ddr_din[8*b +: 8];
            mem[a] = n;
            if (a >= 29'((32'h3100_0000 + 32'h1000) >> 3) && a < 29'((32'h3100_0000 + 32'h2000) >> 3)) begin
                logic [31:0] fv;
                fv = ddr_be[4] ? ddr_din[63:32] : ddr_din[31:0];
                f_times.push_back(cyc - f_t0);
                $display("fence %08x at %0x written %0d cycles after the epoch, %0d frames rendered",
                         fv, {a, 3'd0} + (ddr_be[4] ? 32'd4 : 32'd0), cyc - f_t0, int'(dut.u_cp.frames) - f_frames0);
                if (fv[31:8] == 24'hF0_0000) begin
                    if (int'(dut.u_cp.frames) - f_frames0 < int'(fv[7:0])) begin
                        $display("ERROR: fence %08x before its frame has finished rendering", fv); f_err++;
                    end
                    if (int'(fv[7:0]) < f_last) begin $display("ERROR: fence %08x out of order", fv); f_err++; end
                    f_last = int'(fv[7:0]);
                end
            end
            if (!wib) begin wa <= ddr_addr + 29'd1; wl <= ddr_burstcnt - 8'd1; wib <= (ddr_burstcnt != 8'd1); end
            else begin wa <= wa + 29'd1; wl <= wl - 8'd1; if (wl == 8'd1) wib <= 0; end
        end else if (acc && ddr_rd) begin
            if (wib) $display("ERROR: read inside a write burst");
            rq.push_back('{ddr_addr, ddr_burstcnt, cyc});
        end
    end
    initial forever begin
        @(posedge clk);
        if (rq.size() > 0) begin
            automatic rq_t r = rq.pop_front();
            while (cyc < r.t + lat) @(posedge clk);
            for (int i = 0; i < int'(r.n); i++) begin ddr_dout_ready <= 1; ddr_dout <= rd64(r.a + 29'(i)); @(posedge clk); end
            ddr_dout_ready <= 0;
        end
    end

    // debug: setup program starts and record words 33/34 written
    always_ff @(posedge clk) begin
        if ($test$plusargs("dbg") && dut.b_records >= 680) begin
            if (dut.u_setup.u_fp.go && !dut.u_setup.u_fp.busy)
                $display("%0d: go variant %0d slot %0d half %0d swap %0d", cyc, dut.u_setup.u_fp.go_variant,
                         dut.u_setup.u_fp.go_slot, dut.u_setup.u_fp.go_half, dut.u_setup.u_fp.go_swap);
            if (dut.u_setup.u_fp.rec_we && (dut.u_setup.u_fp.rec_waddr[5:0] == 6'd33 || dut.u_setup.u_fp.rec_waddr[5:0] == 6'd34))
                $display("%0d:   write slot %0d word %0d = %016x", cyc, dut.u_setup.u_fp.rec_waddr[7:6],
                         dut.u_setup.u_fp.rec_waddr[5:0], dut.u_setup.u_fp.rec_wdata);
            if (dut.u_setup.u_fp.done) $display("%0d:   done slot %0d", cyc, dut.u_setup.u_fp.done_slot);
            if (dut.vw_valid && dut.vw_ready && cyc < 886232) $display("%0d:   vw %08x flags %0d fmt %0d", cyc, dut.vw_data, dut.x_flags, dut.x_fmt);
            if (dut.u_setup.u_int.in_we && cyc < 886232 && cyc > 885700)
                $display("%0d:   IN[%0d] = %08x", cyc, dut.u_setup.u_int.in_waddr, dut.u_setup.u_int.in_wdata);
        end
    end
    // +vbl=N: an HDMI scaler with frames of N clocks, the last N/20 of them blank, which takes
    // fb_base N/40 clocks before the blank ends (at its vertical sync) and reads that framebuffer
    // from then until the next blank begins (as ascal.vhd: its first lines are preloaded at the
    // end of the blank, its last line is read before the blank). Once a frame has finished,
    // a tile write into a framebuffer (8 MB) the scaler or the scanout shows is an error, unless
    // the frame before drew into it too (one framebuffer for both: nothing to wait for).
    // +wait=M (with +vbl=N): instead, an output stage that waits for frames (our own framework,
    // doc/FRAMEWORK_INTERFACE.md section 17), and the core told to wait at most M clocks from one
    // take to the next (CTRL + 0x50). A frame of the mode is N clocks: active lines and front porch
    // N - N/20, sync and back porch N/20; a line N/1125. Where the front porch ends it looks at
    // hdmi_wait (through two flip-flops) once a line and adds a line while it is 1; then it raises
    // its blank level, takes fb_base ten clocks later and reads that framebuffer until the active
    // lines of the frame after end. Checked: no take sooner than N after the one before, none later
    // than M (N if larger) and two lines; the core lets go within two clocks of a frame published;
    // the framebuffer the core holds as taken is the one taken; the display word, a little later.
    int vbl_n = 0, fb_err = 0, nrot = 3;
    int wait_m = 0, wt_err = 0, wt_takes = 0, wt_new = 0, wt_rep = 0;
    longint wt_last = -1, wt_min = 0, wt_max = 0, wt_line = 0, wt_ask = 0, wt_rise = -1;
    logic [1:0]  wt_q = 2'b00;
    logic        wt_stuck = 1'b0;
    logic        tb_take = 1'b0, tb_take_late = 1'b0;   // the framebuffer is taken; its display word is in memory
    initial begin
        void'($value$plusargs("wait=%d", wait_m));
        hdmi_waits = wait_m > 0;
        if (wait_m > 0) mem[29'((CTRL + 32'h50) >> 3)] = {32'h5449_4157, 8'd0, 24'(wait_m)};
    end
    int rs_err = 0;                     // +restart: packets run before the new session's acknowledgement
    int dw_err = 0;                     // +vbl, +vsync_analog: the display word (CTRL + 0x2008)
    longint vbl_c = 0, wt_c = 0;
    logic [31:0] tb_hdmi_base = 32'h3000_0000, tb_last = 32'h3000_0000;
    logic        tb_hdmi_rd = 1'b0;
    initial begin hdmi_vbl = 1'b0; void'($value$plusargs("vbl=%d", vbl_n)); void'($value$plusargs("rotate=%d", nrot)); end
    always @(posedge clk) begin
        tb_take <= 1'b0; tb_take_late <= 1'b0;
        if (vbl_n > 0 && wait_m == 0) begin
            vbl_c <= (vbl_c + 1) % vbl_n;
            hdmi_vbl <= vbl_c >= vbl_n - vbl_n / 20;
            if (vbl_c == vbl_n - vbl_n / 20) tb_hdmi_rd <= 1'b0;
            if (vbl_c == vbl_n - vbl_n / 40) begin tb_hdmi_base <= dut.fb_base; tb_hdmi_rd <= 1'b1; tb_take <= 1'b1; tb_take_late <= 1'b1; end
        end
        if (vbl_n > 0 && wait_m > 0) begin
            wt_line = vbl_n / 1125 > 8 ? vbl_n / 1125 : 8;
            wt_ask = vbl_n - vbl_n / 20;
            wt_q <= {wt_q[0], hdmi_wait};
            if (vbl_c == wt_ask - 4 * wt_line) tb_hdmi_rd <= 1'b0;          // the active lines end
            if (vbl_c == wt_ask && !hdmi_vbl) begin                         // where the front porch ends
                if (wt_c != 0) wt_c <= wt_c - 1;                            // inside a line it added
                else if (wt_q[1]) wt_c <= wt_line - 1;                      // one more line
                else begin                                                  // the take
                    hdmi_vbl <= 1'b1; wt_rise <= cyc; vbl_c <= vbl_c + 1;
                    if (wt_last >= 0) begin
                        longint d;
                        d = cyc - wt_last;
                        if (wt_takes == 1 || d < wt_min) wt_min <= d;
                        if (wt_takes == 1 || d > wt_max) wt_max <= d;
                        if (d < vbl_n) begin
                            $display("ERROR: %0d: a take %0d clocks after the one before, the mode's frame is %0d", cyc, d, vbl_n);
                            wt_err <= wt_err + 1;
                        end
                        if (dut.wait_max != 24'd0 && d > (wait_m > vbl_n ? wait_m : vbl_n) + 2 * wt_line + 16) begin
                            $display("ERROR: %0d: a take %0d clocks after the one before, the longest is %0d", cyc, d, wait_m);
                            wt_err <= wt_err + 1;
                        end
                    end
                    wt_last <= cyc; wt_takes <= wt_takes + 1;
                    if (dut.fresh) wt_new <= wt_new + 1; else wt_rep <= wt_rep + 1;
                end
            end else begin
                vbl_c <= (vbl_c + 1) % vbl_n;
                if (vbl_c == vbl_n - 1) hdmi_vbl <= 1'b0;
            end
            if (hdmi_vbl && cyc == wt_rise + 10) begin tb_hdmi_base <= dut.fb_base; tb_hdmi_rd <= 1'b1; tb_take <= 1'b1; end
            if (hdmi_vbl && cyc == wt_rise + 2000) begin
                tb_take_late <= 1'b1;
                if (dut.hdmi_base != tb_hdmi_base) begin
                    $display("ERROR: %0d: the core holds %08x as taken, the stage took %08x", cyc, dut.hdmi_base, tb_hdmi_base);
                    wt_err <= wt_err + 1;
                end
            end
            // the core lets go at once when a frame is published
            wt_stuck <= dut.fresh && hdmi_wait;
            if (wt_stuck && dut.fresh && hdmi_wait) begin
                $display("ERROR: %0d: hdmi_wait still 1 two clocks after a frame was published", cyc);
                wt_err <= wt_err + 1;
            end
        end
        if (dut.r_done) tb_last <= dut.r_fb_base;
        if ($test$plusargs("dbgfb") && (dut.r_start || dut.r_done || (hdmi_vbl && !dut.vbl_q[0])))
            $display("%0d: start %b done %b vbl %b | frame_fb %08x fb_next %08x fb_base %08x hdmi %08x live %b scan %08x hold %b tbh %08x",
                     cyc, dut.r_start, dut.r_done, hdmi_vbl, dut.frame_fb, dut.fb_next, dut.fb_base, dut.hdmi_base,
                     dut.hdmi_live, dut.scan_base, dut.fb_hold, tb_hdmi_base);
        if (dut.m_we[6] && !dut.m_busy[6] && dut.u_cp.frames > 0) begin
            logic [31:0] a;
            a = {dut.m_addr[6], 3'b000};
            if (a - tb_last >= 32'h80_0000 &&
                ((tb_hdmi_rd && a - tb_hdmi_base < 32'h80_0000) || a - dut.u_scan.l_base < 32'h80_0000)) begin
                if (fb_err < 10)
                    $display("ERROR: %0d: tile write at %08x, the scaler shows %08x, the scanout %08x", cyc, a,
                             tb_hdmi_base, dut.u_scan.l_base);
                fb_err <= fb_err + 1;
            end
        end
    end
    // +pace: the frames the followed screen takes (finished frames counted from the pacing's start)
    logic        pace, sh_on = 1'b0, sh_pend = 1'b0;
    logic [31:0] inord;
    initial begin pace = $test$plusargs("pace"); inord = $test$plusargs("inorder") ? 32'd1 : 32'd0; end
    int sh_done = 0, sh_cur = 0, sh_last = 0, sh_new = 0, sh_rep = 0, sh_skip = 0;
    always @(posedge clk) if (sh_on) begin
        int cur;
        // a pending frame leaves d_pend only to become fb_base: the last one finished before it
        cur = (sh_pend && !dut.d_pend) ? sh_done : sh_cur;
        sh_cur <= cur;
        sh_pend <= dut.d_pend;
        if (dut.r_done && !dut.r_bad) sh_done <= sh_done + 1;
        if (vsync_analog ? dut.scan_taken : tb_take) begin
            if ($test$plusargs("dbgshow")) $display("%0d: take shows frame %0d of %0d finished", cyc, cur, sh_done);
            if (cur == sh_last) sh_rep <= sh_rep + 1;
            else begin sh_new <= sh_new + 1; sh_skip <= sh_skip + (cur - sh_last - 1); end
            sh_last <= cur;
        end
    end
    // the display word's framebuffer (CTRL + 0x2008 [63:32]) is the one its screen took: HDMI's is
    // in memory when the scaler samples (late in the blank it was written at the start of), the
    // scanout's (taken at a field's end, written just after) is checked at the next field's end
    int db_n = 0, db_err = 0;
    logic        db_have = 1'b0;
    logic [63:0] db_want;
    always @(posedge clk) begin
        logic [63:0] w;
        if (!vsync_analog && tb_take_late && dut.hdmi_live) begin
            w = rd64(29'((CTRL + 32'h2008) >> 3));
            db_n <= db_n + 1;
            if (w != {dut.fb_base, 13'd0, dut.disp_wait, 1'b1, dut.disp_refr}) begin
                if (db_err < 5) $display("ERROR: %0d: display word %016x, the scaler takes %08x at blank %0d", cyc, w, dut.fb_base, dut.disp_refr);
                db_err <= db_err + 1;
            end
        end
        if (vsync_analog && dut.scan_taken) begin
            w = rd64(29'((CTRL + 32'h2008) >> 3));
            if (db_have) begin
                db_n <= db_n + 1;
                if (w != db_want) begin
                    if (db_err < 5) $display("ERROR: %0d: display word %016x, the scanout took %016x", cyc, w, db_want);
                    db_err <= db_err + 1;
                end
            end
            db_have <= 1'b1;
            db_want <= {dut.fb_base, 13'd0, dut.disp_wait, 1'b0, 16'(dut.disp_refr + 16'd1)};
        end
    end
    // statistics; the clocks the front half works while a frame renders (frames in flight, D19)
    int tris = 0, discards = 0;
    longint overlap = 0;
    logic [12:0] sh_q [$];
    int sh_used = 0, sh_err = 0;
    // the memory's traffic by master (PROF ddr_*): commands and beats as the arbiter's port takes them,
    // read beats as they return (0 renderer, 1 command processor, 2 vertex fetch, 3 binner, 4 texture
    // cache, 5 scanout and input bridge, 6 tile write-out, 7 record reader)
    longint dr_cmds [8], dr_beats [8], dw_beats [8];
    always_ff @(posedge clk) begin
        if (dut.u_arb.q[0].rd && !dut.u_arb.ddr_busy) dr_cmds[dut.u_arb.q[0].g] = dr_cmds[dut.u_arb.q[0].g] + 1;
        if (dut.u_arb.q[0].we && !dut.u_arb.ddr_busy) dw_beats[dut.u_arb.q[0].g] = dw_beats[dut.u_arb.q[0].g] + 1;
        if (dut.u_arb.ddr_dout_ready && sh_q.size() != 0) dr_beats[sh_q[0][12:8]] = dr_beats[sh_q[0][12:8]] + 1;
        if (dut.st_tri) tris <= tris + 1;
        if (dut.st_disc) discards <= discards + 1;
        if (dut.rendering && !(dut.f_idle && dut.s_idle && dut.b_idle)) overlap <= overlap + 1;
        // the read data reaches the master whose read it is (a shadow of the arbiter's tag queue)
        if (dut.u_arb.q[0].rd && !dut.u_arb.ddr_busy) sh_q.push_back({5'(dut.u_arb.q[0].g), dut.u_arb.q[0].bcnt});
        if (dut.u_arb.ddr_dout_ready) begin
            if (sh_q.size() == 0) $display("ERROR: %0d: read data without a read", cyc);
            else begin
                if (!dut.u_arb.m_dout_ready[sh_q[0][12:8]] && sh_err < 10) begin
                    $display("ERROR: %0d: beat %0d of a read of master %0d goes to %b", cyc, sh_used, sh_q[0][12:8],
                             dut.u_arb.m_dout_ready);
                    sh_err++;
                end
                if (sh_used + 1 == int'(sh_q[0][7:0])) begin sh_used = 0; void'(sh_q.pop_front()); end
                else sh_used++;
            end
        end
        // the arbiter routes read data by a queue of tags, one per read the port has taken
        if (dut.u_arb.u_tags.wr && !(dut.u_arb.u_tags.pop && dut.u_arb.u_tags.dvalid)
            && 32'(dut.u_arb.u_tags.count) == 32'(dut.u_arb.u_tags.DEPTH))
            $display("ERROR: %0d: the arbiter's read tag queue overflows", cyc);
    end

    // ---- clock budget (+prof): every clock from the epoch to the fence in exactly one class ----
    logic   prof_on = 0, r_seen = 0, r_fin = 0, tex_cause = 0;
    // the snapshots the record reader reads ahead must be the ones the sequencer changes state to
    logic [15:0] sn_q [$];
    int     sn_err = 0;
    always_ff @(posedge clk) begin
        if (dut.u_render.u_rf.sr_wr) sn_q.push_back(dut.u_render.u_rf.m_dout[31:16]);
        if (dut.u_render.state == dut.u_render.S_REC && dut.u_render.rg_v && dut.u_render.rg_k == 4'd0 &&
            (!dut.u_render.state_valid || dut.u_render.cur_state != dut.u_render.rg[31:16])) begin
            if (sn_q.size() == 0 || sn_q[0] != dut.u_render.rg[31:16]) begin
                if (sn_err < 10) $display("ERROR: snapshot %0d read ahead, the sequencer changes to %0d",
                                          sn_q.size() == 0 ? -1 : int'(sn_q[0]), dut.u_render.rg[31:16]);
                sn_err++;
            end
            if (sn_q.size() != 0) void'(sn_q.pop_front());
        end
    end
    // a record word taken past the record's last (none: the record reader drops the padding)
    wire    rec_pad = 1'b0;
    // front half (epoch to the renderer's start), by what the setup unit's program unit does
    longint f_fp = 0, f_slots = 0, f_int = 0, f_vw = 0, f_bin = 0, f_other = 0;
    // renderer, at the stepper's issue point: stalled (texture queue full, lane credits); a row out
    // (two pixels, one, none: a quad's empty half, emitted for the texture LOD; a two-stage row's
    // second emission); walker or stepper busy with nothing out (empty quads, record starts);
    // both idle, by what the sequencer does
    longint r_cred_lane = 0, r_cred_tex = 0;
    longint r_tex = 0, r_cred = 0, r_row2 = 0, r_row1 = 0, r_row0 = 0, r_em2 = 0, r_walk = 0;
    // the fetch idle by cause: waiting for a command (tile table, list, DDR), a command's own clocks
    // (S_TILE rows, S_ENTRY), record words taken (real ones, padding to whole lines), words not yet
    // in, the record's end (S_REC tail, S_REC_END); and over the whole frame: S_REC clocks, padding
    longint if_cmd = 0, if_cmdc = 0, if_word = 0, if_pad = 0, if_ddr = 0, if_end = 0, a_rec = 0, a_pad = 0, a_recs = 0;
    longint i_fetch = 0, i_prep = 0, i_slot = 0, i_snap = 0, i_load = 0, i_buf = 0, i_clear = 0, i_tend = 0;
    longint i_start = 0, i_end = 0, i_other = 0;
    longint t_tail = 0;
    // work
    longint n_g2 = 0, n_gsplit = 0;
    longint n_eq = 0, n_cq = 0, n_rs = 0, n_snapc = 0, n_cpass = 0, n_cwait = 0, n_fold = 0, n_sweep = 0;
    longint n_ops [2] = '{0, 0}, n_kill [2] = '{0, 0}, n_lwait [2] = '{0, 0};
    longint v_haz [2] = '{0, 0}, v_hazj [2] = '{0, 0}, v_soh [2] = '{0, 0}, v_job [2] = '{0, 0}, v_shj [2] = '{0, 0};
    longint v_fl [2] = '{0, 0}, v_fje [2] = '{0, 0}, v_ije [2] = '{0, 0};
    // walker quads that take one clock and cover nothing (outside an edge)
    longint n_wrej = 0;
    // rows walked, and the rows without a quad inside every edge: how many, their quads
    longint n_erows = 0, n_equads = 0, n_rows = 0;
    // the empty quads the stepper takes, by their place in their row of the record: before the row's
    // first covered quad, between two covered ones, after the last, in a row with none; and of each,
    // those the depth test rejected (z)
    longint eq_lead = 0, eq_gap = 0, eq_trail = 0, eq_none = 0, eqz_lead = 0, eqz_gap = 0, eqz_trail = 0, eqz_none = 0;
    longint eq_pend = 0, eqz_pend = 0;
    logic [11:0] eq_y = 0;
    logic eq_cov = 1'b0, eq_new = 1'b1;
    // runs of quads outside an edge (not the depth test's) within a row: the clocks a walker that
    // tests W quads a clock would save, sum over runs of run - ceil(run / W), for W = 2, 4, 8
    longint er_run = 0, er_save2 = 0, er_save4 = 0, er_save8 = 0;
    // the walker's rows (2026-11-17, a walker that skips quads): per row of a record the quads the
    // generator ends (qend), by kind: E outside an edge, Z behind the depth copy (not E), C the
    // rest; histograms (lengths 0..15, 16 = 16 or more) of the E run before a row's first non-E
    // quad (lead), after its last (trail), between two non-E (gap), of rows with only E (none: their
    // length) and of runs of such rows; of Z runs (each ends at a C, an E or the row's end); the
    // change of the column of the first non-E quad from one row of a record to the next
    // (-16..16, clamped); and the walk class split: the stepper takes an empty quad, waits while
    // the walker walks, waits for the walker's next record (its setup), waits with the walker idle
    longint wh_lead [17], wh_trail [17], wh_gap [17], wh_none [17], wh_nrun [17], wh_z [17], wh_zt [17];
    longint wh_d [33];
    longint wk_empty = 0, wk_walking = 0, wk_setup = 0, wk_idle = 0, wk_other = 0;
    int     ws_lead = 0, ws_pe = 0, ws_pz = 0, ws_nrun = 0, ws_fc = -1, ws_pfc = -1;
    logic   ws_ne = 1'b0;
    initial begin
        for (int i = 0; i < 17; i++) begin
            wh_lead[i] = 0; wh_trail[i] = 0; wh_gap[i] = 0; wh_none[i] = 0; wh_nrun[i] = 0; wh_z[i] = 0; wh_zt[i] = 0;
        end
        for (int i = 0; i < 33; i++) wh_d[i] = 0;
    end
    int     w_q = 0;
    logic   w_st = 1'b0;
    longint b_rd [8] = '{0, 0, 0, 0, 0, 0, 0, 0}, b_wr [8] = '{0, 0, 0, 0, 0, 0, 0, 0};
    // texture cache: clocks it refuses a pair while its miss steps run / while every miss entry
    // is taken; clocks it has no pair to take, by what the renderer does (TI_*)
    longint n_cw_steps = 0, n_cw_full = 0;
    longint n_cw_by [4] = '{0, 0, 0, 0};       // the miss steps by L4's state: find, pick, allocate, no fill slot
    localparam int TI_FRONT = 0, TI_FETCH = 1, TI_SLOT = 2, TI_SNAP = 3, TI_CLEAR = 4, TI_IDLE = 5,
                   TI_STALL = 6, TI_ROWS = 7, TI_WALK = 8;
    longint t_idle [9] = '{0, 0, 0, 0, 0, 0, 0, 0, 0};
    always_ff @(posedge clk) tex_cause <= dut.u_render.tex_qfull;
    always_ff @(posedge clk) if (prof_on) begin
        if (dut.r_start) r_seen <= 1'b1;
        if (dut.r_done) r_fin <= 1'b1;
        for (int i = 0; i < 8; i++) begin
            if (dut.m_rdy[i]) b_rd[i] <= b_rd[i] + 1;
            if (dut.m_we[i] && !dut.m_busy[i]) b_wr[i] <= b_wr[i] + 1;
        end
        if (!r_seen) begin
            if (!`TXSKV) t_idle[TI_FRONT] <= t_idle[TI_FRONT] + 1;
            if (dut.u_setup.fp_busy) f_fp <= f_fp + 1;
            else if (dut.u_setup.in_use == 3'd4) f_slots <= f_slots + 1;
            else if (!dut.u_setup.int_idle) begin
                f_int <= f_int + 1;
                if (!dut.vw_valid) f_vw <= f_vw + 1;
            end else if (!dut.b_idle) f_bin <= f_bin + 1;
            else f_other <= f_other + 1;
        end else if (!r_fin) begin
            automatic logic [7:0] rm = dut.u_render.u_step.sq_half ? dut.u_render.u_step.mask_r[15:8]
                                                                   : dut.u_render.u_step.mask_r[7:0];
            automatic logic [3:0] mm = dut.u_render.u_step.cur_ms ? 4'hF : 4'h1;
            automatic int np = int'(|(rm[3:0] & mm)) + int'(|(rm[7:4] & mm));
            automatic int s = int'(dut.u_render.state);
            automatic logic g_fetch = s == dut.u_render.S_TILE || s == dut.u_render.S_ENTRY || s == dut.u_render.S_REC ||
                                      s == dut.u_render.S_REC_END;
            automatic logic g_snap = s == dut.u_render.S_SNAP || s == dut.u_render.S_SNAP_WR ||
                                     s == dut.u_render.S_LVL;
            automatic logic g_clear = s == dut.u_render.S_CLEAR_DEC || s == dut.u_render.S_CLEAR_FOLD ||
                                      s == dut.u_render.S_CLEAR_DRAIN || s == dut.u_render.S_CLEAR_SET || s == dut.u_render.S_CLEAR;
            automatic int ti;
            if (dut.u_render.w_idle && dut.u_render.s_idle) begin
                ti = (g_fetch || s == dut.u_render.S_REC_LOAD) ? TI_FETCH : (s == dut.u_render.S_SNAP_SLOT) ? TI_SLOT :
                     g_snap ? TI_SNAP : g_clear ? TI_CLEAR : TI_IDLE;
                if (g_fetch) begin
                    i_fetch <= i_fetch + 1;
                    if ((s == dut.u_render.S_TILE || s == dut.u_render.S_ENTRY) && !dut.u_render.rf_cv) if_cmd <= if_cmd + 1;
                    else if (s == dut.u_render.S_TILE || s == dut.u_render.S_ENTRY) if_cmdc <= if_cmdc + 1;
                    else if (s == dut.u_render.S_REC && dut.u_render.rf_take)
                        if (rec_pad) if_pad <= if_pad + 1; else if_word <= if_word + 1;
                    else if (s == dut.u_render.S_REC && dut.u_render.r_left != 8'd0) if_ddr <= if_ddr + 1;
                    else if_end <= if_end + 1;
                end
                else if (s == dut.u_render.S_REC_LOAD) i_prep <= i_prep + 1;
                else if (s == dut.u_render.S_SNAP_SLOT) i_slot <= i_slot + 1;
                else if (g_snap) i_snap <= i_snap + 1;
                else if (s == dut.u_render.S_LDEC && (dut.u_render.res_pend[!dut.u_render.cur_buf] || dut.u_render.inv_run))
                    i_buf <= i_buf + 1;
                else if (s == dut.u_render.S_LDEC || s == dut.u_render.S_LDRAIN || s == dut.u_render.S_LOAD) i_load <= i_load + 1;
                else if (g_clear) i_clear <= i_clear + 1;
                else if (s == dut.u_render.S_TEND) i_tend <= i_tend + 1;
                else if (s == dut.u_render.S_IDLE || s == dut.u_render.S_DESC) i_start <= i_start + 1;
                else if (s == dut.u_render.S_FENCE || s == dut.u_render.S_DONE) i_end <= i_end + 1;
                else i_other <= i_other + 1;
            end else if (dut.u_render.stall) begin
                ti = TI_STALL;
                if (tex_cause) r_tex <= r_tex + 1;
                else begin
                    r_cred <= r_cred + 1;
                    // where the credits are: most of them in a lane's FIFO (the lanes are behind),
                    // or in the texture path ahead of it
                    if (dut.u_render.fifo_count[0] >= 9'd128 || dut.u_render.fifo_count[1] >= 9'd128) r_cred_lane <= r_cred_lane + 1;
                    else r_cred_tex <= r_cred_tex + 1;
                end
            end else if (dut.u_render.u_step.sq_act) begin
                ti = TI_ROWS;
                if (np == 2) r_row2 <= r_row2 + 1;          // (a second emission of a two-stage row: none since 2026-11-18)
                else if (np == 1) r_row1 <= r_row1 + 1;
                else r_row0 <= r_row0 + 1;
            end else begin
                ti = TI_WALK;
                r_walk <= r_walk + 1;
                if (dut.u_render.u_step.take && dut.u_render.q_mask == 16'd0) wk_empty <= wk_empty + 1;
                else if (dut.u_render.u_walk.out_valid) wk_other <= wk_other + 1;
                else if (dut.u_render.u_walk.walking) wk_walking <= wk_walking + 1;
                else if (int'(dut.u_render.u_walk.pstate) != 0) wk_setup <= wk_setup + 1;   // not P_IDLE
                else wk_idle <= wk_idle + 1;
            end
            if (!`TXSKV) t_idle[ti] <= t_idle[ti] + 1;
            if (s == dut.u_render.S_REC) a_rec <= a_rec + 1;
            if (rec_pad) a_pad <= a_pad + 1;
            if (s == dut.u_render.S_ENTRY && dut.u_render.rf_cv && dut.u_render.rf_kind != 2'd2) a_recs <= a_recs + 1;
            if (dut.u_render.u_step.take) begin
                if (dut.u_render.q_mask == 16'd0) n_eq <= n_eq + 1; else n_cq <= n_cq + 1;
                begin
                    automatic longint p = eq_pend, pz = eqz_pend;
                    automatic logic cov = eq_cov;
                    if (eq_new || dut.u_render.q_y != eq_y) begin          // the row before ends
                        if (cov) begin eq_trail <= eq_trail + p; eqz_trail <= eqz_trail + pz; end
                        else begin eq_none <= eq_none + p; eqz_none <= eqz_none + pz; end
                        p = 0; pz = 0; cov = 1'b0;
                    end
                    if (dut.u_render.q_mask == 16'd0) begin
                        p = p + 1;
                        if (dut.u_render.u_walk.out_zrej) pz = pz + 1;
                    end else begin
                        if (cov) begin eq_gap <= eq_gap + p; eqz_gap <= eqz_gap + pz; end
                        else begin eq_lead <= eq_lead + p; eqz_lead <= eqz_lead + pz; end
                        p = 0; pz = 0; cov = 1'b1;
                    end
                    if (dut.u_render.q_done) begin                       // the record's last quad
                        if (cov) begin eq_trail <= eq_trail + p; eqz_trail <= eqz_trail + pz; end
                        else begin eq_none <= eq_none + p; eqz_none <= eqz_none + pz; end
                        p = 0; pz = 0; cov = 1'b0;
                    end
                    eq_pend <= p; eqz_pend <= pz; eq_cov <= cov; eq_y <= dut.u_render.q_y; eq_new <= dut.u_render.q_done;
                end
                begin
                    automatic longint r = er_run;
                    automatic logic edge_out = dut.u_render.q_mask == 16'd0 && !dut.u_render.u_walk.out_zrej;
                    if (eq_new || dut.u_render.q_y != eq_y || !edge_out) begin   // a run ends
                        er_save2 <= er_save2 + r - (r + 1) / 2;
                        er_save4 <= er_save4 + r - (r + 3) / 4;
                        er_save8 <= er_save8 + r - (r + 7) / 8;
                        r = 0;
                    end
                    if (edge_out) r = r + 1;
                    er_run <= r;
                end
            end
            for (int l = 0; l < 2; l++) begin
                if (dut.u_render.fifo_pop[l] && !dut.u_render.fifo_dout[l][144]) n_ops[l] <= n_ops[l] + 1;
                if (dut.u_render.fifo_pop[l] && dut.u_render.fifo_dout[l][144]) n_kill[l] <= n_kill[l] + 1;
                if (dut.u_render.fifo_dvalid[l] && !dut.u_render.fifo_dout[l][144] && !dut.u_render.lane_ready[l])
                    n_lwait[l] <= n_lwait[l] + 1;
            end
            if (dut.u_render.rs_go) n_rs <= n_rs + 1;
            if (dut.u_render.u_walk.walking && dut.u_render.u_walk.run && !dut.u_render.u_walk.phase) begin
                if (dut.u_render.u_walk.rej) n_wrej <= n_wrej + 1;
            end
            if (dut.u_render.u_walk.walking && dut.u_render.u_walk.run && dut.u_render.u_walk.qend) begin
                automatic logic isE = dut.u_render.u_walk.rej && dut.u_render.u_walk.erej;
                automatic logic isZ = dut.u_render.u_walk.rej && !dut.u_render.u_walk.erej;
                automatic int col = int'((dut.u_render.u_walk.cur_qx - dut.u_render.u_walk.first_qx) >> 1);
                automatic int lead = ws_lead, pe = ws_pe, pz = ws_pz, fc = ws_fc;
                automatic logic ne = ws_ne;
                if (isE) begin
                    if (pz != 0) begin wh_z[pz > 16 ? 16 : pz] <= wh_z[pz > 16 ? 16 : pz] + 1; pz = 0; end
                    if (ne) pe = pe + 1; else lead = lead + 1;
                end else begin
                    if (ne && pe != 0) wh_gap[pe > 16 ? 16 : pe] <= wh_gap[pe > 16 ? 16 : pe] + 1;
                    pe = 0;
                    if (!ne) fc = col;
                    ne = 1'b1;
                    if (isZ) pz = pz + 1;
                    else if (pz != 0) begin wh_z[pz > 16 ? 16 : pz] <= wh_z[pz > 16 ? 16 : pz] + 1; pz = 0; end
                end
                if (dut.u_render.u_walk.rowend || dut.u_render.u_walk.fin) begin
                    if (ne) begin
                        wh_lead[lead > 16 ? 16 : lead] <= wh_lead[lead > 16 ? 16 : lead] + 1;
                        wh_trail[pe > 16 ? 16 : pe] <= wh_trail[pe > 16 ? 16 : pe] + 1;
                        if (pz != 0) wh_zt[pz > 16 ? 16 : pz] <= wh_zt[pz > 16 ? 16 : pz] + 1;
                        if (ws_nrun != 0) wh_nrun[ws_nrun > 16 ? 16 : ws_nrun] <= wh_nrun[ws_nrun > 16 ? 16 : ws_nrun] + 1;
                        ws_nrun <= 0;
                        if (ws_pfc >= 0) begin
                            automatic int dd = fc - ws_pfc;
                            dd = dd < -16 ? -16 : dd > 16 ? 16 : dd;
                            wh_d[dd + 16] <= wh_d[dd + 16] + 1;
                        end
                        ws_pfc <= dut.u_render.u_walk.fin ? -1 : fc;
                    end else begin
                        wh_none[lead > 16 ? 16 : lead] <= wh_none[lead > 16 ? 16 : lead] + 1;
                        if (dut.u_render.u_walk.fin) begin
                            automatic int nr = ws_nrun + 1;
                            wh_nrun[nr > 16 ? 16 : nr] <= wh_nrun[nr > 16 ? 16 : nr] + 1;
                            ws_nrun <= 0;
                        end else ws_nrun <= ws_nrun + 1;
                        if (dut.u_render.u_walk.fin) ws_pfc <= -1;
                    end
                    lead = 0; pe = 0; pz = 0; ne = 1'b0; fc = -1;
                end
                ws_lead <= lead; ws_pe <= pe; ws_pz <= pz; ws_ne <= ne; ws_fc <= fc;
            end
            if (dut.u_render.u_walk.walking && dut.u_render.u_walk.run && dut.u_render.u_walk.qend) begin
                automatic logic st = w_st || !dut.u_render.u_walk.rej;
                if (dut.u_render.u_walk.rowend) begin
                    n_rows <= n_rows + 1;
                    if (!st) begin
                        n_erows <= n_erows + 1; n_equads <= n_equads + w_q + 1;
                    end
                    w_q <= 0; w_st <= 1'b0;
                end else begin
                    w_q <= w_q + 1; w_st <= st;
                end
            end
            if (s == dut.u_render.S_SNAP_WR) n_snapc <= n_snapc + 1;
            if (s == dut.u_render.S_CLEAR_FOLD && dut.u_render.cl_fold) n_fold <= n_fold + 1;
            if (s == dut.u_render.S_CLEAR_SET) n_sweep <= n_sweep + 1;
            if (`TXSKV && `TXCIR) n_cpass <= n_cpass + 1;
`ifdef PND_TEX_DP
            // groups of both stages, and those whose halves read a common set (taken as two)
            if (`TXC.in_valid && `TXC.b_room && !`TXC.acc_b && `TXC.in_hv == 2'b11) n_g2 <= n_g2 + 1;
            if (`TXC.in_valid && `TXC.b_room && !`TXC.acc_b && `TXC.two) n_gsplit <= n_gsplit + 1;
`endif
            if (`TXSKV && !`TXCIR) begin
                n_cwait <= n_cwait + 1;
                if (`TXC.v4 && `TXC.miss4 != 8'd0) begin
                    n_cw_steps <= n_cw_steps + 1;
                    if (`TXC.l4 == 2'd0) n_cw_by[0] <= n_cw_by[0] + 1;
                    else if (`TXC.l4 == 2'd1) n_cw_by[1] <= n_cw_by[1] + 1;
                    else if (`TXC.fire) n_cw_by[2] <= n_cw_by[2] + 1;
                    else n_cw_by[3] <= n_cw_by[3] + 1;
                end else if (`TXC.v4 && !`TXC.q_room) n_cw_full <= n_cw_full + 1;
            end
        end else t_tail <= t_tail + 1;
    end
    // ---- +fragdump=FILE (2026-11-17, how much a depth pass per tile would save): during the first
    // frame's rendering one line per event, for tools/core/hidden_pixels.py:
    //   S slot DEPTH STENCIL_FUNC ALPHA_TEST BLEND LOGIC COLOR_MASK   a state slot written (any time)
    //   T buf gen startvalue cycle        a buffer's generation or start value changed (tile start, folded clear)
    //   D lane addr gen zs                a direct write of a lane's banks (load, clear, invalidation)
    //   W lane addr gen zs                a pixel's write of a lane's banks (zs: per sample {stencil, depth})
    //   R slot row stg lst v0 v1 x y cov0 cov1 z0 z1   a quad row the stepper issues (taken: !stall)
    //   Q slot covered hidden outside     a record's quads by what the walker did with them
    int     fragfd = 0;
    string  fragfn;
    initial if ($value$plusargs("fragdump=%s", fragfn)) fragfd = $fopen(fragfn, "w");
    logic [9:0]  fd_gcur [2];
    logic [31:0] fd_gzs [2];
    logic        fd_init = 1'b1;
    logic [2:0]  fd_q [$];
    logic [2:0]  fd_rs = 3'd0;
    int          fd_c = 0, fd_z = 0, fd_e = 0;
    always @(posedge clk) if (fragfd != 0) begin
        if (r_fin) begin
            $fclose(fragfd);
            fragfd = 0;
        end else begin
            automatic logic win = r_seen || dut.r_start;
            if (dut.u_render.st_wr)
                $fwrite(fragfd, "S %0d %h %h %h %h %h %h\n", dut.u_render.nsl, dut.u_render.regs[3], dut.u_render.regs[6],
                        dut.u_render.regs[8], dut.u_render.regs[9], dut.u_render.regs[11], dut.u_render.regs[12][3:0]);
            for (int b = 0; b < 2; b++)
                if (fd_init || dut.u_render.g_cur[b] != fd_gcur[b] || dut.u_render.g_zs[b] != fd_gzs[b]) begin
                    if (win) $fwrite(fragfd, "T %0d %0d %h %0d\n", b, dut.u_render.g_cur[b], dut.u_render.g_zs[b], cyc);
                    fd_gcur[b] = dut.u_render.g_cur[b]; fd_gzs[b] = dut.u_render.g_zs[b];
                end
            fd_init = !win;
            if (win) begin
                for (int l = 0; l < 2; l++)
                    if (dut.u_render.zw_v[l])
                        $fwrite(fragfd, "%s %0d %h %0d %h\n", dut.u_render.zw_px[l] ? "W" : "D", l, dut.u_render.zw_addr[l],
                                dut.u_render.zw_gen[l], dut.u_render.zw_zs[l]);
                if (dut.u_render.px_rowv && !dut.u_render.stall)
                    $fwrite(fragfd, "R %0d %0d %0d %0d %0d %0d %h %h %h %h %h %h\n", dut.u_render.px_slot[0], dut.u_render.px_row,
                            1'b0, 1'b1, dut.u_render.px_valid[0], dut.u_render.px_valid[1],
                            dut.u_render.px_x[0], dut.u_render.px_y[0], dut.u_render.px_cov[0], dut.u_render.px_cov[1],
                            dut.u_render.px_z[0], dut.u_render.px_z[1]);
                // the walker's records: their slots in load order, the quads by kind until each one's last
                if (dut.u_render.rec_load) fd_q.push_back({dut.u_render.cur_buf, dut.u_render.cur_slot});
                if (dut.u_render.u_walk.walking && dut.u_render.u_walk.run && dut.u_render.u_walk.qend) begin
                    if (!dut.u_render.u_walk.rej) fd_c = fd_c + 1;
                    else if (dut.u_render.u_walk.erej) fd_e = fd_e + 1;
                    else fd_z = fd_z + 1;
                    if (dut.u_render.u_walk.fin) begin
                        $fwrite(fragfd, "Q %0d %0d %0d %0d\n", fd_rs, fd_c, fd_z, fd_e);
                        fd_c = 0; fd_z = 0; fd_e = 0;
                    end
                end
                if (dut.u_render.u_walk.take && fd_q.size() != 0) fd_rs = fd_q.pop_front();
            end
        end
    end

    // ---- early depth rejection, measured (+prof; SPEC §9.10.8): every pixel of a quad row the
    // stepper emits, tested against the lanes' depth as it stands (what a test ahead of the
    // texture unit reads: the pixels in flight have not written it yet) and against the depth in
    // order (every pixel emitted before it written, the alpha test and stencil results aside: what
    // a depth copy written at the stepper would read). A quad with no pixel passing could leave
    // with all its emissions. Only in states where the depth test decides alone (test on, stencil
    // off or its dpfail KEEP).
    logic [95:0] ez_shz [2][1024];
    int          ez_sht [2][1024];
    int          ez_ep [2] = '{1, 1};
    logic [9:0]  ez_gc [2];
    logic [31:0] ez_gz [2];
    logic        ez_first = 1'b1, ez_lvs = 1'b0, ez_lvo = 1'b0, ez_el = 1'b1, ez_any = 1'b0;
    longint      ez_em = 0;
    longint      ez_q = 0, ez_qe = 0, ez_qs = 0, ez_qo = 0, ez_e = 0, ez_es = 0, ez_eo = 0;
    longint      ez_p = 0, ez_ps = 0, ez_po = 0;
    // the test as an early-Z stage ahead of the stepper can make it in a clock: a bound for the
    // whole quad (the plane at its corner plus the negative parts of 32 C1 and 32 C2, saturated as a
    // sample is) against each covered pixel's deepest stored sample, only for LESS and LEQUAL, and
    // not in a tile after a record whose depth writes can raise the depth. Counted beside: quads it
    // rejects that the exact test as it stands would not (the bound wrong) or the test in order would
    // not (a pixel in flight raising the depth)
    logic [23:0] ez_bq [$];
    logic        ez_tk = 1'b0, ez_lvb = 1'b0;
    logic [1:0]  ez_inc = 2'b00;
    longint      ez_qb = 0, ez_eb = 0, ez_bad = 0, ez_unsafe = 0, ez_incr = 0;
    // two cheaper forms, testing all four pixels of the quad (coverage not known yet): the quad's
    // bound, and one bound per record (the plane's minimum over the record's box in the tile)
    logic [23:0] ez_rq [$];
    logic [23:0] ez_rb = 24'd0;
    logic [49:0] ez_bq2 [$];               // {record start, row start, quad bound, record bound}
    logic [1:0]  ez_st = 2'b00;
    longint      ez_qcr = 0, ez_qcs = 0;
    logic        ez_lvd = 1'b0, ez_lvc = 1'b0;
    longint      ez_qd = 0, ez_ed = 0, ez_qc = 0, ez_ec = 0;
    longint      ez_rtl = 0;                 // quads the walker left with mask 0 by its depth test
    function automatic logic [23:0] ez_zsat(input logic signed [64:0] v);
        return v[64] ? 24'd0 : (|v[63:32]) ? 24'hFF_FFFF : v[31:8];
    endfunction
    logic [9:0]  ez_a [2];
    logic [127:0] ez_mz [2];
    logic [9:0]  ez_mg [2];
    always_comb for (int l = 0; l < 2; l++)
        ez_a[l] = {dut.u_render.px_slot[l][1], dut.u_render.px_y[l][4:0], dut.u_render.px_x[l][4:1]};
    assign ez_mz[0] = dut.u_render.lane[0].u_lane.zmem[ez_a[0]];
    assign ez_mz[1] = dut.u_render.lane[1].u_lane.zmem[ez_a[1]];
    assign ez_mg[0] = dut.u_render.lane[0].u_lane.gmem[ez_a[0]];
    assign ez_mg[1] = dut.u_render.lane[1].u_lane.gmem[ez_a[1]];
    wire  [1:0]  ez_sl = {1'b0, dut.u_render.px_slot[0][0]};
    wire         ez_den = dut.u_render.lane[0].u_lane.slots[ez_sl].d_en;
    wire  [2:0]  ez_df = dut.u_render.lane[0].u_lane.slots[ez_sl].d_func;
    wire         ez_dw = dut.u_render.lane[0].u_lane.slots[ez_sl].d_wr;
    wire         ez_sen = dut.u_render.lane[0].u_lane.slots[ez_sl].s_en;
    wire  [2:0]  ez_dpf = dut.u_render.lane[0].u_lane.slots[ez_sl].s_dpfail;
    function automatic logic ez_test(input logic [2:0] f, input logic [23:0] z, input logic [23:0] s);
        case (f)
            3'd0: return 1'b0;
            3'd1: return z < s;
            3'd2: return z == s;
            3'd3: return z <= s;
            3'd4: return z > s;
            3'd5: return z != s;
            3'd6: return z >= s;
            default: return 1'b1;
        endcase
    endfunction
    always_ff @(posedge clk) begin
        // the depth in order restarts with the lanes' wherever they are written directly (tile
        // load, clears), a buffer takes a new tile or start value, or the frame marks every entry
        // unwritten
        automatic logic [1:0] bump = 2'b00;
        for (int b = 0; b < 2; b++) begin
            ez_gc[b] <= dut.u_render.g_cur[b]; ez_gz[b] <= dut.u_render.g_zs[b];
            if (ez_gc[b] != dut.u_render.g_cur[b] || ez_gz[b] != dut.u_render.g_zs[b]) bump[b] = 1'b1;
        end
        if (dut.u_render.dir_we[0] || dut.u_render.dir_we[1]) bump[dut.u_render.dir_waddr[9]] = 1'b1;
        if (dut.u_render.inv_run) bump = 2'b11;
        for (int b = 0; b < 2; b++) if (bump[b]) ez_ep[b] <= ez_ep[b] + 1;
        for (int b = 0; b < 2; b++) if (ez_gc[b] != dut.u_render.g_cur[b]) ez_inc[b] <= 1'b0;
        if (dut.u_render.rec_load) begin
            automatic logic [1:0] s = dut.u_render.cur_slot;
            if (dut.u_render.lane[0].u_lane.slots[s].d_en && dut.u_render.lane[0].u_lane.slots[s].d_wr &&
                dut.u_render.lane[0].u_lane.slots[s].d_func >= 3'd4) begin
                ez_inc[dut.u_render.cur_buf] <= 1'b1;
                if (prof_on) ez_incr <= ez_incr + 1;
            end
        end
        if (dut.u_render.rec_load) begin
            automatic logic signed [64:0] nw = 65'(((dut.u_render.r_qx1 - dut.u_render.r_qx0) >> 1) + 12'd1) <<< 5;
            automatic logic signed [64:0] nh = 65'(((dut.u_render.r_qy1 - dut.u_render.r_qy0) >> 1) + 12'd1) <<< 5;
            automatic logic signed [64:0] w = 65'(dut.u_render.r_pc1[0]) * nw;
            automatic logic signed [64:0] h = 65'(dut.u_render.r_pc2[0]) * nh;
            // z_p0 is 8 (C1 + C2) + 128 from the first quad's corner
            ez_rq.push_back(ez_zsat(dut.u_render.z_p0 + (w < 0 ? w : 65'sd0) + (h < 0 ? h : 65'sd0)
                                    - (65'(dut.u_render.r_pc1[0]) <<< 3) - (65'(dut.u_render.r_pc2[0]) <<< 3)));
        end
        if (dut.u_render.u_step.take && dut.u_render.u_step.fresh && ez_rq.size() != 0) ez_rb = ez_rq.pop_front();
        // a covered quad's pixel 0 center (+ 128) is in org the clock after its take
        ez_tk <= dut.u_render.u_step.take && dut.u_render.u_step.q_mask != 16'd0;
        if (dut.u_render.u_step.take)
            ez_st <= {dut.u_render.u_step.fresh, !dut.u_render.u_step.fresh && dut.u_render.u_step.q_row0[0]};
        if (ez_tk) begin
            automatic logic signed [64:0] c1 = 65'(dut.u_render.u_step.cur[0].c1) <<< 5;
            automatic logic signed [64:0] c2 = 65'(dut.u_render.u_step.cur[0].c2) <<< 5;
            automatic logic signed [64:0] v = dut.u_render.u_step.org[0] + (c1 < 0 ? c1 : 65'sd0) + (c2 < 0 ? c2 : 65'sd0)
                                               - (c1 >>> 2) - (c2 >>> 2);   // 8 C from the center back to the corner
            ez_bq.push_back(ez_zsat(v));
            ez_bq2.push_back({ez_st, ez_zsat(v), ez_rb});
        end
        if (prof_on && r_seen && !r_fin && dut.u_render.q_zrej && dut.u_render.u_step.take)
            ez_rtl <= ez_rtl + 1;
        if (prof_on && r_seen && !r_fin && dut.u_render.px_rowv && !dut.u_render.stall) begin
            automatic logic lvs = 1'b0, lvo = 1'b0, lvb = 1'b0, el = 1'b1, any = 1'b0;
            automatic logic [23:0] zb = (ez_bq.size() != 0) ? ez_bq[0] : 24'd0;
            automatic logic [23:0] zr = (ez_bq2.size() != 0) ? ez_bq2[0][23:0] : 24'd0;
            automatic logic lvd = 1'b0, lvc = 1'b0;
            automatic int np = 0, nps = 0, npo = 0;
            // every pixel of the row, covered or not, against the quad's and the record's bound
            if (ez_first) for (int l = 0; l < 2; l++) begin
                automatic logic [1:0] b = {1'b0, dut.u_render.px_slot[l][1]};
                automatic logic [23:0] smax = 24'd0;
                automatic logic okb = ez_den && (ez_df == 3'd1 || ez_df == 3'd3) && (!ez_sen || ez_dpf == 3'd0) && !ez_inc[b[0]];
                for (int k = 0; k < 4; k++) begin
                    automatic logic [23:0] st = (ez_mg[l] == dut.u_render.g_cur[b[0]]) ? ez_mz[l][32*k +: 24]
                                                                                    : dut.u_render.g_zs[b[0]][23:0];
                    if ((dut.u_render.msaa || k == 0) && st > smax) smax = st;
                end
                if (!okb || (ez_df == 3'd1 ? zb < smax : zb <= smax)) lvd = 1'b1;
                if (!okb || (ez_df == 3'd1 ? zr < smax : zr <= smax)) lvc = 1'b1;
            end
            if (ez_first) for (int l = 0; l < 2; l++) if (dut.u_render.px_valid[l]) begin
                automatic logic [1:0] b = {1'b0, dut.u_render.px_slot[l][1]};
                automatic logic [3:0] cov = dut.u_render.px_cov[l];
                automatic logic [95:0] z = dut.u_render.px_z[l];
                automatic logic ok = ez_den && (!ez_sen || ez_dpf == 3'd0);
                automatic logic ps = 1'b0, po = 1'b0, wr = 1'b0;
                automatic logic [95:0] nz;
                automatic logic [23:0] smax = 24'd0;
                automatic logic okb = ez_den && (ez_df == 3'd1 || ez_df == 3'd3) && (!ez_sen || ez_dpf == 3'd0) && !ez_inc[b[0]];
                for (int k = 0; k < 4; k++) begin
                    automatic logic [23:0] st = (ez_mg[l] == dut.u_render.g_cur[b[0]]) ? ez_mz[l][32*k +: 24]
                                                                                    : dut.u_render.g_zs[b[0]][23:0];
                    automatic logic [23:0] so = (ez_sht[l][ez_a[l]] == ez_ep[b[0]]) ? ez_shz[l][ez_a[l]][24*k +: 24] : st;
                    nz[24*k +: 24] = so;
                    if ((dut.u_render.msaa || k == 0) && st > smax) smax = st;
                    if (cov[k]) begin
                        if (ez_test(ez_df, z[24*k +: 24], st)) ps = 1'b1;
                        if (ez_test(ez_df, z[24*k +: 24], so)) begin
                            po = 1'b1;
                            if (ez_den && ez_dw) begin nz[24*k +: 24] = z[24*k +: 24]; wr = 1'b1; end
                        end
                    end
                end
                if (wr) begin ez_shz[l][ez_a[l]] <= nz; ez_sht[l][ez_a[l]] <= ez_ep[b[0]]; end
                any = 1'b1;
                np++;
                if (ok && !ps) nps++;
                if (ok && !po) npo++;
                if (!ok) el = 1'b0;
                if (!ok || ps) lvs = 1'b1;
                if (!ok || po) lvo = 1'b1;
                if (!okb || (ez_df == 3'd1 ? zb < smax : zb <= smax)) lvb = 1'b1;
            end
            ez_p <= ez_p + np; ez_ps <= ez_ps + nps; ez_po <= ez_po + npo;
            ez_first <= 1'b1;
            if (dut.u_render.px_row && 1'b1) begin
                ez_q <= ez_q + 1; ez_e <= ez_e + ez_em + 1;
                if (ez_el && el) ez_qe <= ez_qe + 1;
                if ((ez_any || any) && !(ez_lvs || lvs)) begin ez_qs <= ez_qs + 1; ez_es <= ez_es + ez_em + 1; end
                if ((ez_any || any) && !(ez_lvo || lvo)) begin ez_qo <= ez_qo + 1; ez_eo <= ez_eo + ez_em + 1; end
                if ((ez_any || any) && !(ez_lvb || lvb)) begin
                    ez_qb <= ez_qb + 1; ez_eb <= ez_eb + ez_em + 1;
                    if (ez_lvs || lvs) ez_bad <= ez_bad + 1;
                    if (ez_lvo || lvo) ez_unsafe <= ez_unsafe + 1;
                end
                if ((ez_any || any) && !(ez_lvd || lvd)) begin ez_qd <= ez_qd + 1; ez_ed <= ez_ed + ez_em + 1; end
                if ((ez_any || any) && !(ez_lvc || lvc)) begin
                    ez_qc <= ez_qc + 1; ez_ec <= ez_ec + ez_em + 1;
                    if (ez_bq2.size() != 0 && ez_bq2[0][49]) ez_qcr <= ez_qcr + 1;
                    if (ez_bq2.size() != 0 && ez_bq2[0][48]) ez_qcs <= ez_qcs + 1;
                end
                ez_em <= 0; ez_lvs <= 1'b0; ez_lvo <= 1'b0; ez_lvb <= 1'b0; ez_el <= 1'b1; ez_any <= 1'b0;
                ez_lvd <= 1'b0; ez_lvc <= 1'b0;
            end else begin
                ez_em <= ez_em + 1;
                ez_lvs <= ez_lvs || lvs; ez_lvo <= ez_lvo || lvo; ez_lvb <= ez_lvb || lvb; ez_el <= ez_el && el;
                ez_lvd <= ez_lvd || lvd; ez_lvc <= ez_lvc || lvc;
                ez_any <= ez_any || any;
            end
        end
        // every covered quad's last emission retires its bound (inside the measured frame or not)
        if (dut.u_render.px_rowv && !dut.u_render.stall && dut.u_render.px_row && 1'b1 && ez_bq.size() != 0)
            void'(ez_bq.pop_front());
        if (dut.u_render.px_rowv && !dut.u_render.stall && dut.u_render.px_row && 1'b1 && ez_bq2.size() != 0)
            void'(ez_bq2.pop_front());
    end
    task automatic prof_report();
        $display("PROF ez_quads %0d %0d", ez_q, ez_qe);
        $display("PROF ez_emissions %0d", ez_e);
        $display("PROF ez_pixels %0d", ez_p);
        $display("PROF ez_stale %0d %0d %0d", ez_qs, ez_es, ez_ps);
        $display("PROF ez_inorder %0d %0d %0d", ez_qo, ez_eo, ez_po);
        $display("PROF ez_bound %0d %0d %0d %0d %0d", ez_qb, ez_eb, ez_bad, ez_unsafe, ez_incr);
        $display("PROF ez_bound4 %0d %0d", ez_qd, ez_ed);
        $display("PROF ez_recbound %0d %0d %0d %0d", ez_qc, ez_ec, ez_qcr, ez_qcs);
        $display("PROF ez_rtl %0d", ez_rtl);
        $display("PROF front_fp %0d", f_fp);
        $display("PROF front_slots %0d", f_slots);
        $display("PROF front_int %0d", f_int);
        $display("PROF front_int_novw %0d", f_vw);
        $display("PROF front_bin %0d", f_bin);
        $display("PROF front_other %0d", f_other);
        $display("PROF stall_tex %0d", r_tex);
        $display("PROF stall_cred %0d", r_cred);
        $display("PROF stall_cred_lane %0d", r_cred_lane);
        $display("PROF stall_cred_tex %0d", r_cred_tex);
        $display("PROF row2 %0d", r_row2);
        $display("PROF row1 %0d", r_row1);
        $display("PROF row0 %0d", r_row0);
        $display("PROF em2 %0d", r_em2);
        $display("PROF walk %0d", r_walk);
        $display("PROF idle_fetch %0d", i_fetch);
        $display("PROF idle_fetch_by cmd %0d cmdclk %0d word %0d pad %0d ddr %0d end %0d", if_cmd, if_cmdc, if_word, if_pad, if_ddr, if_end);
        $display("PROF rec_stream clocks %0d padding %0d records %0d", a_rec, a_pad, a_recs);
        $display("PROF idle_prep %0d", i_prep);
        $display("PROF idle_slot %0d", i_slot);
        $display("PROF idle_snap %0d", i_snap);
        $display("PROF idle_load %0d", i_load);
        $display("PROF idle_buf %0d", i_buf);
        $display("PROF idle_clear %0d", i_clear);
        $display("PROF idle_tend %0d", i_tend);
        $display("PROF idle_start %0d", i_start);
        $display("PROF idle_end %0d", i_end);
        $display("PROF idle_other %0d", i_other);
        $display("PROF tail %0d", t_tail);
        $display("PROF quads_empty %0d", n_eq);
        $display("PROF empty_by_place lead %0d gap %0d trail %0d none %0d", eq_lead, eq_gap, eq_trail, eq_none);
        $display("PROF edge_runs_saved w2 %0d w4 %0d w8 %0d", er_save2 + er_run - (er_run + 1) / 2, er_save4 + er_run - (er_run + 3) / 4, er_save8 + er_run - (er_run + 7) / 8);
        $display("PROF empty_by_place_zrej lead %0d gap %0d trail %0d none %0d", eqz_lead, eqz_gap, eqz_trail, eqz_none);
        $display("PROF quads_covered %0d", n_cq);
        $display("PROF quads_rejected %0d", n_wrej);
        $display("PROF walk_rows %0d", n_rows);
        $display("PROF walk_split empty %0d walking %0d setup %0d idle %0d other %0d", wk_empty, wk_walking, wk_setup, wk_idle, wk_other);
        $write("PROF wh_lead");  for (int i = 0; i < 17; i++) $write(" %0d", wh_lead[i]);  $write("\n");
        $write("PROF wh_trail"); for (int i = 0; i < 17; i++) $write(" %0d", wh_trail[i]); $write("\n");
        $write("PROF wh_gap");   for (int i = 0; i < 17; i++) $write(" %0d", wh_gap[i]);   $write("\n");
        $write("PROF wh_none");  for (int i = 0; i < 17; i++) $write(" %0d", wh_none[i]);  $write("\n");
        $write("PROF wh_nrun");  for (int i = 0; i < 17; i++) $write(" %0d", wh_nrun[i]);  $write("\n");
        $write("PROF wh_z");     for (int i = 0; i < 17; i++) $write(" %0d", wh_z[i]);     $write("\n");
        $write("PROF wh_zt");    for (int i = 0; i < 17; i++) $write(" %0d", wh_zt[i]);    $write("\n");
        $write("PROF wh_d");     for (int i = 0; i < 33; i++) $write(" %0d", wh_d[i]);     $write("\n");
        $display("PROF empty_rows %0d", n_erows);
        $display("PROF empty_row_quads %0d", n_equads);
        $display("PROF lane_ops %0d %0d", n_ops[0], n_ops[1]);
        $display("PROF lane_kills %0d %0d", n_kill[0], n_kill[1]);
        $display("PROF lane_waits %0d %0d", n_lwait[0], n_lwait[1]);
        $display("PROF resolve_reads %0d", n_rs);
        $display("PROF ddr_read_cmds %0d %0d %0d %0d %0d %0d %0d %0d", dr_cmds[0], dr_cmds[1], dr_cmds[2], dr_cmds[3],
                 dr_cmds[4], dr_cmds[5], dr_cmds[6], dr_cmds[7]);
        $display("PROF ddr_read_beats %0d %0d %0d %0d %0d %0d %0d %0d", dr_beats[0], dr_beats[1], dr_beats[2], dr_beats[3],
                 dr_beats[4], dr_beats[5], dr_beats[6], dr_beats[7]);
        $display("PROF ddr_write_beats %0d %0d %0d %0d %0d %0d %0d %0d", dw_beats[0], dw_beats[1], dw_beats[2], dw_beats[3],
                 dw_beats[4], dw_beats[5], dw_beats[6], dw_beats[7]);
        $display("PROF snapshots %0d", n_snapc);
        $display("PROF clears_folded %0d", n_fold);
        $display("PROF clears_swept %0d", n_sweep);
        $display("PROF cache_passes %0d", n_cpass);
`ifdef PND_TEX_DP
        $display("PROF groups_two_stages %0d split %0d", n_g2, n_gsplit);
`endif
        $display("PROF cache_waits %0d", n_cwait);
        $display("PROF cache_waits_steps %0d", n_cw_steps);
        $display("PROF cache_waits_full %0d", n_cw_full);
        $display("PROF cache_waits_by %0d %0d %0d %0d (find, pick, allocate, no fill slot)", n_cw_by[0], n_cw_by[1], n_cw_by[2], n_cw_by[3]);
        $display("PROF tex_idle_front %0d", t_idle[TI_FRONT]);
        $display("PROF tex_idle_fetch %0d", t_idle[TI_FETCH]);
        $display("PROF tex_idle_slot %0d", t_idle[TI_SLOT]);
        $display("PROF tex_idle_snap %0d", t_idle[TI_SNAP]);
        $display("PROF tex_idle_clear %0d", t_idle[TI_CLEAR]);
        $display("PROF tex_idle_idle %0d", t_idle[TI_IDLE]);
        $display("PROF tex_idle_stall %0d", t_idle[TI_STALL]);
        $display("PROF tex_idle_rows %0d", t_idle[TI_ROWS]);
        $display("PROF tex_idle_walk %0d", t_idle[TI_WALK]);
        $display("PROF cache_misses %0d", dut.u_render.tex_misses);
        $display("PROF triangles %0d", tris);
        $display("PROF discarded %0d", discards);
        $display("PROF records %0d", dut.b_records);
        $display("PROF tile_refs %0d", dut.b_refs);
        $display("PROF tiles %0d", dut.st_tiles);
        $display("PROF pixels %0d", dut.st_pix);
        for (int i = 0; i < 8; i++) $display("PROF beats_%0d %0d %0d", i, b_rd[i], b_wr[i]);
    endtask

    localparam logic [31:0] CTRL = 32'h3100_0000;
    int wrap;
    task automatic put32(input logic [31:0] ba, input logic [31:0] v);
        logic [63:0] w;
        w = rd64(29'(ba >> 3));
        if (ba[2]) w[63:32] = v; else w[31:0] = v;
        mem[29'(ba >> 3)] = w;
    endtask
    function automatic logic [31:0] get32(input logic [31:0] ba);
        logic [63:0] w;
        w = rd64(29'(ba >> 3));
        return ba[2] ? w[63:32] : w[31:0];
    endfunction
    initial begin
        int fd, rc, n, errors, ntail, nsc, total, nfr, stuck;
        logic [28:0] a; logic [63:0] v;
        logic [31:0] fa, fv;
        longint t0;
        string sfx;
        if (!$value$plusargs("busy=%d", busy_pct)) busy_pct = 25;
        nfr = 1;
        if (!$value$plusargs("scenes=%d", nsc)) nsc = 0;
        total = 0;
        for (int sc = 0; sc < (nsc == 0 ? 1 : nsc); sc++) begin
            sfx = (nsc == 0) ? "" : $sformatf("%0d", sc);
            fd = $fopen({"mem", sfx, ".txt"}, "r");
            while (!$feof(fd)) begin rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break; mem[a] = v; end
            $fclose(fd);
            fd = $fopen({"info", sfx, ".txt"}, "r");
            rc = $fscanf(fd, "%d %h %h", ntail, fa, fv);
            $fclose(fd);
            if (sc == 0) begin
                repeat (4) @(posedge clk); #1 rst <= 0;
                // the identity's tag, whatever the level (a level written here waited forever for the next one)
                while (rd64(29'((CTRL + 32'h10) >> 3)) != {32'(dut.VERSION), 32'h5244_4E50}) @(posedge clk);
                // the interface level follows the identity and the version, and in the GL core it is the core's own level
                repeat (64) @(posedge clk);
                if (rd64(29'((CTRL + 32'hC0) >> 3)) != {32'h5244_4E50, 16'(dut.VERSION), 16'(dut.VERSION)}) begin
                    $display("the interface level is %h", rd64(29'((CTRL + 32'hC0) >> 3)));
                    $fatal(1, "the word at 0xC0");
                end
                repeat (400) @(posedge clk);          // the first poll records the idle control block
                if ($test$plusargs("abandon")) begin
                    // +abandon: first a session that ends in the middle of the frame (a program killed
                    // while it draws), up to the last DRAW before FRAME_END; the scene's session after
                    // it must start from empty tile lists. With +fill the fill word held below the frame's end,
                    // never final (+abandon_at=BYTES, the middle by default)
                    logic [31:0] rb, w;
                    int i, cut, len;
                    rb = rd64(29'((CTRL + 32'h20) >> 3)) & 64'hFFFF_FFFF;
                    i = 0; cut = 0;
                    while (i < ntail) begin
                        w = get32(rb + 32'(4 * i));
                        if (w[31:24] == 8'h04) break;
                        case (w[31:24])
                            8'h01: len = 2; 8'h02: len = 4; 8'h05: len = 3; 8'h06: len = 9; 8'h07: len = 4; 8'h09: len = 2;
                            default: len = 1;
                        endcase
                        i += len;
                        if (w[31:24] == 8'h02 || w[31:24] == 8'h09) cut = i;
                    end
                    mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'h7FF, 20'(cut)};
                    while (rd64(29'((CTRL + 32'h38) >> 3)) != {32'h7FF, 12'd0, 20'(cut)}) @(posedge clk);
                    repeat (20000) @(posedge clk);
                    $display("abandoned a session after %0d of %0d ring words, %0d records binned", cut, ntail,
                             dut.b_records);
                end
            end
            // the fence word starts as 0, like the model's memory
            mem[29'(fa >> 3)] = 64'd0;
            if ($value$plusargs("frames=%d", nfr) && nfr > 1) begin
                // the ring nfr times; every copy but the last fences with 0xF00000nn; +rotate(=N): copy c
                // draws into the framebuffer 8 MB * ((nfr - 1 - c) mod N, default 3) above the ring's
                logic [31:0] rb, rsz;
                logic [31:0] rw [$];
                rb = rd64(29'((CTRL + 32'h20) >> 3)) & 64'hFFFF_FFFF;
                for (int i = 0; i < ntail; i++) rw.push_back(get32(rb + 32'(4 * i)));
                for (int c = 0; c < nfr; c++)
                    for (int i = 0; i < ntail; ) begin
                        int len;
                        case (rw[i][31:24])
                            8'h01: len = 2; 8'h02: len = 4; 8'h05: len = 3; 8'h06: len = 9; 8'h07: len = 4; default: len = 1;
                        endcase
                        for (int j = 0; j < len; j++)
                            put32(rb + 32'(4 * (c * ntail + i + j)),
                                  (rw[i][31:24] == 8'h05 && j == 2 && c < nfr - 1) ? 32'hF000_0000 + 32'(c + 1) :
                                  (rw[i][31:24] == 8'h07 && j == 1 && $test$plusargs("rotate")) ?
                                      rw[i + j] + 32'h80_0000 * 32'((nfr - 1 - c) % nrot) : rw[i + j]);
                        i += len;
                    end
                rsz = 16;
                while (rsz < 32'(nfr * ntail + 1)) rsz *= 2;
                mem[29'((CTRL + 32'h20) >> 3)] = {rsz, rb};
                ntail = nfr * ntail;
            end
            t0 = cyc;
            f_t0 = cyc; f_frames0 = int'(dut.u_cp.frames); f_last = 0; f_times.delete();
            prof_on = 1'b1;
        if ($value$plusargs("wrap=%d", wrap)) begin
            // host streaming through a small ring: packets never cross the end (NOPs pad it),
            // space is freed by the core's CMD_HEAD write-back, the tail is published in chunks
            logic [31:0] rw [$];
            int wp, pub, head, k;
            fd = $fopen({"ring", sfx, ".txt"}, "r");
            while (!$feof(fd)) begin rc = $fscanf(fd, "%h", v); if (rc != 1) break; rw.push_back(v[31:0]); end
            $fclose(fd);
            mem[29'((CTRL + 32'h20) >> 3)] = {32'(wrap), 32'h3180_0000};
            wp = 0; pub = 0; k = 0;
            while (k < rw.size()) begin
                int len;
                case (rw[k][31:24])
                    8'h01: len = 2; 8'h02: len = 4; 8'h05: len = 3; 8'h06: len = 9; 8'h07: len = 4; default: len = 1;
                endcase
                if (wp + len > wrap) begin
                    // pad to the end with NOPs, then wrap
                    while (wp < wrap) begin
                        do begin
                            head = int'(rd64(29'((CTRL + 32'h38) >> 3)) & 64'hFFFFF);
                            if ((head - wp - 1 + wrap) % wrap < 1) begin
                                mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'(sc + 1), 20'(wp)};
                                @(posedge clk);
                            end
                        end while ((head - wp - 1 + wrap) % wrap < 1);
                        put32(32'h3180_0000 + 4 * wp, 32'd0);
                        wp++;
                    end
                    wp = 0;
                end
                // wait for room (one slot stays empty), publishing what is written meanwhile
                forever begin
                    head = int'(rd64(29'((CTRL + 32'h38) >> 3)) & 64'hFFFFF);
                    if (pub == 0 && wp == 0 && k == 0) head = 0;
                    if ((head - wp - 1 + wrap) % wrap >= len) break;
                    mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'(sc + 1), 20'(wp)};
                    pub = wp;
                    repeat (20) @(posedge clk);
                end
                for (int j = 0; j < len; j++) put32(32'h3180_0000 + 4 * ((wp + j) % wrap), rw[k + j]);
                wp = (wp + len) % wrap;
                k += len;
                if (k % 7 == 0 || k == rw.size()) begin
                    mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'(sc + 1), 20'(wp)};
                    pub = wp;
                end
            end
            ntail = wp;
        end else if (pace && nfr > 1) begin
            mem[29'((CTRL + 32'h30) >> 3)] = {inord, 12'(sc + 1), 20'(ntail / nfr)};
            sh_on <= 1'b1;
            fork begin
                logic [15:0] r0;
                int jit, dly;
                if (!$value$plusargs("pace=%d", jit)) jit = 0;
                if (!$value$plusargs("pace_at=%d", dly)) dly = 0;
                r0 = 16'(rd64(29'((CTRL + 32'h2008) >> 3)));
                for (int c = 2; c <= nfr; c++) begin
                    while (16'(rd64(29'((CTRL + 32'h2008) >> 3))) == r0) @(posedge clk);
                    r0 = 16'(rd64(29'((CTRL + 32'h2008) >> 3)));
                    repeat (dly + (jit > 0 ? int'($urandom_range(jit)) : 0)) @(posedge clk);
                    if ($test$plusargs("dbgshow")) $display("%0d: refresh %0d, tail to copy %0d", cyc, r0, c);
                    mem[29'((CTRL + 32'h30) >> 3)] = {inord, 12'(sc + 1), 20'(c * (ntail / nfr))};
                end
            end join_none
        end else
            mem[29'((CTRL + 32'h30) >> 3)] = {inord, 12'(sc + 1), 20'(ntail)};
            if ($test$plusargs("restart")) begin
                int ran;
                while (!dut.r_start) @(posedge clk);
                mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'h800 | 12'(sc + 1), 20'd0};
                ran = 0;
                while (rd64(29'((CTRL + 32'h38) >> 3)) != {32'h800 | 32'(sc + 1), 32'd0}) begin
                    @(posedge clk);
                    if (dut.u_cp.session && int'(dut.u_cp.head) > ntail) ran++;
                end
                if (ran) begin
                    $display("ERROR: the old ring ran past its tail (%0d) for %0d clocks before the new session",
                             ntail, ran);
                    rs_err++;
                end
                $display("new session acknowledged %0d cycles after the epoch, %0d frames rendered", cyc - t0,
                         int'(dut.u_cp.frames) - f_frames0);
                mem[29'(fa >> 3)] = 64'd0;
                f_frames0 = int'(dut.u_cp.frames); f_last = 0;     // the new session's fences count anew
                begin
                    // the framebuffer as it was before the first session (scenes that blend onto it)
                    logic [63:0] init [logic [28:0]];
                    fd = $fopen({"mem", sfx, ".txt"}, "r");
                    while (!$feof(fd)) begin rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break; init[a] = v; end
                    $fclose(fd);
                    fd = $fopen({"expect", sfx, ".txt"}, "r");
                    while (!$feof(fd)) begin
                        rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break;
                        mem[a] = init.exists(a) ? init[a] : 64'd0;
                    end
                    $fclose(fd);
                end
                mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'h800 | 12'(sc + 1), 20'(ntail)};
            end
            if (!$value$plusargs("stuck=%d", stuck)) stuck = 50_000_000;
            while (rd64(29'(fa >> 3)) != (fa[2] ? {fv, 32'd0} : {32'd0, fv}) &&
                   rd64(29'(fa >> 3)) != {fv, fv}) begin
                @(posedge clk);
                if (cyc - t0 > stuck) begin
                    $display("ERROR: no fence");
                    $display("STUCK cp %s, render %s (rx_busy %0d rx_left %0d), binner %s, setup int %s fp busy %0d, fetch idle %0d",
                             dut.u_cp.st.name(), dut.u_render.state.name(), dut.u_render.rx_busy, dut.u_render.rx_left,
                             dut.u_bin.st.name(), dut.u_setup.u_int.st.name(), dut.u_setup.u_fp.busy, dut.f_idle);
                    $display("STUCK arbiter g %0d qn %0d in_burst %0d, m_rd %b m_we %b m_busy %b, tags %0d, port rd %0d we %0d",
                             dut.u_arb.g, dut.u_arb.qn, dut.u_arb.in_burst, dut.m_rd, dut.m_we, dut.m_busy,
                             dut.u_arb.u_tags.count, ddr_rd, ddr_we);
                    $display("STUCK texture cache idle %0d, render tex_idle %0d tex_qfull %0d", `TXC.idle,
                             dut.u_render.tex_idle, dut.u_render.tex_qfull);
                    $display("STUCK cache L4 %s lookups %0d%0d%0d%0d b_used %0d queue %0d head in %0d, ft head %0d issue %0d tail %0d rx_k %0d wr_act %0d, released %0d",
                             `TXC.l4.name(), `TXC.v1, `TXC.v2,
                             `TXC.v3, `TXC.v4, `TXC.b_used,
                             `TXC.q_count, `TXC.h_in,
                             `TXC.ft_head, `TXC.ft_issue, `TXC.ft_tail,
                             `TXC.rx_k, `TXC.wr_act, `TXC.rel);
                    $display("STUCK fetch vi %0d of %0d, inflight %0d tags %0d/%0d beats %0d/%0d ib_pending %0d need_idx %0d settled %0d room %0d, vw %0d/%0d, d %0d/%0d",
                             dut.g_vf.u_fetch.vi, dut.g_vf.u_fetch.nvert, dut.g_vf.u_fetch.inflight, dut.g_vf.u_fetch.tg_count, dut.g_vf.u_fetch.tg_v,
                             dut.g_vf.u_fetch.bf_count, dut.g_vf.u_fetch.bf_v, dut.g_vf.u_fetch.ib_pending, dut.g_vf.u_fetch.need_idx,
                             dut.g_vf.u_fetch.settled, dut.g_vf.u_fetch.room, dut.vw_valid, dut.vw_ready, dut.d_valid, dut.d_ready);
                    break;
                end
            end
            prof_on = 1'b0;
            if ($test$plusargs("prof")) begin
                $display("PROF total %0d", cyc - t0);
                prof_report();
            end
            repeat (200) @(posedge clk);
            if (vbl_n > 0 || vsync_analog) begin
                // the display word: two more blanks (HDMI) or fields (scanout, 1.7 M clocks each), each
                // written with its count and the screen
                logic [63:0] d0, dwd;
                longint w0;
                d0 = rd64(29'((CTRL + 32'h2008) >> 3));
                w0 = cyc;
                do begin
                    @(posedge clk);
                    dwd = rd64(29'((CTRL + 32'h2008) >> 3));
                end while ((16'(dwd[15:0] - d0[15:0]) < 16'd2 || dwd[16] != !vsync_analog) &&
                           cyc - w0 < (vsync_analog ? 64'd4_000_000 : 64'(3 * (wait_m > vbl_n ? wait_m : vbl_n))));
                if (16'(dwd[15:0] - d0[15:0]) < 16'd2 || dwd[16] != !vsync_analog || dwd[18:17] != dut.disp_wait || dwd[31:19] != 0) begin
                    $display("ERROR: display word %016x after %016x", dwd, d0);
                    dw_err++;
                end else
                    $display("display word: %s, %0d %s", dwd[16] ? "HDMI" : "the scanout", dwd[15:0],
                             dwd[16] ? "blanks" : "fields");
            end
            errors = 0; n = 0;
            fd = $fopen({"expect", sfx, ".txt"}, "r");
            while (!$feof(fd)) begin
                rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break;
                if (rd64(a) !== v) begin
                    if ((errors < 5 || $test$plusargs("allerr")) && nsc == 0)
                        $display("ERROR: word %h: got %016x expected %016x", a, rd64(a), v);
                    errors++;
                end
                n++;
            end
            $fclose(fd);
            fd = $fopen({"dump", sfx, ".txt"}, "w");
            // +dumpheap: only the control block and the bin heap (a game frame's textures are millions of words)
            begin
                logic [63:0] hc;
                logic [28:0] h0, h1;
                hc = rd64(29'((CTRL + 32'h28) >> 3));
                h0 = 29'(hc[31:0] >> 3); h1 = h0 + 29'(hc[63:32] >> 3);
                foreach (mem[k])
                    if (!$test$plusargs("dumpheap") || (k >= h0 && k < h1) || (k >> 13) == 29'(CTRL >> 16))
                        $fdisplay(fd, "%07h %016h", k, mem[k]);
            end
            $fclose(fd);
            v = rd64(29'((CTRL + 32'h38) >> 3));
            $display("scene %0d: triangles %0d, discarded %0d, binned records %0d, tile references %0d, overflow %0d",
                     sc, tris, discards, dut.b_records, dut.b_refs, dut.b_overflow);
            $display("%0d clocks binning while a frame renders", overlap);
            $display("ring head %0d (tail %0d) epoch %0d, %0d cycles from the epoch to the fence; frame %0d cycles",
                     v[31:0], ntail, v[63:32], cyc - t0, dut.st_cyc);
            if (nfr > 1 && f_times.size() >= 2)
                $display("frame period %0d cycles (between the last two fences)",
                         f_times[f_times.size() - 1] - f_times[f_times.size() - 2]);
            $display("%0d framebuffer words compared, %0d differ", n, errors);
            if (vbl_n > 0 || fb_err > 0)
                $display("frames that waited for their framebuffer to leave the screen: %0d; tile writes into a framebuffer on screen: %0d",
                         dut.st_held, fb_err);
            if (wait_m > 0) begin
                $display("waiting for frames (at most %0d clocks, the mode's frame %0d): %0d takes, %0d of a new frame, %0d again; from one to the next %0d to %0d clocks; %0d errors",
                         wait_m, vbl_n, wt_takes, wt_new, wt_rep, wt_min, wt_max, wt_err);
                if (wt_err > 0) total++;
            end
            if (sh_on) begin
                $display("paced%s: %0d frames finished; the screen took %0d new, %0d again, skipped %0d",
                         inord[0] ? ", in order" : "", sh_done, sh_new, sh_rep, sh_skip);
                if (inord[0] && sh_skip > 0) begin
                    $display("ERROR: frames skipped in order");
                    total++;
                end
            end
            if (db_n > 0 || db_err > 0)
                $display("display word framebuffers: %0d checked, %0d wrong", db_n, db_err);
            total += errors + f_err + fb_err + rs_err + dw_err + sn_err + db_err;
        end
        if ($test$plusargs("input")) begin
            while (!in_done || !st_done) @(posedge clk);
            repeat (2000) @(posedge clk);
            total += input_check();
        end
        // a ring session is a program on the core: no info box (fpga/Pinedra_MiSTer.sv)
        if (dut.u_cp.session && !alive) begin $display("ERROR: a session, but no program seen (alive)"); total++; end
        if (total == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end

    // +input: keyboard, mouse and joystick events as hps_io gives them, while the scene runs; the
    // ring in the control block must hold the last 256 of them, in order (input_bridge.sv). A key
    // and a mouse packet sometimes arrive in the same clock.
    logic [35:0] in_exp [$];
    logic        in_done = 1'b0;
    initial begin
        if ($test$plusargs("input")) begin
            wait (!rst);
            repeat (2000) @(posedge clk);
            for (int i = 0; i < 300; i++) begin
                int kind;
                logic [9:0]  k;
                logic [23:0] m;
                logic [7:0]  w;
                kind = $urandom % 7;                 // 5, 6: pads 1 to 5's events (core 1.6.0), 6 with a key
                k = 10'($urandom); m = 24'($urandom); w = 8'($urandom);
                repeat (4 + (($urandom % 2) ? $urandom % 48 : $urandom % 3000)) @(posedge clk);
                #1;
                if (kind == 0 || kind == 4 || kind == 6) begin
                    ps2_key <= {~ps2_key[10], k};
                    in_exp.push_back({4'd1, 22'd0, k});
                end
                if (kind == 1 || kind == 4) begin
                    ps2_mouse <= {~ps2_mouse[24], m}; ps2_mouse_ext <= {8'($urandom), w};
                    in_exp.push_back({4'd2, w, m});
                end
                if (kind == 2) begin
                    logic [31:0] j;
                    j = $urandom;
                    if (j == joy) j = ~j;
                    joy <= j;
                    in_exp.push_back({4'd3, j});
                end
                if (kind == 3) begin
                    logic [31:0] st;
                    st = $urandom;
                    if (st == {joy_r, joy_l}) st = ~st;
                    {joy_r, joy_l} <= st;
                    in_exp.push_back({4'd4, st});
                end
                if (kind == 5 || kind == 6) begin
                    // a pad 1 to 5's buttons (type 3 + 2 p) or one of its sticks (4 + 2 p: x, y, the side)
                    logic [3:0]  t;
                    logic [31:0] d;
                    int          pn;
                    pn = 1 + $urandom % 5;
                    t = 4'(3 + 2 * pn + $urandom % 2);
                    d = t[0] ? $urandom : {15'd0, 1'($urandom), 16'($urandom)};
                    pad_ev <= {~pad_ev[36], t, d};
                    in_exp.push_back({t, d});
                end
            end
            in_done = 1'b1;
        end
    end
    // +input: the OSD's status, 40 changes far apart or close together
    logic st_done = 1'b0;
    initial begin
        if ($test$plusargs("input")) begin
            wait (!rst);
            for (int i = 0; i < 40; i++) begin
                repeat (1 + (($urandom % 2) ? $urandom % 4 : $urandom % 40000)) @(posedge clk);
                #1 status <= {$urandom, $urandom};
            end
            st_done = 1'b1;
        end
    end
    function automatic int input_check();
        int bad, n;
        logic [63:0] e;
        n = int'(rd64(29'((CTRL + 32'h2000) >> 3)) & 64'hFFFF_FFFF);
        bad = 0;
        if (n != in_exp.size()) begin
            $display("ERROR: input: %0d events counted, %0d sent", n, in_exp.size()); bad++;
        end
        for (int i = (n > 256 ? n - 256 : 0); i < n && i < in_exp.size(); i++) begin
            e = rd64(29'((CTRL + 32'h2800) >> 3) + 29'(i % 256));
            if (e !== {16'(i), in_exp[i][35:32], 12'd0, in_exp[i][31:0]}) begin
                if (bad < 5) $display("ERROR: input event %0d: %016x, expected type %0d payload %08x",
                                      i, e, in_exp[i][35:32], in_exp[i][31:0]);
                bad++;
            end
        end
        e = rd64(29'((CTRL + 32'h2010) >> 3));
        if (e !== status) begin
            $display("ERROR: status word %016x, the OSD's status %016x", e, status); bad++;
        end
        $display("input: %0d events, status %016x, %0d errors", n, e, bad);
        return bad;
    endfunction
    // the time limit (+timeout=NS, default 2 s); at it, where the units stand
    initial begin
        longint tmo;
        if (!$value$plusargs("timeout=%d", tmo)) tmo = 2_000_000_000;
        #(tmo);
        $display("ERROR: timeout at %0d ns: cmd_proc %s, binner %s (heap lines free %0h, overflow %0d), renderer %s, record reader %s",
                 tmo, dut.u_cp.st.name(), dut.u_bin.st.name(), dut.u_bin.room, dut.b_overflow,
                 dut.u_render.state.name(), dut.u_render.u_rf.st.name());
        $finish;
    end
endmodule
