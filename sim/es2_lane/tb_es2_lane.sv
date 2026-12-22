module tb_es2_lane;
    localparam int N = 400000;
    logic clk = 0; always #5 clk = ~clk;
    logic [103:0] t [0:N-1]; logic [103:0] x; logic [23:0] r; int bad = 0;
    logic [6:1] fr;
    always_ff @(posedge clk) fr <= {fr[5:1], x[97]};
    f24_lane #(.FRAC(1'b1)) d (.clk, .op(x[102:100]), .sat(x[96]), .frac(fr[6]), .a(x[95:72]), .b(x[71:48]), .c(x[47:24]), .r, .prod(), .dot(1'b0), .sum('0));
    // dot products: three lanes and their sum. One in eight is none: the first lane's own result
    logic [171:0] u [0:N-1]; logic [171:0] y; logic [23:0] s; logic [7:1] dot; int bad3 = 0;
    logic [2:0][30:0] p; logic [41:0] sum;
    always_ff @(posedge clk) dot <= {dot[6:1], y[169]};
    for (genvar k = 0; k < 3; k++) begin : l
        logic [23:0] q;
        f24_lane #(.FRAC(k == 0)) f (.clk, .op(3'd0), .sat(y[168]), .frac(1'b0), .a(y[24*k + 96 +: 24]), .b(y[24*k + 24 +: 24]), .c(24'd0), .r(q), .prod(p[k]),
                    .dot(k == 0 && dot[7]), .sum);
    end
    assign s = l[0].q;
    f24_dot3 d3 (.clk, .p, .sum);
    initial begin
        $readmemh("lane.hex", t); $readmemh("dot.hex", u);
        for (int i = 0; i < N + 10; i++) begin
            x = t[i < N ? i : 0]; y = u[i < N ? i : 0];
            @(posedge clk); #1;
            if (i >= 9 && i - 9 < N && r !== t[i-9][23:0]) begin
                if (bad < 10) $display("lane %0d: %h got %h", i - 9, t[i-9], r);
                bad++;
            end
            if (i >= 9 && i - 9 < N && s !== u[i-9][23:0]) begin
                if (bad3 < 10) $display("dot %0d: %h got %h", i - 9, u[i-9], s);
                bad3++;
            end
        end
        $display("lane: %0d tests, %0d wrong", N, bad);
        $display("dot product: %0d tests, %0d wrong", N, bad3);
        if (bad != 0 || bad3 != 0) $fatal; $finish;
    end
endmodule
