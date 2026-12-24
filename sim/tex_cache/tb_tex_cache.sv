// tb_tex_cache: texel words through the cache against the model's addressing.
`timescale 1ns/1ps
module tb_tex_cache;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic        in_valid = 0, in_ready, inval = 0, out_valid, out_ready = 0;
    logic [7:0]  in_use = 0;
    logic [25:0] in_line [8];
    logic [5:0]  in_off [8];
    logic [1:0]  in_bpp = 0, out_bpp;
    logic [63:0] in_pay = 0, out_pay;
    logic [31:0] out_word [8];
    logic [1:0]  out_byte [8];
    logic        m_rd, m_busy = 0, m_dout_ready = 0, idle;
    logic [28:0] m_addr;
    logic [7:0]  m_bcnt;
    logic [63:0] m_dout = 0;
    logic [31:0] st_pairs, st_misses;
    tex_cache #(.PW(64)) dut (.*);

    // DDR model
    logic [63:0] mem [logic [28:0]];
    typedef struct { logic [28:0] a; logic [7:0] n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int lat = 14, jit = 0;
    bit hold = 0;
    initial hold = $test$plusargs("hold");
    always_ff @(posedge clk) begin cyc <= cyc + 1; m_busy <= (($urandom % 100) < 25); end
    // how often the rare paths ran: a lookup in flight snooping an allocation of its line or
    // of a way of its set, a pair with several missing lines, no way free (busy), the fill table
    // or the queue full, the head waiting for its lines or for room at the output
    int cv_fwd = 0, cv_vic = 0, cv_multi = 0, cv_prep = 0, cv_ftfull = 0, cv_qfull = 0, cv_hwait = 0, cv_oroom = 0;
    logic [1:0] l4_q = 0;
    always_ff @(posedge clk) begin
        int nf, nv;
        nf = 0; nv = 0;
        l4_q <= 2'(dut.l4);
        if (dut.fire)
            for (int k = 0; k < 8; k++) begin
                if (dut.v1 && dut.bla_q[26*k +: 26] == dut.a_line) nf++;
                else if (dut.v1 && dut.bla_q[26*k +: 6] == dut.a_line[5:0]) nv++;
                if (dut.v2 && dut.ln2[k] == dut.a_line) nf++;
                else if (dut.v2 && dut.ln2[k][5:0] == dut.a_line[5:0]) nv++;
                if (dut.v3 && dut.ln3[k] == dut.a_line) nf++;
                else if (dut.v3 && dut.ln3[k][5:0] == dut.a_line[5:0]) nv++;
            end
        cv_fwd <= cv_fwd + nf; cv_vic <= cv_vic + nv;
        if (dut.fire && (dut.miss4 & ~dut.a_eq) != 8'd0) cv_multi <= cv_multi + 1;
        if (l4_q == 2'(dut.S_PREP) && dut.l4 == dut.S_PREP) cv_prep <= cv_prep + 1;
        if (dut.v4 && dut.l4 == dut.S_FIRE && !dut.fire) cv_ftfull <= cv_ftfull + 1;
        if (dut.v4 && !dut.q_room) cv_qfull <= cv_qfull + 1;
        if (dut.h_v && !dut.h_in) cv_hwait <= cv_hwait + 1;
        if (dut.h_v && dut.h_in && !dut.go) cv_oroom <= cv_oroom + 1;
    end
    // +jit=N: up to N clocks more per read (the reads still come back in order)
    always_ff @(posedge clk) if (m_rd && !m_busy) rq.push_back('{m_addr, m_bcnt, cyc + longint'(jit > 0 ? $urandom % (jit + 1) : 0)});
    initial forever begin
        @(posedge clk);
        if (rq.size() > 0) begin
            automatic rq_t r = rq.pop_front();
            while (cyc < r.t + lat) @(posedge clk);
            for (int i = 0; i < int'(r.n); i++) begin
                m_dout_ready <= 1; m_dout <= mem.exists(r.a + 29'(i)) ? mem[r.a + 29'(i)] : 64'd0; @(posedge clk);
            end
            m_dout_ready <= 0;
        end
    end

    // expected texels in order
    int          exp_bpp [$];
    logic [7:0]  exp_use [$];
    logic [31:0] exp_tex [$][8];
    int          sent = 0, got = 0, errors = 0;

    function automatic logic [31:0] texel(input logic [31:0] w, input logic [1:0] b, input logic [1:0] bpp);
        case (bpp)
            2'd0, 2'd3: return w;                      // 32 bpp, in blocks or in rows
            2'd1: return b[1] ? {16'd0, w[31:16]} : {16'd0, w[15:0]};
            default: return {24'd0, w[8*b +: 8]};
        endcase
    endfunction

    // acceptance as the cache sees it at the edge
    logic acc_q = 0;
    always @(posedge clk) acc_q <= in_valid && in_ready;
    // checker
    always @(posedge clk) begin
        if (out_valid && out_ready) begin
            for (int k = 0; k < 8; k++)
                if (exp_use[got][k] && texel(out_word[k], out_byte[k], $bits(out_bpp)'(exp_bpp[got])) !== exp_tex[got][k]) begin
                    if (errors < 10) $display("ERROR: pair %0d tap %0d: got %08x expected %08x (bpp class %0d)",
                                              got, k, texel(out_word[k], out_byte[k], $bits(out_bpp)'(exp_bpp[got])), exp_tex[got][k], exp_bpp[got]);
                    errors++;
                end
            if (out_pay !== 64'(got)) begin if (errors < 10) $display("ERROR: pair %0d payload %0d", got, out_pay); errors++; end
            got++;
        end
        // +hold: the output also stops for 150 clocks out of every 500, so the queue fills
        out_ready <= ($urandom % 8) != 0 && !(hold && (cyc % 500) < 150);
    end

    initial begin
        int fd, rc, n, b, u;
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
                logic [31:0] ex [8];
                rc = $fscanf(fd, "%d %h", b, u);
                for (int k = 0; k < 8; k++) begin
                    logic [25:0] l; logic [5:0] o; logic [31:0] t;
                    rc = $fscanf(fd, "%h %h %h", l, o, t);
                    in_line[k] <= l; in_off[k] <= o; ex[k] = t;
                end
                exp_bpp.push_back(b); exp_use.push_back(8'(u)); exp_tex.push_back(ex);
                in_valid <= 1; in_bpp <= $bits(in_bpp)'(b); in_use <= 8'(u); in_pay <= 64'(sent);
                do begin @(posedge clk); #1; end while (!acc_q);
                in_valid <= 0;
                sent++;
                if ($urandom % 4 == 0) begin repeat ($urandom % 3) @(posedge clk); #1; end
            end
        end
        while (got < sent) @(posedge clk);
        $display("%0d pairs, %0d misses, %0d errors, %0d cycles", got, st_misses, errors, cyc);
        $display("rare paths: snooped lines %0d, snooped ways %0d, several lines %0d, no way %0d, fill table full %0d, queue full %0d, head waits %0d, output full %0d",
                 cv_fwd, cv_vic, cv_multi, cv_prep, cv_ftfull, cv_qfull, cv_hwait, cv_oroom);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
    initial begin #50_000_000; $display("ERROR: timeout, sent %0d got %0d", sent, got); $finish; end
endmodule
