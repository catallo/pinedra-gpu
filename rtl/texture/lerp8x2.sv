// lerp8x2.sv - Two UNORM8 lerps with a shared 8-bit weight (SPEC §9.8.3),
// each exactly as rtl/texture/lerp8.sv: r = a + (((b - a) * f + 128) >> 8).
//
// Quartus 17 maps one inferred product per DSP block whatever its width, so
// the two products share one: (|d1| << 16 | |d0|) * f, a 24 x 8 product
// whose halves are |d0| * f and |d1| * f (each at most 255^2 < 2^16, so the
// low half never carries into the high one). Same three stages and the same
// sign handling as lerp8.

module lerp8x2 #(
    parameter MULTSTYLE = "dsp"        // "dsp" or "logic"
) (
    input  logic       clk,
    input  logic [7:0] a0, b0, a1, b1,
    input  logic [7:0] f,
    output logic [7:0] r0, r1
);
    logic [7:0]  mag0, mag1, a0_1, a1_1, a0_2, a1_2, f1;
    logic        neg0, neg1, neg0_2, neg1_2;
    (* multstyle = MULTSTYLE *) logic [31:0] prod;   // {|d1| * f, |d0| * f}

    function automatic logic [7:0] fin(input logic [7:0] a, input logic neg, input logic [15:0] p);
        return neg ? (a - 8'((p + 16'd127) >> 8)) : (a + 8'((p + 16'd128) >> 8));
    endfunction

    always_ff @(posedge clk) begin
        // stage 1: magnitudes and signs of the differences
        neg0 <= (b0 < a0); mag0 <= (b0 < a0) ? (a0 - b0) : (b0 - a0);
        neg1 <= (b1 < a1); mag1 <= (b1 < a1) ? (a1 - b1) : (b1 - a1);
        a0_1 <= a0; a1_1 <= a1; f1 <= f;
        // stage 2: one unsigned product for both
        prod <= {mag1, 8'd0, mag0} * f1;
        a0_2 <= a0_1; a1_2 <= a1_1; neg0_2 <= neg0; neg1_2 <= neg1;
        // stage 3: round and add
        r0 <= fin(a0_2, neg0_2, prod[15:0]);
        r1 <= fin(a1_2, neg1_2, prod[31:16]);
    end
endmodule
