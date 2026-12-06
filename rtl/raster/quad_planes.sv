// quad_planes.sv - Plane stepper: depth at every sample and the attribute
// planes at every pixel center of the quads the walker emits
// (SPEC §9.6, model/pinedra/interp.py pixel_attributes / sample_depths).
//
// Runs beside rtl/raster/quad_coverage.sv and consumes its quad stream (same
// record order, row-major quads, one quad per two clocks at most). Per
// record it holds the plane values at the center of the first quad's first
// pixel (from rtl/raster/record_prep.sv) and the plane slopes, and steps:
//   next quad in the row:  org += 32 C1         next row:  row += 32 C2, org = row
// so org is pixel 0's center of every quad (pixel p at the quad's corner +
// (16 (p & 1) + 8, 16 (p >> 1) + 8)):
//   P0 = org,  P1 = P0 + 16 C1,  P2 = org + 16 C2,  P3 = P2 + 16 C1
// (the earlier stepper held the corner and added 8 (C1 + C2) and
// 8 (C1 + 3 C2), two derived constants per plane: 1,188 registers and their
// adders at the record switch).
// Depth at the two §9.5.1 samples relative to the pixel center (1/16 px, D29):
//   (-4, -4), (4, 4)  ->  zc + d0, zc - d0   with d0 = -4 C1 - 4 C2
//   (one sample at the center without MSAA; the formats keep room for four,
//   samples 2 and 3 are 0), z = SATU_24((P + 128) >> 8), the 128 already in
//   record_prep's z value.
// Every sum is exact in 65 bits; W, T and the fog (class C) leave as the
// mantissas the perspective division takes (SPEC §9.6, model eval_w /
// eval_t): SATS_28(P >> 5) as sign and 27-bit magnitude. P's own 64-bit
// saturation folds into it (|P| >= 2^63 saturates the mantissa either way).
// The colors r, g, b, a (class A, D28) are screen-linear and need no
// division: their planes are stepped in 30 bits, two's complement and
// wrapping (at every pixel whose color is used the value lies within ±2^29,
// SPEC §9.3.7, so the wrapped value is the exact one there), and they leave
// as the color itself, SATU_8((P + 2^16) >> 17), in the slot's low 8 bits.
//
//
// Texture stages: the last four planes are s0, t0, s1, t1, and every pixel
// leaves with all of them: a row is emitted once, whatever its stages (the
// texture unit takes both stages of a row in one clock since 2026-11-18;
// until then a row was emitted once per enabled stage, with that stage's s, t
// in two slots). A quad takes two clocks; `hold` keeps the walker's next quad
// back during the first. A quad with no covered sample is taken (the planes
// step past it) but not emitted.
//
// Two record contexts: the next record is loaded while the current one is
// walked, and the stepper switches when the quad after a record's last quad
// arrives (the walker's `done`). One pixel pair per clock: pixels 0 and 1 in
// the clock after the quad is taken (one clock per emission), then pixels 2
// and 3. `stall` freezes everything (shared with the walker).

