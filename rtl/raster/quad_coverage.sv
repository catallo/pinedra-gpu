// quad_coverage.sv - Quad walker and coverage evaluator (SPEC §9.5, TIMING.md §3.4)
//
// For bin records inside one tile: walks the 2x2 quads of each record's
// clamped bounding box within the tile in row-major order and produces, per
// quad, the 16-bit coverage mask (bit 4*p + s: pixel p of the quad, sample s)
// at one quad per two clocks. Records are accepted while the previous one is
// still walking: the next record's setup overlaps the current walk. A quad
// that lies wholly outside one edge takes one clock and leaves with mask 0:
// beside each origin value the generator steps the edge's largest value over
// the quad, E + 512 (max(dEdx, 0) + max(dEdy, 0)), and a negative one of the
// three rejects the quad (every sample is then outside; the bound is exact,
// see Width below). If that edge does not rise to the right (dEdx <= 0), every
// later quad of the row is outside it too, and the row ends with this quad;
// the stepper notices the next row by its first column, so it needs nothing.
//
// Rows outside the triangle: a row of the box (two pixels high, the box
// wide) that the triangle misses lies wholly outside one edge (the
// triangle's edges and the box's sides are the only separating axes, and
// the box lies inside the triangle's bounding box). Per edge the generator
// steps the largest value of the edge over the row, the quad value at the
// box's last column for an edge that rises to the right, at its first column
// otherwise. A negative one ends the row with its first quad (one clock; that
// quad is outside the edge too); if that edge does not rise downwards either
// (dEdy <= 0), every later row is outside it too and the record ends there.
//
// Arithmetic (SPEC §9.5.2): for a sample at (x, y) in 1/256 px,
//   E_e = E_e(R) + dEdx_e * (x - R_x) + dEdy_e * (y - R_y)
//   inside_e = E_e > 0 or (E_e == 0 and top_left_e)
// E_e is an exact 48-bit signed integer. The caller supplies the three edge
// values at the ORIGIN of the first quad (top-left corner of pixel
// (qx0, qy0)); this module steps them by 512 * dEdx per quad column and
// 512 * dEdy per quad row. A sample of pixel p is the quad origin plus a
// pixel offset (256 dEdx for an odd column, 256 dEdy for the lower row) plus
// a sample offset dEdx * ox + dEdy * oy, (ox, oy) the §9.5.1 position in the
// pixel. Every offset is a multiple of 32 (1/8 px), so offsets are kept in
// units of 32 and the low five bits of the edge value pass through the adds.
// The first version stored the 16 combined pixel-plus-sample offsets per
// edge in two banks (about 4,100 ALMs); keeping the 4 sample offsets and
// adding the pixel offset in its own stage stores a third of the constants.
//
// Width: 40 bits suffice for the walk. Within the tile every value the walker
// forms (a quad's origin or largest value, a row's largest value, a sample) is
// the origin value plus at most 32 steps of 512 |dEdx| or 512 |dEdy|, so it
// differs from it by at most 2^37 (|dEdx|, |dEdy| <= 2^23). An origin value
// outside [-2^38, 2^38) is clamped there at the load: every value of the walk
// then keeps its sign and is not 0, as with the exact 48 bits, and inside the
// range nothing changes; every value fits in 40 signed bits.
//
// Structure (TIMING.md rules 4, 5, 8, 9):
//   setup     : 3 clocks per record (multiples of the six slopes, then the 4
//               sample offsets per edge) into the bank the walker is not
//               using; the record's other parameters wait in a pending set
//   generator : quad coordinates, origin values (40-bit add per step)
//   stage M   : the half's two pixel values per edge (35-bit adds, constants
//               selected by a phase register); bounding-box flags from the
//               registered quad position (one compare each)
//   stage A   : 12 x (30-bit add of a sample offset + sign + zero test; 24 with the four
//               samples before D29)
//   stage B   : AND of the three edges, box mask -> out_mask
// The per-record flags travel with the quad through the pipeline so a
// record switch cannot touch a quad in flight; the setup does not write the
// sample offsets of a bank that a quad in stage M still reads. `stall`
// freezes the generator and the pipeline (not the setup).
//
// Early depth rejection (SPEC §9.10.8, TIMING.md §3.4): with z_en a record's
// quad whose four pixels all fail the depth test against the tile buffer as
// rtl/tile/depth_copy.sv holds it (each pixel's deepest sample) leaves like a
// quad outside an edge: one clock, mask 0. The record's depth is bounded
// below by one value, the plane's minimum over the record's box in the tile
// (z_p0 + z_kbox, saturated as a sample's depth is; the renderer forms it), which cannot pass
// where the deepest stored sample fails. The test for the next quad of the
// row runs while the generator holds the current one: the copy's address is
// that quad's from the generator's next state, its entries come back in the
// next clock and the decision is registered as the quad enters (`zr`, one
// more input of the edge rejection). The first quad of a row or record is
// never rejected this way.

