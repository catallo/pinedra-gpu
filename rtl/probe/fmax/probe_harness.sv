// probe_harness.sv - Fmax probe harness (doc/TIMING.md §5).
//
// probe_lfsr feeds a DUT with W registered pseudo-random bits; probe_reduce
// folds the DUT's registered outputs into one register that drives the only
// output pin. Nothing is optimized away and the only paths that matter are
// register-to-register inside the DUT. The build script writes a probe_top
// per DUT that connects the three (fpga/probe/run_one.sh).

module probe_lfsr #(parameter int W = 64) (input logic clk, output logic [W-1:0] d);
    initial d = {W{1'b1}};
    always_ff @(posedge clk)
        d <= {d[W-2:0], d[W-1] ^ d[W/2] ^ d[W/3] ^ d[0]};
endmodule

module probe_reduce #(parameter int W = 32) (input logic clk, input logic [W-1:0] q, output logic out);
    // two-level reduction keeps the XOR tree off the DUT's critical path
    localparam int H = (W + 31) / 32;
    logic [H-1:0] part;
    always_ff @(posedge clk) begin
        for (int i = 0; i < H; i++) begin
            logic [31:0] chunk;
            chunk = 32'd0;
            for (int b = 0; b < 32; b++)
                if (32*i + b < W) chunk[b] = q[32*i + b];
            part[i] <= ^chunk;
        end
        out <= ^part;
    end
endmodule
