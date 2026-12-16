module tb_es2_varying;
    localparam int N = 200000;
    logic clk = 0; always #5 clk = ~clk;
    logic [279:0] t [0:N-1]; logic [279:0] x = '0;
    logic valid_in = 0, valid_out; logic [27:0] p_a [4]; logic signed [9:0] d_e [4]; logic [3:0][23:0] v;
    always_comb for (int i = 0; i < 4; i++) begin p_a[i] = x[220 - 28*i +: 28]; d_e[i] = x[126 - 10*i +: 10]; end
    varying_div d (.clk, .valid_in, .whole(x[276]), .p_w(x[275:248]), .p_a, .d_e, .valid_out, .v);

    int bad = 0, nout = 0, t0 = -1, lat = 0, cyc = 0, i = 0;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (valid_in && t0 < 0) t0 <= cyc;
        if (valid_out) begin
            if (nout == 0) lat = cyc - t0;
            for (int k = 0; k < 4; k++) if (v[k] !== t[nout][72 - 24*k +: 24]) begin
                if (bad < 10) $display("test %0d, component %0d: want %h got %h", nout, k, t[nout][72 - 24*k +: 24], v[k]);
                bad++;
            end
            nout++;
        end
    end
    initial begin
        $readmemh("varying.hex", t);
        repeat (3) @(posedge clk);
        while (i < N) begin
            #1; valid_in = $urandom_range(7) != 0; x = t[i]; if (valid_in) i++;
            @(posedge clk);
        end
        #1; valid_in = 0; repeat (40) @(posedge clk);
        if (nout != N) begin $display("%0d results of %0d", nout, N); bad++; end
        if (lat != 19) begin $display("latency %0d, not 19", lat); bad++; end
        $display("varying: %0d tests, latency %0d, %0d wrong", N, lat, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
