// record_prep.sv - Per-record, per-tile start values (SPEC §9.5.2, §9.6;
// TIMING.md §3.4)
//
// A record's edge functions and planes are referenced to R, the corner of
// its clamped bounding box. A tile renders the part of the box inside the
// tile, starting at the quad (qx0, qy0); this unit evaluates every edge at
// that quad's origin (the top-left corner of pixel (qx0, qy0)) and every
// plane at the center of that pixel, the first one the stepper emits:
//
//   dxq = (qx0 - bx0) * 16,  dyq = (qy0 - by0) * 16       (1/16 px, -16 .. 2^15: quads are
//   aligned to even pixels, so the first quad may start one pixel left of or above the box)
//   edge e:   E_org  = E_e(R) + (dEdx_e * dxq + dEdy_e * dyq) * 16      (1/256 px units)
//   plane p:  P_p0   = C0 + C1 * (dxq + 8) + C2 * (dyq + 8)            (exact, 65 bits)
//   z:        z_p0   = the same + 128, the rounding of SATU_24((P + 128) >> 8) folded in
// The stepper then needs no constant for its first pixel (rtl/raster/quad_planes.sv).
//
// The items arrive as a stream, one per clock at most, in index order:
// 0..2 the edges (C0 = E_e(R), C1 = dEdx_e, C2 = dEdy_e), 3 the z plane,
// 4.. the attribute planes. The caller reads them from its record buffer, so
// there is no wide operand mux here (the first version selected the items
// from parallel inputs through a 10:1 mux of 48 bits and measured 113 MHz,
// limited by the routing to that mux). Pipeline: input register; four
// 24 x 17 partial products, each one DSP block alone in its stage (rule 4;
// an inferred 48 x 17 product put Quartus's own partial-product add into the
// next stage and measured 122 MHz); the two products; their sum and the edge
// shift; the add of the constant.

module record_prep #(
    parameter int NP = 6                     // attribute planes after z: w, r, g, b, a, fog (+ 4 texture)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,              // one pulse, before the items
    input  logic [11:0] bx0, by0, qx0, qy0, // sampled at start
    input  logic        item_valid,
    input  logic [4:0]  item_idx,
    input  logic        item_last,          // the record's last item (records have 7 to 11 planes)
    input  logic signed [47:0] item_c0, item_c1, item_c2,
    output logic        done,               // one pulse after the last item; results then valid until the next start
    output logic signed [47:0] e_org [3],
    output logic signed [64:0] z_p0,         // z at the first pixel's center, + 128
    output logic signed [64:0] p_p0 [NP]     // the planes at the first pixel's center
);
    localparam int NI = 4 + NP;

    logic signed [16:0] dxq, dyq;            // to the first quad's origin (the edges)
    logic signed [16:0] dxp, dyp;            // to its first pixel's center (the planes)
    logic signed [16:0] dx1, dy1;            // the item's, with the input register
    logic        v1, v2, v3, v4;
    logic [4:0]  i1, i2, i3, i4;
    logic        e1, e2, e3, e4;                // last item
    logic signed [47:0] c1_1, c2_1;
    // z's C0 + 128, added at the input so that the delay to stage 5 stays a plain shift
    // register (Quartus puts it into M10K; an add between its stages kept 150 registers)
    logic signed [48:0] c0_1, c0_2, c0_3, c0_4;
    // stage 2: four 24 x 17 partial products, each one DSP block and alone in its stage
    logic signed [41:0] pa_lo, pb_lo;        // C[23:0] (unsigned) x d
    logic signed [41:0] pa_hi, pb_hi;        // C[47:24] (signed) x d
    // stage 3: the two products; stage 4: their sum (edge shift)
    logic signed [64:0] pa3, pb3;
    logic signed [64:0] s4;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (start) begin
            dxq <= (17'($signed({1'b0, qx0})) - 17'($signed({1'b0, bx0}))) <<< 4;
            dyq <= (17'($signed({1'b0, qy0})) - 17'($signed({1'b0, by0}))) <<< 4;
            dxp <= ((17'($signed({1'b0, qx0})) - 17'($signed({1'b0, bx0}))) <<< 4) + 17'sd8;
            dyp <= ((17'($signed({1'b0, qy0})) - 17'($signed({1'b0, by0}))) <<< 4) + 17'sd8;
        end
        // ---- 1: input register ----
        v1 <= item_valid; i1 <= item_idx; e1 <= item_valid && item_last;
        c0_1 <= 49'(item_c0) + ((item_idx == 5'd3) ? 49'sd128 : 49'sd0);
        c1_1 <= item_c1; c2_1 <= item_c2;
        dx1 <= (item_idx < 5'd3) ? dxq : dxp;
        dy1 <= (item_idx < 5'd3) ? dyq : dyp;
        // ---- 2: partial products ----
        v2 <= v1; i2 <= i1; e2 <= e1; c0_2 <= c0_1;
        pa_lo <= $signed({1'b0, c1_1[23:0]}) * dx1;
        pa_hi <= $signed(c1_1[47:24]) * dx1;
        pb_lo <= $signed({1'b0, c2_1[23:0]}) * dy1;
        pb_hi <= $signed(c2_1[47:24]) * dy1;
        // ---- 3: combine the halves ----
        v3 <= v2; i3 <= i2; e3 <= e2; c0_3 <= c0_2;
        pa3 <= (65'(pa_hi) <<< 24) + 65'(pa_lo);
        pb3 <= (65'(pb_hi) <<< 24) + 65'(pb_lo);
        // ---- 4: sum, edge shift ----
        v4 <= v3; i4 <= i3; e4 <= e3; c0_4 <= c0_3;
        s4 <= (i3 < 5'd3) ? ((pa3 + pb3) <<< 4) : (pa3 + pb3);
        // ---- 5: add the constant, store ----
        if (v4) begin
            logic signed [64:0] r;
            r = s4 + 65'(c0_4);
            if (i4 < 5'd3)       e_org[i4[1:0]] <= 48'(r);
            else if (i4 == 5'd3) z_p0 <= r;
            else                 p_p0[i4 - 5'd4] <= r;
            if (e4) done <= 1'b1;
        end
        if (rst) begin
            done <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0;
            e1 <= 1'b0; e2 <= 1'b0; e3 <= 1'b0; e4 <= 1'b0;
        end
    end
endmodule
