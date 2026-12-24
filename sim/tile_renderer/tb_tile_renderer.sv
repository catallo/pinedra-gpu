// Full-frame test of tile_renderer: DDR model loaded with the model's image,
// framebuffer compared word for word with the model's render.
`timescale 1ns/1ps
module tb_tile_renderer;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic clk_2x = 1;                       // twice clk, edge on edge (used only with the cache's DP mode)
    always #2.5 clk_2x = ~clk_2x;

    logic        start = 0, busy, done;
    logic [31:0] desc_addr;
    logic        ddr_rd, ddr_we, ddr_busy = 0, ddr_dout_ready = 0;
    logic [28:0] ddr_addr;
    logic [7:0]  ddr_burstcnt, ddr_be;
    logic [63:0] ddr_din, ddr_dout = 0;
    logic [31:0] stat_tiles, stat_records, stat_pixels, stat_cycles;
    logic [31:0] out_fb_base;
    logic [11:0] out_fb_w, out_fb_h;
    logic [13:0] out_fb_stride;
    logic        bad_desc;

    // the renderer's four masters (its own, the texture cache's, the write engine's, the record
    // reader's) share the DDR model
    logic        r_rd, r_we, tm_rd, tm_busy, tm_dout_ready, r_busy, r_rdy, wo_we, wo_busy, rf_rd, rf_busy, rf_rdy;
    logic [28:0] r_addr, tm_addr, wo_addr, rf_addr;
    logic [7:0]  r_bcnt, r_be, tm_bcnt, wo_bcnt, wo_be, rf_bcnt;
    logic [63:0] r_din, wo_din;
    tile_renderer dut (.clk, .clk_2x, .rst, .start, .desc_addr, .busy, .done,
        .ddr_rd(r_rd), .ddr_we(r_we), .ddr_addr(r_addr), .ddr_burstcnt(r_bcnt), .ddr_din(r_din), .ddr_be(r_be),
        .ddr_busy(r_busy), .ddr_dout(ddr_dout), .sq_dout(ddr_dout), .ld_dout(ddr_dout),
        .ddr_dout_ready(r_rdy),
        .tm_rd, .tm_addr, .tm_bcnt, .tm_busy, .tm_dout(ddr_dout), .tm_dout_ready,
        .rf_rd, .rf_addr, .rf_bcnt, .rf_busy, .rf_dout_ready(rf_rdy),
        .wo_we, .wo_addr, .wo_bcnt, .wo_din, .wo_be, .wo_busy,
        .out_fb_base, .out_fb_w, .out_fb_h, .out_fb_stride, .bad_desc,
        .v_we(1'b0), .v_i(3'd0), .v_w(32'd0), .v_start(1'b0), .v_w0(24'd0), .v_vsize(16'd0), .v_done(),
        .stat_tiles, .stat_records, .stat_pixels, .stat_cycles);
    logic [3:0]  a_busy, a_rdy;
    logic [28:0] a_addr [4];
    logic [7:0]  a_bcnt [4], a_be [4];
    logic [63:0] a_din [4];
    assign a_addr[0] = r_addr; assign a_bcnt[0] = r_bcnt; assign a_be[0] = r_be; assign a_din[0] = r_din;
    assign a_addr[1] = tm_addr; assign a_bcnt[1] = tm_bcnt; assign a_be[1] = 8'd0; assign a_din[1] = 64'd0;
    assign a_addr[2] = wo_addr; assign a_bcnt[2] = wo_bcnt; assign a_be[2] = wo_be; assign a_din[2] = wo_din;
    assign r_busy = a_busy[0]; assign tm_busy = a_busy[1]; assign r_rdy = a_rdy[0]; assign tm_dout_ready = a_rdy[1];
    assign wo_busy = a_busy[2];
    assign a_addr[3] = rf_addr; assign a_bcnt[3] = rf_bcnt; assign a_be[3] = 8'd0; assign a_din[3] = 64'd0;
    assign rf_busy = a_busy[3]; assign rf_rdy = a_rdy[3];
    ddr_arb #(.N(4)) u_arb (.clk, .rst, .m_rd({rf_rd, 1'b0, tm_rd, r_rd}), .m_we({1'b0, wo_we, 1'b0, r_we}), .m_addr(a_addr), .m_bcnt(a_bcnt),
        .m_din(a_din), .m_be(a_be), .m_busy(a_busy), .m_dout_ready(a_rdy),
        .ddr_rd, .ddr_we, .ddr_addr, .ddr_burstcnt, .ddr_din, .ddr_be, .ddr_busy, .ddr_dout_ready);

    // ---- DDR model ----
    logic [63:0] mem [logic [28:0]];
    function automatic logic [63:0] rd64(input logic [28:0] a);
        return mem.exists(a) ? mem[a] : 64'd0;
    endfunction
    logic        wr_in_burst = 0;
    logic [28:0] wr_a;
    logic [7:0]  wr_left;
    typedef struct { logic [28:0] a; logic [7:0] n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int busy_pct = 25;
    always_ff @(posedge clk) begin
        cyc <= cyc + 1;
        ddr_busy <= (($urandom % 100) < busy_pct);
    end
    wire acc = (ddr_rd || ddr_we) && !ddr_busy && !rst;      // the memory model ignores the bus during reset
    always_ff @(posedge clk) begin
        if (acc && ddr_we) begin
            logic [28:0] a;
            logic [63:0] o, n;
            a = wr_in_burst ? wr_a : ddr_addr;
            o = rd64(a); n = o;
            for (int b = 0; b < 8; b++) if (ddr_be[b]) n[8*b +: 8] = ddr_din[8*b +: 8];
            mem[a] = n;
            if (!wr_in_burst) begin
                wr_a <= ddr_addr + 29'd1; wr_left <= ddr_burstcnt - 8'd1; wr_in_burst <= (ddr_burstcnt != 8'd1);
            end else begin
                wr_a <= wr_a + 29'd1; wr_left <= wr_left - 8'd1;
                if (wr_left == 8'd1) wr_in_burst <= 0;
            end
        end else if (acc && ddr_rd) begin
            if (wr_in_burst) begin $display("ERROR: read inside a write burst"); end
            rq.push_back('{ddr_addr, ddr_burstcnt, cyc});
        end
    end
    initial begin
        forever begin
            @(posedge clk);
            if (rq.size() > 0) begin
                automatic rq_t r = rq.pop_front();
                while (cyc < r.t + 14) @(posedge clk);
                for (int i = 0; i < int'(r.n); i++) begin
                    ddr_dout_ready <= 1; ddr_dout <= rd64(r.a + 29'(i));
                    @(posedge clk);
                end
                ddr_dout_ready <= 0;
            end
        end
    end

    // ---- cycles per sequencer state (+states) ----
    longint st_cyc [32];
    initial foreach (st_cyc[i]) st_cyc[i] = 0;
    always_ff @(posedge clk) if (!rst && dut.state != 0) st_cyc[int'(dut.state)] <= st_cyc[int'(dut.state)] + 1;
    // drains split: the walker or stepper still busy, or only the pipeline behind them
    longint dr_busy = 0, dr_tail = 0, n_snap = 0;
    always_ff @(posedge clk) if (!rst && (dut.state == dut.S_SNAP_SLOT || dut.state == dut.S_LDRAIN || dut.state == dut.S_CLEAR_DRAIN)) begin
        if (!(dut.w_idle && dut.s_idle)) dr_busy <= dr_busy + 1; else dr_tail <= dr_tail + 1;
    end
    always_ff @(posedge clk) if (!rst && dut.state == dut.S_SNAP_WR) n_snap <= n_snap + 1;
    // the two tile buffers: a tile start waiting for its buffer, the resolve, the front end idle
    longint buf_wait = 0, rs_cyc = 0, rs_reads = 0, rs_refused = 0, fe_idle = 0;
    always_ff @(posedge clk) if (!rst && dut.state != 0) begin
        if (dut.state == dut.S_LDEC && dut.res_pend[!dut.cur_buf]) buf_wait <= buf_wait + 1;
        if (dut.rs_run) rs_cyc <= rs_cyc + 1;
        if (dut.rs_go) rs_reads <= rs_reads + 1;
        if (dut.rs_rd && !dut.rs_go) rs_refused <= rs_refused + 1;
        if (dut.w_idle && dut.s_idle) fe_idle <= fe_idle + 1;
    end
    // walker: rejected quads after one outside an edge that falls to the right (an early row end
    // would skip them), and rejected quads before the row's first quad that is not rejected
    longint wk_q = 0, wk_rej = 0, wk_after_end = 0, wk_left = 0;
    logic wk_ended = 0, wk_seen = 0;
    always_ff @(posedge clk) if (!rst && dut.u_walk.walking && dut.u_walk.run && dut.u_walk.qend) begin
        logic first, ended, seen, end_now;
        first = (dut.u_walk.cur_qx == dut.u_walk.first_qx);
        ended = first ? 1'b0 : wk_ended;
        seen  = first ? 1'b0 : wk_seen;
        end_now = 1'b0;
        for (int e = 0; e < 3; e++) if (dut.u_walk.far[e][47] && dut.u_walk.cdx[e] <= 0) end_now = 1'b1;
        wk_q <= wk_q + 1;
        if (dut.u_walk.rej) wk_rej <= wk_rej + 1;
        if (ended) wk_after_end <= wk_after_end + 1;
        if (dut.u_walk.rej && !seen) wk_left <= wk_left + 1;
        wk_ended <= ended || (dut.u_walk.rej && end_now);
        wk_seen  <= seen || !dut.u_walk.rej;
    end
    // state changes: the new state still in the other slot; waits for a slot (walker idle) by length
    logic [15:0] tb_slot_state [2];
    logic [1:0]  tb_slot_v = 2'b00;
    longint sc_n = 0, sc_other = 0, sc_w [5];
    initial foreach (sc_w[i]) sc_w[i] = 0;
    int sc_len = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (dut.state == dut.S_SNAP_WR) begin tb_slot_state[dut.nsl] <= dut.r_state; tb_slot_v[dut.nsl] <= 1'b1; end
        if (dut.state == dut.S_REC_END && (!dut.state_valid || dut.cur_state != dut.r_state)) begin
            sc_n <= sc_n + 1;
            if (tb_slot_v[dut.cur_slot + 2'd1] && tb_slot_state[dut.cur_slot + 2'd1] == dut.r_state) sc_other <= sc_other + 1;
        end
        if (dut.state == dut.S_SNAP_SLOT) sc_len <= sc_len + 1;
        else if (sc_len != 0) begin
            sc_len <= 0;
            if (sc_len < 16) sc_w[0] <= sc_w[0] + 1; else if (sc_len < 64) sc_w[1] <= sc_w[1] + 1;
            else if (sc_len < 256) sc_w[2] <= sc_w[2] + 1; else if (sc_len < 1024) sc_w[3] <= sc_w[3] + 1;
            else sc_w[4] <= sc_w[4] + 1;
        end
    end
    // the resolve reads a buffer only once nothing of its tile is left anywhere
    always_ff @(posedge clk) if (!rst && dut.rs_go) begin
        if (dut.bcnt[0][dut.rq] != 0 || dut.bcnt[1][dut.rq] != 0 || (dut.step_slots[4*dut.rq +: 4] != 4'd0)) begin
            $display("ERROR: cycle %0d: resolve read of buffer %0d with pixels left (%0d %0d, stepper %b)", cyc, dut.rq,
                     dut.bcnt[0][dut.rq], dut.bcnt[1][dut.rq], dut.step_slots);
            $finish;
        end
    end
    always_ff @(posedge clk) if (!rst) for (int l = 0; l < 2; l++) for (int b = 0; b < 2; b++)
        if (dut.bcnt[l][b] > 10'd600) begin
            $display("ERROR: cycle %0d: lane %0d buffer %0d pixel count %0d", cyc, l, b, dut.bcnt[l][b]);
            $finish;
        end
    // the front end's work: quads the stepper takes (empty ones too), rows it emits, holds
    longint wq = 0, wq_empty = 0, rows_em = 0, rows_empty = 0, hold_cyc = 0, recs_loaded = 0, quad_px = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (dut.u_step.take) begin
            wq <= wq + 1;
            if (dut.q_mask == 16'd0) wq_empty <= wq_empty + 1;
            quad_px <= quad_px + longint'($countones({|dut.q_mask[15:12], |dut.q_mask[11:8], |dut.q_mask[7:4], |dut.q_mask[3:0]}));
        end
        if (dut.px_rowv && !dut.stall) begin
            rows_em <= rows_em + 1;
            if (!dut.px_valid[0] && !dut.px_valid[1]) rows_empty <= rows_empty + 1;
        end
        if (dut.s_hold && dut.q_valid) hold_cyc <= hold_cyc + 1;
        if (dut.rec_load) recs_loaded <= recs_loaded + 1;
    end
    // a lane must never get more pixels out than went in (the credits would wrap)
    wire [1:0] lane_iss = {dut.lane[1].issue, dut.lane[0].issue};    // every emission is a pixel's last since 2026-11-18
    int iss_px [2] = '{0, 0};
    // the rows' lane data leave the side FIFO as they went in
    logic [7:0] rf_cov [$];
    longint rf_n = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (dut.u_tex.rf_wr) rf_cov.push_back({dut.u_tex.rf_din[dut.u_tex.LW +: 4], dut.u_tex.rf_din[0 +: 4]});
        if (dut.u_tex.e_v) begin
            logic [7:0] g;
            g = {dut.u_tex.e_row[dut.u_tex.LW +: 4], dut.u_tex.e_row[0 +: 4]};
            if (rf_cov.size() == 0) begin $display("ERROR: %0d: row emit %0d with no row pushed", cyc, rf_n); $finish; end
            else if (rf_cov[0] != g) begin
                $display("ERROR: %0d: row emit %0d has coverage %h, pushed %h (pushed rows waiting %0d)", cyc, rf_n, g, rf_cov[0], rf_cov.size());
                $finish;
            end
            void'(rf_cov.pop_front());
            rf_n <= rf_n + 1;
        end
    end
    // the cache gives out one result per pass taken
    longint c_in = 0, c_out = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (dut.u_tex.g_path[0].sk_v && dut.u_tex.g_path[0].c_in_ready) c_in <= c_in + 1;
        if (dut.u_tex.po_take[0]) c_out <= c_out + 1;   // taken from path 0's cache (stage 0)
        if (c_out > c_in) begin
            $display("ERROR: %0d: the cache gave out %0d results for %0d passes", cyc, c_out, c_in);
            $display("  cache: L4 %s lookups %0d%0d%0d%0d queue %0d ft %0d..%0d", dut.u_tex.g_path[0].u_cache.l4.name(),
                     dut.u_tex.g_path[0].u_cache.v1, dut.u_tex.g_path[0].u_cache.v2, dut.u_tex.g_path[0].u_cache.v3, dut.u_tex.g_path[0].u_cache.v4,
                     dut.u_tex.g_path[0].u_cache.q_count, dut.u_tex.g_path[0].u_cache.ft_head, dut.u_tex.g_path[0].u_cache.ft_tail);
            $finish;
        end
    end
    always_ff @(posedge clk) if (!rst) for (int l = 0; l < 2; l++) if (lane_iss[l]) iss_px[l] <= iss_px[l] + 1;
    always_ff @(posedge clk) if (!rst)
        for (int l = 0; l < 2; l++)
            if (dut.cnt[l] == 8'd0 && dut.fifo_pop[l] && !lane_iss[l]) begin
                $display("ERROR: %0d: lane %0d popped a pixel it never issued (tile %0d, records %0d)",
                         cyc, l, stat_tiles, stat_records);
                $display("  stepper pixels %0d %0d; texture unit in (covered) %0d %0d, quads %0d %0d, row emits %0d %0d, out %0d %0d",
                         iss_px[0], iss_px[1], rin[0], rin[1], qpix[0], qpix[1], epix[0], epix[1], rout[0], rout[1]);
                $display("  cache: L4 %s queue %0d ft %0d..%0d issue %0d", dut.u_tex.g_path[0].u_cache.l4.name(),
                         dut.u_tex.g_path[0].u_cache.q_count, dut.u_tex.g_path[0].u_cache.ft_head, dut.u_tex.g_path[0].u_cache.ft_tail,
                         dut.u_tex.g_path[0].u_cache.ft_issue);
                $finish;
            end
    // texture cache: clocks a pass waits at its input, in total and at tile ends, and what held
    // the lookups then: a pair taking its lines, the queue full (the head waits for its lines)
    longint c_stall = 0, c_stall_tend = 0, c_busy = 0, cs_alloc = 0, cs_q = 0, cs_other = 0;
    longint f_alloc = 0, f_lat = 0;
    longint f_t [$];
    logic [5:0] f_tail_q = 6'd0;
    always_ff @(posedge clk) f_tail_q <= dut.u_tex.g_path[0].u_cache.ft_tail;
    always_ff @(posedge clk) if (!rst) begin
        if (dut.u_tex.g_path[0].sk_v && !dut.u_tex.g_path[0].c_in_ready) begin
            c_stall <= c_stall + 1;
            if (dut.state == dut.S_TEND) c_stall_tend <= c_stall_tend + 1;
            if (dut.u_tex.g_path[0].u_cache.v4 && dut.u_tex.g_path[0].u_cache.miss4 != 8'd0) cs_alloc <= cs_alloc + 1;
            else if (dut.u_tex.g_path[0].u_cache.v4 && !dut.u_tex.g_path[0].u_cache.q_room) cs_q <= cs_q + 1;
            else cs_other <= cs_other + 1;
        end
        // fill latency: allocation (table tail moves) to completion
        if (dut.u_tex.g_path[0].u_cache.c_v && f_t.size() > 0) begin f_lat <= f_lat + (cyc - f_t[0]); void'(f_t.pop_front()); f_alloc <= f_alloc + 1; end
        if (dut.u_tex.g_path[0].u_cache.ft_tail != f_tail_q) f_t.push_back(cyc);
        if (dut.u_tex.g_path[0].sk_v && dut.u_tex.g_path[0].c_in_ready) c_busy <= c_busy + 1;
    end
    // the sequencer's own steps while the walker has nothing: record fetch, state, level bases
    longint idle_rec = 0, idle_snap = 0;
    always_ff @(posedge clk) if (!rst && dut.w_idle && dut.s_idle) begin
        if (dut.state == dut.S_REC || dut.state == dut.S_ENTRY || dut.state == dut.S_TILE) idle_rec <= idle_rec + 1;
        if (dut.state == dut.S_SNAP || dut.state == dut.S_SNAP_WR || dut.state == dut.S_LVL || dut.state == dut.S_SNAP_SLOT)
            idle_snap <= idle_snap + 1;
    end
    // waiting for the next record's start: why
    longint rl_prep = 0, rl_walk = 0, rl_step = 0, st_cred = 0, st_tex = 0, run_cyc = 0;
    always_ff @(posedge clk) if (!rst && dut.state != 0) begin
        run_cyc <= run_cyc + 1;
        if (dut.state == dut.S_REC_LOAD) begin
            if (!dut.prep_done_seen) rl_prep <= rl_prep + 1;
            else if (!dut.w_ready) rl_walk <= rl_walk + 1;
            else if (!dut.s_ready) rl_step <= rl_step + 1;
        end
        if (dut.tex_qfull) st_tex <= st_tex + 1;
        else if (dut.stall) st_cred <= st_cred + 1;
    end

    // ---- test ----
    initial begin
        int fd, rc, n, errors, w, h, stride, nrec, ntiles, ef;
        logic [31:0] da, fbb;
        logic [28:0] a;
        logic [63:0] v;
        fd = $fopen("info.txt", "r");
        rc = $fscanf(fd, "%h %h %d %d %d %d %d", da, fbb, w, h, stride, nrec, ntiles);
        $fclose(fd);
        fd = $fopen("mem.txt", "r");
        n = 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h", a, v);
            if (rc != 2) break;
            mem[a] = v; n++;
        end
        $fclose(fd);
        $display("image: %0d words, framebuffer %0dx%0d at %h, %0d tiles, %0d records", n, w, h, fbb, ntiles, nrec);
        desc_addr = da;
        if (!$value$plusargs("busy=%d", busy_pct)) busy_pct = 25;
        $display("DDR waitrequest %0d %%", busy_pct);
        repeat (4) @(posedge clk); #1;
        rst <= 0;
        repeat (2) @(posedge clk); #1;
        start <= 1; @(posedge clk); #1; start <= 0;
        while (!done) @(posedge clk);
        repeat (4) @(posedge clk);
        // compare
        errors = 0;
        ef = $fopen("errors.txt", "w");
        fd = $fopen("expect.txt", "r");
        n = 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h", a, v);
            if (rc != 2) break;
            if (rd64(a) !== v) begin
                if (errors < 10) $display("ERROR: word %h (byte %h): got %016x expected %016x", a, {a, 3'b000}, rd64(a), v);
                $fdisplay(ef, "%h", a);
                errors++;
            end
            n++;
        end
        $fclose(fd);
        $fclose(ef);
        v = rd64(29'((da + 32'h40) >> 3));
        if (v[31:0] != 32'h600D_F00D) begin
            $display("ERROR: fence not written (%016x)", v); errors++;
        end
        $display("%0d tiles, %0d record references, %0d pixels written, %0d cycles", stat_tiles, stat_records, stat_pixels, stat_cycles);
        $display("%0d framebuffer words compared, %0d differ", n, errors);
        if ($test$plusargs("states"))
            for (int i = 1; i < 32; i++) if (st_cyc[i] != 0) $display("  state %2d: %0d cycles", i, st_cyc[i]);
        if ($test$plusargs("states"))
            $display("  drains: %0d cycles with the walker busy, %0d behind it; %0d snapshots", dr_busy, dr_tail, n_snap);
        if ($test$plusargs("states"))
            $display("  tile buffers: a tile start waited %0d clocks for its buffer; resolve %0d clocks, %0d reads, %0d refused; walker and stepper idle %0d clocks",
                     buf_wait, rs_cyc, rs_reads, rs_refused, fe_idle);
        if ($test$plusargs("states"))
            $display("  walker: %0d quads, %0d rejected; %0d after a row end, %0d rejected before the row's first quad inside",
                     wk_q, wk_rej, wk_after_end, wk_left);
        if ($test$plusargs("states"))
            $display("  state changes: %0d, %0d to the state the other slot holds; slot waits <16 %0d, <64 %0d, <256 %0d, <1024 %0d, more %0d",
                     sc_n, sc_other, sc_w[0], sc_w[1], sc_w[2], sc_w[3], sc_w[4]);
        if ($test$plusargs("states"))
            $display("  record start waits: prep %0d, walker %0d, stepper %0d; stepper stalled: texture queue %0d, credits %0d (of %0d)",
                     rl_prep, rl_walk, rl_step, st_tex, st_cred, run_cyc);
        if ($test$plusargs("states"))
            $display("  front end: %0d records, %0d quads taken (%0d empty, %0d covered pixels), %0d rows emitted (%0d without a covered pixel), walker held %0d clocks",
                     recs_loaded, wq, wq_empty, quad_px, rows_em, rows_empty, hold_cyc);
        if ($test$plusargs("states"))
            $display("  walker and stepper idle during: record fetch %0d, state %0d; texture cache misses %0d",
                     idle_rec, idle_snap, dut.tex_misses);
        if ($test$plusargs("states"))
            $display("  texture cache: %0d passes taken, %0d clocks a pass waited (%0d of them at tile ends)",
                     c_busy, c_stall, c_stall_tend);
        if ($test$plusargs("states"))
            $display("  cache waits: allocation %0d, queue full %0d, other %0d; %0d fills, %0d clocks each on average",
                     cs_alloc, cs_q, cs_other, f_alloc, (f_alloc > 0) ? f_lat / f_alloc : 0);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
    int rin [2], rout [2], qpush, pgrows, emits, r0, r1, dbl0, orphan1, qpix [2], epix [2];
    int takes = 0, prows = 0, rstarts = 0, mism = 0, qmax = 0, qfull_n = 0;
    always @(posedge clk) begin
        if (dut.u_tex.qf_count > qmax) qmax = dut.u_tex.qf_count;
        if (dut.tex_qfull) qfull_n++;
    end
    logic [7:0] exp_rows [$];
    initial begin rin = '{0, 0}; rout = '{0, 0}; qpush = 0; pgrows = 0; emits = 0; r0 = 0; r1 = 0; dbl0 = 0;
                  orphan1 = 0; qpix = '{0, 0}; epix = '{0, 0}; end
    always @(posedge clk) begin
        if (dut.u_tex.in_v) begin
            for (int l = 0; l < 2; l++) if (dut.u_tex.in_cov[l] != 0) rin[l]++;
            if (!dut.u_tex.in_row) begin r0++; if (dut.u_tex.h_v) dbl0++; end else begin r1++; if (!dut.u_tex.h_v) orphan1++; end
        end
        for (int l = 0; l < 2; l++) if (dut.u_tex.out_v[l]) rout[l]++;
        if (dut.u_tex.qf_wr) qpush++;
        if (dut.u_tex.in_v && (dut.u_tex.in_cov[0] != 0 || dut.u_tex.in_cov[1] != 0))
            ;
        if (dut.u_tex.qf_wr && dut.u_tex.qf_din[dut.u_tex.QW-3 -: 2] != 0)
            ;

        if (dut.u_tex.qf_wr)
            for (int r = 0; r < 2; r++) for (int l = 0; l < 2; l++)
                if (dut.u_tex.qf_din[dut.u_tex.RW*r + dut.u_tex.LW*l +: 4] != 0) qpix[l]++;
        if (dut.u_tex.rf_wr) for (int l = 0; l < 2; l++) if (dut.u_tex.rf_din[dut.u_tex.LW*l +: 4] != 0) pgrows++;
        if (dut.u_tex.qf_pop) begin takes++; prows += $countones(dut.u_tex.present); end
        if (dut.u_tex.qf_wr) begin
            for (int r = 0; r < 2; r++)
                if (dut.u_tex.qf_din[dut.u_tex.QW-3 -: 2] & (2'b01 << r))
                    exp_rows.push_back({dut.u_tex.qf_din[dut.u_tex.RW*r + dut.u_tex.LW +: 4], dut.u_tex.qf_din[dut.u_tex.RW*r +: 4]});
        end
        if (dut.u_tex.rf_wr) begin
            logic [7:0] got;
            got = {dut.u_tex.rf_din[dut.u_tex.LW +: 4], dut.u_tex.rf_din[0 +: 4]};
            if (exp_rows.size() > 0) begin
                if (exp_rows[0] != got && mism < 8) begin
                    $display("%0d: row %0d started with cov %h, pushed %h (pg_row %0d, present %b)", $time/10, rstarts, got, exp_rows[0],
                             dut.u_tex.pg_ri, dut.u_tex.present);
                    mism++;
                end
                void'(exp_rows.pop_front());
            end
            rstarts++;
        end
        if (dut.u_tex.e_v) emits++;
        if (dut.u_tex.e_v) for (int l = 0; l < 2; l++) if (dut.u_tex.e_row[dut.u_tex.LW*l +: 4] != 0) epix[l]++;
    end
    initial begin
        longint tmo;
        if (!$value$plusargs("timeout=%d", tmo)) tmo = 2_000_000;   // clocks
        #(tmo * 10);
        $display("tex: pixels in %0d %0d out %0d %0d, rows 0/1 %0d %0d (row 0 over a held row 0: %0d, row 1 alone %0d), quads %0d, row emits %0d, emitted pixels %0d %0d, quad pixels %0d %0d, row-start pixels %0d",
                 rin[0], rin[1], rout[0], rout[1], r0, r1, dbl0, orphan1, qpush, emits, epix[0], epix[1], qpix[0], qpix[1], pgrows);
        $display("tex: quads taken %0d, present rows %0d, rows started %0d, quad FIFO max %0d, qfull clocks %0d", takes, prows, rstarts, qmax, qfull_n);
        $display("ERROR: timeout: state %0d, tiles %0d, records %0d, credits %0d %0d, prep_done_seen %0d, tex idle %0d, qf %0d pg %0d h %0d",
                 dut.state, stat_tiles, stat_records, dut.cnt[0], dut.cnt[1], dut.prep_done_seen, dut.tex_idle,
                 dut.u_tex.qf_v, dut.u_tex.pg_inrow, dut.u_tex.h_v);
        $finish;
    end
endmodule
