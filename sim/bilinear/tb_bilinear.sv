`timescale 1ns/1ps
module tb_bilinear;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [31:0] t00 = 0, t10 = 0, t01 = 0, t11 = 0, result;
    logic [7:0]  fu = 0, fv = 0;
    bilinear dut (.clk(clk), .t00(t00), .t10(t10), .t01(t01), .t11(t11), .fu(fu), .fv(fv), .result(result));

    logic three_point = 0;
    wire [31:0] filtered;
    tex_filter selectable (.clk, .three_point, .t00, .t10, .t01, .t11, .fu, .fv, .result(filtered));
    logic [63:0] exp_q [$];
    int errors = 0, checked = 0;

    initial begin
        int fd, rc;
        logic [31:0] a, b, c, d, r;
        logic [7:0] u, v;
        logic [63:0] expv;
        logic [31:0] expected;
        logic mode;
        int lat = 0;
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: no vectors.txt"); $finish; end
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h", a, b, c, d, u, v, r, mode, expected);
            if (rc != 9) break;
            three_point <= mode;
            t00 <= a; t10 <= b; t01 <= c; t11 <= d; fu <= u; fv <= v;
            exp_q.push_back({r, expected});
            @(posedge clk); #1;
            lat++;
            if (lat >= 6) begin
                expv = exp_q.pop_front();
                if ({result, filtered} !== expv) begin
                    if (errors < 10) $display("ERROR: vector %0d: got %016x expected %016x", checked, {result, filtered}, expv);
                    errors++;
                end
                checked++;
            end
        end
        // drain the rest of the queue
        while (exp_q.size() != 0) begin
            @(posedge clk); #1;
            expv = exp_q.pop_front();
            if ({result, filtered} !== expv) begin
                if (errors < 10) $display("ERROR: vector %0d: got %016x expected %016x", checked, {result, filtered}, expv);
                errors++;
            end
            checked++;
        end
        $display("%0d vectors checked", checked);
        if (!checked || errors) $fatal(1, "%0d errors in %0d vectors", errors, checked);
        $display("PASS");
        $finish;
    end
endmodule
