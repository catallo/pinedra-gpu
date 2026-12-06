// lerp8.sv - UNORM8 linear interpolation with an 8-bit binary weight
// (SPEC §9.8.3): r = a + (((b - a) * f + 128) >> 8), arithmetic shift.
//
// Three stages (TIMING.md rule 4: the product lands in a register and
// nothing else): difference, product, rounding and add. The product is the
// 8 x 8 UNSIGNED product of |b - a| and f, built in ALMs by default
// (MULTSTYLE): Quartus 17 maps one inferred product per DSP block whatever
// its width, so 24 lerps per clock would cost 24 blocks, while the logic
// product measured 171 MHz at 35 ALMs. The sign is applied with the exact
// rounding of the signed definition:
//   d >= 0:  (d*f + 128) >> 8   =  (P + 128) >> 8
//   d <  0:  (d*f + 128) >> 8   = -((P + 127) >> 8)      with P = |d| * f
// (floor of (128 - P)/256 equals -(q + [s > 128]) for P = 256 q + s.)

module lerp8 #(
    parameter MULTSTYLE = "logic"      // "logic" (ALMs) or "dsp"
) (
    input  logic       clk,
    input  logic [7:0] a, b,
    input  logic [7:0] f,
    output logic [7:0] r
);
    logic [7:0]  mag;          // |b - a|
    logic        neg;          // b < a
    logic [7:0]  a1, a2, f1;
    logic        neg2;
    (* multstyle = MULTSTYLE *) logic [15:0] prod;   // |d| * f, up to 65025

    always_ff @(posedge clk) begin
        // stage 1: magnitude and sign of the difference
        neg <= (b < a);
        mag <= (b < a) ? (a - b) : (b - a);
        a1  <= a;
        f1  <= f;
        // stage 2: unsigned product
        prod <= mag * f1;
        a2   <= a1;
        neg2 <= neg;
        // stage 3: round and add
        r <= neg2 ? (a2 - 8'((prod + 16'd127) >> 8)) : (a2 + 8'((prod + 16'd128) >> 8));
    end
endmodule
