// SPDX-License-Identifier: GPL-3.0-or-later
//
// rtl/mister/hornet_sdram.sv against a reference memory, on the 128 MB chip model
// (sim/common/sdram_chip_model_128.sv): a download of two windows (character RAM, the SHARC's RAM at
// 0x1400000), then ports A, B and C at once with random traffic of the board's kinds: port A
// byte-enabled writes to character RAM, single and in runs; port B read streams and writes; port C
// tile-row reads (four words) of character RAM. Every read is checked; a port C read may return the
// value from before or after a port A write that overlaps it, or that was still queued (acknowledged,
// at most five) when it was asked for. At the end port C reads all of the
// character RAM window back.
//
//     scripts/run_verilator.sh sdram_tb [+seed=N] [+ops=N] [+only=a]

`timescale 1ns/1ps

module tb_sdram;

logic clk_mem = 0;
wire  clk;
always #7.8125 clk_mem = !clk_mem;                      // 64 MHz: the core runs the controller at clk
assign clk = clk_mem;

logic        init = 1, reset = 1, flush = 0;
logic [2:0]  b_left = 3'd0;
wire  [15:0] SDRAM_DQ;
logic [12:0] SDRAM_A;
logic [1:0]  SDRAM_BA;
logic        SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS, SDRAM_CLK, SDRAM_CKE;

logic        a_req = 0, a_ack;
logic [18:0] a_addr = 0;
logic [3:0]  a_be = 0;
logic [31:0] a_wdata = 0;
logic        b_req = 0, b_we = 0, b_ack;
logic [22:0] b_addr = 0;
logic [31:0] b_wdata = 0, b_rdata;
logic        c_req = 0, c_ack;
logic [18:0] c_addr = 0;
logic [127:0] c_rdata;
logic        d_we = 0, d_ready;
logic [25:0] d_addr = 0;
logic [15:0] d_din = 0;

hornet_sdram dut (.*);
sdram_chip_model_128 chip (.clk(SDRAM_CLK), .SDRAM_DQ, .SDRAM_A, .SDRAM_BA, .SDRAM_nCS, .SDRAM_nWE,
                           .SDRAM_nRAS, .SDRAM_nCAS);

// the windows, in SDRAM word addresses (byte >> 2)
localparam int CHR0  = 32'h040_0000, CHR_N = 8192;      // 0x1000000 >> 2
localparam int BR0   = 32'h090_0000, BR_N  = 8192;      // port B region 1 = (0x2000000 >> 2) + 1M words

logic [31:0] ref_m [int];
int errors = 0, nops = 3000, seed = 1;
string only = "abc";                                   // +only=: the ports that run
longint n_a = 0, n_b = 0, n_c = 0, t_a = 0, t_b = 0, t_c = 0;   // accesses, clocks waiting

function automatic bit has(input string s, input string c);
    for (int i = 0; i < s.len(); i++) if (s.substr(i, i) == c) return 1;
    return 0;
endfunction

function automatic logic [31:0] merge(input logic [31:0] o, input logic [31:0] n, input logic [3:0] be);
    for (int k = 0; k < 4; k++) if (be[k]) o[8*k +: 8] = n[8*k +: 8];
    return o;
endfunction

task automatic dl_word(input int w, input logic [31:0] v);
    for (int h = 0; h < 2; h++) begin
        @(negedge clk);
        while (!d_ready) @(negedge clk);
        d_we = 1; d_addr = 26'(2 * w + h); d_din = h ? v[15:0] : v[31:16];
        @(negedge clk);
        d_we = 0;
    end
endtask

int          qa_w [5] = '{-1, -1, -1, -1, -1};               // the last five port A writes: word, value before
logic [31:0] qa_old [5];
bit          final_pass = 0;                               // the queue is empty: exact values

task automatic a_op(input logic [18:0] ad, input logic [3:0] be, input logic [31:0] wd);
    int w;
    w = CHR0 + int'(ad);
    @(negedge clk);
    a_req = 1; a_addr = ad; a_be = be; a_wdata = wd;
    @(negedge clk);
    while (!a_ack) begin @(negedge clk); t_a++; end
    a_req = 0;
    qa_w[n_a % 5] = w; qa_old[n_a % 5] = ref_m.exists(w) ? ref_m[w] : 0;
    ref_m[w] = merge(ref_m.exists(w) ? ref_m[w] : 0, wd, be);
    n_a++;
endtask

task automatic b_op(input logic we, input logic [22:0] ad, input logic [31:0] wd);
    int w;
    logic [31:0] exp;
    w = 32'h080_0000 + int'(ad);
    @(negedge clk);
    b_req = 1; b_we = we; b_addr = ad; b_wdata = wd;
    @(negedge clk);
    while (!b_ack) begin @(negedge clk); t_b++; end
    b_req = 0;
    if (we) ref_m[w] = wd;
    else begin
        exp = ref_m.exists(w) ? ref_m[w] : 32'h0;
        if (b_rdata !== exp) begin
            errors++;
            if (errors < 20) $display("B read %06X: %08X, expected %08X at %t", ad, b_rdata, exp, $time);
        end
    end
    n_b++;
endtask

task automatic c_op(input logic [18:0] ad);
    // a row of four words
    int w, sw [5];
    logic [31:0] prev [4], so [5];
    w = CHR0 + int'({ad[18:2], 2'b00});
    @(negedge clk);
    for (int k = 0; k < 4; k++) prev[k] = ref_m.exists(w + k) ? ref_m[w + k] : 32'h0;
    for (int q = 0; q < 5; q++) begin sw[q] = qa_w[q]; so[q] = qa_old[q]; end
    c_req = 1; c_addr = ad;
    @(negedge clk);
    while (!c_ack) begin @(negedge clk); t_c++; end
    c_req = 0;
    for (int k = 0; k < 4; k++) begin
        logic [31:0] v;
        bit ok;
        v = c_rdata[32*k +: 32];
        ok = v === prev[k];
        if (!final_pass) begin
            ok |= v === (ref_m.exists(w + k) ? ref_m[w + k] : 32'h0);
            for (int q = 0; q < 5; q++) ok |= (sw[q] == w + k && v === so[q]) || (qa_w[q] == w + k && v === qa_old[q]);
        end
        if (!ok) begin
            errors++;
            if (errors < 20) $display("C read %05X word %0d: %08X, expected %08X at %t", ad, k, v, prev[k], $time);
        end
    end
    n_c++;
endtask

initial begin
    int r;
    if ($value$plusargs("seed=%d", seed)) ;
    if ($value$plusargs("ops=%d", nops)) ;
    if ($value$plusargs("only=%s", only)) ;
    r = $urandom(seed);
    repeat (20) @(posedge clk);
    init = 0;
    repeat (600) @(posedge clk);
    reset = 0;
    repeat (4) @(posedge clk);

    // download
    for (int i = 0; i < CHR_N; i++)  begin ref_m[CHR0 + i]  = $urandom; dl_word(CHR0 + i, ref_m[CHR0 + i]); end
    for (int i = 0; i < BR_N; i++)   begin ref_m[BR0 + i]   = $urandom; dl_word(BR0 + i, ref_m[BR0 + i]); end
    $display("download done at %t", $time);

    fork
        // port A
        for (int i = 0; i < (has(only, "a") ? nops : 0); i++) begin
            if ($urandom_range(0, 3) == 0) begin            // a run, as a character upload
                int s, n;
                s = $urandom_range(0, CHR_N - 32); n = $urandom_range(4, 32);
                for (int j = 0; j < n; j++) a_op(19'(s + j), 4'hF, $urandom);
            end else a_op(19'($urandom_range(0, CHR_N - 1)), 4'($urandom_range(1, 15)), $urandom);
        end
        // port B
        for (int i = 0; i < (has(only, "b") ? nops : 0); i++) begin
            int k;
            k = $urandom_range(0, 9);
            if (k < 6) begin                                // a stream
                int s, n;
                s = $urandom_range(0, BR_N - 80); n = $urandom_range(8, 64);
                for (int j = 0; j < n; j++) b_op(0, 23'(32'h10_0000 + s + j), 0);
            end else if (k < 8) b_op(0, 23'(32'h10_0000 + $urandom_range(0, BR_N - 1)), 0);
            else b_op(1, 23'(32'h10_0000 + $urandom_range(0, BR_N - 1)), $urandom);
        end
        // port C: tile rows, 16 words a tile, two words a row, rows of a few tiles repeated
        for (int i = 0; i < (has(only, "c") ? nops : 0); i++) begin
            int t0, row;
            t0 = $urandom_range(0, CHR_N / 16 - 8); row = $urandom_range(0, 7);
            for (int rr = row; rr < row + 3 && rr < 8; rr++)
                for (int t = t0; t < t0 + 6; t++)
                    c_op(19'(16 * t + 4 * (rr % 4)));
        end
    join
    repeat (200) @(posedge clk);                         // port A's queue drained
    final_pass = 1;
    for (int i = 0; i < CHR_N; i += 4) c_op(19'(i));

    $display("ops: A %0d, B %0d, C %0d; %0d errors", n_a, n_b, n_c, errors);
    $display("clocks an access after the first: A %0.2f, B %0.2f, C %0.2f",
             real'(t_a) / n_a, real'(t_b) / n_b, real'(t_c) / n_c);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
end

endmodule
