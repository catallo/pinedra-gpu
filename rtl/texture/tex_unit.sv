// tex_unit.sv - Texturing of the renderer's pixel pairs (SPEC §9.8, §9.9.1-2;
// model gpu.render_record: texel_coords, lod_lambda, sample, texenv_stage)
//
// Input: one quad row per clock from the two perspective dividers (lane 0
// even x, lane 1 odd x): coverage (0 = helper pixel, still needed for the
// level of detail), the texture coordinates s, t (S16.16) of both stages,
// primary color and fog (UNORM8), and the pixel's metadata. Output, in order:
// the covered pixels with their color after the texture environment, fog
// factor and metadata, for fog_alpha and the tile lanes.
//
//   quads    rows 0 and 1 of a quad are paired; each stage's level of detail
//            comes from pixels 0, 1, 2 at row 1, the first enabled stage's in
//            that clock and stage 1's of a two-stage quad in the next (one
//            tex_lod for both: a quad's rows come one a clock, and only row 1
//            starts a LOD), and the quad goes into a RAM FIFO
//   passes   per row with a covered pixel: per enabled stage one pass per
//            level (two for trilinear), through two tap units (one per lane)
//            into the cache; a row without texturing takes one empty pass,
//            so the order of all pixels is kept
//   texels   the cache's words are decoded, filtered within each level (nearest has
//            zero weights), and a second level is blended by the trilinear
//            fraction (every pass goes through that lerp, weight 0 if none)
//   combine  stage 0 then stage 1 texture environment per lane (texenv)
//
// The renderer's credits bound the pixels in flight, so the quad FIFO and
// the output never overflow: the output is not stallable. Configuration
// (descriptors, environments) comes per state slot: four slots of two
// stages, indexed {slot, stage}; every point that reads it takes the slot
// from the pixels' metadata (bits MW-1, MW-2), so pixels of four states can
// be in flight together. The renderer rewrites a slot only once none of its
// pixels is left. The level bases are in RAM (one per stage, {slot,
// level}), read as a pass is issued.