module quad_coverage #(
    parameter int NROW0 = 1,                // copies of out_row0 (the stepper's planes take one each)
    parameter int NB = 2, ZB = $clog2(NB)   // tile buffers, bits of their number
) (
    input  logic        clk,
    input  logic        rst,

    // ---- record load: accepted in a cycle with load && load_ready ----
    output logic        load_ready,
    input  logic        load,
    input  logic signed [47:0] e_origin0, e_origin1, e_origin2,   // E_e at the first quad's origin
    input  logic signed [23:0] dedx0, dedx1, dedx2,               // dEdx_e (per 1/256 px)
    input  logic signed [23:0] dedy0, dedy1, dedy2,               // dEdy_e
    input  logic [2:0]  top_left,
    input  logic        msaa,                                      // 1: two samples (D29), 0: one at the center
    input  logic [11:0] qx0, qy0,        // first quad (even pixel coordinates, absolute)
    input  logic [11:0] qx1, qy1,        // last quad (even pixel coordinates, inclusive)
    input  logic [11:0] bx0, by0, bx1, by1,   // clamped bounding box in pixels, [bx0, bx1) x [by0, by1)

    // ---- quad stream: an output is taken in a cycle with out_valid && !stall ----
    input  logic        stall,
    output logic        out_valid,
    output logic [11:0] out_qx, out_qy,
    output logic [15:0] out_mask,        // bit 4*p + s; p: 0 (0,0) 1 (1,0) 2 (0,1) 3 (1,1)
    output logic [NROW0-1:0] out_row0,   // the quad is in its row's first column (copies)
    output logic        done,            // set with a record's last quad, same handshake
    output logic        idle,            // no record pending or walking, pipeline empty

    // ---- early depth rejection: per record (with load), the tile buffers, the depth copy ----
    input  logic        z_en,            // the record's quads may be rejected by depth
    input  logic        z_lt,            // the test is LESS (else LEQUAL)
    input  logic [ZB-1:0] z_buf,           // the record's tile buffer
    input  logic [23:0] z_bnd,           // the record's depth bound, SATU_24((z_p0 + z_kbox) >> 8) (the renderer's)
    input  logic [9:0]  g_cur [NB],       // each buffer's generation ...
    input  logic [23:0] g_z [NB],         // ... and start depth
    output logic [ZB+7:0] zc_addr,         // copy address (taken at the clock edge)
    input  logic [9:0]  zc_gen [4],      // the four pixels' entries, the clock after
    input  logic [23:0] zc_z [4],
    output logic        out_zrej         // the quad's mask is 0 by the depth test (with out_valid)
);

    // ------------------------------------------------------------------
    // Pending record and setup into the free constant bank
    // ------------------------------------------------------------------
    logic signed [39:0] n_org [3], n_far [3];   // origin values (clamped) and the quad's largest values
    logic [3:0]  n_ncol;                       // the box's last column, in quads from the first
    logic signed [27:0] n_cm [3];              // n_ncol * dEdx
    logic signed [39:0] n_sfar [3];            // the edge's largest quad value over the first row
    logic signed [23:0] n_cdx [3], n_cdy [3];
    logic [2:0]  n_tl;
    logic        n_ms;
    logic [11:0] n_qx0, n_qy0, n_qx1, n_qy1, n_bx0, n_by0, n_bx1, n_by1;
    logic [11:0] n_bx0m, n_by0m, n_bx1m, n_by1m;   // bounds for the odd pixel: x + 1 in [x0, x1) <=> x in [x0 - 1, x1 - 1)
    logic        n_zen, n_zlt; logic [ZB-1:0] n_zbuf;
    logic [23:0] n_zb;                         // the record's depth bound (the renderer sums and saturates it)

    // three times each slope (the second sample's offset is 6 dx + 6 dy)
    logic signed [26:0] mlt [6];             // [2*e + coord]
    // banks: per edge the 2 sample offsets (units of 32 of 1/256 px, i.e. 256 dEdx = 8 units; four
    // samples until D29). The pixel offsets 8 dEdx and 8 dEdy are the walking record's slopes
    // shifted, and 8 (dEdx + dEdy) is loaded with them: the first walker kept all three in both banks.
    logic signed [27:0] soff [2][3][2];
    logic        wb;                         // bank the walker uses; setup fills ~wb

    typedef enum logic [2:0] { P_IDLE, P_MUL, P_OFF, P_READY } pstate_t;
    pstate_t pstate;

    assign load_ready = (pstate == P_IDLE);

    logic take;                              // the walker takes the pending record in this cycle
    logic m_valid, m_wb;                     // stage M (declared here for the setup's bank guard)

    // an origin value into [-2^38, 2^38) (see Width above)
    function automatic logic signed [39:0] clamp40(input logic signed [47:0] v);
        if (v[47:38] == {10{v[38]}}) return 40'(v);
        return v[47] ? -40'sd274877906944 : 40'sd274877906943;
    endfunction

    function automatic logic signed [26:0] mul3(input logic signed [23:0] c);
        return (27'(c) <<< 1) + 27'(c);
    endfunction

    always_ff @(posedge clk) begin
        case (pstate)
        P_IDLE: begin
            if (load) begin
                n_org[0] <= clamp40(e_origin0); n_org[1] <= clamp40(e_origin1); n_org[2] <= clamp40(e_origin2);
                n_cdx[0] <= dedx0; n_cdx[1] <= dedx1; n_cdx[2] <= dedx2;
                n_cdy[0] <= dedy0; n_cdy[1] <= dedy1; n_cdy[2] <= dedy2;
                n_tl <= top_left; n_ms <= msaa;
                n_qx0 <= qx0; n_qy0 <= qy0; n_qx1 <= qx1; n_qy1 <= qy1;
                n_ncol <= 4'((qx1 - qx0) >> 1);
                n_bx0 <= bx0; n_by0 <= by0; n_bx1 <= bx1; n_by1 <= by1;
                n_bx0m <= (bx0 == 12'd0) ? 12'd0 : bx0 - 12'd1; n_by0m <= (by0 == 12'd0) ? 12'd0 : by0 - 12'd1;
                n_bx1m <= bx1 - 12'd1; n_by1m <= by1 - 12'd1;
                n_zen <= z_en; n_zlt <= z_lt; n_zbuf <= z_buf; n_zb <= z_bnd;
                pstate <= P_MUL;
            end
        end
        P_MUL: begin
            for (int e = 0; e < 3; e++)
                n_cm[e] <= (n_ncol[0] ? 28'(n_cdx[e]) : 28'sd0) + (n_ncol[1] ? 28'(n_cdx[e]) <<< 1 : 28'sd0)
                         + (n_ncol[2] ? 28'(n_cdx[e]) <<< 2 : 28'sd0) + (n_ncol[3] ? 28'(n_cdx[e]) <<< 3 : 28'sd0);
            for (int e = 0; e < 3; e++)
                n_far[e] <= n_org[e] + ((n_cdx[e] > 24'sd0) ? (40'(n_cdx[e]) <<< 9) : 40'sd0)
                                     + ((n_cdy[e] > 24'sd0) ? (40'(n_cdy[e]) <<< 9) : 40'sd0);
            for (int e = 0; e < 3; e++) begin
                mlt[2*e]     <= mul3(n_cdx[e]);
                mlt[2*e + 1] <= mul3(n_cdy[e]);
            end
            pstate <= P_OFF;
        end
        // sample offsets, units of 32: 2x (2,2) (6,6), i.e. (-4,-4) and (4,4) in 1/16 px from the
        // center (SPEC §9.5.1, D29); 1x (4,4) for both.
        // Not while stage M still reads this bank for a quad of an earlier record.
        P_OFF: if (!(m_valid && m_wb != wb)) begin
            // SATU_24 of the bound >> 8, as the stepper's sample depths
            for (int e = 0; e < 3; e++) begin
                n_sfar[e] <= n_far[e] + ((n_cdx[e] > 24'sd0) ? (40'(n_cm[e]) <<< 9) : 40'sd0);
                if (n_ms) begin
                    soff[~wb][e][0] <= (28'(n_cdx[e]) + 28'(n_cdy[e])) <<< 1;         // 2 dx + 2 dy
                    soff[~wb][e][1] <= (28'(mlt[2*e]) + 28'(mlt[2*e + 1])) <<< 1;     // 6 dx + 6 dy
                end else begin
                    for (int k = 0; k < 2; k++)
                        soff[~wb][e][k] <= (28'(n_cdx[e]) + 28'(n_cdy[e])) <<< 2;     // 4 dx + 4 dy
                end
            end
            pstate <= P_READY;
        end
        P_READY: begin
            if (take) begin
                wb     <= ~wb;
                pstate <= P_IDLE;
            end
        end
        default: pstate <= P_IDLE;
        endcase
        if (rst) begin
            pstate <= P_IDLE; wb <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Generator: the current record's walk
    // ------------------------------------------------------------------
    logic signed [39:0] org [3], row [3];
    logic signed [39:0] far [3], far_row [3];   // stepped like org and row
    logic signed [23:0] cdx [3], cdy [3];
    logic signed [27:0] pxy8 [3];            // 8 (dEdx + dEdy), units of 32
    logic signed [39:0] sfar [3];            // the edge's largest quad value over the current row
    logic [2:0]  fall;                       // per edge: dEdx <= 0
    logic [2:0]  ypos;                       // per edge: dEdy > 0
    logic [2:0]  tl;
    logic        ms;
    logic [11:0] cur_qx, cur_qy, last_qx, last_qy, first_qx;
    logic [11:0] box_x0, box_y0, box_x1, box_y1, box_x0m, box_y0m, box_x1m, box_y1m;
    logic        walking;                    // a record is being walked
    logic        col0;                       // cur_qx is first_qx (the row's first column)
    logic        phase;                      // 0: pixels 0, 1; 1: pixels 2, 3
    logic        gen_last;
    logic        zen, zlt; logic [ZB-1:0] zbuf;             // the record's depth test and bound
    logic [23:0] zb;
    logic        zr;                         // the quad in the generator fails the depth test

    wire run = !stall;
    wire last_col = (cur_qx + 12'd2 > last_qx);
    wire last_row = (cur_qy + 12'd2 > last_qy);
    wire erej = far[0][39] | far[1][39] | far[2][39];  // the quad is outside an edge: one clock, mask 0
    wire rej = erej | zr;                               // ... or behind the tile's depth
    wire rend = |({far[2][39], far[1][39], far[0][39]} & fall);   // ... and so is the rest of the row
    // the row lies outside an edge: only ever at its first quad (which is outside it too, and
    // ends the row); and so do the rows below if the edge does not rise downwards
    wire [2:0] sng = {sfar[2][39], sfar[1][39], sfar[0][39]};
    wire rowout = |sng;
    wire rowend = last_col || rend || rowout;
    wire qend = phase || rej;                           // this clock ends the quad
    wire fin  = gen_last || ((rend || rowout) && last_row) || |(sng & ~ypos);   // the record's last quad
    assign take = (pstate == P_READY) && (!walking || (run && qend && fin));

    // the generator's next quad: the copy is read for the quad after it in its row
    logic [11:0] nqx, nqy;
    always_comb begin
        nqx = cur_qx; nqy = cur_qy;
        if (take) begin
            nqx = n_qx0; nqy = n_qy0;
        end else if (walking && run && qend && !fin) begin
            if (rowend) begin nqx = first_qx; nqy = cur_qy + 12'd2; end
            else nqx = cur_qx + 12'd2;
        end
    end
    // (each candidate's column + 1 from registers, beside the choice)
    always_comb begin
        if (take)                                zc_addr = {n_zbuf, n_qy0[4:1], n_qx0[4:1] + 4'd1};
        else if (walking && run && qend && !fin) zc_addr = rowend ? {zbuf, cur_qy[4:1] + 4'd1, first_qx[4:1] + 4'd1}
                                                                  : {zbuf, cur_qy[4:1], cur_qx[4:1] + 4'd2};
        else                                     zc_addr = {zbuf, cur_qy[4:1], cur_qx[4:1] + 4'd1};
    end

    // the depth test of the next quad in the row: each pixel's entry, or the start depth where
    // the entry is from another tile; every pixel fails
    logic        zdec;
    always_comb begin
        logic fs;
        fs = zlt ? (zb >= g_z[zbuf]) : (zb > g_z[zbuf]);
        zdec = zen;
        for (int p = 0; p < 4; p++)
            if (!((zc_gen[p] == g_cur[zbuf]) ? (zlt ? (zb >= zc_z[p]) : (zb > zc_z[p])) : fs)) zdec = 1'b0;
    end

    always_ff @(posedge clk) begin
        if (take) begin
            zen <= n_zen; zlt <= n_zlt; zbuf <= n_zbuf; zb <= n_zb; zr <= 1'b0;
            org <= n_org; row <= n_org; cdx <= n_cdx; cdy <= n_cdy; sfar <= n_sfar;
            for (int e = 0; e < 3; e++) begin
                fall[e] <= (n_cdx[e] <= 24'sd0);
                ypos[e] <= (n_cdy[e] > 24'sd0);
                pxy8[e] <= (28'(n_cdx[e]) + 28'(n_cdy[e])) <<< 3;
            end
            far <= n_far; far_row <= n_far;
            tl <= n_tl; ms <= n_ms;
            cur_qx <= n_qx0; cur_qy <= n_qy0; first_qx <= n_qx0; last_qx <= n_qx1; last_qy <= n_qy1;
            col0 <= 1'b1;
            box_x0 <= n_bx0; box_y0 <= n_by0; box_x1 <= n_bx1; box_y1 <= n_by1;
            box_x0m <= n_bx0m; box_y0m <= n_by0m; box_x1m <= n_bx1m; box_y1m <= n_by1m;
            gen_last <= (n_qx0 + 12'd2 > n_qx1) & (n_qy0 + 12'd2 > n_qy1);
            phase    <= 1'b0;
            walking  <= 1'b1;
        end else if (walking && run) begin
            phase <= !qend;
            if (qend) begin
                zr <= !fin && !rowend && zdec;
                if (fin) begin
                    walking <= 1'b0;
                end else if (rowend) begin
                    for (int e = 0; e < 3; e++) begin
                        row[e] <= row[e] + (40'(cdy[e]) <<< 9);
                        org[e] <= row[e] + (40'(cdy[e]) <<< 9);
                        far_row[e] <= far_row[e] + (40'(cdy[e]) <<< 9);
                        far[e] <= far_row[e] + (40'(cdy[e]) <<< 9);
                        sfar[e] <= sfar[e] + (40'(cdy[e]) <<< 9);
                    end
                    cur_qx <= nqx;
                    cur_qy <= nqy;
                    col0   <= 1'b1;
                    gen_last <= (cur_qy + 12'd4 > last_qy) & (first_qx + 12'd2 > last_qx);
                end else begin
                    for (int e = 0; e < 3; e++) begin
                        org[e] <= org[e] + (40'(cdx[e]) <<< 9);
                        far[e] <= far[e] + (40'(cdx[e]) <<< 9);
                    end
                    cur_qx <= nqx;
                    col0   <= 1'b0;
                    gen_last <= (cur_qx + 12'd4 > last_qx) & last_row;
                end
            end
        end
        if (rst) begin
            walking <= 1'b0; phase <= 1'b0; gen_last <= 1'b0; zr <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Pipeline M -> A -> B
    // ------------------------------------------------------------------
    logic signed [34:0] pix [2][3];          // the half's two pixel values per edge, units of 32
    logic [4:0]  low [3];                    // low five bits of the origin values
    logic        m_phase, m_last, m_ms, m_rej, m_zrej, m_row0;
    logic [2:0]  m_tl;
    logic [11:0] m_qx, m_qy;
    logic [3:0]  m_pib;
    logic [2:0][7:0] inside_a, inside_lo;
    logic        a_valid, a_phase, a_last, a_ms, a_rej, a_zrej, a_row0;
    // a copy per plane of the stepper: one register would steer all their accumulators' updates
    (* dont_merge *) logic [NROW0-1:0] row0_q;
    assign out_row0 = row0_q;
    logic [11:0] a_qx, a_qy;
    logic [3:0]  a_pib;

    // stage A arithmetic: inside bits of the 8 samples of the half (pixel j, sample k -> bit 4j + k).
    // Only the sign of E = {pix + soff, low} and whether it is 0 matter, so the add is 30 bits
    // wide: with pix = H 2^28 + L (L the low 28 bits), T = L + soff lies in [-2^27, 3 2^27), so
    // T = t 2^28 + T[27:0] with t in {-1, 0, 1} and E's high part is H + t; H's compares with
    // -1, 0 and 1 are shared by the pixel's samples (the first walker added 43 bits).
    // (Here H is 7 bits: pix is 35.)
    logic [2:0][7:0] inside_now;
    always_comb begin
        for (int e = 0; e < 3; e++)
            for (int j = 0; j < 2; j++) begin
                logic signed [6:0] h;
                logic hn, hz, hm1, hp1;
                h   = pix[j][e][34:28];
                hn  = h[6];
                hz  = (h == 7'sd0);
                hm1 = (h == -7'sd1);
                hp1 = (h == 7'sd1);
                for (int k = 0; k < 2; k++) begin
                    logic [29:0] t;
                    logic neg, hi0;
                    t = {2'b00, pix[j][e][27:0]} + 30'(soff[m_wb][e][k]);
                    case (t[29:28])
                        2'b11:   begin neg = hn | hz;   hi0 = hp1; end     // H - 1
                        2'b01:   begin neg = hn & ~hm1; hi0 = hm1; end     // H + 1
                        default: begin neg = hn;        hi0 = hz;  end     // H
                    endcase
                    inside_now[e][4*j + k] = ~neg & (~(hi0 && t[27:0] == 28'd0 && low[e] == 5'd0) | m_tl[e]);
                end
                inside_now[e][4*j + 2 +: 2] = 2'b00;          // samples 2 and 3: none since D29
            end
    end
    logic [15:0] mask_b;
    always_comb begin
        for (int k = 0; k < 8; k++) begin
            mask_b[k]     = inside_lo[0][k] & inside_lo[1][k] & inside_lo[2][k];
            mask_b[k + 8] = inside_a[0][k]  & inside_a[1][k]  & inside_a[2][k];
        end
        for (int p = 0; p < 4; p++) begin
            if (!a_pib[p] || a_rej) mask_b[4*p +: 4] = 4'b0000;
            if (!a_ms)     mask_b[4*p + 1 +: 3] = 3'b000;
        end
    end

    assign idle = (pstate == P_IDLE) && !walking && !m_valid && !a_valid && !out_valid;

    always_ff @(posedge clk) begin
        if (run) begin
            // stage M: pixel values of the half (pixels 0, 1 or 2, 3)
            for (int e = 0; e < 3; e++) begin
                pix[0][e] <= org[e][39:5] + (phase ? 35'(cdy[e]) <<< 3 : 35'sd0);
                pix[1][e] <= org[e][39:5] + 35'(phase ? pxy8[e] : 28'(cdx[e]) <<< 3);
                low[e]    <= org[e][4:0];
            end
            m_valid <= walking;
            m_phase <= qend;                     // a rejected quad is one slot, complete at once
            m_rej   <= rej && !phase;
            m_zrej  <= zr && !erej && !phase;
            m_last  <= fin;
            m_tl    <= tl;
            m_ms    <= ms;
            m_wb    <= wb;
            m_qx    <= cur_qx;
            m_qy    <= cur_qy;
            m_row0  <= col0;
            begin
                logic px0, px1, py0, py1;
                px0 = (cur_qx >= box_x0)  && (cur_qx < box_x1);
                px1 = (cur_qx >= box_x0m) && (cur_qx < box_x1m);
                py0 = (cur_qy >= box_y0)  && (cur_qy < box_y1);
                py1 = (cur_qy >= box_y0m) && (cur_qy < box_y1m);
                m_pib <= {px1 & py1, px0 & py1, px1 & py0, px0 & py0};
            end
            // stage A
            inside_a <= inside_now;
            a_valid  <= m_valid;
            a_phase  <= m_phase;
            a_rej    <= m_rej;
            a_zrej   <= m_zrej;
            a_last   <= m_last;
            a_ms     <= m_ms;
            a_qx     <= m_qx;
            a_qy     <= m_qy;
            a_row0   <= m_row0;
            a_pib    <= m_pib;
            if (a_valid && !a_phase) inside_lo <= inside_a;
            // stage B
            out_valid <= a_valid & a_phase;
            done      <= a_valid & a_phase & a_last;
            out_zrej  <= a_valid & a_phase & a_zrej;
            out_qx    <= a_qx;
            out_qy    <= a_qy;
            out_mask  <= mask_b;
            row0_q    <= {NROW0{a_row0}};
        end
        if (rst) begin
            m_valid <= 1'b0; a_valid <= 1'b0; out_valid <= 1'b0; done <= 1'b0;
            m_phase <= 1'b0; a_phase <= 1'b0; m_last <= 1'b0; a_last <= 1'b0; m_ms <= 1'b0; a_ms <= 1'b0;
            m_rej <= 1'b0; a_rej <= 1'b0; m_zrej <= 1'b0; a_zrej <= 1'b0; out_zrej <= 1'b0;
            m_tl <= '0; out_mask <= '0; row0_q <= '0; out_qx <= '0; out_qy <= '0; m_wb <= 1'b0;
            m_qx <= '0; m_qy <= '0; a_qx <= '0; a_qy <= '0; m_pib <= '0; a_pib <= '0;
            inside_lo <= '0; inside_a <= '0;
        end
        // stalled: every pipeline register holds, including out_valid and done
    end

endmodule
