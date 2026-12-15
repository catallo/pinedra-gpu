// The levels that one pixel samples (SPEC §9.8.1; SPEC_ES2 §3.2 for the bias of TEX).
// Bit-exact with select_levels() in model/pinedra/texture.py.
//
// In the GL core a quad has one selection. Here TEX can add a bias that differs between the pixels of a quad.
//   f      the weight of level l1, 0 if only l0 is sampled
//   linear the levels are filtered
// 3 clocks. Not stallable.
module texel_level (
    input  logic        clk,
    input  logic signed [15:0] lambda,          // of the quad, S8.8
    input  logic signed [21:0] bias,            // of the pixel, S14.8; 0 without a bias
    input  logic [2:0]  min_filter,
    input  logic        mag_filter,
    input  logic [3:0]  max_level,
    output logic [3:0]  l0, l1,
    output logic [7:0]  f,
    output logic        linear
);
    // min_filter: 0, 1 level 0; 2, 3 the nearest level; 4, 5 two levels; the odd ones are linear
    logic signed [22:0] sum;
    logic signed [15:0] lam;
    logic [2:0] min1, min2; logic mag1, mag2; logic [3:0] top1, top2;
    logic signed [8:0] near;
    assign near = 9'($signed(lam[15:8])) + $signed({8'd0, lam[7]});
    always_ff @(posedge clk) begin
        sum <= 23'(lambda) + 23'(bias);
        min1 <= min_filter; mag1 <= mag_filter; top1 <= max_level;
        lam <= (sum < -23'sd32768) ? -16'sd32768 : (sum > 23'sd32512) ? 16'sd32512 : 16'(sum);
        min2 <= min1; mag2 <= mag1; top2 <= top1;

        l0 <= 4'd0; l1 <= 4'd0; f <= 8'd0; linear <= min2[0];
        if (lam <= 16'sd0) linear <= mag2;
        else if (min2[2]) begin                 // two levels
            l0 <= top2; l1 <= top2;
            if (lam[14:8] < 7'(top2)) begin l0 <= lam[11:8]; l1 <= lam[11:8] + 4'd1; f <= lam[7:0]; end
        end else if (min2[1]) begin             // the nearest level
            l0 <= (near > $signed({5'd0, top2})) ? top2 : near[3:0];
            l1 <= (near > $signed({5'd0, top2})) ? top2 : near[3:0];
        end
    end
endmodule
