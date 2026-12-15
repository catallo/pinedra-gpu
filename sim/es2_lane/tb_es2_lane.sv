module tb_es2_lane;
    localparam int N = 400000;
    logic clk = 0; always #5 clk = ~clk;
    logic [103:0] t [0:N-1]; logic [103:0] x; logic [23:0] r; int bad = 0;
    f24_lane d (.clk, .op(x[102:100]), .sat(x[96]), .a(x[95:72]), .b(x[71:48]), .c(x[47:24]), .r);
    initial begin
        $readmemh("lane.hex", t);
        for (int i = 0; i < N + 10; i++) begin
            x = t[i < N ? i : 0];
            @(posedge clk); #1;
            if (i >= 9 && i - 9 < N && r !== t[i-9][23:0]) begin
                if (bad < 10) $display("lane %0d: %h got %h", i - 9, t[i-9], r);
                bad++;
            end
        end
        $display("lane: %0d tests, %0d wrong", N, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
