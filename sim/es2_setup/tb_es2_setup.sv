// From draws to records as the profile sets them: vertex fetch, setup unit, binner and the record reader, on one memory, against
// the model. The bench plays the command processor. What the reader gives is the tile lists with every word of every
// record, so nothing in between is looked at.
`timescale 1ns/1ps
module tb_es2_setup;
    localparam logic [31:0] BIN = 32'h3200_0000;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    logic [63:0] mem [logic [28:0]], init [0:524287]; logic [319:0] draws [0:1023]; logic [67:0] want [0:2097151];
    int ndraws, width, height, ntri, nculled, bad = 0;

    bit fast = 0; initial fast = $test$plusargs("fast");     // +fast: a memory without waits
    // ---- memory: reads of two units, writes of one; random wait requests and pauses, 12 clocks at least
    logic v_rd, v_ready = 0, r_rd, r_ready = 0, b_we, busy = 0; logic [28:0] v_addr, r_addr, b_addr, wa;
    logic [7:0] v_bcnt, r_bcnt, b_bcnt, b_be; logic [63:0] v_dout = '0, r_dout = '0, b_din;
    logic [36:0] vq [$], rq [$]; int vw = 0, rw = 0, wn = 0;
    function automatic logic [63:0] rd(input logic [28:0] a); return mem.exists(a) ? mem[a] : 64'd0; endfunction
    always @(posedge clk) begin
        busy <= !fast && $urandom_range(3) == 0; v_ready <= 1'b0; r_ready <= 1'b0;
        if (b_we && !busy) begin
            logic [28:0] a; logic [63:0] x;
            a = wn == 0 ? b_addr : wa; x = rd(a);
            for (int b = 0; b < 8; b++) if (b_be[b]) x[8*b +: 8] = b_din[8*b +: 8];
            mem[a] = x; wa = a + 29'd1; wn = wn == 0 ? int'(b_bcnt) - 1 : wn - 1;
        end
        if (v_rd && !busy) begin if (vq.size() == 0) vw = 12; vq.push_back({v_bcnt, v_addr}); end
        if (vw > 0) vw--;
        else if (vq.size() > 0 && (fast || $urandom_range(3) != 0)) begin
            v_ready <= 1'b1; v_dout <= rd(vq[0][28:0]); vq[0] = {vq[0][36:29] - 8'd1, vq[0][28:0] + 29'd1};
            if (vq[0][36:29] == 8'd0) void'(vq.pop_front());
        end
        if (r_rd && !busy) begin if (rq.size() == 0) rw = 12; rq.push_back({r_bcnt, r_addr}); end
        if (rw > 0) rw--;
        else if (rq.size() > 0 && $urandom_range(3) != 0) begin
            r_ready <= 1'b1; r_dout <= rd(rq[0][28:0]); rq[0] = {rq[0][36:29] - 8'd1, rq[0][28:0] + 29'd1};
            if (rq[0][36:29] == 8'd0) void'(rq.pop_front());
        end
    end

    // ---- the units
    logic d_valid = 0, d_ready, vw_valid, vw_ready, f_idle, s_idle, b_idle, rec_valid, rec_release, st_tri, st_discard;
    logic [31:0] d_vbase, d_count, d_ibase, vw_data, pof, pou, smin, smax, table_base; logic [5:0] n;
    logic [2:0] cull, clr_mask; logic [15:0] state; logic [1:0] rec_slot; logic [8:0] rd_addr; logic [63:0] rd_data;
    logic clr_valid = 0, clr_ready, fe_req = 0, fe_done, overflow; logic [11:0] cx0, cy0, cx1, cy1;
    vtx_fetch #(.COMPS(32)) u_f (.clk, .rst, .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt(n),
        .m_rd(v_rd), .m_addr(v_addr), .m_bcnt(v_bcnt), .m_busy(busy), .m_dout(v_dout), .m_dout_ready(v_ready),
        .vw_valid, .vw_ready, .vw_data, .idle(f_idle));
    setup_unit u_s (.clk, .rst, .vw_valid, .vw_ready, .vw_data, .ctx_flags(3'd0), .ctx_fmt(n), .ctx_sx0(smin[15:0]),
        .ctx_sy0(smin[31:16]), .ctx_sx1(smax[15:0]), .ctx_sy1(smax[31:16]), .ctx_cull(cull), .ctx_pof(pof), .ctx_pou(pou),
        .ctx_fbw(12'(width)), .ctx_fbh(12'(height)), .ctx_state(state), .rec_valid, .rec_slot, .rec_release,
        .rd_addr, .rd_data, .idle(s_idle), .st_tri, .st_discard);
    binner #(.COMPS(32)) u_b (.clk, .rst, .bin_base(BIN), .bin_lines(22'h40000), .tiles_x(7'((width + 31) / 32)),
        .tiles_y(7'((height + 31) / 32)), .rec_valid, .rec_slot, .rec_release, .rd_addr, .rd_data,
        .clr_valid, .clr_ready, .clr_x0(cx0), .clr_y0(cy0), .clr_x1(cx1), .clr_y1(cy1), .clr_mask, .clr_state(state),
        .fe_req, .fe_done, .table_base, .ovf_clear(1'b0), .m_we(b_we), .m_addr(b_addr), .m_bcnt(b_bcnt), .m_din(b_din),
        .m_be(b_be), .m_busy(busy), .idle(b_idle), .overflow, .st_records(), .st_refs(), .st_skips());

    // ---- the record reader, against the list
    logic start = 0, c_v, c_pop, d_v, d_pop, s_v, s_pop = 0; logic [1:0] c_kind; logic [6:0] c_tx, c_ty; logic [3:0] c_lines;
    logic [191:0] d_out, s_out; int at = 0, left = 0, sg = 0, seen = 0; logic ended = 0, pace = 0;
    tile_fetch #(.SNAP_GROUPS(10), .SNAP_BYTES(256)) u_r (.clk, .rst, .start, .table_base, .tiles_x(16'((width + 31) / 32)),
        .tiles_y(16'((height + 31) / 32)), .state_base(32'h3100_0000), .m_rd(r_rd), .m_addr(r_addr), .m_bcnt(r_bcnt),
        .m_busy(busy), .m_dout(r_dout), .m_dout_ready(r_ready), .c_v, .c_pop, .c_kind, .c_tx, .c_ty, .c_lines,
        .d_v, .d_pop, .d_out, .s_v, .s_pop, .s_out);
    logic [15:0] states [$]; int p;             // p: at, within a clock
    // a command, then the groups of its record. The list has a snapshot between the two
    wire want_snap = want[at][67:64] == 4'd7;
    assign c_pop = c_v && pace && want[at][67:64] < 4'd4;
    assign d_pop = d_v && pace && want[at][67:64] == 4'd4;
    task automatic check(input logic [67:0] got);
        if (got !== want[p]) begin if (bad < 8) $display("word %0d: %h, not %h", p, got, want[p]); bad++; end
        p++;
    endtask
    always @(posedge clk) begin
        pace <= seen > 3000 ? $urandom_range(1) == 0 : $urandom_range(15) == 0;
        p = at;
        if (want_snap) begin states.push_back(want[p][15:0]); p++; end
        if (c_pop) begin
            check({2'b00, c_kind, c_kind == 2'd0 ? {46'd0, c_tx, c_ty, 4'd0} : {60'd0, c_lines}});
            if (c_kind == 2'd3) ended <= 1'b1;
        end
        if (d_pop) begin
            seen++;
            for (int i = 0; i < 3; i++) if (i == 0 || want[p][67:64] == 4'(4 + i)) check({4'(4 + i), d_out[64*i +: 64]});
        end
        at <= p;
        // the reader is ahead with them: a snapshot is taken once its record was
        s_pop <= s_v && $urandom_range(3) == 0 && !s_pop && states.size() > 0;
        if (s_pop) begin
            if (sg == 0 && states.size() == 0) begin $display("a snapshot too many"); bad++; end
            for (int i = 0; i < 3; i++) if (states.size() > 0 && s_out[64*i +: 64] !== {32'(states[0]), 32'(3 * sg + i)}) begin
                if (bad < 8) $display("snapshot %0d, word %0d: %h", states[0], 3 * sg + i, s_out[64*i +: 64]); bad++;
            end
            sg = sg + 1; if (sg == 10) begin sg = 0; void'(states.pop_front()); end
        end
    end
    // a unit that hangs would never let the loops below end
    int still = 0, tlast = 0;
    always @(posedge clk) begin
        still <= tris != tlast || t0 == 0 || start || seen != 0 ? 0 : still + 1; tlast <= tris;
        if (still == 200000) begin
            $display("no triangle for %0d clocks: setup in state %0d (word %0d of corner %0d), waits to start %b, program %b holds %0d, slots %0d %0d %0d, binner in state %0d",
                still, u_s.u_int.st, u_s.u_int.k, u_s.u_int.v, u_s.u_int.h_v, u_s.fp_busy, u_s.u_fp.held, u_s.p_alloc, u_s.p_done, u_s.p_rel, u_b.st);
            $fatal;
        end
    end
    int tris = 0, disc = 0, t0 = 0, t = 0;
    always @(posedge clk) begin tris += int'(st_tri); disc += int'(st_discard); t++; end

    initial begin
        int fd;
        fd = $fopen("info.txt", "r"); void'($fscanf(fd, "%d %d %d %d %d", ndraws, width, height, ntri, nculled));
        $readmemh("mem.hex", init); $readmemh("draws.hex", draws);
`ifdef BINNER_TILE_TEST
        $readmemh("want1.hex", want);
