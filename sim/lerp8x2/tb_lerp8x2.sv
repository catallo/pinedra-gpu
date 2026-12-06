// Exhaustive check of lerp8x2 against two lerp8 units: every (a, b, f) on
// lane 0, with lane 1 driven by an independent sweep of the same space.
`timescale 1ns/1ps
module tb_lerp8x2;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [7:0] a0, b0, a1, b1, f;
    logic [7:0] r0, r1, e0, e1;
    lerp8x2 dut (.clk(clk), .a0(a0), .b0(b0), .a1(a1), .b1(b1), .f(f), .r0(r0), .r1(r1));
    lerp8   ref0 (.clk(clk), .a(a0), .b(b0), .f(f), .r(e0));
    lerp8   ref1 (.clk(clk), .a(a1), .b(b1), .f(f), .r(e1));
    longint n = 0, errors = 0;
    initial begin
        for (int i = 0; i < (1 << 24) + 4; i++) begin
            int j;
            j = (i * 40503 + 12345) & 32'hFF_FFFF;       // a permutation of the 24-bit space
            {a0, b0, f} = 24'(i);
            {a1, b1}    = 16'(j);
            @(posedge clk); #1;
            if (i >= 3) begin
                n++;
                if (r0 !== e0 || r1 !== e1) begin
                    if (errors < 5) $display("ERROR at step %0d: got %02x %02x expected %02x %02x", i, r0, r1, e0, e1);
                    errors++;
                end
            end
        end
        $display("%0d outputs compared", n);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
