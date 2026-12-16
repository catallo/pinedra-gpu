// The start values of a record in a tile (SPEC §9.5.2, §9.6). As rtl/raster/record_prep.sv, which keeps the planes in
// registers; here they leave as a stream, because a record has up to 34 of them.
//
//   items 0 to 2, the edges:  E at the corner of the first quad    item 3, depth, and later ones:  P at the centre of
//   the first pixel, for depth with the 128 that rounds it
// One item a clock at most, in the order of their numbers. Five clocks from an item to its result.
module plane_prep (
    input  logic        clk, rst,
    input  logic        start,                  // before the items
    input  logic [11:0] bx0, by0, qx0, qy0,     // at start: the box's corner, and the first quad in the tile
    input  logic        item_v,
    input  logic [5:0]  item_i,
    input  logic signed [47:0] c0, c1, c2,
    output logic        v,
    output logic [5:0]  i,
    output logic signed [64:0] p,
    output logic signed [47:0] p_c1, p_c2,      // the item's slopes, beside it
    output logic signed [47:0] e_org [3],       // kept until the next start
    output logic signed [64:0] z_p0
);
    logic signed [16:0] dxq, dyq, dxp, dyp, dx1, dy1;
    logic [4:1] vs; logic [5:0] is [1:4];
    logic signed [48:0] k [1:4];
    logic signed [47:0] a [1:4], b [1:4];
    logic signed [41:0] pa_lo, pa_hi, pb_lo, pb_hi;     // 24 x 17 bits: a DSP block each, alone in its stage
    logic signed [64:0] pa, pb, s;
    always_ff @(posedge clk) begin
        if (start) begin
            dxq <= (17'(qx0) - 17'(bx0)) <<< 4; dxp <= ((17'(qx0) - 17'(bx0)) <<< 4) + 17'sd8;
            dyq <= (17'(qy0) - 17'(by0)) <<< 4; dyp <= ((17'(qy0) - 17'(by0)) <<< 4) + 17'sd8;
        end
        vs <= rst ? 4'd0 : {vs[3:1], item_v};
        is[1] <= item_i; k[1] <= 49'(c0) + (item_i == 6'd3 ? 49'sd128 : 49'sd0); a[1] <= c1; b[1] <= c2;
        for (int n = 2; n <= 4; n++) begin is[n] <= is[n-1]; k[n] <= k[n-1]; a[n] <= a[n-1]; b[n] <= b[n-1]; end
        dx1 <= item_i < 6'd3 ? dxq : dxp;
        dy1 <= item_i < 6'd3 ? dyq : dyp;
        pa_lo <= $signed({1'b0, a[1][23:0]}) * dx1; pa_hi <= $signed(a[1][47:24]) * dx1;
        pb_lo <= $signed({1'b0, b[1][23:0]}) * dy1; pb_hi <= $signed(b[1][47:24]) * dy1;
        pa <= (65'(pa_hi) <<< 24) + 65'(pa_lo);
        pb <= (65'(pb_hi) <<< 24) + 65'(pb_lo);
        s <= is[3] < 6'd3 ? (pa + pb) <<< 4 : pa + pb;
        v <= vs[4] && !rst; i <= is[4]; p <= s + 65'(k[4]); p_c1 <= a[4]; p_c2 <= b[4];
        if (v && i < 6'd3) e_org[i[1:0]] <= 48'(p);
        if (v && i == 6'd3) z_p0 <= p;
    end
endmodule
