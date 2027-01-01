// tex_decode.sv - Texel format expansion to RGBA8 (SPEC §8.3)
//
// One texel per clock and instance. The input is the 32-bit word the texel
// lies in and the texel's position in it (byte offset within the word: 0 or
// 2 for 16 bpp, 0..3 for 8 bpp); the output is RGBA8 packed as the vertex
// color word (r in [7:0]). P8 looks the index up in a 256-entry palette
// (RGBA8888 words, written by the texture unit when a stage is bound).
// Three stages: select and expand (palette address), palette data register
// (TIMING.md rule 6), result.
//
//   0 RGBA8888 as is            4 L8     r = g = b = l, a = 255
//   1 RGB565   5/6 -> 8 bits    5 A8     r = g = b = 0
//   2 RGBA5551 a = 0 or 255     6 LA88   r = g = b = l
//   3 RGBA4444 v * 17           7 P8     palette[index]
//   8 ARGB8888 a framebuffer's word 0xAARRGGBB (stored in rows, SPEC §8.2)

module tex_decode #(
    parameter bit PAL = 1                       // 0: without the palette (the ES 2 profile has none), P8 gives 0
) (
    input  logic        clk,
    input  logic [3:0]  fmt,
    input  logic [31:0] word,
    input  logic [1:0]  byte_ofs,
    // palette write port
    input  logic        pal_we,
    input  logic [7:0]  pal_waddr,
    input  logic [31:0] pal_wdata,
    output logic [31:0] rgba
);
    (* ramstyle = "M10K" *) logic [31:0] pal [256];
    logic [31:0] pq, pq2, e1, e2;
    logic        is_p8, is_p8_2;

    function automatic logic [7:0] x5(input logic [4:0] v); return {v, v[4:2]}; endfunction
    function automatic logic [7:0] x6(input logic [5:0] v); return {v, v[5:4]}; endfunction
    function automatic logic [7:0] x4(input logic [3:0] v); return {v, v}; endfunction   // v * 17

    always_ff @(posedge clk) begin
        logic [15:0] h;
        logic [7:0]  b;
        if (pal_we) pal[pal_waddr] <= pal_wdata;
        h = byte_ofs[1] ? word[31:16] : word[15:0];
        b = word[8 * byte_ofs +: 8];
        pq <= pal[b];
        is_p8 <= (fmt == 4'd7);
        case (fmt)
            4'd0: e1 <= word;
            4'd8: e1 <= {word[31:24], word[7:0], word[15:8], word[23:16]};
            4'd1: e1 <= {8'hFF, x5(h[4:0]), x6(h[10:5]), x5(h[15:11])};
            4'd2: e1 <= {h[0] ? 8'hFF : 8'h00, x5(h[5:1]), x5(h[10:6]), x5(h[15:11])};
            4'd3: e1 <= {x4(h[3:0]), x4(h[7:4]), x4(h[11:8]), x4(h[15:12])};
            4'd4: e1 <= {8'hFF, b, b, b};
            4'd5: e1 <= {b, 24'd0};
            4'd6: e1 <= {h[15:8], h[7:0], h[7:0], h[7:0]};
            default: e1 <= 32'd0;
        endcase
        pq2 <= pq; e2 <= e1; is_p8_2 <= is_p8;
        rgba <= PAL && is_p8_2 ? pq2 : e2;
    end
endmodule