module tex_unit #(
    parameter int QD = 128,                 // quad FIFO depth
    parameter int MW = 107                  // metadata bits per pixel
) (
    input  logic        clk,
    input  logic        clk_2x,             // twice clk, edge on edge (used with PND_TEX_DP: tex_cache.sv)
    input  logic        rst,
    // ---- configuration per {slot, stage} (a slot is stable while its pixels are in flight) ----
    input  logic [3:0]  c_log2w [8], c_log2h [8],
    input  logic [3:0]  c_maxlvl [8],
    input  logic [3:0]  c_fmt [8],              // SPEC §8.3: 0 to 7, 8 RGBA8888 in rows
    input  logic [1:0]  c_wraps [8], c_wrapt [8],
    input  logic [2:0]  c_minf [8],
    input  logic        c_magf [8], c_three [8],
    input  logic signed [15:0] c_bias [8],
    input  logic [21:0] c_env_rgb [8], c_env_a [8],   // texenv_cfg outputs
    input  logic [31:0] c_envc [8],         // TEXENVn_COLOR
    // level bases: line address of level lb_level of both stages of slot lb_slot
    input  logic        lb_we,
    input  logic [1:0]  lb_slot,
    input  logic [3:0]  lb_level,
    input  logic [25:0] lb_data [2],
    input  logic        inval,              // texture memory may have changed (frame start)
    // ---- quad rows ----
    input  logic        in_v,
    input  logic        in_row,             // 0: pixels 0, 1 of the quad; 1: pixels 2, 3
    input  logic [1:0]  in_ten,             // texture stages of the record
    input  logic [3:0]  in_cov [2],
    input  logic signed [31:0] in_st [2][4],   // s0, t0, s1, t1
    input  logic [7:0]  in_c8 [2][5],       // r, g, b, a, fog
    input  logic [MW-1:0] in_meta [2],
    // ---- covered pixels out ----
    output logic        out_v [2],
    output logic [31:0] out_color [2],
    output logic [7:0]  out_fog [2],
    output logic [MW-1:0] out_meta [2],
    output logic [3:0]  out_cov [2],
    // ---- DDR (cache fills) ----
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    output logic        idle,
    output logic        qfull,              // the quad FIFO has room for less than the rows in the dividers: stall
    output logic [31:0] st_misses
);
    function automatic logic [1:0] bpp_of(input logic [3:0] fmt);
        case (fmt)
            4'd0:             return 2'd0;     // RGBA8888
            4'd4, 4'd5, 4'd7: return 2'd2;     // L8, A8, P8
            4'd8:             return 2'd3;     // RGBA8888 in rows (a framebuffer)
            default:          return 2'd1;     // 16 bpp
        endcase
    endfunction

    // ------------------------------------------------------------------ quad assembly
    // a row: per lane cov, st[4], c8[5], meta
    localparam int LW = 4 + 4 * 32 + 5 * 8 + MW;   // per lane
    localparam int RW = 2 * LW;                    // per row
    localparam int CW = 2 * 12;                    // the quad's slot's texture size and format, both stages
    localparam int QW = CW + 2 + 2 + 2 * RW;       // quad entry: {cfg, ten, row_present[1:0], row1, row0}
    logic        h_v;                       // row 0 held (completed by its emissions)
    logic [RW-1:0] h_row;
    logic [1:0]  h_ten;
    // the second stage's LOD inputs, for the clock after row 1
    logic        l2_pend;
    logic signed [31:0] l2_st [3][2];       // s1, t1 of pixels 0, 1, 2
    logic [1:0]  l2_slot;
    function automatic logic [LW-1:0] pk_lane(input int l);
        logic [LW-1:0] x;
        x[3:0] = in_cov[l];
        x[4 +: 128] = {in_st[l][3], in_st[l][2], in_st[l][1], in_st[l][0]};
        for (int k = 0; k < 5; k++) x[132 + 8*k +: 8] = in_c8[l][k];
        x[172 +: MW] = in_meta[l];
        return x;
    endfunction
    wire [RW-1:0] cur_row = {pk_lane(1), pk_lane(0)};
    wire  [1:0]   islot = in_meta[0][MW-1 -: 2];             // the incoming row's state slot
    wire  [1:0]   lten = in_ten;
    wire          fs = (lten == 2'b10);                    // the first enabled stage: 1 when stage 1 alone
    wire  [2:0]   ics = {islot, fs};                       // {slot, stage} of the first stage's LOD

    // quad FIFO and the LOD results FIFO
    logic        qf_wr, qf_pop, qf_v;
    logic [QW-1:0] qf_din, qf_dout;
    logic [$clog2(QD):0] qf_count;
    sync_fifo #(.W(QW), .DEPTH(QD)) u_qf (.clk, .rst, .wr(qf_wr), .din(qf_din), .pop(qf_pop),
        .dout(qf_dout), .dvalid(qf_v), .count(qf_count));
    // LOD, one stage per issue: {l0, l1, f, linear}; the quad's entry {stage 1, stage 0}
    // is written with its last stage, the first one of a two-stage quad waits in lod_hold
    logic        lod_in_v, lod_stg, lod_last;
    logic signed [47:0] lu [3], lv [3];
    logic signed [15:0] lod_bias;
    logic [2:0]  lod_minf;
    logic        lod_magf;
    logic [3:0]  lod_maxl;
    logic        lod_v;
    logic [3:0]  lod_l0, lod_l1;
    logic [7:0]  lod_f;
    logic        lod_lin;
    logic [1:0]  ldl [1:9];                 // {stage, last} beside tex_lod
    logic [16:0] lod_r, lod_hold;
    tex_lod u_lod (.clk, .valid_in(lod_in_v), .u0(lu[0]), .v0(lv[0]), .u1(lu[1]), .v1(lv[1]),
        .u2(lu[2]), .v2(lv[2]), .lod_bias(lod_bias), .min_filter(lod_minf), .mag_filter(lod_magf),
        .max_level(lod_maxl), .valid_out(lod_v), .lambda(), .l0(lod_l0), .l1(lod_l1), .f(lod_f), .linear(lod_lin));
    assign lod_r = {lod_l0, lod_l1, lod_f, lod_lin};
    always_ff @(posedge clk) begin
        ldl[1] <= {lod_stg, lod_last};
        for (int k = 2; k <= 9; k++) ldl[k] <= ldl[k-1];
        if (lod_v && !ldl[9][0]) lod_hold <= lod_r;
    end
    logic        lf_v, lf_pop;
    logic [33:0] lf_dout;
    sync_fifo #(.W(34), .DEPTH(QD)) u_lf (.clk, .rst, .wr(lod_v && ldl[9][0]),
        .din(ldl[9][1] ? {lod_r, lod_hold} : {17'd0, lod_r}),
        .pop(lf_pop), .dout(lf_dout), .dvalid(lf_v), .count());

    function automatic logic signed [47:0] tc(input logic signed [31:0] st, input logic [3:0] lg);
        return 48'(st) <<< lg;                 // texel_coords: S16.16 << log2 size (never saturates)
    endfunction

    always_ff @(posedge clk) begin
        qf_wr <= 1'b0; lod_in_v <= 1'b0;
        // stage 1's LOD of a two-stage quad, the clock after its row 1 (no row 1 comes then)
        if (l2_pend) begin
            lu[0] <= tc(l2_st[0][0], c_log2w[{l2_slot, 1'b1}]); lv[0] <= tc(l2_st[0][1], c_log2h[{l2_slot, 1'b1}]);
            lu[1] <= tc(l2_st[1][0], c_log2w[{l2_slot, 1'b1}]); lv[1] <= tc(l2_st[1][1], c_log2h[{l2_slot, 1'b1}]);
            lu[2] <= tc(l2_st[2][0], c_log2w[{l2_slot, 1'b1}]); lv[2] <= tc(l2_st[2][1], c_log2h[{l2_slot, 1'b1}]);
            lod_bias <= c_bias[{l2_slot, 1'b1}]; lod_minf <= c_minf[{l2_slot, 1'b1}]; lod_magf <= c_magf[{l2_slot, 1'b1}];
            lod_maxl <= c_maxlvl[{l2_slot, 1'b1}];
            lod_in_v <= 1'b1; lod_stg <= 1'b1; lod_last <= 1'b1;
            l2_pend <= 1'b0;
        end
        if (rst) begin
            h_v <= 1'b0; l2_pend <= 1'b0;
        end else if (in_v) begin
            if (!in_row) begin
                h_v <= 1'b1; h_row <= cur_row; h_ten <= in_ten;
            end else begin
                // row 1: the first enabled stage's LOD from pixels 0, 1 (the held row) and 2 (lane 0 here)
                logic [1:0] present;
                lu[0] <= tc(h_row[4 + 64*fs +: 32], c_log2w[ics]);
                lv[0] <= tc(h_row[36 + 64*fs +: 32], c_log2h[ics]);
                lu[1] <= tc(h_row[LW + 4 + 64*fs +: 32], c_log2w[ics]);
                lv[1] <= tc(h_row[LW + 36 + 64*fs +: 32], c_log2h[ics]);
                lu[2] <= tc(in_st[0][2*fs], c_log2w[ics]);
                lv[2] <= tc(in_st[0][2*fs + 1], c_log2h[ics]);
                lod_bias <= c_bias[ics]; lod_minf <= c_minf[ics]; lod_magf <= c_magf[ics];
                lod_maxl <= c_maxlvl[ics];
                lod_in_v <= 1'b1; lod_stg <= fs; lod_last <= (lten != 2'b11);
                if (lten == 2'b11) begin
                    l2_pend <= 1'b1; l2_slot <= islot;
                    l2_st[0][0] <= h_row[68 +: 32];      l2_st[0][1] <= h_row[100 +: 32];
                    l2_st[1][0] <= h_row[LW + 68 +: 32]; l2_st[1][1] <= h_row[LW + 100 +: 32];
                    l2_st[2][0] <= in_st[0][2];          l2_st[2][1] <= in_st[0][3];
                end
                // the quad: the held row 0 and this row
                present = {(in_cov[0] != 4'd0) || (in_cov[1] != 4'd0),
                           (h_row[3:0] != 4'd0) || (h_row[LW +: 4] != 4'd0)};
                // the slot's texture sizes and formats go with the quad: the passes take them from
                // it, not through the slot's mux (the slot does not change while they are here)
                qf_wr <= 1'b1;
                qf_din <= {c_fmt[{islot, 1'b1}], c_log2h[{islot, 1'b1}], c_log2w[{islot, 1'b1}],
                           c_fmt[{islot, 1'b0}], c_log2h[{islot, 1'b0}], c_log2w[{islot, 1'b0}],
                           h_ten, present, cur_row, h_row};
                h_v <= 1'b0;
            end
        end
    end
`ifdef VERILATOR
    always_ff @(posedge clk) if (l2_pend && in_v && in_row) $display("TEXUNIT: row 1 in the clock of a stage-1 LOD");
`endif

    // ------------------------------------------------------------------ pass generator
    // Two paths (2026-11-17): path 0 takes stage 0's passes, and an empty pass for a row without
    // stage 0 (so that every row goes through it, in order); path 1 takes stage 1's. Each has its
    // own tap units, skid, cache (a whole tex_cache each), decoders and filters. A row's passes
    // are issued on both paths together, one a clock on each (a trilinear stage takes two: level
    // 0, then level 1); the row's results meet behind the filters (a join FIFO per path, one
    // entry a row) before the texture environments.
    localparam int NP = 2;
    localparam int SKD = 16;
    localparam int PPW = 2 + 1 + 1 + 1 + 1 + 1 + 8 + 2;   // {slot, row last, stage, level, stage final, null, f, bpp}
    localparam int SKW0 = 8 + 8 * 26 + 8 * 6 + 2 + 32 + PPW + 8;
    localparam int TL  = 6;
    localparam int LBW = 26;                // a level base: a line address
    localparam int SKW = SKW0;
    localparam int CPW = 64;
    localparam int JD = 64;                 // rows a join FIFO holds
    // side FIFO: the row's lane data and stages, one entry per row
    logic        rf_wr, rf_pop, rf_v;
    logic [RW+2-1:0] rf_din, rf_dout;
    logic [8:0]  rf_count;
    logic [7:0]  pg_seq;                    // row sequence number (travels with the passes; checks)
    sync_fifo #(.W(RW + 2), .DEPTH(256)) u_rf (.clk, .rst, .wr(rf_wr), .din(rf_din), .pop(rf_pop),
        .dout(rf_dout), .dvalid(rf_v), .count(rf_count));

    // per path: the issue registers of the tap units and the payload beside them
    logic        tp_v [2];
    logic signed [47:0] tp_u [2][2], tp_v_ [2][2];   // [path][lane]
    logic [3:0]  tp_level [2];
    logic        tp_lin [2];
    logic [1:0]  tp_slot [2];
    logic [PPW-1:0] tp_pay [2][0:TL];
    logic [7:0]  tp_seq [2][0:TL];
    logic [7:0]  tp_use [2][0:TL];
    logic        tp_valid [2][0:TL];
    logic        tap_v [2][2];
    logic [25:0] tap_line [2][2][4];       // [path][lane][tap]
    logic [5:0]  tap_off [2][2][4];
    logic        tap_sub [2][2][4];        // a sub-texel select of other layouts (unused here)
    logic [7:0]  tap_fu [2][2], tap_fv [2][2];
    // level bases: one RAM per stage (path 0 reads stage 0's, path 1 stage 1's), read at {slot,
    // level} of the pass being issued, so the word arrives with the tap units' input registers
    (* ramstyle = "M10K" *) logic [LBW-1:0] lbr0 [64];
    (* ramstyle = "M10K" *) logic [LBW-1:0] lbr1 [64];
    logic [LBW-1:0] lb_q [2];
    logic [5:0]  lb_ra [2];
    always_ff @(posedge clk) begin
        if (lb_we) begin lbr0[{lb_slot, lb_level}] <= lb_data[0]; lbr1[{lb_slot, lb_level}] <= lb_data[1]; end
        lb_q[0] <= lbr0[lb_ra[0]]; lb_q[1] <= lbr1[lb_ra[1]];
    end
    genvar ln, pa, t;
    generate for (pa = 0; pa < NP; pa++) begin : g_tp
        for (ln = 0; ln < 2; ln++) begin : g_tap
            tex_tap u_tap (.clk, .valid_in(tp_v[pa]), .u(tp_u[pa][ln]), .v(tp_v_[pa][ln]), .level(tp_level[pa]),
                .linear(tp_lin[pa]), .log2w(c_log2w[{tp_slot[pa], 1'(pa)}]), .log2h(c_log2h[{tp_slot[pa], 1'(pa)}]),
                .bpp_class(bpp_of(c_fmt[{tp_slot[pa], 1'(pa)}])), .wrap_s(c_wraps[{tp_slot[pa], 1'(pa)}]),
                .wrap_t(c_wrapt[{tp_slot[pa], 1'(pa)}]), .base(lb_q[pa]),
                .valid_out(tap_v[pa][ln]), .line(tap_line[pa][ln]), .offset(tap_off[pa][ln]), .fu(tap_fu[pa][ln]),
                .fv(tap_fv[pa][ln]));
            for (t = 0; t < 4; t++) begin : g_nosub
                assign tap_sub[pa][ln][t] = 1'b0;
            end
        end
    end endgenerate

    // a stage's passes as {level 1 (trilinear), level 0}; its lod {l0, l1, f, lin}
    function automatic logic [1:0] stage_passes(input logic en, input logic [16:0] ls);
        return en ? {(ls[8:1] != 8'd0), 1'b1} : 2'b00;
    endfunction

    // The generator works on the quad at the FIFO head: it starts a row and issues that row's first
    // passes in the same clock, keeps a row that needs more passes in pg_rowd, and pops the quad
    // (combinationally) when its last present row starts, so a quad of single passes takes two
    // clocks, the walker's rate.
    logic        pg_inrow;                  // a started row has passes left
    logic        pg_ri;                     // next row of the head quad
    logic [RW-1:0] pg_rowd;
    logic [CW-1:0] pg_cfg, s_cfg;           // the row's {fmt, log2h, log2w} of stage 1, of stage 0
    logic [33:0] pg_lodr, s_lod;
    logic [1:0]  pg_todo [2], h_todo [2], s_todo [2];   // per path: {level-1 pass, level-0 pass} to issue
    logic [1:0]  present, hten;
    logic        hr, room, pg_start, pg_skip, last_row, act, s_null;
    logic [RW-1:0] hrow, s_row;
    logic [1:0]  n_slot;
    logic        n_lvl [2];
    logic [16:0] n_ls [2];
    logic [3:0]  n_level [2], n_lw [2], n_lh [2], n_fmt [2];
    logic [4:0]  sk_room [2];               // a skid's entries in use or on the way
    always_comb begin
        present  = qf_dout[QW-CW-3 -: 2];
        hten     = qf_dout[QW-CW-1 -: 2];
        hr       = (!pg_ri && present[0]) ? 1'b0 : 1'b1;
        hrow     = hr ? qf_dout[RW +: RW] : qf_dout[0 +: RW];
        h_todo[0] = stage_passes(hten[0], lf_dout[16:0]);
        h_todo[1] = stage_passes(hten[1], lf_dout[33:17]);
        room     = (sk_room[0] < 5'(SKD - 2)) && (sk_room[1] < 5'(SKD - 2));
        // a row starts only with a place in the side FIFO: the caches hold more rows than that FIFO
        // (their reorder buffers); a started row's further passes never wait for it
        pg_start = !pg_inrow && qf_v && lf_v && present[hr] && room && (rf_count < 9'd254);
        pg_skip  = !pg_inrow && qf_v && lf_v && !present[hr];
        last_row = hr || !present[1];
        qf_pop   = pg_skip || (pg_start && last_row);
        lf_pop   = qf_pop;
        act      = pg_start || (pg_inrow && room);
        s_row    = pg_inrow ? pg_rowd : hrow;
        s_lod    = pg_inrow ? pg_lodr : lf_dout;
        s_cfg    = pg_inrow ? pg_cfg : qf_dout[QW-1 -: CW];
        s_todo[0] = pg_inrow ? pg_todo[0] : h_todo[0];
        s_todo[1] = pg_inrow ? pg_todo[1] : h_todo[1];
        s_null   = !pg_inrow && !hten[0];   // path 0's empty pass goes with the row's start
        n_slot   = s_row[172 + MW - 1 -: 2];               // lane 0's metadata
        for (int p = 0; p < 2; p++) begin
            n_lvl[p]   = !s_todo[p][0];                    // level 0 first, then level 1
            n_ls[p]    = p ? s_lod[33:17] : s_lod[16:0];
            n_level[p] = n_lvl[p] ? n_ls[p][12:9] : n_ls[p][16:13];
            {n_fmt[p], n_lh[p], n_lw[p]} = p ? s_cfg[12 +: 12] : s_cfg[0 +: 12];
            lb_ra[p]   = {n_slot, n_level[p]};
        end
    end

    always_ff @(posedge clk) begin
        logic [1:0] rest [2];
        rf_wr <= 1'b0;
        tp_v[0] <= 1'b0; tp_v[1] <= 1'b0;
        if (pg_skip) pg_ri <= 1'b0;
        if (pg_start) begin
            rf_wr <= 1'b1; rf_din <= {hten, hrow};
            pg_seq <= pg_seq + 8'd1;
            pg_ri <= !last_row;
            pg_rowd <= hrow; pg_lodr <= lf_dout; pg_cfg <= qf_dout[QW-1 -: CW];
        end
        if (act) begin
            for (int p = 0; p < 2; p++) begin
                rest[p] = s_todo[p] & (n_lvl[p] ? 2'b00 : 2'b10);   // what is left after this clock's pass
                tp_seq[p][0] <= pg_inrow ? pg_seq - 8'd1 : pg_seq;
                tp_slot[p] <= n_slot;
                if (s_todo[p] != 2'b00) begin
                    // the next pass of stage p: the stage's result is complete after a level-1 pass or
                    // a level-0 pass with none to follow; the path's last pass of the row is its stage's
                    logic lin;
                    lin = n_ls[p][0];
                    tp_v[p] <= 1'b1; tp_lin[p] <= lin; tp_level[p] <= n_level[p];
                    for (int l = 0; l < 2; l++) begin
                        tp_u[p][l]  <= tc(s_row[LW*l + 4 + 64*p +: 32], n_lw[p]);
                        tp_v_[p][l] <= tc(s_row[LW*l + 4 + 64*p + 32 +: 32], n_lh[p]);
                    end
                    tp_pay[p][0] <= {n_slot, rest[p] == 2'b00, 1'(p), n_lvl[p], rest[p] == 2'b00, 1'b0,
                                     (n_lvl[p] ? n_ls[p][8:1] : 8'd0), bpp_of(n_fmt[p])};
                    tp_use[p][0] <= {(s_row[LW +: 4] != 4'd0) ? (lin ? 4'hF : 4'h1) : 4'h0,
                                     (s_row[0 +: 4] != 4'd0) ? (lin ? 4'hF : 4'h1) : 4'h0};
                end else if (p == 0 && s_null) begin
                    // path 0's empty pass for a row without stage 0: keeps the row in order through it
                    tp_v[p] <= 1'b1; tp_lin[p] <= 1'b0; tp_level[p] <= 4'd0;
                    for (int l = 0; l < 2; l++) begin tp_u[p][l] <= 48'sd0; tp_v_[p][l] <= 48'sd0; end
                    tp_pay[p][0] <= {n_slot, 1'b1, 1'b0, 1'b0, 1'b1, 1'b1, 8'd0, 2'd0};
                    tp_use[p][0] <= 8'd0;
                end
                pg_todo[p] <= rest[p];
            end
            pg_inrow <= (rest[0] != 2'b00) || (rest[1] != 2'b00);
        end
        if (rst) begin
            pg_inrow <= 1'b0; pg_ri <= 1'b0; pg_seq <= 8'd0;
        end
        // payload delay lines beside the tap units: index k is valid k clocks after the issue
        // register (index 0 is that register), so index TL meets the taps' outputs
        for (int p = 0; p < 2; p++)
            for (int k = 1; k <= TL; k++) begin
                tp_pay[p][k] <= tp_pay[p][k-1]; tp_seq[p][k] <= tp_seq[p][k-1]; tp_use[p][k] <= tp_use[p][k-1];
                tp_valid[p][k] <= tp_valid[p][k-1] && !rst;
            end
    end
    assign tp_valid[0][0] = tp_v[0];
    assign tp_valid[1][0] = tp_v[1];

    // ------------------------------------------------------------------ the caches
    // Two builds (doc/BUDGET.md, "Two textures a clock"): by default each path has a cache of its
    // own (tex_cache: path 0 holds stage 0's texels, path 1 stage 1's), both at the core's clock;
    // with the define PND_TEX_DP one cache serves both paths, the lines of both stages in its
    // 16 KB, its data banks read twice a clock at clk_2x (tex_cache_dp). What a path's cache
    // gives out: a pass's texel words, in order.
    logic        po_take [2];               // a pass taken by the path this clock
    logic        po_room [2];               // the path can take what is in flight and more
    logic [31:0] po_word [2][8];
    logic [1:0]  po_byte [2][8];
    logic [1:0]  po_bpp [2];
    logic [CPW-1:0] po_pay [2];
    logic        sk_idle [2], c_idle [2];
    logic [31:0] cmiss [2];
`ifndef PND_TEX_DP
    // the caches' fills, one port: both caches' line reads go out on the unit's one memory port,
    // taken in turn when both ask; the beats come back in the order of the reads, each read's
    // eight to the cache that asked. The read shown may change while the port is busy: the core's
    // arbiter takes a command's address in the clock it accepts it (ddr_arb.sv), and a cache
    // keeps asking until then.
    logic        cm_rd [2], cm_busy [2], cm_rdy [2];
    logic [28:0] cm_addr [2];
    logic [7:0]  cm_bcnt [2];
    logic        arb_b, arb_last_b;
    logic        id_wr, id_v, id_pop;
    logic [0:0]  id_din, id_dout;
    logic [2:0]  beat;
    always_comb begin
        arb_b    = cm_rd[1] && (!cm_rd[0] || !arb_last_b);
        m_rd     = cm_rd[0] || cm_rd[1];
        m_addr   = arb_b ? cm_addr[1] : cm_addr[0];
        m_bcnt   = arb_b ? cm_bcnt[1] : cm_bcnt[0];
        cm_busy[0] = m_busy || arb_b;
        cm_busy[1] = m_busy || !arb_b;
        id_wr    = m_rd && !m_busy;
        id_din   = arb_b;
        cm_rdy[0] = m_dout_ready && id_v && !id_dout[0];
        cm_rdy[1] = m_dout_ready && id_v && id_dout[0];
        id_pop   = m_dout_ready && id_v && (beat == 3'd7);
    end
    sync_fifo #(.W(1), .DEPTH(32)) u_id (.clk, .rst, .wr(id_wr), .din(id_din), .pop(id_pop),
        .dout(id_dout), .dvalid(id_v), .count());
    always_ff @(posedge clk) begin
        if (id_wr) arb_last_b <= arb_b;
        if (m_dout_ready && id_v) beat <= beat + 3'd1;
        if (rst) begin arb_last_b <= 1'b0; beat <= 3'd0; end
    end
`ifdef VERILATOR
    always_ff @(posedge clk) if (m_dout_ready && !id_v) $display("TEXUNIT: a fill beat with no read waiting");
`endif

    // per path: a skid between the tap units (6 clocks, not stallable) and the path's cache
    generate for (pa = 0; pa < NP; pa++) begin : g_path
        logic [4:0]  sk_inflight;
        logic        sk_wr, sk_v, sk_pop;
        logic [SKW-1:0] sk_din, sk_dout;
        logic [5:0]  sk_count;
        sync_fifo #(.W(SKW), .DEPTH(SKD)) u_sk (.clk, .rst, .wr(sk_wr), .din(sk_din), .pop(sk_pop),
            .dout(sk_dout), .dvalid(sk_v), .count(sk_count));
        always_ff @(posedge clk) begin
            if (rst) sk_inflight <= 5'd0;
            else sk_inflight <= sk_inflight + (tp_v[pa] ? 5'd1 : 5'd0) - (tp_valid[pa][TL] ? 5'd1 : 5'd0);
        end
        assign sk_room[pa] = 5'(sk_count) + sk_inflight;
        assign sk_idle[pa] = (sk_inflight == 5'd0) && !sk_v;
        always_comb begin
            sk_wr = tp_valid[pa][TL];
            sk_din = '0;
            sk_din[7:0] = tp_use[pa][TL];
            for (int l = 0; l < 2; l++)
                for (int k = 0; k < 4; k++) begin
                    sk_din[8 + 26*(4*l + k) +: 26] = tap_line[pa][l][k];
                    sk_din[8 + 208 + 6*(4*l + k) +: 6] = tap_off[pa][l][k];
                end
            sk_din[264 +: 2] = tp_pay[pa][TL][1:0];
            sk_din[266 +: 32] = {tap_fv[pa][1], tap_fu[pa][1], tap_fv[pa][0], tap_fu[pa][0]};
            sk_din[298 +: PPW] = tp_pay[pa][TL];
            sk_din[298 + PPW +: 8] = tp_seq[pa][TL];
        end
        logic        c_in_ready, c_out_v;
        logic [25:0] c_line [8];
        logic [5:0]  c_off [8];
        logic [CPW-1:0] c_pay_in;
        always_comb for (int k = 0; k < 8; k++) begin
            c_line[k] = sk_dout[8 + 26*k +: 26];
            c_off[k]  = sk_dout[216 + 6*k +: 6];
        end
        assign c_pay_in = CPW'({sk_dout[298 + PPW +: 8], sk_dout[298 +: PPW], sk_dout[266 +: 32]});
        wire [1:0] c_lay = sk_dout[264 +: 2];
        assign sk_pop = sk_v && c_in_ready;
        tex_cache #(.PW(CPW), .FD(pa ? 256 : 512)) u_cache (
            .clk, .rst, .in_valid(sk_v), .in_ready(c_in_ready), .in_use(sk_dout[7:0]), .in_line(c_line),
            .in_off(c_off), .in_bpp(c_lay), .in_pay(c_pay_in), .inval,
            .out_valid(c_out_v), .out_ready(po_room[pa]), .out_word(po_word[pa]), .out_byte(po_byte[pa]),
            .out_bpp(po_bpp[pa]), .out_pay(po_pay[pa]),
            .m_rd(cm_rd[pa]), .m_addr(cm_addr[pa]), .m_bcnt(cm_bcnt[pa]), .m_busy(cm_busy[pa]), .m_dout(m_dout),
            .m_dout_ready(cm_rdy[pa]), .st_pairs(), .st_misses(cmiss[pa]), .idle(c_idle[pa]));
        assign po_take[pa] = c_out_v && po_room[pa];
    end endgenerate
`else
    // one skid of groups between the tap units and the cache: a group is the passes the two paths
    // issued in one clock, {overlap, halves there, half B, half A}, each half as a path's skid
    // entry in the other build
    localparam int GW = 2 * SKW + 3;
    logic [4:0]  gk_inflight;
    logic        gk_wr, gk_v, gk_pop, gk_ovl;
    logic [GW-1:0] gk_din, gk_dout;
    logic [5:0]  gk_count;
    sync_fifo #(.W(GW), .DEPTH(SKD)) u_gk (.clk, .rst, .wr(gk_wr), .din(gk_din), .pop(gk_pop),
        .dout(gk_dout), .dvalid(gk_v), .count(gk_count));
    always_ff @(posedge clk) begin
        if (rst) gk_inflight <= 5'd0;
        else gk_inflight <= gk_inflight + ((tp_v[0] || tp_v[1]) ? 5'd1 : 5'd0)
                                        - ((tp_valid[0][TL] || tp_valid[1][TL]) ? 5'd1 : 5'd0);
    end
    assign sk_room[0] = 5'(gk_count) + gk_inflight;
    assign sk_room[1] = sk_room[0];
    assign sk_idle[0] = (gk_inflight == 5'd0) && !gk_v;
    assign sk_idle[1] = sk_idle[0];
    always_comb begin
        gk_wr = tp_valid[0][TL] || tp_valid[1][TL];
        gk_din = '0;
        gk_ovl = 1'b0;
        for (int h = 0; h < 2; h++) begin
            gk_din[SKW*h +: 8] = tp_valid[h][TL] ? tp_use[h][TL] : 8'd0;
            for (int l = 0; l < 2; l++)
                for (int k = 0; k < 4; k++) begin
                    gk_din[SKW*h + 8 + 26*(4*l + k) +: 26] = tap_line[h][l][k];
                    gk_din[SKW*h + 216 + 6*(4*l + k) +: 6] = tap_off[h][l][k];
                end
            gk_din[SKW*h + 264 +: 2] = tp_pay[h][TL][1:0];
            gk_din[SKW*h + 266 +: 32] = {tap_fv[h][1], tap_fu[h][1], tap_fv[h][0], tap_fu[h][0]};
            gk_din[SKW*h + 298 +: PPW] = tp_pay[h][TL];
            gk_din[SKW*h + 298 + PPW +: 8] = tp_seq[h][TL];
        end
        // the halves' taps in use read a common set: the cache takes the group as two
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 8; j++)
                if (tp_valid[0][TL] && tp_valid[1][TL] && tp_use[0][TL][i] && tp_use[1][TL][j]
                    && tap_line[0][i >> 2][i & 3][5:0] == tap_line[1][j >> 2][j & 3][5:0]) gk_ovl = 1'b1;
        gk_din[2*SKW +: 2] = {tp_valid[1][TL], tp_valid[0][TL]};
        gk_din[2*SKW + 2] = gk_ovl;
    end
    logic        cd_in_ready, cd_out_v, cd_out_ready;
    logic [1:0]  cd_hv;
    logic [15:0] cd_use;
    logic [25:0] cd_line [16];
    logic [5:0]  cd_off [16];
    logic [1:0]  cd_bpp_in [2], cd_bpp [2];
    logic [63:0] cd_pay_in [2], cd_pay [2];
    logic [31:0] cd_word [16];
    logic [1:0]  cd_byte [16];
    always_comb
        for (int h = 0; h < 2; h++) begin
            cd_use[8*h +: 8] = gk_dout[SKW*h +: 8];
            for (int k = 0; k < 8; k++) begin
                cd_line[8*h + k] = gk_dout[SKW*h + 8 + 26*k +: 26];
                cd_off[8*h + k]  = gk_dout[SKW*h + 216 + 6*k +: 6];
            end
            cd_bpp_in[h] = gk_dout[SKW*h + 264 +: 2];
            cd_pay_in[h] = 64'({gk_dout[SKW*h + 298 + PPW +: 8], gk_dout[SKW*h + 298 +: PPW], gk_dout[SKW*h + 266 +: 32]});
        end
    assign gk_pop = gk_v && cd_in_ready;
    assign cd_out_ready = po_room[0] && po_room[1];
    tex_cache_dp #(.PW(64), .FD(512)) u_cdp (
        .clk, .clk_2x, .rst, .in_valid(gk_v), .in_ready(cd_in_ready), .in_hv(gk_dout[2*SKW +: 2]),
        .in_ovl(gk_dout[2*SKW + 2]), .in_use(cd_use), .in_line(cd_line), .in_off(cd_off), .in_bpp(cd_bpp_in),
        .in_pay(cd_pay_in), .inval,
        .out_valid(cd_out_v), .out_ready(cd_out_ready), .out_hv(cd_hv), .out_word(cd_word), .out_byte(cd_byte),
        .out_bpp(cd_bpp), .out_pay(cd_pay),
        .m_rd, .m_addr, .m_bcnt, .m_busy, .m_dout, .m_dout_ready, .st_pairs(), .st_misses(cmiss[0]), .idle(c_idle[0]));
    assign cmiss[1] = 32'd0;
    assign c_idle[1] = 1'b1;
    always_comb
        for (int h = 0; h < 2; h++) begin
            po_take[h] = cd_out_v && cd_out_ready && cd_hv[h];
            for (int k = 0; k < 8; k++) begin po_word[h][k] = cd_word[8*h + k]; po_byte[h][k] = cd_byte[8*h + k]; end
            po_bpp[h] = cd_bpp[h];
            po_pay[h] = cd_pay[h];
        end
`endif

    // ------------------------------------------------------------------ per path: decode, filters, join
    // texel: decode (3 clocks) -> filter (6) -> lerp with the held level (3) -> result (3 more)
    localparam int DL = 9;
    logic        j_v [2], j_pop [2];
    logic [63:0] j_dout [2];                // a row's stage texels, {lane 1, lane 0}
    generate for (pa = 0; pa < NP; pa++) begin : g_back
        // the cache's output as the back path takes it, the in-flight count unchanged (from the take)
        logic        b_take;
        logic [31:0] b_word [8];
        logic [1:0]  b_byte [8];
        logic [CPW-1:0] b_pay;
        always_comb begin
            b_take = po_take[pa]; b_word = po_word[pa]; b_byte = po_byte[pa]; b_pay = po_pay[pa];
        end
        // decode (the pass's {slot, stage}: the path's stage)
        logic [31:0] dec [2][4];
        logic [3:0]  pass_fmt;
        wire [2:0] pass_index = {b_pay[32 + 16 -: 2], 1'(pa)};
        always_comb pass_fmt = c_fmt[pass_index];
        // Pick the mode from the same slot and stage as the format. Delay
        // it alongside decode, including bubbles and the second mip pass.
        logic [2:0] three;
        always_ff @(posedge clk) three <= {three[1:0], c_three[pass_index]};
        for (ln = 0; ln < 2; ln++) begin : g_dec
            for (t = 0; t < 4; t++) begin : g_t
                tex_decode u_dec (.clk, .fmt(pass_fmt), .word(b_word[4*ln + t]), .byte_ofs(b_byte[4*ln + t]),
                    .pal_we(1'b0), .pal_waddr(8'd0), .pal_wdata(32'd0), .rgba(dec[ln][t]));
            end
        end
        // payload beside decode (3) and filter (6): flip-flops to 3 (the weights are used there), RAM to 9
        logic [63:0] dp [1:DL];
        logic        dv [1:DL];
        always_ff @(posedge clk) begin
            dv[1] <= b_take && !rst; dp[1] <= b_pay[63:0];
            for (int k = 2; k <= 3; k++) dp[k] <= dp[k-1];
            for (int k = 2; k <= DL; k++) dv[k] <= dv[k-1];
        end
        delay_ram #(.W(64), .D(DL - 3)) u_dp (.clk, .din(dp[3]), .dout(dp[DL]));
        logic [31:0] bil [2];
        for (ln = 0; ln < 2; ln++) begin : g_bil
            tex_filter u_filter (.clk, .three_point(three[2]),
                .t00(dec[ln][0]), .t10(dec[ln][1]), .t01(dec[ln][2]), .t11(dec[ln][3]),
                .fu(dp[3][16*ln +: 8]), .fv(dp[3][16*ln + 8 +: 8]), .result(bil[ln]));
        end
        // trilinear: a level-1 pass blends with the held level-0 result; every pass takes the lerp
        logic [31:0] held [2];
        logic [31:0] la [2], lb [2];
        logic [7:0]  lfw;
        always_comb begin
            lfw = dp[DL][34 +: 8] & {8{dp[DL][44]}};      // the trilinear fraction on a level-1 pass
            for (int l = 0; l < 2; l++) begin
                la[l] = dp[DL][44] ? held[l] : bil[l];
                lb[l] = bil[l];
            end
        end
        always_ff @(posedge clk) if (dv[DL]) begin held[0] <= bil[0]; held[1] <= bil[1]; end
        logic [31:0] tri_r [2];
        for (ln = 0; ln < 2; ln++) begin : g_tri
            for (t = 0; t < 4; t = t + 2) begin : g_c
                lerp8x2 #(.MULTSTYLE("dsp")) u_l (.clk, .a0(la[ln][8*t +: 8]), .b0(lb[ln][8*t +: 8]),
                    .a1(la[ln][8*t + 8 +: 8]), .b1(lb[ln][8*t + 8 +: 8]), .f(lfw),
                    .r0(tri_r[ln][8*t +: 8]), .r1(tri_r[ln][8*t + 8 +: 8]));
            end
        end
        logic        tv [1:3];
        logic [63:0] tpay [1:3];
        always_ff @(posedge clk) begin
            tv[1] <= dv[DL] && !rst; tpay[1] <= dp[DL];
            for (int k = 2; k <= 3; k++) begin tv[k] <= tv[k-1]; tpay[k] <= tpay[k-1]; end
        end
        // passes between the cache's output and the join FIFO (the cache waits while the FIFO
        // could not take them all)
        logic [4:0]  inflight;
        logic [6:0]  j_count;
        always_ff @(posedge clk) begin
            if (rst) inflight <= 5'd0;
            else inflight <= inflight + (po_take[pa] ? 5'd1 : 5'd0) - (tv[3] ? 5'd1 : 5'd0);
        end
        assign po_room[pa] = (7'(inflight) + j_count) < 7'(JD - 2);
        // the join FIFO: the path's last pass of a row brings the stage's texels (0 for an empty pass)
        // pay bits (from bit 32): [1:0] bpp, [9:2] f, [10] null, [11] stage final, [12] level, [13] stage,
        // [14] the path's last pass of the row, [16:15] slot
        logic        j_wr;
        logic [63:0] j_din;
        always_comb begin
            j_wr  = tv[3] && tpay[3][32 + 14];
            j_din = tpay[3][32 + 10] ? 64'd0 : {tri_r[1], tri_r[0]};
        end
        sync_fifo #(.W(64), .DEPTH(JD)) u_j (.clk, .rst, .wr(j_wr), .din(j_din), .pop(j_pop[pa]),
            .dout(j_dout[pa]), .dvalid(j_v[pa]), .count(j_count));
    end endgenerate
    // one path: path 1's outputs at rest (continuous assignments, as the instances drive path 0's)
    generate if (NP == 1) begin : g_one_path
        for (ln = 0; ln < 2; ln++) begin : g_l
            assign tap_v[1][ln] = 1'b0;
            assign tap_fu[1][ln] = '0;
            assign tap_fv[1][ln] = '0;
            for (t = 0; t < 4; t++) begin : g_t
                assign tap_line[1][ln][t] = '0;
                assign tap_off[1][ln][t] = '0;
            end
        end
`ifndef PND_TEX_DP
        assign cm_rd[1] = 1'b0;
        assign cm_addr[1] = '0;
        assign cm_bcnt[1] = '0;
        assign sk_room[1] = 5'd0;
        assign sk_idle[1] = 1'b1;
        assign po_take[1] = 1'b0;
        assign po_bpp[1] = '0;
        assign po_pay[1] = '0;
        assign cmiss[1] = '0;
        assign c_idle[1] = 1'b1;
        for (t = 0; t < 8; t++) begin : g_w
            assign po_word[1][t] = '0;
            assign po_byte[1][t] = '0;
        end
`endif
        assign po_room[1] = 1'b1;
        assign j_v[1] = 1'b0;
        assign j_dout[1] = '0;
    end endgenerate
    assign st_misses = cmiss[0] + cmiss[1];

    // ------------------------------------------------------------------ rows: the two paths meet, then texenv
    // a row leaves when path 0's entry is there (every row has one) and path 1's if the row has stage 1
    logic        e_v;
    logic [RW+2-1:0] e_row;
    logic [31:0] e_ct [2][2];               // [lane][stage]
    wire         r_go = rf_v && j_v[0] && (!rf_dout[RW + 1] || j_v[1]);
    assign j_pop[1] = r_go && rf_dout[RW + 1];
    assign rf_pop   = r_go;
    assign j_pop[0] = r_go;
    always_ff @(posedge clk) begin
        e_v <= r_go && !rst;
        if (r_go) begin
            e_row <= rf_dout;
            for (int l = 0; l < 2; l++) begin
                e_ct[l][0] <= j_dout[0][32*l +: 32];
                e_ct[l][1] <= j_dout[1][32*l +: 32];
            end
        end
    end

    // texenv: stage 0 then stage 1 per lane; disabled stages pass the previous color.
    // The row's output fields, the primary colors and the stage-1 texels wait in RAM delays.
    localparam int EL = 7;                  // texenv latency
    localparam int OFW = 4 + 8 + MW;        // per lane: cov, fog, meta
    logic [31:0] cf0 [2], s0_out [2], s1_in [2], s1_out [2];
    logic        s0_v [2], s1_v [2];
    logic        edv [1:2*EL];
    logic [1:0]  eten [1:2*EL];
    logic [1:0]  esl [1:2*EL];              // the row's slot beside eten
    wire  [1:0]  e_slot = e_row[172 + MW - 1 -: 2];
    logic [2*OFW-1:0] of_in, of_out;
    logic [63:0] cf_d, ct1_d, s1in_d;
    always_comb begin
        for (int l = 0; l < 2; l++) begin
            cf0[l] = {e_row[LW*l + 132 + 24 +: 8], e_row[LW*l + 132 + 16 +: 8], e_row[LW*l + 132 + 8 +: 8], e_row[LW*l + 132 +: 8]};
            of_in[OFW*l +: OFW] = {e_row[LW*l + 172 +: MW], e_row[LW*l + 132 + 32 +: 8], e_row[LW*l +: 4]};
        end
    end
    always_ff @(posedge clk) begin
        edv[1] <= e_v && !rst; eten[1] <= e_row[RW +: 2]; esl[1] <= e_slot;
        for (int k = 2; k <= 2*EL; k++) begin edv[k] <= edv[k-1]; eten[k] <= eten[k-1]; esl[k] <= esl[k-1]; end
    end
    delay_ram #(.W(2 * OFW), .D(2 * EL)) u_of (.clk, .din(of_in), .dout(of_out));
    delay_ram #(.W(64), .D(EL)) u_cf (.clk, .din({cf0[1], cf0[0]}), .dout(cf_d));
    delay_ram #(.W(64), .D(EL)) u_ct1 (.clk, .din({e_ct[1][1], e_ct[0][1]}), .dout(ct1_d));
    delay_ram #(.W(64), .D(EL)) u_s1i (.clk, .din({s1_in[1], s1_in[0]}), .dout(s1in_d));
    generate for (ln = 0; ln < 2; ln++) begin : g_env
        texenv u_e0 (.clk, .valid_in(e_v), .ct(e_ct[ln][0]), .cc(c_envc[{e_slot, 1'b0}]), .cf(cf0[ln]), .cp(cf0[ln]),
            .cfg_rgb(c_env_rgb[{e_slot, 1'b0}]), .cfg_a(c_env_a[{e_slot, 1'b0}]), .valid_out(s0_v[ln]), .result(s0_out[ln]));
        assign s1_in[ln] = eten[EL][0] ? s0_out[ln] : cf_d[32*ln +: 32];      // stage 0 enabled?
        texenv u_e1 (.clk, .valid_in(s0_v[ln]), .ct(ct1_d[32*ln +: 32]), .cc(c_envc[{esl[EL], 1'b1}]), .cf(cf_d[32*ln +: 32]),
            .cp(s1_in[ln]), .cfg_rgb(c_env_rgb[{esl[EL], 1'b1}]), .cfg_a(c_env_a[{esl[EL], 1'b1}]), .valid_out(s1_v[ln]),
            .result(s1_out[ln]));
        always_ff @(posedge clk) begin
            logic [OFW-1:0] f;
            f = of_out[OFW*ln +: OFW];
            out_v[ln]     <= edv[2*EL] && (f[3:0] != 4'd0) && !rst;
            out_color[ln] <= eten[2*EL][1] ? s1_out[ln] : s1in_d[32*ln +: 32];
            out_fog[ln]   <= f[11:4];
            out_meta[ln]  <= f[12 +: MW];
            out_cov[ln]   <= f[3:0];
        end
    end endgenerate

    // the renderer's stall reaches the stepper at once, but up to PL rows (PL / 2 quads)
    // are already inside the dividers: keep 16 quads of room
    always_ff @(posedge clk) qfull <= (qf_count >= ($clog2(QD) + 1)'(QD - 16));
    assign idle = !h_v && !qf_v && !pg_inrow && sk_idle[0] && sk_idle[1] && c_idle[0] && c_idle[1] && !rf_v &&
                  !j_v[0] && !j_v[1] && !e_v && !l2_pend;
endmodule
