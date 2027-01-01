// The profile's whole core: commands in the ring, memory with random waits behind the DDR port and the texture cache's, the scanout reading
// beside the rendering. After the last fence the memory must be the model's, in every word.
// +limit=N: the clocks after which it gives up, with the units' states.
// +frame: frames of a program, from frame.py, only for the clocks that each takes: ring.hex and frame.bin
module tb_es2_top;
    logic clk = 0, clk_2x = 1, rst = 1; always #5 clk = ~clk; always #2.5 clk_2x = ~clk_2x;
    localparam logic [31:0] CTRL = 32'h3100_0000, RING = 32'h3180_0000, HEAP = 32'h3800_0000;
    localparam int MW = 20;                     // the scene's memory: 2^20 words of 8 bytes; the rest is sparse
    logic [63:0] low [1 << MW], want [1 << MW], high [1 << 25]; logic [87:0] img [1 << MW]; logic [31:0] ring [1 << 18];

    logic ddr_rd, ddr_we, ddr_busy = 1, ddr_dout_ready = 0; logic [28:0] ddr_addr; logic [7:0] ddr_burstcnt, ddr_be; logic [63:0] ddr_din, ddr_dout;
    logic tx_rd, tx_busy = 1, tx_dout_ready = 0; logic [28:0] tx_addr; logic [7:0] tx_burstcnt; logic [63:0] tx_dout;
    core_top #(.CTRL(CTRL), .VERSION(32'd4), .POLL(64), .ES2(1'b1), .TEXPORT(1'b1), .UCODE("setup_prog.hex")) dut (.clk, .clk_2x, .rst,
        .ddr_rd, .ddr_we, .ddr_addr, .ddr_burstcnt, .ddr_din, .ddr_be, .ddr_busy, .ddr_dout, .ddr_dout_ready,
        .tx_rd, .tx_addr, .tx_burstcnt, .tx_busy, .tx_dout, .tx_dout_ready,
        .fb_base(), .fb_w(), .fb_h(), .fb_stride(), .rendering(), .hdmi_vbl(1'b0), .hdmi_wait(), .hdmi_waits(1'b0), .vid_31k(1'b1), .vid_50hz(1'b0),
        .vid_lines(2'd0), .vsync_analog(1'b0), .vid_r(), .vid_g(), .vid_b(), .vid_hs(), .vid_vs(), .vid_de(), .vid_f1(), .vid_15k(), .vid_pe(),
        .vid_retimed(), .ps2_key('0), .ps2_mouse('0), .ps2_mouse_ext('0), .joy('0), .joy_l('0), .joy_r('0), .pad_ev('0), .status('0),
        .osd_hide(), .pic_fill(), .opt_set(), .opt_new(), .alive(), .shown());

    // the core forces every address into the top half of the memory; the model's start at 0
    function automatic logic [63:0] rd(input logic [28:0] a);
        return a[25:MW] == 0 ? low[a[MW-1:0]] : a[25] ? high[a[24:0]] : 64'd0;
    endfunction
    // +cmd=N: the memory begins a burst of reads every N clocks at most. The DE10-Nano's times fit 8 to 10 (doc/ES2_VERTEX.md §11)
    int CMD = 0; longint tc = 0; initial void'($value$plusargs("cmd=%d", CMD));
    int BUSY = 25, LAT = 14, TLAT = 14, seed = 1, bad = 0; longint t = 0, tf = 0; bit frame = 0; initial frame = $test$plusargs("frame");
    logic [28:0] ra [$]; longint rt [$]; int wl = 0; logic [28:0] wa;
    always @(posedge clk) begin
        t <= t + 1; ddr_busy <= $urandom_range(99) < BUSY; ddr_dout_ready <= 0;
        if (!rst && !ddr_busy && ddr_we) begin
            logic [28:0] a; logic [63:0] w;
            a = wl == 0 ? ddr_addr : wa; w = rd(a);
            for (int b = 0; b < 8; b++) if (ddr_be[b]) w[8*b +: 8] = ddr_din[8*b +: 8];
            if (a[25:MW] == 0) low[a[MW-1:0]] = w; else high[a[24:0]] = w;
            if (frame && {a, 3'd0} == CTRL + 32'h1000) begin $display("frame %0d: %0d clocks", w[31:0], t - tf); tf = t; end
            wl <= wl == 0 ? int'(ddr_burstcnt) - 1 : wl - 1; wa <= a + 29'd1;
        end
        if (!rst && !ddr_busy && ddr_rd) begin
            tc = t > tc + longint'(CMD) ? t : tc + longint'(CMD);
            for (int i = 0; i < int'(ddr_burstcnt); i++) begin ra.push_back(ddr_addr + 29'(i)); rt.push_back(tc + longint'(LAT)); end
        end
        if (ra.size() != 0 && rt[0] <= t && $urandom_range(99) >= BUSY / 4) begin
            ddr_dout_ready <= 1; ddr_dout <= rd(ra[0]); void'(ra.pop_front()); void'(rt.pop_front());
        end
    end
    // the texture cache's port
    logic [28:0] xa [$]; longint xt [$];
    always @(posedge clk) begin
        tx_busy <= $urandom_range(99) < BUSY; tx_dout_ready <= 0;
        if (!rst && !tx_busy && tx_rd) for (int i = 0; i < int'(tx_burstcnt); i++) begin xa.push_back(tx_addr + 29'(i)); xt.push_back(t + longint'(TLAT)); end
        if (xa.size() != 0 && xt[0] <= t && $urandom_range(99) >= BUSY / 4) begin
            tx_dout_ready <= 1; tx_dout <= rd(xa[0]); void'(xa.pop_front()); void'(xt.pop_front());
        end
    end
    // +prof: the clocks of each state of the command processor and the binner, and how busy setup and the renderer are
    int cs [64] = '{default: 0}, bs [32] = '{default: 0}, pf [6] = '{default: 0};
    always @(posedge clk) if (!rst) begin
        cs[6'(dut.u_cp.st)] <= cs[6'(dut.u_cp.st)] + 1; bs[5'(dut.u_bin.st)] <= bs[5'(dut.u_bin.st)] + 1;
        pf[0] <= pf[0] + int'(dut.u_render.busy); pf[1] <= pf[1] + int'(dut.u_setup.fp_busy); pf[2] <= pf[2] + int'(!dut.u_setup.idle);
        pf[3] <= pf[3] + int'(dut.u_render.busy && !dut.u_setup.idle);
    end
    // ... what the vertex fetch waits for: words taken, refused by setup; none there and an index read is wanted or under way, a
    // vertex read is refused, another reason; index reads
    int fv [9] = '{default: 0};
    `define VF dut.g_fe.u_fetch
    always @(posedge clk) if (!rst && `VF.busy) begin
        if (`VF.vw_valid) begin if (`VF.vw_ready) fv[0] <= fv[0] + 1; else fv[1] <= fv[1] + 1; end
        else if (`VF.indexed && `VF.f == 3'd0 && `VF.vi != `VF.nvert && !`VF.iv[`VF.iaddr[6]]) fv[2] <= fv[2] + 1;
        else if (`VF.m_rd && `VF.m_busy) fv[3] <= fv[3] + 1; else fv[4] <= fv[4] + 1;
        if (`VF.take) begin if (`VF.hit) fv[5] <= fv[5] + 1; else fv[6] <= fv[6] + 1; end
        if (`VF.tr != `VF.tk && !`VF.keep[`VF.tr[2:0]]) fv[8] <= fv[8] + 1;
        fv[7] <= fv[7] + int'(`VF.a[5]);
    end
    final $display("fetch: corners found %0d, read %0d; triangles %0d, dropped %0d", fv[5], fv[6], fv[7], fv[8]);
    // ... and what the renderer does in the last frame
    int rn [64] = '{default: 0}, rq [16] = '{default: 0}, last = 0;
    `define RN dut.u_render
    always @(posedge clk) if (frame && last > 1 && high[25'((CTRL + 32'h1000) >> 3)] == 64'(last - 1)) begin
        rn[6'(`RN.state)] <= rn[6'(`RN.state)] + 1;
        rq[0] <= rq[0] + int'(6'(`RN.state) == 6'd13 && !`RN.zb_seen); rq[1] <= rq[1] + int'(6'(`RN.state) == 6'd13 && `RN.zb_seen && !`RN.w_ready);
        rq[2] <= rq[2] + int'(!`RN.u_in.ctx_free); rq[3] <= rq[3] + int'(!`RN.w_idle); rq[4] <= rq[4] + int'(`RN.q_stall);
        rq[5] <= rq[5] + int'(`RN.u_in.q_wr); rq[6] <= rq[6] + int'(`RN.u_core.used[5]); rq[7] <= rq[7] + int'(`RN.sh_v);
        rq[8] <= rq[8] + int'(`RN.in_v && !`RN.in_rdy); rq[9] <= rq[9] + int'(`RN.rs_run); rq[10] <= rq[10] + int'(`RN.wo_we && !`RN.wo_busy);
        rq[11] <= rq[11] + int'(`RN.u_in.wv && !`RN.room); rq[12] <= rq[12] + int'(`RN.b_v && `RN.b_tex && !`RN.u_early.x_v);
        rq[13] <= rq[13] + int'(`RN.rec_load); rq[14] <= rq[14] + int'(6'(`RN.state) == 6'd4 && !`RN.rf_cv);
        rq[15] <= rq[15] + int'(6'(`RN.state) == 6'd5 && `RN.rf_dpop && !`RN.rf_dv);
    end
    function automatic logic [24:0] idx(input logic [31:0] a);
        return a[27:3];
    endfunction
    function automatic logic [28:0] at(input logic [31:0] a);
        return {3'b001, a[28:3]};
    endfunction

    initial begin
        int fd, n, words, frames, limit = 100000000;
        void'($value$plusargs("limit=%d", limit)); void'($value$plusargs("busy=%d", BUSY)); void'($value$plusargs("lat=%d", LAT)); void'($value$plusargs("tlat=%d", TLAT)); void'($value$plusargs("seed=%d", seed)); void'($urandom(seed));
        fd = $fopen("info.txt", "r"); void'($fscanf(fd, "%d %d", words, frames)); $fclose(fd); last = frames;
        for (int i = 0; i < 1 << 25; i++) high[i] = 0;
        for (int i = 0; i < 1 << MW; i++) begin low[i] = 0; img[i] = '1; end
        if (frame) begin                        // address, bytes, data, as often as needed
            logic [31:0] base, bytes; logic [63:0] x; fd = $fopen("frame.bin", "rb");
            while ($fread(base, fd) == 4 && $fread(bytes, fd) == 4) for (int i = 0; i < int'(bytes); i += 8) begin
                void'($fread(x, fd)); high[idx(base + 32'(i))] = x;
            end
            $fclose(fd);
        end else $readmemh("mem.hex", img);
        $readmemh("ring.hex", ring, 0, words - 1);
        for (int i = 0; i < 1 << MW && !(&img[i]); i++) low[img[i][64 +: MW]] = img[i][63:0];
        want = low;
        for (int i = 0; i < 1 << MW; i++) img[i] = '1;
        if (!frame) $readmemh("want.hex", img);
        for (int i = 0; i < 1 << MW && !(&img[i]); i++) want[img[i][64 +: MW]] = img[i][63:0];
        for (int i = 0; i < words; i += 2) high[idx(RING + 32'(4 * i))] = {ring[i + 1], ring[i]};
        repeat (8) @(posedge clk); #1; rst = 0;
        repeat (2000) @(posedge clk); #1;
        if (high[idx(CTRL + 32'h10)] !== {32'd4, "2SEP"}) begin $display("the identity is %h", high[idx(CTRL + 32'h10)]); bad++; end
        if (high[idx(CTRL + 32'hC0)] !== {"2SEP", 16'd4, dut.IFACE}) begin $display("the interface level is %h", high[idx(CTRL + 32'hC0)]); bad++; end
        high[idx(CTRL + 32'h20)] = {32'd262144, RING};
        high[idx(CTRL + 32'h28)] = {32'h0200_0000, HEAP};
        repeat (1000) @(posedge clk); #1;       // a poll in between must not find the epoch with an older ring
        if (frame && $test$plusargs("serial"))      // +serial: a frame's commands once the one before has ended
            for (int k = 1; k < frames; k++) begin
                high[idx(CTRL + 32'h30)] = {32'd0, 12'd1, 20'(k * ((words - 3) / frames))};
                while (rd(at(CTRL + 32'h1000)) != 64'(k)) @(posedge clk);
                repeat (20000) @(posedge clk); #1; tf = t;
            end
        high[idx(CTRL + 32'h30)] = {32'd0, 12'd1, 20'(words)};
        for (n = 0; n < limit && rd(at(CTRL + 32'h1000)) != 64'h600D && !(bad != 0); n++) @(posedge clk);
        if (n >= limit) begin $display("no end: command processor in state %0d at word %0d of %0d, renderer in state %0d", dut.u_cp.st, dut.u_cp.head, words, dut.u_render.state);
            $display("vertices: at work %0d, to ask for %0d, to come %0d, to go out %0d, places %0d; core idle %0d, contexts %h", `RN.vm, `RN.u_vin.ask, `RN.u_vin.left, `RN.u_vout.left, `RN.u_vin.owed, `RN.sh_idle, `RN.u_core.used); bad++; end
        repeat (200) @(posedge clk);
        for (int i = 0; i < 1 << MW; i++) if (low[i] !== want[i]) begin
            if (bad < 8) $display("word %h: want %h got %h", i, want[i], low[i]);
            bad++;
        end
        $display("top: %0d command words, %0d frames, %0d clocks, %0d wrong", words, frames, n, bad);
        if ($test$plusargs("prof")) begin
            for (int i = 0; i < 64; i++) if (cs[i] > n / 100) $display("command processor state %0d: %0d", i, cs[i]);
            for (int i = 0; i < 32; i++) if (bs[i] > n / 100) $display("binner state %0d: %0d", i, bs[i]);
            $display("vertex words: taken %0d, refused %0d; none: index read %0d, vertex read refused %0d, else %0d", fv[0], fv[1], fv[2], fv[3], fv[4]);
            $display("busy: renderer %0d, setup's planes %0d, setup %0d, both %0d", pf[0], pf[1], pf[2], pf[3]);
        end
        if (frame) begin
            for (int i = 0; i < 64; i++) if (rn[i] > 1000) $display("renderer state %0d: %0d", i, rn[i]);
            $display("triangles %0d, quads %0d, rows out %0d; REC_LOAD waits for planes %0d, the walker %0d; no context %0d; walker busy %0d, stalled %0d; core full %0d, refuses %0d; lanes full %0d; waits for early texels %0d; resolve %0d; words written %0d; no command %0d, no record %0d",
                rq[13], rq[5], rq[7], rq[0], rq[1], rq[2], rq[3], rq[4], rq[6], rq[8], rq[11], rq[12], rq[9], rq[10], rq[14], rq[15]);
        end
        if (bad != 0) $fatal; $finish;
    end
endmodule
