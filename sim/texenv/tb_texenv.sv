`timescale 1ns/1ps
module tb_texenv;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [2:0]  mode = 0, cls = 0;
    logic [21:0] comb_rgb = 0, comb_a = 0, cfg_rgb, cfg_a;
    logic        valid_in = 0, valid_out;
    logic [31:0] ct = 0, cc = 0, cf = 0, cp = 0, result;
    texenv_cfg u_cfg (.clk, .mode, .cls, .comb_rgb, .comb_a, .cfg_rgb, .cfg_a);
    texenv dut (.clk, .valid_in, .ct, .cc, .cf, .cp, .cfg_rgb, .cfg_a, .valid_out, .result);
    logic [31:0] eq [$];
    int got = 0, errors = 0;
    logic [31:0] q_ct, q_cc, q_cf, q_cp;
    logic q_v = 0;
    always @(posedge clk) begin
        if (valid_out) begin
            if (result !== eq[got]) begin
                if (errors < 10) $display("ERROR: vector %0d: got %08x expected %08x", got, result, eq[got]);
                errors++;
            end
            got++;
        end
    end
    initial begin
        int fd, rc, m, c, n;
        logic [31:0] rr, ra, t, k, f, p, e;
        fd = $fopen("vectors.txt", "r");
        n = 0;
        forever begin
            rc = $fscanf(fd, "%d %d %h %h %h %h %h %h %h\n", m, c, rr, ra, t, k, f, p, e);
            if (rc != 9) break;
            // the configuration is one clock ahead of the data (texenv_cfg registers it)
            mode <= 3'(m); cls <= 3'(c); comb_rgb <= rr[21:0]; comb_a <= ra[21:0];
            @(posedge clk); #1;
            valid_in <= 1; ct <= t; cc <= k; cf <= f; cp <= p; eq.push_back(e);
            @(posedge clk); #1;
            valid_in <= 0;
            n++;
        end
        repeat (12) @(posedge clk);
        $display("%0d vectors, %0d results, %0d errors", n, got, errors);
        if (errors == 0 && got == n) $display("PASS"); else $display("FAIL");
        $finish;
    end
endmodule
