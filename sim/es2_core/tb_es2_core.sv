module tb_es2_core import sh_pkg::*; ();
    logic clk = 0; always #5 clk = ~clk;
    logic [73:0] prog [0:1023]; logic [95:0] uni [0:255]; logic [19:0] cfg [0:3]; logic [203:0] in [0:65535];
    logic [66:0] exp [0:65535]; logic [31:0] cn [0:2];
    logic rst = 1, cfg_half = 0, cfg_nar = 0, prog_we = 0, uni_we = 0, cfg_we = 0, in_v = 0, tr_v = 0;
    logic in_rdy, in_row, in_last, tq_v, tq_rdy, tq_row, out_v, out_row, idle;
    logic [9:0] prog_a, cfg_pc; logic [73:0] prog_d; logic [7:0] uni_a, cfg_u; logic [95:0] uni_d;
    logic [1:0] cfg_slot, in_slot, tq_slot, out_alive;
    logic [3:0] in_reg, in_cov; logic [1:0][95:0] in_d; logic [2:0] tq_samp;
    logic tq_bias; logic [1:0][95:0] tq_c; logic [1:0][31:0] tr_rgba, out_rgba;
    // some registers' rows come as texels beside a row that is not to stay (EARLY=1)
    int EARLY = 1; logic in_tex; logic [3:0] in_treg; logic [1:0][95:0] in_td, tr_d;
    assign in_treg = in_reg;
    generate for (genvar n = 0; n < 8; n++) begin : g_u8 u8_to_f24 u (.u(tr_rgba[n/4][8*(n%4) +: 8]), .f(tr_d[n/4][24*(n%4) +: 24])); end endgenerate
    logic vtx = 0, vo_row, v_done, v_free = 0; logic [1:0] vo_we; logic [3:0] vo_q, vo_dst, v_q; logic [1:0][95:0] vo_d;    // vertices: es2_top
    sh_core d (.*);

    // texture stub: one row every TEXC clocks, answers at least LATENCY later, in order
    int LATENCY = 40, TEXC = 1, GAP = 0, seed = 1, t = 0, tcd = 0;
    logic [63:0] rq [$]; int rt [$]; int lastrow = 1, lastt = 0;
    function automatic logic [31:0] tex(input logic b, input logic [2:0] sm, input logic [1:0] sl, input logic [3:0][23:0] c);
        logic [31:0] h;
        h = (({c[0], c[2][7:0]} * 32'h9E3779B1) ^ ({c[1], c[2][15:8]} * 32'h85EBCA6B) ^ ({c[3], c[2][23:16]} * 32'hC2B2AE35)) + {26'd0, b, sm, sl};
        return h ^ (h >> 15);
    endfunction
    int bad = 0, nout = 0, t0 = 0, j = 0;
    assign tq_rdy = tcd == 0;
    always @(posedge clk) begin
        t <= t + 1;
        if (tq_v && tq_rdy) begin
            int w; w = t + LATENCY + (GAP != 0 ? $urandom_range(GAP) : 0); if (w < lastt) w = lastt; lastt = w;
            rq.push_back({tex(tq_bias, tq_samp, tq_slot, tq_c[1]), tex(tq_bias, tq_samp, tq_slot, tq_c[0])}); rt.push_back(w);
            if (int'(tq_row) == lastrow) begin $display("texture rows out of step"); bad++; end
            lastrow = int'(tq_row); tcd <= TEXC - 1;
        end else if (tcd != 0) tcd <= tcd - 1;
        tr_v <= 0;
        if (rq.size() != 0 && rt[0] <= t) begin tr_v <= 1; tr_rgba <= rq.pop_front(); void'(rt.pop_front()); end
        if (out_v) begin
            if ({out_row, out_alive, out_rgba} !== exp[nout]) begin
                if (bad < 8) $display("row %0d: want %h got %h", nout, exp[nout], {out_row, out_alive, out_rgba});
                bad++;
            end
            nout++;
        end
    end
    initial begin
        void'($value$plusargs("latency=%d", LATENCY)); void'($value$plusargs("gap=%d", GAP));
        void'($value$plusargs("texc=%d", TEXC)); void'($value$plusargs("early=%d", EARLY));
        $readmemh("prog.hex", prog); $readmemh("uni.hex", uni); $readmemh("cfg.hex", cfg); $readmemh("count.hex", cn);
        $readmemh("in.hex", in); $readmemh("exp.hex", exp);
        repeat (4) @(posedge clk); #1; rst = 0;
        for (int i = 0; i < 1024; i++) begin
            prog_we = 1; prog_a = 10'(i); prog_d = prog[i]; uni_we = i < 256; uni_a = 8'(i); uni_d = uni[i % 256];
            cfg_we = i < 4; cfg_slot = 2'(i); {cfg_nar, cfg_half, cfg_pc, cfg_u} = cfg[i % 4]; @(posedge clk); #1;
        end
        prog_we = 0; uni_we = 0; cfg_we = 0; t0 = t;
        while (j < int'(cn[0])) begin
            in_v = GAP == 0 || $urandom_range(3) != 0; {in_last, in_slot, in_cov, in_row, in_reg, in_td} = in[j];
            in_tex = EARLY != 0 && (((j / 2) * 32'h9E3779B1) >> 13 & 32'd3) != 0; in_d = in_tex ? ~in_td : in_td;
            @(negedge clk); if (in_v && in_rdy) j++;
            @(posedge clk); #1;
        end
        in_v = 0;
        for (int i = 0; i < 200000 && nout < int'(cn[1]); i++) @(posedge clk);
        t0 = t - t0; repeat (50) @(posedge clk);
        if (nout != int'(cn[1])) begin $display("%0d rows came out of %0d", nout, cn[1]); bad++; end
        if (!idle) begin $display("not idle at the end"); bad++; end
        $display("core: %0d quads, %0d instructions, %0d clocks (%.1f a quad, ALU busy %.0f%%), %0d wrong",
                 cn[1] / 2, cn[2], t0,
                 2.0 * t0 / cn[1], 200.0 * cn[2] / t0, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
