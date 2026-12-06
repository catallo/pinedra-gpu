// bilinear.sv - Bilinear filter of one pixel (SPEC §9.8.3), RGBA8 texels
// T00 T10 T01 T11 and U0.8 weights fu, fv:
//   top    = lerp(T00, T10, fu)
//   bottom = lerp(T01, T11, fu)
//   result = lerp(top, bottom, fv)
// Twelve lerps in six lerp8x2 pairs (the top and bottom lerps of a channel
// share fu, the final lerps of two channels fv), 6 clocks of latency, one
// pixel per clock. Texels are packed {A, B, G, R} (bits 31:24 = A).

module bilinear #(
    parameter MULTSTYLE = "logic"            // lerp products in ALMs or "dsp"
) (
    input  logic        clk,
    input  logic [31:0] t00, t10, t01, t11,
    input  logic [7:0]  fu, fv,
    output logic [31:0] result
);
    logic [31:0] top, bottom;
    logic [7:0]  fv1, fv2, fv3;

    always_ff @(posedge clk) begin
        fv1 <= fv; fv2 <= fv1; fv3 <= fv2;     // align fv with the first lerps' latency
    end

    genvar c;
    generate
        for (c = 0; c < 4; c++) begin : ch
            lerp8x2 #(.MULTSTYLE(MULTSTYLE)) u_tb (.clk(clk), .a0(t00[8*c +: 8]), .b0(t10[8*c +: 8]),
                .a1(t01[8*c +: 8]), .b1(t11[8*c +: 8]), .f(fu), .r0(top[8*c +: 8]), .r1(bottom[8*c +: 8]));
        end
        for (c = 0; c < 4; c = c + 2) begin : fin
            lerp8x2 #(.MULTSTYLE(MULTSTYLE)) u_fin (.clk(clk), .a0(top[8*c +: 8]), .b0(bottom[8*c +: 8]),
                .a1(top[8*c + 8 +: 8]), .b1(bottom[8*c + 8 +: 8]), .f(fv3), .r0(result[8*c +: 8]), .r1(result[8*c + 8 +: 8]));
        end
    endgenerate
endmodule