module quad_planes #(
    parameter int NP = 6,
    parameter int TAGW = 8                  // opaque per-record data that travels with every pixel
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        stall,

    // ---- record load (into the pending context) ----
    output logic        load_ready,
    input  logic        load,
    input  logic signed [64:0] z_p0,         // z at the first pixel's center, + 128
    input  logic signed [47:0] cz1, cz2,
    input  logic signed [64:0] p_p0 [NP],   // the planes there
    input  logic signed [47:0] cp1 [NP],
    input  logic signed [47:0] cp2 [NP],
    input  logic        msaa,
    input  logic [2:0]  slot,               // {buffer, state slot}, travels with the pixels
    input  logic [TAGW-1:0] tag,

    // ---- quads from the walker (taken when q_valid && !stall && !hold) ----
    output logic        hold,               // the stepper is busy with the current quad's emissions
    input  logic        q_valid,
    input  logic [11:0] q_x, q_y,
    input  logic [15:0] q_mask,
    input  logic [NP:0] q_row0,             // q_x is the record's first column: the walker's copies, one per plane
    input  logic        q_done,

    // ---- pixels: two per clock (lane 0: even x, lane 1: odd x) ----
    output logic        px_valid [2],
    output logic [11:0] px_x [2],
    output logic [11:0] px_y [2],
    output logic [3:0]  px_cov [2],
    output logic [95:0] px_z [2],           // sample k at [24k +: 24]
    output logic [27:0] px_p [2][NP],       // {sign, |SATS_28(P >> 5)|}, colors UNORM8; plane p + 1 in slot p
    output logic [2:0]  px_slot [2],
    output logic [TAGW-1:0] px_tag [2],
    output logic        px_rowv,            // a quad row is out (also with no pixel covered: texture LOD)
    output logic        px_row,             // 0: pixels 0, 1 of the quad; 1: pixels 2, 3
    output logic        idle,               // no record pending, no quad or pixel in flight
    output logic [7:0]  slot_use            // slots of the records and pixels still here (one clock late)
);
    localparam int NQ = NP + 1;             // plane 0 is z
    localparam int NO = NP;                 // attribute slots out
    localparam int NS = NO + 1;             // slots out, z included

    // ------------------------------------------------------------------
    // Contexts: per plane the start value and the slopes
    // ------------------------------------------------------------------
    // the next record (loaded while the current one walks): start value and slopes
    typedef struct packed {
        logic signed [64:0] p0;
        logic signed [47:0] c1, c2;         // slopes; the steps 32 C and 16 C are shifts at use
    } nctx_t;
    // the current record: its slopes (the start value goes straight into the accumulators)
    typedef struct packed {
        logic signed [47:0] c1, c2;
    } cctx_t;
    cctx_t cur [NQ];
    nctx_t nxt [NQ];
    logic signed [53:0] cur_d0, nxt_d0;     // sample 1's offset is -d0
    logic        cur_ms, nxt_ms;
    logic [2:0]  cur_slot, nxt_slot;
    logic [TAGW-1:0] cur_tag, nxt_tag, tagA, tagB, tagC;
    logic        nxt_valid;
    assign load_ready = !nxt_valid;

    // ------------------------------------------------------------------
    // Walk state
    // ------------------------------------------------------------------
    logic signed [64:0] org [NQ], row [NQ];
    logic        fresh;                      // next quad starts a record (switch to pending)
    logic [11:0] qx_r, qy_r;
    logic [15:0] mask_r;

    // emission sequence of the taken quad: its two halves (rows)
    logic        sq_act, sq_half;
    assign hold = sq_act && !sq_half;
    wire take = q_valid && !stall && !hold;

    // stage A: one sum per slot per emission; stage B: the second pixel of the half
    logic        vA;
    logic        halfA, halfB, halfC;
    logic [11:0] xA, yA;
    logic [7:0]  covA;
    logic signed [64:0] a [NS];
    logic        msA;
    logic [2:0]  slotA;
    logic signed [52:0] hA [NS];           // 16 C1
    logic signed [53:0] d0A;
    // stage B
    logic        vB;
    logic [11:0] xB, yB;
    logic [7:0]  covB;
    logic signed [64:0] pB [2][NS];
    logic [27:0] pB0m [NO];                  // pixel 0's mantissas, a stage early (BUDGET.md, 2026-11-17)
    logic        msB;
    logic [2:0]  slotB;
    logic signed [53:0] d0B;
    // stage C: sample sums, attribute saturation
    logic        vC;
    logic [11:0] xC, yC;
    logic [7:0]  covC;
    logic signed [64:0] zsC [2][2];
    logic [27:0] pC [2][NO];
    logic        msC;
    logic [2:0]  slotC;

    // SATS_28(P >> 5) as {sign, magnitude}: a negative value fits when bits
    // 59..27 are all ones and it is not -2^27; only a 27-bit negate
    function automatic logic [27:0] mant28(input logic signed [64:0] p);
        logic signed [59:0] v;
        v = 60'(p >>> 5);
        if (!v[59]) return {1'b0, (|v[58:27]) ? 27'h7FF_FFFF : v[26:0]};
        if (!(&v[58:27]) || v[26:0] == 27'd0) return {1'b1, 27'h7FF_FFFF};
        return {1'b1, 27'(-v[26:0])};
    endfunction

    function automatic logic [23:0] zsat(input logic signed [64:0] v);   // SATU_24(v >> 8), v already + 128
        if (v[64]) return 24'd0;
        if (|v[63:32]) return 24'hFF_FFFF;
        return v[31:8];
    endfunction

    // Class A, the colors r, g, b, a (planes and slots 2 to 5; SPEC §9.3.5, §9.6, D28): only the
    // low 30 bits of a value are kept and stepped, the slopes are SAT_26 in the record already
    localparam int QA0 = 2, QA1 = 5;
    function automatic bit is_a(input int q);
        return q >= QA0 && q <= QA1;
    endfunction
    function automatic logic signed [64:0] np(input logic signed [64:0] v, input int q);
        if (!is_a(q)) return v;
        return 65'(signed'(v[29:0]));
    endfunction
    function automatic logic signed [47:0] ns(input logic signed [47:0] c, input int q);
        if (!is_a(q)) return c;
        return 48'(signed'(c[25:0]));
    endfunction
    // a slot as it leaves: the mantissa (W, T, C) or the color itself (A)
    function automatic logic [27:0] slot_out(input logic signed [64:0] p, input int o);
        logic signed [30:0] t;
        if (!is_a(o)) return mant28(p);
        t = (31'(signed'(p[29:0])) + 31'sd65536) >>> 17;    // (P + 2^16) >> 17: -4096 .. 4095
        if (t[30]) return 28'd0;
        if (|t[29:8]) return 28'd255;
        return {20'd0, t[7:0]};
    endfunction
    // sample 0's depth offset (SPEC §9.5.1, D29): -4 C1 - 4 C2, sample 1's its negation; 0 without MSAA
    function automatic logic signed [53:0] d0f(input logic signed [47:0] c1, input logic signed [47:0] c2, input logic ms);
        if (!ms) return 54'sd0;
        return -((54'(c1) + 54'(c2)) <<< 2);
    endfunction

    always_ff @(posedge clk) begin
        // ---- load the next record, constants derived on the way in ----
        if (load && load_ready) begin
            nxt[0].p0 <= z_p0; nxt[0].c1 <= cz1; nxt[0].c2 <= cz2;
            for (int p = 0; p < NP; p++) begin
                nxt[p + 1].p0 <= np(p_p0[p], p + 1); nxt[p + 1].c1 <= ns(cp1[p], p + 1); nxt[p + 1].c2 <= ns(cp2[p], p + 1);
            end
            nxt_d0 <= d0f(cz1, cz2, msaa);
            nxt_ms <= msaa; nxt_slot <= slot; nxt_tag <= tag;
            nxt_valid <= 1'b1;
        end
        // ---- take a quad: switch context or step ----
        if (take) begin
            if (fresh) begin
                for (int q = 0; q < NQ; q++) begin
                    cur[q].c1 <= nxt[q].c1; cur[q].c2 <= nxt[q].c2;
                end
                cur_d0 <= nxt_d0;
                for (int q = 0; q < NQ; q++) begin
                    org[q] <= nxt[q].p0; row[q] <= nxt[q].p0;
                end
                cur_ms <= nxt_ms; cur_slot <= nxt_slot; cur_tag <= nxt_tag;
                nxt_valid <= 1'b0;
            end else begin
                // each plane steers its own update with its copy of the row flag
                for (int q = 0; q < NQ; q++)
                    if (q_row0[q]) begin
                        row[q] <= np(row[q] + (65'(cur[q].c2) <<< 5), q);
                        org[q] <= np(row[q] + (65'(cur[q].c2) <<< 5), q);
                    end else begin
                        org[q] <= np(org[q] + (65'(cur[q].c1) <<< 5), q);
                    end
            end
            fresh  <= q_done;
            qx_r   <= q_x; qy_r <= q_y; mask_r <= q_mask;
        end
        if (rst) begin
            nxt_valid <= 1'b0; fresh <= 1'b1;
        end
    end

    // ---- A: the first pixel of each half, from the registered org: half 0 in
    // the clock after the take (one clock per emission), then half 1 ----
    assign idle = !nxt_valid && !sq_act && !vA && !vB && !vC && !px_valid[0] && !px_valid[1];

    // the pending record, the active one (until its last quad has been taken and emitted) and
    // every stage after it, helper rows included (their texture LOD reads the slot's state)
    always_ff @(posedge clk) begin
        logic [7:0] u;
        u = 8'd0;
        if (nxt_valid) u[nxt_slot] = 1'b1;
        if (!fresh || sq_act) u[cur_slot] = 1'b1;
        if (vA) u[slotA] = 1'b1;
        if (vB) u[slotB] = 1'b1;
        if (vC) u[slotC] = 1'b1;
        if (px_rowv || px_valid[0] || px_valid[1]) u[px_slot[0]] = 1'b1;
        slot_use <= rst ? 8'd0 : u;
    end
    always_ff @(posedge clk) begin
        if (!stall) begin
            if (take) begin
                // a quad with no covered sample steps the planes but emits nothing: it has no
                // pixel, and the texture LOD only needs the rows of quads that have one
                sq_act <= (q_mask != 16'd0); sq_half <= 1'b0;
            end else if (sq_act) begin
                if (!sq_half) sq_half <= 1'b1;
                else          sq_act <= 1'b0;
            end
            vA    <= sq_act;
            halfA <= sq_half;
            xA    <= qx_r; yA <= qy_r + (sq_half ? 12'd1 : 12'd0);
            covA  <= sq_half ? mask_r[15:8] : mask_r[7:0];
            msA   <= cur_ms; slotA <= cur_slot; tagA <= cur_tag;
            d0A   <= cur_d0;
            // slot o carries plane o
            for (int o = 0; o < NS; o++) begin
                a[o]  <= np(org[o] + (sq_half ? 65'(cur[o].c2) <<< 4 : 65'sd0), o);
                hA[o] <= 53'(cur[o].c1) <<< 4;
            end
        end
        if (rst) begin
            sq_act <= 1'b0; vA <= 1'b0;
        end
    end

    // ---- B: second pixel of the half; C: samples and saturation; D: out ----
    always_ff @(posedge clk) begin
        if (!stall) begin
            vB <= vA; xB <= xA; yB <= yA; covB <= covA; msB <= msA; slotB <= slotA; tagB <= tagA; d0B <= d0A;
            halfB <= halfA; halfC <= halfB;
            px_rowv <= vC; px_row <= halfC;
            // pixel 0 keeps its z (the samples are added next stage) and its attributes already as the
            // 28-bit mantissas, taken straight from stage A (65 bits a slot held a clock for nothing
            // before, 2026-11-17); pixel 1 needs its add here
            pB[0][0] <= a[0];
            for (int o = 0; o < NS; o++) pB[1][o] <= np(a[o] + 65'(hA[o]), o);
            for (int p = 0; p < NO; p++) pB0m[p] <= slot_out(a[p + 1], p + 1);
            vC <= vB; xC <= xB; yC <= yB; covC <= covB; msC <= msB; slotC <= slotB; tagC <= tagB;
            for (int l = 0; l < 2; l++) begin
                zsC[l][0] <= pB[l][0] + 65'(d0B);
                zsC[l][1] <= pB[l][0] - 65'(d0B);
                for (int p = 0; p < NO; p++) pC[l][p] <= (l == 0) ? pB0m[p] : slot_out(pB[l][p + 1], p + 1);
            end
            for (int l = 0; l < 2; l++) begin
                logic [3:0] cv;
                cv = covC[4*l +: 4] & (msC ? 4'b0011 : 4'b0001);
                px_valid[l] <= vC && (cv != 4'd0);
                px_cov[l]   <= cv;
                px_x[l]     <= xC + 12'(l);
                px_y[l]     <= yC;
                px_slot[l]  <= slotC;
                px_tag[l]   <= tagC;
                for (int k = 0; k < 2; k++) px_z[l][24*k +: 24] <= (msC || k == 0) ? zsat(zsC[l][k]) : 24'd0;
                px_z[l][95:48] <= 48'd0;
                for (int p = 0; p < NO; p++) px_p[l][p] <= pC[l][p];
            end
        end
        if (rst) begin
            vB <= 1'b0; vC <= 1'b0; px_rowv <= 1'b0;
            for (int l = 0; l < 2; l++) px_valid[l] <= 1'b0;
        end
    end
endmodule
