// A binned frame through the profile's tile_renderer, compared word for word with the model's. Memory with random waits.
module tb_es2_tile;
    logic clk = 0, rst = 1; always #5 clk = ~clk;
    localparam int MW = 20;                     // 2^20 words of 8 bytes
    logic [63:0] mem [1 << MW]; logic [87:0] img [1 << MW]; logic [87:0] want [1 << 19];

    logic start = 0, busy, done, bad_desc, out_offscreen;
    logic [31:0] desc_addr, stat_tiles, stat_records, stat_pixels, stat_cycles, out_fb_base;
    logic [11:0] out_fb_w, out_fb_h; logic [13:0] out_fb_stride;
    logic ddr_rd, ddr_we, ddr_busy, ddr_dout_ready, rf_rd, rf_busy, rf_dout_ready, wo_we, wo_busy;
    logic [28:0] ddr_addr, rf_addr, wo_addr; logic [7:0] ddr_burstcnt, ddr_be, rf_bcnt, wo_bcnt, wo_be;
    logic tm_rd, tm_busy, tm_dout_ready; logic [28:0] tm_addr; logic [7:0] tm_bcnt;
    logic [63:0] ddr_din, wo_din, q;
    logic clk_2x; assign clk_2x = 1'b0;
    logic v_we = 0, v_start = 0, v_done; logic [2:0] v_i = 0; logic [31:0] v_w = 0; logic [23:0] v_w0 = 0; logic [15:0] v_vsize = 0;   // vertices: es2_top
