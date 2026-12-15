// Texel coordinates of one pixel (SPEC_ES2 §5): u = (s * width) >> 2, v = (t * height) >> 2.
//
// s and t have 18 fraction bits, u and v 16. The inputs have one bit more than f24_to_s18 gives, for the largest
// step of a quad that covers a cube map's edge. Two products a coordinate, of 17 and 16 bits with 13; they fit one
// DSP block, but Quartus uses two while blocks are free.
// 3 clocks. Not stallable.
module texel_coord (
    input  logic        clk,
    input  logic signed [32:0] s, t,
    input  logic [11:0] wm1, hm1,               // width - 1, height - 1
    output logic signed [42:0] u, v
);
    function automatic logic signed [42:0] sum(input logic signed [30:0] hi, input logic [28:0] lo);
        logic signed [46:0] x;
        x = $signed({hi, 16'd0}) + $signed({18'd0, lo});
        return 43'(x >>> 2);
    endfunction

    logic signed [32:0] s1, t1; logic [12:0] w1, h1;
    logic signed [30:0] uh, vh; logic [28:0] ul, vl;
    always_ff @(posedge clk) begin
        s1 <= s; t1 <= t; w1 <= {1'b0, wm1} + 13'd1; h1 <= {1'b0, hm1} + 13'd1;
        uh <= $signed(s1[32:16]) * $signed({1'b0, w1}); ul <= s1[15:0] * w1;
        vh <= $signed(t1[32:16]) * $signed({1'b0, h1}); vl <= t1[15:0] * h1;
        u <= sum(uh, ul); v <= sum(vh, vl);
    end
endmodule