`else
        $readmemh("want0.hex", want);
`endif
        for (int i = 0; i < 524288 && !$isunknown(init[i]); i++) mem[29'(i)] = init[i];
        for (int i = 0; i < 256; i++) for (int k = 0; k < 32; k++) mem[29'(32'h3100_0000 >> 3) + 29'(32 * i + k)] = {32'(i), 32'(k)};
        repeat (5) @(posedge clk); #1; rst = 0; repeat (3000) @(posedge clk); #1;
        t0 = t;
        for (int i = 0; i < ndraws; i++) begin
            logic [9:0][31:0] d; d = draws[i];
            if (d[9][0]) begin                              // a clear waits until setup is empty, and the draws before are binned
                while (!(f_idle && s_idle)) begin @(posedge clk); #1; end
                {cy0, cx0} = {d[8][27:16], d[8][11:0]}; {cy1, cx1} = {d[7][27:16], d[7][11:0]}; clr_mask = d[6][2:0];
                state = d[0][15:0]; clr_valid = 1; @(negedge clk); while (!clr_ready) @(negedge clk); @(posedge clk); #1; clr_valid = 0;
            end else begin
                while (!d_ready) begin @(posedge clk); #1; end
                // as the command processor: the context of a draw is set once the fetch has ended the one before
                n = d[9][13:8]; {d_vbase, d_count, d_ibase, smin, smax} = d[8:4]; cull = d[3][2:0]; pof = d[2]; pou = d[1];
                state = d[0][15:0]; d_valid = 1; @(posedge clk); #1; d_valid = 0; @(posedge clk); #1;
            end
        end
        while (!(f_idle && s_idle && b_idle)) begin @(posedge clk); #1; end
        t0 = t - t0;
        fe_req = 1; while (!fe_done) begin @(posedge clk); #1; end fe_req = 0; @(posedge clk); #1;
        start = 1; @(posedge clk); #1; start = 0;
        for (int i = 0; i < 20000000 && !ended; i++) @(posedge clk);
        for (int i = 0; i < 20000 && states.size() != 0; i++) @(posedge clk);       // the bench takes them slowly
        repeat (500) @(posedge clk);
        if (!ended || states.size() != 0) begin $display("the reader did not end (%b): word %0d, %0d snapshots missing", ended, at, states.size()); bad++; end
        if (tris != ntri || disc != nculled || overflow) begin $display("%0d triangles, %0d discarded", tris, disc); bad++; end
        $display("setup: %0d draws, %0d triangles, %0d culled, %0d clocks, %0d words of records read, %0d wrong", ndraws, ntri, nculled, t0, at, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
