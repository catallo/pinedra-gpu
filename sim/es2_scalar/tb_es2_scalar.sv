module tb_es2_scalar;
    localparam int N = 400000;
    logic clk = 0; always #5 clk = ~clk;
    logic [55:0] t [0:N-1]; logic [55:0] x; logic [23:0] r; int bad = 0;
    sh_scalar d (.clk, .op(x[53:52]), .sat(x[48]), .x(x[47:24]), .r);
    initial begin
        $readmemh("scalar.hex", t);
        for (int i = 0; i < N + 10; i++) begin
            x = t[i < N ? i : 0];
            @(posedge clk); #1;
            if (i >= 9 && i - 9 < N && r !== t[i-9][23:0]) begin
                if (bad < 10) $display("scalar %0d: %h got %h", i - 9, t[i-9], r);
                bad++;
            end
        end
        $display("scalar: %0d tests, %0d wrong", N, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