`ifndef TILES
`define TILES 3
`endif
    tile_renderer #(.NB(`TILES)) dut (.*, .ddr_dout(q), .sq_dout(q), .ld_dout(q), .tm_dout(p2 ? q2 : q));

    // +port2: the texture reads have a port of their own
    bit p2 = 0; initial p2 = $test$plusargs("port2"); logic [63:0] q2; logic b2 = 1, r2 = 0, tb2, tr2;
    logic [28:0] ra2 [$]; int rt2 [$];
    assign tm_busy = p2 ? b2 : tb2; assign tm_dout_ready = p2 ? r2 : tr2;
    always @(posedge clk) begin
        b2 <= $urandom_range(99) < BUSY; r2 <= 0;
        if (!rst && p2 && !b2 && tm_rd) for (int i = 0; i < int'(tm_bcnt); i++) begin ra2.push_back(tm_addr + 29'(i)); rt2.push_back(t + LAT); end
        if (ra2.size() != 0 && rt2[0] <= t && $urandom_range(99) >= BUSY / 4) begin r2 <= 1; q2 <= mem[ra2[0][MW-1:0]]; void'(ra2.pop_front()); void'(rt2.pop_front()); end
    end

    logic m_rd, m_we, m_busy = 1, m_rdy = 0; logic [28:0] m_addr; logic [7:0] m_bcnt, m_be; logic [63:0] m_din;
    logic [28:0] aa [4]; logic [7:0] ab [4], ae [4]; logic [63:0] ad [4];
    assign aa = '{ddr_addr, wo_addr, rf_addr, tm_addr}; assign ab = '{ddr_burstcnt, wo_bcnt, rf_bcnt, tm_bcnt};
    assign ae = '{ddr_be, wo_be, 8'd0, 8'd0}; assign ad = '{ddr_din, wo_din, 64'd0, 64'd0};
    logic nc;
    ddr_arb #(.N(4)) u_arb (.clk, .rst, .m_rd({tm_rd && !p2, rf_rd, 1'b0, ddr_rd}), .m_we({2'b00, wo_we, ddr_we}), .m_addr(aa), .m_bcnt(ab),
        .m_din(ad), .m_be(ae), .m_busy({tb2, rf_busy, wo_busy, ddr_busy}), .m_dout_ready({tr2, rf_dout_ready, nc, ddr_dout_ready}),
        .ddr_rd(m_rd), .ddr_we(m_we), .ddr_addr(m_addr), .ddr_burstcnt(m_bcnt), .ddr_din(m_din), .ddr_be(m_be),
        .ddr_busy(m_busy), .ddr_dout_ready(m_rdy));

    // ---- memory: reads answer in order, LAT clocks later at the earliest ----
    int BUSY = 25, LAT = 14, seed = 1, t = 0, bad = 0;
    logic [28:0] ra [$]; int rt [$]; int wl = 0; logic [28:0] wa;
    always @(posedge clk) begin
        t <= t + 1; m_busy <= $urandom_range(99) < BUSY; m_rdy <= 0;
        if (!rst && !m_busy && m_we) begin
            logic [28:0] a; a = wl == 0 ? m_addr : wa;
            for (int b = 0; b < 8; b++) if (m_be[b]) mem[a[MW-1:0]][8*b +: 8] <= m_din[8*b +: 8];
            wl <= wl == 0 ? int'(m_bcnt) - 1 : wl - 1; wa <= a + 29'd1;
        end
        if (!rst && !m_busy && m_rd) for (int i = 0; i < int'(m_bcnt); i++) begin ra.push_back(m_addr + 29'(i)); rt.push_back(t + LAT); end
        if (ra.size() != 0 && rt[0] <= t && $urandom_range(99) >= BUSY / 4) begin
            m_rdy <= 1; q <= mem[ra[0][MW-1:0]]; void'(ra.pop_front()); void'(rt.pop_front());
        end
        // what must never happen: a row from the core without its place, or a queue that overflows
        if (!rst && dut.sh_v && !dut.m_v) begin $display("%0d: a row of the core without its pixels", t); bad++; end
        for (int l = 0; l < 2; l++)
            if (!rst && dut.cnt[l] > 10'd256) begin $display("%0d: lane %0d holds %0d pixels", t, l, dut.cnt[l]); bad++; end
        if (!rst && dut.u_in.owed > 9'd256) begin $display("%0d: %0d registers are waiting", t, dut.u_in.owed); bad++; end
        if (bad > 20) $fatal;
        if (dut.busy) begin
            pg[0] <= pg[0] + int'(dut.u_in.wv && !(dut.u_in.owed < 9'(dut.u_in.BD - 4)));
            pg[1] <= pg[1] + int'(dut.u_in.wv && !(dut.u_in.rows < 9'(dut.u_in.MD - 6))); pg[2] <= pg[2] + int'(dut.u_in.wv && !dut.room);
            pg[3] <= pg[3] + int'(!dut.u_in.wv); pg[4] <= pg[4] + int'(dut.u_tex.u_cache.v4 && !dut.u_tex.u_cache.push);
            pg[5] <= pg[5] + int'(dut.u_tex.u_cache.v4 && !dut.u_tex.u_cache.q_room); pg[6] <= pg[6] + int'(dut.u_tex.u_cache.l4 == 2 && !dut.u_tex.u_cache.ft_room);
            pg[7] <= pg[7] + int'(dut.u_tex.u_cache.h_v && !dut.u_tex.u_cache.h_in); pg[8] <= pg[8] + int'(tm_rd && tm_busy); pg[9] <= pg[9] + int'(!dut.u_tex.u_cache.h_v);
            pf[0] <= pf[0] + int'(dut.b_v && dut.b_rdy); pf[1] <= pf[1] + int'(dut.b_v && dut.b_tex && !dut.u_early.x_v);
            pf[2] <= pf[2] + int'(dut.in_v && !dut.in_rdy); pf[3] <= pf[3] + int'(!dut.b_v);
            pf[4] <= pf[4] + int'(dut.tq_v && dut.tq_rdy); pf[5] <= pf[5] + int'(dut.tq_v && !dut.tq_rdy);
            st_n[6'(dut.state)] <= st_n[6'(dut.state)] + 1;
            ph[0] <= ph[0] + int'(!dut.u_in.ctx_free); ph[1] <= ph[1] + int'(6'(dut.state) == 6'd13 && !dut.zb_seen); ph[2] <= ph[2] + int'(6'(dut.state) == 6'd13 && dut.zb_seen && !dut.w_ready);
            ph[3] <= ph[3] + int'(!dut.w_idle); ph[4] <= ph[4] + int'(dut.u_in.q_wr); ph[5] <= ph[5] + int'(dut.u_in.qv); ph[6] <= ph[6] + int'(dut.u_core.ready != 0); ph[7] <= ph[7] + int'(dut.u_core.used[5]);
            ph[8] <= ph[8] + int'(6'(dut.state) == 6'd13 && dut.zb_seen && dut.w_ready && dut.zc_dpend); ph[9] <= ph[9] + int'(dut.sh_v);
            pf[6] <= pf[6] + int'(6'(dut.state) == 6'd14); pf[7] <= pf[7] + int'(dut.q_stall); pf[8] <= pf[8] + int'(tm_rd && !tm_busy);
        end
    end

    int st_n [64] = '{default: 0};
    int ph [10] = '{default: 0};
    int pg [10] = '{default: 0};
    int pf [9] = '{default: 0};             // +prof: what the clocks went to
    initial begin
        int fd, n, w, h, stride, recs, px; logic [31:0] fb;
        void'($value$plusargs("busy=%d", BUSY)); void'($value$plusargs("lat=%d", LAT)); void'($value$plusargs("seed=%d", seed)); void'($urandom(seed));
        fd = $fopen("info.txt", "r"); void'($fscanf(fd, "%h %h %d %d %d %d %d", desc_addr, fb, w, h, stride, recs, px)); $fclose(fd);
        for (int i = 0; i < 1 << MW; i++) begin mem[i] = 0; img[i] = '1; end
        for (int i = 0; i < 1 << 19; i++) want[i] = '1;
        $readmemh("mem.hex", img); $readmemh("want.hex", want);
        for (int i = 0; i < 1 << MW && !(&img[i]); i++) mem[img[i][64 +: MW]] = img[i][63:0];
        repeat (8) @(posedge clk); #1; rst = 0;
        repeat (2) @(posedge clk); #1; start = 1; @(posedge clk); #1; start = 0;
        for (n = 0; n < 4000000 && !done; n++) @(posedge clk);
        if (!done) begin $display("no end: state %0d", dut.state); bad++; end
        repeat (200) @(posedge clk);            // the fence may still be in the arbiter
        for (n = 0; !(&want[n]); n++) if (mem[want[n][64 +: MW]] !== want[n][63:0]) begin
            if (bad < 8) $display("word %h (x %0d, y %0d): want %h got %h", want[n][87:64], (int'(want[n][87:64]) * 8 - int'(fb)) % stride / 4,
                                  (int'(want[n][87:64]) * 8 - int'(fb)) / stride, want[n][63:0], mem[want[n][64 +: MW]]);
            bad++;
        end
        // the model counts pixels before the depth test; a quad rejected early does not reach this count
        if (int'(stat_records) != recs || int'(stat_pixels) > px) begin
            $display("records %0d of %0d, pixels %0d of %0d", stat_records, recs, stat_pixels, px); bad++;
        end
        fd = $fopen("got.hex", "w"); for (int i = 0; i < stride * h / 8; i++) $fdisplay(fd, "%h", mem[(fb >> 3) + i]); $fclose(fd);
        $display("%0dx%0d: %0d records, %0d of %0d pixels, %0d clocks, %0d wrong", w, h, recs, stat_pixels, px, stat_cycles, bad);
        if ($test$plusargs("prof"))
            $display("rows in %0d, waiting for early texels %0d, core refuses %0d, none %0d; requests %0d, refused %0d; S_LDEC %0d, walker stalled %0d, texture lines %0d",
                     pf[0], pf[1], pf[2], pf[3], pf[4], pf[5], pf[6], pf[7], pf[8]);
        if ($test$plusargs("prof"))
            $display("rows: issue waits for the queue %0d, for places behind the core %0d, for the lanes %0d, no quad %0d; cache: lookup held %0d, queue full %0d, fills full %0d, head waits for its line %0d, no head %0d, read command waits %0d",
                     pg[0], pg[1], pg[2], pg[3], pg[4], pg[5], pg[6], pg[7], pg[9], pg[8]);
        if ($test$plusargs("prof")) begin
            for (int i = 0; i < 64; i++) if (st_n[i] > stat_cycles / 100) $display("state %0d: %0d", i, st_n[i]);
            $display("no free context %0d; REC_LOAD waits for planes %0d, walker %0d, depth copy %0d; walker busy %0d; quads in %0d; quads waiting %0d; core: a ready quad %0d, full %0d; rows out %0d",
                     ph[0], ph[1], ph[2], ph[8], ph[3], ph[4], ph[5], ph[6], ph[7], ph[9]);
        end
        if (bad != 0) $fatal; $finish;
    end
endmodule
