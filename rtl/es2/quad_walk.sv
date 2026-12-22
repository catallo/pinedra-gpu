// The ES2 profile's quad walker: the 2x2 quads of a record's box in a tile, row by row, one a clock, with the pixels that
// are inside (SPEC §9.5). The GL core has rtl/raster/quad_coverage.sv, which takes two clocks for a quad with pixels, as it
// has two samples a pixel. Here a pixel has one, at its centre.
//
// The caller gives each edge's value at the centre of the first quad's first pixel, less 1 if the edge does not own the
// points on it: then a pixel is inside where no value is negative, and its test is the sign of one sum.
//
// A quad outside the triangle leaves with mask 0. Beside an edge's value the generator steps the largest of the quad's
// four, E + 256 (max(dEdx, 0) + max(dEdy, 0)). If that is negative and the edge does not rise to the right, the rest of the
// row is outside too, and the row ends. Per edge it also steps the largest value over the row; a negative one ends the
// row with its first quad, and the record if the edge does not rise downwards. (The record's last quad says `done`, also
// with mask 0.)
//
// Width: the box is within the tile, so every value is the first one plus at most 32 steps of 512 |dE| <= 2^37. A first
// value outside [-2^38, 2^38) is clamped there: every value of the walk keeps its sign.
//
// Records are taken while the one before is still walking: 3 clocks of setup into registers of their own.
//
// Early depth rejection (SPEC §9.10.8), as in the GL core's: with z_en a quad whose four pixels all fail the depth test
// against the copy in rtl/tile/depth_copy.sv leaves with mask 0. The record's depth has one bound over its box in the
// tile, z_bnd. The next quad's entries are read while the generator holds the one before it; a row's first quad is never
// rejected so.
module quad_walk #(parameter int NB = 2, ZB = $clog2(NB)) (     // tile buffers, bits of their number
    input  logic        clk, rst,
    // ---- a record: taken with load && load_ready ----
    output logic        load_ready,
    input  logic        load,
    input  logic signed [47:0] e_org [3],               // at the first quad (above)
    input  logic signed [23:0] dedx [3], dedy [3],      // per 1/256 pixel
    input  logic [11:0] qx0, qy0, qx1, qy1,             // first and last quad: even pixels, both in the box
    input  logic [11:0] bx0, by0, bx1, by1,             // the box in pixels, [bx0, bx1) x [by0, by1)
    // ---- quads: one is taken with out_valid && !stall ----
    input  logic        stall,
    output logic        out_valid,
    output logic [11:0] out_qx, out_qy,
    output logic [3:0]  out_mask,                       // pixels (0,0) (1,0) (0,1) (1,1)
    output logic        done,                           // with a record's last quad
    output logic        idle,
    // ---- early depth rejection ----
    input  logic        z_en, z_lt,                     // with the record: on; the test is LESS (else LEQUAL)
    input  logic [ZB-1:0] z_buf,                        // its tile buffer
    input  logic [23:0] z_bnd,
    input  logic [9:0]  g_cur [NB],                     // each buffer's generation and start depth
    input  logic [23:0] g_z [NB],
    output logic [ZB+7:0] zc_addr,                      // the copy's address, its four entries a clock later
    input  logic [9:0]  zc_gen [4],
    input  logic [23:0] zc_z [4],
    output logic        out_zrej                        // the quad's mask is 0 by the depth test
);
    // ---- the next record ----
    typedef enum logic [1:0] { P_IDLE, P_MUL, P_SUM, P_READY } pstate_t;
    pstate_t pstate;
    logic signed [39:0] n_org [3], n_far [3], n_sfar [3];       // the first quad's value, its largest, the first row's largest
    logic signed [23:0] n_cdx [3], n_cdy [3];
    logic [3:0]  n_ncol; logic signed [27:0] n_cm [3];          // the last column, times dEdx
    logic [11:0] n_qx0, n_qy0, n_qx1, n_qy1, n_bx0, n_by0, n_bx1, n_by1, n_bx0m, n_by0m, n_bx1m, n_by1m;
    logic        n_zen, n_zlt; logic [ZB-1:0] n_zbuf; logic [23:0] n_zb;
    logic        take;                                          // the walker takes it
    assign load_ready = pstate == P_IDLE;
    function automatic logic signed [39:0] clamp40(input logic signed [47:0] v);
        if (v[47:38] == {10{v[38]}}) return 40'(v);
        return v[47] ? -40'sd274877906944 : 40'sd274877906943;
    endfunction
    function automatic logic signed [23:0] up(input logic signed [23:0] v); return v[23] ? 24'sd0 : v; endfunction
    always_ff @(posedge clk) begin
        case (pstate)
        P_IDLE: if (load) begin
            for (int e = 0; e < 3; e++) n_org[e] <= clamp40(e_org[e]);
            n_cdx <= dedx; n_cdy <= dedy;
            n_qx0 <= qx0; n_qy0 <= qy0; n_qx1 <= qx1; n_qy1 <= qy1;
            n_ncol <= 4'((qx1 - qx0) >> 1);
            n_bx0 <= bx0; n_by0 <= by0; n_bx1 <= bx1; n_by1 <= by1;
            n_bx0m <= (bx0 == 12'd0) ? 12'd0 : bx0 - 12'd1; n_by0m <= (by0 == 12'd0) ? 12'd0 : by0 - 12'd1;
            n_bx1m <= bx1 - 12'd1; n_by1m <= by1 - 12'd1;       // for the odd pixel: x + 1 in [x0, x1)
            n_zen <= z_en; n_zlt <= z_lt; n_zbuf <= z_buf; n_zb <= z_bnd;
            pstate <= P_MUL;
        end
        P_MUL: begin
            for (int e = 0; e < 3; e++) begin
                n_cm[e] <= (n_ncol[0] ? 28'(up(n_cdx[e])) : 28'sd0) + (n_ncol[1] ? 28'(up(n_cdx[e])) <<< 1 : 28'sd0)
                         + (n_ncol[2] ? 28'(up(n_cdx[e])) <<< 2 : 28'sd0) + (n_ncol[3] ? 28'(up(n_cdx[e])) <<< 3 : 28'sd0);
                n_far[e] <= n_org[e] + (40'(up(n_cdx[e])) <<< 8) + (40'(up(n_cdy[e])) <<< 8);
            end
            pstate <= P_SUM;
        end
        P_SUM: begin
            for (int e = 0; e < 3; e++) n_sfar[e] <= n_far[e] + (40'(n_cm[e]) <<< 9);
            pstate <= P_READY;
        end
        default: if (take) pstate <= P_IDLE;
        endcase
        if (rst) pstate <= P_IDLE;
    end

    // ---- the walk ----
    logic signed [39:0] org [3], row [3], far [3], far_row [3], sfar [3];
    logic signed [23:0] cdx [3], cdy [3];
    logic signed [24:0] cxy [3];                        // dEdx + dEdy
    logic [2:0]  fall, ypos;                            // per edge: dEdx <= 0, dEdy > 0
    logic [11:0] cur_qx, cur_qy, last_qx, last_qy, first_qx;
    logic [11:0] box_x0, box_y0, box_x1, box_y1, box_x0m, box_y0m, box_x1m, box_y1m;
    logic        walking, gen_last;
    logic        zen, zlt; logic [ZB-1:0] zbuf; logic [23:0] zb;
    logic        zr;                                    // the quad fails the depth test
    wire run = !stall;
    wire last_col = cur_qx + 12'd2 > last_qx;
    wire last_row = cur_qy + 12'd2 > last_qy;
    wire [2:0] out3 = {far[2][39], far[1][39], far[0][39]};
    wire [2:0] sng = {sfar[2][39], sfar[1][39], sfar[0][39]};
    wire erej = |out3;
    wire rend = |(out3 & fall), rowout = |sng;
    wire rowend = last_col || rend || rowout;
    wire fin  = gen_last || ((rend || rowout) && last_row) || |(sng & ~ypos);
    assign take = pstate == P_READY && (!walking || (run && fin));

    logic [11:0] nqx, nqy;                              // the next quad; the copy is read for the one after it
    always_comb begin
        nqx = cur_qx; nqy = cur_qy;
        if (take) begin nqx = n_qx0; nqy = n_qy0; end
        else if (walking && run && !fin) begin
            if (rowend) begin nqx = first_qx; nqy = cur_qy + 12'd2; end
            else nqx = cur_qx + 12'd2;
        end
    end
    always_comb begin
        if (take)                        zc_addr = {n_zbuf, n_qy0[4:1], n_qx0[4:1] + 4'd1};
        else if (walking && run && !fin) zc_addr = rowend ? {zbuf, cur_qy[4:1] + 4'd1, first_qx[4:1] + 4'd1}
                                                          : {zbuf, cur_qy[4:1], cur_qx[4:1] + 4'd2};
        else                             zc_addr = {zbuf, cur_qy[4:1], cur_qx[4:1] + 4'd1};
    end
    logic zdec;                                         // every pixel of the next quad in the row fails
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
            org <= n_org; row <= n_org; cdx <= n_cdx; cdy <= n_cdy; sfar <= n_sfar; far <= n_far; far_row <= n_far;
            for (int e = 0; e < 3; e++) begin
                fall[e] <= n_cdx[e] <= 24'sd0; ypos[e] <= n_cdy[e] > 24'sd0;
                cxy[e] <= 25'(n_cdx[e]) + 25'(n_cdy[e]);
            end
            cur_qx <= n_qx0; cur_qy <= n_qy0; first_qx <= n_qx0; last_qx <= n_qx1; last_qy <= n_qy1;
            box_x0 <= n_bx0; box_y0 <= n_by0; box_x1 <= n_bx1; box_y1 <= n_by1;
            box_x0m <= n_bx0m; box_y0m <= n_by0m; box_x1m <= n_bx1m; box_y1m <= n_by1m;
            gen_last <= (n_qx0 + 12'd2 > n_qx1) & (n_qy0 + 12'd2 > n_qy1);
            walking <= 1'b1;
        end else if (walking && run) begin
            zr <= !fin && !rowend && zdec;
            cur_qx <= nqx; cur_qy <= nqy;
            if (fin) walking <= 1'b0;
            else if (rowend) begin
                for (int e = 0; e < 3; e++) begin
                    row[e] <= row[e] + (40'(cdy[e]) <<< 9); org[e] <= row[e] + (40'(cdy[e]) <<< 9);
                    far_row[e] <= far_row[e] + (40'(cdy[e]) <<< 9); far[e] <= far_row[e] + (40'(cdy[e]) <<< 9);
                    sfar[e] <= sfar[e] + (40'(cdy[e]) <<< 9);
                end
                gen_last <= (cur_qy + 12'd4 > last_qy) & (first_qx + 12'd2 > last_qx);
            end else begin
                for (int e = 0; e < 3; e++) begin
                    org[e] <= org[e] + (40'(cdx[e]) <<< 9); far[e] <= far[e] + (40'(cdx[e]) <<< 9);
                end
                gen_last <= (cur_qx + 12'd4 > last_qx) & last_row;
            end
        end
        if (rst) begin walking <= 1'b0; gen_last <= 1'b0; zr <= 1'b0; end
    end

    // ---- the pixels' signs and the box, then the mask ----
    logic [2:0][3:0] in; logic [3:0] ib;
    logic        m_v, m_last, m_rej, m_zrej; logic [11:0] m_qx, m_qy;
    assign idle = pstate == P_IDLE && !walking && !m_v && !out_valid;
    always_ff @(posedge clk) begin
        if (run) begin
            for (int e = 0; e < 3; e++) begin
                logic signed [39:0] s1, s2, s3;
                s1 = org[e] + (40'(cdx[e]) <<< 8); s2 = org[e] + (40'(cdy[e]) <<< 8); s3 = org[e] + (40'(cxy[e]) <<< 8);
                in[e] <= ~{s3[39], s2[39], s1[39], org[e][39]};
            end
            begin
                logic px0, px1, py0, py1;
                px0 = cur_qx >= box_x0 && cur_qx < box_x1; px1 = cur_qx >= box_x0m && cur_qx < box_x1m;
                py0 = cur_qy >= box_y0 && cur_qy < box_y1; py1 = cur_qy >= box_y0m && cur_qy < box_y1m;
                ib <= {px1 & py1, px0 & py1, px1 & py0, px0 & py0};
            end
            m_v <= walking; m_last <= fin; m_rej <= erej | zr; m_zrej <= zr & !erej; m_qx <= cur_qx; m_qy <= cur_qy;
            out_valid <= m_v; done <= m_v & m_last; out_zrej <= m_v & m_zrej; out_qx <= m_qx; out_qy <= m_qy;
            out_mask <= m_rej ? 4'd0 : in[0] & in[1] & in[2] & ib;
        end
        if (rst) begin m_v <= 1'b0; out_valid <= 1'b0; done <= 1'b0; out_zrej <= 1'b0; end
    end
endmodule
