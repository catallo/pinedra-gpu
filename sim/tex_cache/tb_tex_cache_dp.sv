// tb_tex_cache_dp: texel words through the cache read twice a clock (tex_cache_dp), in groups of two
// pairs, against the model's addressing (vectors: gen_dp.py). As tb_tex_cache, with halves.
`timescale 1ns/1ps
module tb_tex_cache_dp;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic clk_2x = 1;                       // twice clk, edge on edge
    always #2.5 clk_2x = ~clk_2x;
    logic        in_valid = 0, in_ready, inval = 0, out_valid, out_ready = 0;
    logic [1:0]  in_hv = 0, out_hv;
    logic        in_ovl = 0;
    logic [15:0] in_use = 0;
    logic [25:0] in_line [16];
    logic [5:0]  in_off [16];
    logic [1:0]  in_bpp [2], out_bpp [2];
    logic [63:0] in_pay [2], out_pay [2];
    logic [31:0] out_word [16];
    logic [1:0]  out_byte [16];
    logic        m_rd, m_busy = 0, m_dout_ready = 0, idle;
    logic [28:0] m_addr;
    logic [7:0]  m_bcnt;
    logic [63:0] m_dout = 0;
    logic [31:0] st_pairs, st_misses;
    tex_cache_dp #(.PW(64)) dut (.*);

    // DDR model
    logic [63:0] mem [logic [28:0]];
    typedef struct { logic [28:0] a; logic [7:0] n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int lat = 14, jit = 0;
    bit hold = 0;
    initial hold = $test$plusargs("hold");
    always_ff @(posedge clk) begin cyc <= cyc + 1; m_busy <= (($urandom % 100) < 25); end
    // the rare paths, as tb_tex_cache's, and groups taken as two
    int cv_fwd = 0, cv_vic = 0, cv_multi = 0, cv_prep = 0, cv_ftfull = 0, cv_qfull = 0, cv_hwait = 0, cv_oroom = 0, cv_two = 0;
    logic [1:0] l4_q = 0;
    always_ff @(posedge clk) begin
        int nf, nv;
        nf = 0; nv = 0;
        l4_q <= 2'(dut.l4);
        if (dut.fire)
            for (int k = 0; k < 16; k++) begin
                if (dut.v1 && dut.bla_q[26*k +: 26] == dut.a_line) nf++;
                else if (dut.v1 && dut.bla_q[26*k +: 6] == dut.a_line[5:0]) nv++;
                if (dut.v2 && dut.ln2[k] == dut.a_line) nf++;
                else if (dut.v2 && dut.ln2[k][5:0] == dut.a_line[5:0]) nv++;
                if (dut.v3 && dut.ln3[k] == dut.a_line) nf++;
                else if (dut.v3 && dut.ln3[k][5:0] == dut.a_line[5:0]) nv++;
            end
        cv_fwd <= cv_fwd + nf; cv_vic <= cv_vic + nv;
        if (dut.fire && (dut.miss4 & ~dut.a_eq) != 16'd0) cv_multi <= cv_multi + 1;
        if (l4_q == 2'(dut.S_PREP) && dut.l4 == dut.S_PREP) cv_prep <= cv_prep + 1;
        if (dut.v4 && dut.l4 == dut.S_FIRE && !dut.fire) cv_ftfull <= cv_ftfull + 1;
        if (dut.v4 && !dut.q_room) cv_qfull <= cv_qfull + 1;
        if (dut.h_v && !dut.h_in) cv_hwait <= cv_hwait + 1;
        if (dut.h_v && dut.h_in && !dut.go) cv_oroom <= cv_oroom + 1;
        if (in_valid && dut.b_room && dut.two && !dut.acc_b) cv_two <= cv_two + 1;
    end
    always_ff @(posedge clk) if (m_rd && !m_busy) rq.push_back('{m_addr, m_bcnt, cyc + longint'(jit > 0 ? $urandom % (jit + 1) : 0)});
    initial forever begin
        @(posedge clk);
        if (rq.size() > 0) begin
            rq_t r = rq.pop_front();
            while (cyc < r.t + lat) @(posedge clk);
            for (int i = 0; i < int'(r.n); i++) begin
                m_dout_ready <= 1; m_dout <= mem.exists(r.a + 29'(i)) ? mem[r.a + 29'(i)] : 64'd0; @(posedge clk);
            end
            m_dout_ready <= 0;
        end
    end

    // expected halves in order: a group taken as two comes out as two, its A half first
    typedef struct { int h; int bpp; logic [7:0] use_; logic [31:0] tex [8]; longint pay; } half_t;
    half_t       exp_q [$];
    int          sent = 0, got = 0, errors = 0;

    function automatic logic [31:0] texel(input logic [31:0] w, input logic [1:0] b, input logic [1:0] bpp);
        case (bpp)
            2'd0, 2'd3: return w;
            2'd1: return b[1] ? {16'd0, w[31:16]} : {16'd0, w[15:0]};
            default: return {24'd0, w[8*b +: 8]};
        endcase
    endfunction

    logic acc_q = 0;
    always @(posedge clk) acc_q <= in_valid && in_ready;
    // checker: each output's halves against the expected ones, in order
    always @(posedge clk) begin
        if (out_valid && out_ready) begin
            for (int h = 0; h < 2; h++)
                if (out_hv[h]) begin
                    half_t e;
                    if (exp_q.size() == 0) begin
                        if (errors < 10) $display("ERROR: a half %0d out with none expected", h);
                        errors++;
                    end else begin
                        e = exp_q.pop_front();
                        if (e.h != h) begin
                            if (errors < 10) $display("ERROR: half %0d out, half %0d expected (payload %0d)", h, e.h, e.pay);
                            errors++;
                        end
                        for (int k = 0; k < 8; k++)
                            if (e.use_[k] && texel(out_word[8*h + k], out_byte[8*h + k], 2'(e.bpp)) !== e.tex[k]) begin
                                if (errors < 10) $display("ERROR: payload %0d half %0d tap %0d: got %08x expected %08x (bpp class %0d)",
                                                          e.pay, h, k, texel(out_word[8*h + k], out_byte[8*h + k], 2'(e.bpp)), e.tex[k], e.bpp);
                                errors++;
                            end
                        if (out_pay[h] !== 64'(e.pay)) begin
                            if (errors < 10) $display("ERROR: half %0d payload %0d, expected %0d", h, out_pay[h], e.pay);
                            errors++;
                        end
                        got++;
                    end
                end
        end
        out_ready <= ($urandom % 8) != 0 && !(hold && (cyc % 500) < 150);
    end

    initial begin
        int fd, rc, n, hv;
        string tag;
        logic [28:0] a; logic [63:0] v;
        void'($value$plusargs("lat=%d", lat));
        void'($value$plusargs("jit=%d", jit));
        fd = $fopen("vectors.txt", "r");
        repeat (3) @(posedge clk); #1 rst <= 0;
        forever begin
            rc = $fscanf(fd, "%s", tag);
            if (tag == "E" || rc != 1) break;
            if (tag == "M") begin
                rc = $fscanf(fd, "%d", n);
                for (int i = 0; i < n; i++) begin rc = $fscanf(fd, "%h %h", a, v); mem[a] = v; end
            end else if (tag == "I") begin
                while (got < sent) @(posedge clk);
                #1 inval <= 1; @(posedge clk); #1 inval <= 0;
                @(posedge clk); while (!idle) @(posedge clk);
                #1;
            end else begin
                logic [15:0] u16;
                logic        ovl;
                half_t       hh [2];
                rc = $fscanf(fd, "%d", hv);
                u16 = 0;
                for (int h = 0; h < 2; h++) begin
                    int b, u;
                    rc = $fscanf(fd, "%d %h", b, u);
                    hh[h].h = h; hh[h].bpp = b; hh[h].use_ = 8'(u); hh[h].pay = 64'(2 * sent + h);
                    for (int k = 0; k < 8; k++) begin
                        logic [25:0] l; logic [5:0] o; logic [31:0] t;
                        rc = $fscanf(fd, "%h %h %h", l, o, t);
                        in_line[8*h + k] <= l; in_off[8*h + k] <= o; hh[h].tex[k] = t;
                    end
                    in_bpp[h] <= 2'(b); in_pay[h] <= 64'(2 * sent + h);
                    u16[8*h +: 8] = 8'(u);
                end
                #0;
                // the halves' taps in use read a common set (as tex_unit finds it before its skid)
                ovl = 1'b0;
                for (int i = 0; i < 8; i++)
                    for (int j = 8; j < 16; j++)
                        if (hv == 3 && u16[i] && u16[j] && in_line[i][5:0] == in_line[j][5:0]) ovl = 1'b1;
                for (int h = 0; h < 2; h++) if ((hv >> h) & 1) exp_q.push_back(hh[h]);
                in_valid <= 1; in_hv <= 2'(hv); in_use <= u16; in_ovl <= ovl;
                do begin @(posedge clk); #1; end while (!acc_q);
                in_valid <= 0;
                sent++;
                if ($urandom % 4 == 0) begin repeat ($urandom % 3) @(posedge clk); #1; end
            end
        end
        while (exp_q.size() > 0) @(posedge clk);
        $display("%0d groups, %0d halves out, %0d misses, %0d errors, %0d cycles", sent, got, st_misses, errors, cyc);
        $display("rare paths: snooped lines %0d, snooped ways %0d, several lines %0d, no way %0d, fill table full %0d, queue full %0d, head waits %0d, output full %0d, groups as two %0d",
                 cv_fwd, cv_vic, cv_multi, cv_prep, cv_ftfull, cv_qfull, cv_hwait, cv_oroom, cv_two);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
    initial begin #80_000_000; $display("ERROR: timeout, sent %0d got %0d", sent, got); $finish; end
endmodule
