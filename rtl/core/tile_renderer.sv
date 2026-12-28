// tile_renderer.sv - Renders one binned frame from DDR (doc/CORE.md formats):
// the first end-to-end path of the core, untextured.
//
// The lanes hold two tiles (address bit 9 picks the buffer); tiles take
// the buffers in turn. For every tile of the frame descriptor's tile table
// that has records:
//   start  once the first record is in and the tile before the last one has
//          left the other buffer: the tile takes that buffer with a new
//          generation, so every entry reads as the start value until it is
//          written (tile_pixel_lane). A color clear of the whole tile with a
//          full color mask (SPEC §4.3) needs no load, and under the
//          descriptor's discard bit (SPEC §4.3, D18) no tile loads; such a
//          tile starts with the fresh tile (depth 0xFFFFFF, stencil 0, color
//          0) merged with that clear if it is one. Otherwise the pipeline
//          drains and the tile's framebuffer rows are loaded into the two
//          pixel lanes (every sample takes the pixel). While the tile still
//          holds its start value everywhere (no triangle and no sweep yet), a
//          clear of the whole tile is merged into that start value too: a
//          color clear followed by a depth clear sweeps nothing
//   walk   the tile's record list: the record reader (rec_fetch.sv, a DDR master
//          of its own) reads the lists and records ahead into a FIFO, and the
//          state snapshots of the records that change state into another; a
//          triangle record's words are streamed from it into record_prep, a
//          group of three words a clock, then the walker and the stepper are
//          loaded; a clear record drains the pipeline and runs a
//          read-modify-write sweep over the scissor rectangle through the
//          lanes' direct ports (unless it merges into the start value, as
//          above); a record with a different state snapshot takes it beside
//          its own groups and writes it into the next of the four state slots
//          once that slot (the oldest) is free
//   end    nothing waits: the next tile's records follow the last one, and
//          the pixels carry their buffer
//   resolve once a finished tile's last pixel is written and the write
//          engine is free, its entries are read between the lanes' pixels,
//          two samples averaged (or sample 0), into a FIFO that a write
//          engine of its own (a third DDR master) empties a row burst at a
//          time
// then the fence, after the last write-out. At a frame's start every entry
// of both buffers is marked unwritten (1,024 clocks beside the first
// tile's reads), so a frame takes up to 1,023 tiles per buffer.
//
// Pixel path per lane (lane = x parity): quad_planes -> persp_divide ->
// fog_alpha -> sync_fifo -> tile_pixel_lane. The pipeline between the stepper
// and the FIFO is not stallable; credits (pixels issued minus pixels taken
// from the FIFO) stall the walker and the stepper before the FIFO can fill.
// Texturing (rtl/texture/tex_unit.sv) sits between the dividers and
// fog_alpha; every quad row passes it (untextured rows take an empty pass),
// so pixels stay in submission order. Its cache fills use a second DDR port.
// The stepper emits every row once with both stages' s, t (the dividers carry
// four texture coordinates since 2026-11-18; a two-stage row was emitted twice
// before); a pixel takes one credit.
//
// Early depth rejection (SPEC §9.10.8, EZ): rtl/tile/depth_copy.sv mirrors the
// lanes' depth, each pixel's deepest sample, and the walker leaves a quad whose
// four pixels all fail the depth test against it with mask 0, as one outside
// an edge, before the stepper and the texture unit spend clocks on it. Only
// for LESS and LEQUAL with the stencil test off or keeping on both failures,
// and not for the rest of a tile once a record's depth function could raise
// the depth (the copy lags the pixels in flight; every write it misses must
// only lower it). A record does not start while a direct write (tile load,
// clear) is on its way into the copy.

module tile_renderer #(
    parameter bit EZ = 1'b1                 // early depth rejection
) (
    input  logic        clk,
    input  logic        clk_2x,             // twice clk, edge on edge (used with PND_TEX_DP: tex_cache.sv)
    input  logic        rst,
    input  logic        start,
    input  logic [31:0] desc_addr,          // byte address of the frame descriptor
    output logic        busy,
    output logic        done,               // one pulse after the fence

    output logic        ddr_rd,
    output logic        ddr_we,
    output logic [28:0] ddr_addr,           // 64-bit word address
    output logic [7:0]  ddr_burstcnt,
    output logic [63:0] ddr_din,
    output logic [7:0]  ddr_be,
    input  logic        ddr_busy,
    // the DDR read data, one copy per group of registers it is loaded into, each placed
    // next to its group (they cover the renderer; doc/TIMING.md §3.1)
    input  logic [63:0] ddr_dout,           // record words and state snapshots (the record reader's)
    input  logic [63:0] sq_dout,            // frame descriptor
    input  logic [63:0] ld_dout,            // tile load
    input  logic        ddr_dout_ready,

    // texture cache fills (a second master)
    output logic        tm_rd,
    output logic [28:0] tm_addr,
    output logic [7:0]  tm_bcnt,
    input  logic        tm_busy,
    input  logic [63:0] tm_dout,            // the DDR read data, a copy next to the cache
    input  logic        tm_dout_ready,

    // record reader (a fourth master): tile table, lists and records ahead of the sequencer
    output logic        rf_rd,
    output logic [28:0] rf_addr,
    output logic [7:0]  rf_bcnt,
    input  logic        rf_busy,
    input  logic        rf_dout_ready,      // its data is ddr_dout

    // tile write-out (a third master): the resolved rows, behind the next tile
    output logic        wo_we,
    output logic [28:0] wo_addr,
    output logic [7:0]  wo_bcnt,
    output logic [63:0] wo_din,
    output logic [7:0]  wo_be,
    input  logic        wo_busy,

    input  logic        v_we, v_start,      // vertex programs: only the ES 2 profile's renderer has them
    input  logic [2:0]  v_i,
    input  logic [31:0] v_w,
    input  logic [23:0] v_w0,
    input  logic [15:0] v_vsize,
    output logic        v_done,

    output logic [31:0] out_fb_base,        // framebuffer of the last accepted descriptor
    output logic [11:0] out_fb_w, out_fb_h,
    output logic [13:0] out_fb_stride,
    output logic        out_offscreen,      // the last accepted descriptor's frame is not shown
    output logic        bad_desc,           // the last start found no valid descriptor
    output logic [31:0] stat_tiles,
    output logic [31:0] stat_records,
    output logic [31:0] stat_pixels,
    output logic [31:0] stat_cycles
);
    assign v_done = 1'b0;
    localparam int NP = 10;                  // w, r, g, b, a, fog, s0, t0, s1, t1
    localparam int NO = 10;                  // stepper slots out: w, r, g, b, a, fog, s0, t0, s1, t1
    localparam int CREDIT_LIMIT = 496;       // lane FIFO depth 512; covers the texture unit's latency
                                             // (240 of 256 until 0.10.1: BUDGET.md, "deeper buffers")
    localparam int TAGW = 74;                // m_c x 5 (only the fog's, [39:32], is used since D28), m_t x 4, texture stages

    // ==================================================================
    // Frame descriptor and per-frame registers
    // ==================================================================
    logic [31:0] fb_base, fb_stride, table_base, state_base, fence_addr, fence_val;
    logic [11:0] fb_w, fb_h;
    logic [15:0] tiles_x, tiles_y;
    logic        msaa;

    // tile position
    logic [15:0] tx, ty;
    logic [31:0] tile_row_base;              // fb_base + tile_y0 * stride
    logic [31:0] row_addr;                   // byte address of the current row of the tile
    logic [11:0] q_a, q_b, q_c, q_d;         // record box clipped to the tile (first step of the quad range)
    // received record groups (three words, rec_fetch.sv), registered with their decoded position
    // (stage R0) before use (R1): group 0 words 0-2 (header), 1 the edges' values, 2 their slopes
    // (one item a clock: the group stays three clocks), 3 + p plane p
    logic        rg_v;
    logic [191:0] rg;
    logic [3:0]  rg_k;
    logic [1:0]  es;                         // group 2: the edge whose item goes out
    logic [3:0]  rg_pp;                      // stepper plane (texture planes mapped by the stages present)
    logic        rg_lastp;                   // the record's last plane
    // the plane's slopes again, for the 11 x 2 x 48 registers beside the stepper: their own copies,
    // one per group of planes (0-3, 4-7, 8-10), and their write enables decoded in R0
    (* dont_merge *) logic [47:0] rg_p1 [3], rg_p2 [3];
    logic [NP:0] rgp_pc;
    logic [11:0] tile_x0, tile_y0;           // pixels
    logic [5:0]  rows, cols;                 // tile rows / columns inside the framebuffer (1..32)

    // ==================================================================
    // DDR command/receive helper
    // ==================================================================
    logic        rx_busy;                    // a read burst is outstanding (command or data)
    logic [7:0]  rx_left;                    // beats still to arrive
    logic [7:0]  rx_k;                       // beat index within the burst
    wire         rx_beat = ddr_dout_ready;
    wire         cmd_accept = (ddr_rd || ddr_we) && !ddr_busy;

    // ==================================================================
    // Submodules
    // ==================================================================
    // ---- record_prep ----
    logic        prep_start, item_valid, item_last, prep_done;
    logic [4:0]  item_idx;
    logic signed [47:0] item_c0, item_c1, item_c2;
    logic [11:0] r_bx0, r_by0, r_bx1, r_by1, r_qx0, r_qy0, r_qx1, r_qy1;
    logic signed [47:0] e_org [3];
    logic signed [64:0] z_p0;               // z at the first quad's pixel 0 center, + 128
    logic signed [64:0] p_p0 [NP];          // the planes there
    record_prep #(.NP(NP)) u_prep (
        .clk(clk), .rst(rst), .start(prep_start), .bx0(r_bx0), .by0(r_by0), .qx0(r_qx0), .qy0(r_qy0),
        .item_valid(item_valid), .item_idx(item_idx), .item_last(item_last), .item_c0(item_c0), .item_c1(item_c1), .item_c2(item_c2),
        .done(prep_done), .e_org(e_org), .z_p0(z_p0), .p_p0(p_p0));

    // ---- record holding registers (until the walker/stepper load) ----
    logic signed [63:0] r_e [3];
    logic signed [23:0] r_dedx [3], r_dedy [3];
    logic [2:0]  r_tl;
    logic signed [47:0] r_pc1 [NP + 1], r_pc2 [NP + 1];   // slopes of z and the NP planes
    logic signed [7:0]  r_ew, r_ec [5], r_es [4];
    logic [1:0]  r_tex;                      // texture stages of the record
    logic [TAGW-1:0] r_tag;                  // persp constants m_c (r, g, b, a, fog), m_t (s0, t0, s1, t1), stages

    // ---- walker and stepper ----
    logic        stall, rec_load, w_ready, s_ready, w_idle, s_idle;
    logic        q_valid, q_done;
    logic [NP:0] q_row0;
    logic [11:0] q_x, q_y;
    logic [15:0] q_mask;
    // early depth rejection: the record's test (from the latest snapshot at its load), its depth
    // bound's offset over the box, the depth copy
    logic        z_en, z_lt, q_zrej, zc_dpend;
    logic [1:0]  ez_inc;                     // per buffer: a record of its tile may raise the depth
    logic signed [64:0] z_kbox;
    // the walker's depth bound, summed and saturated here: 24 bits to the walker instead of two
    // 65-bit values (2026-11-17); z_p0 is record_prep's fourth item and z_kbox comes from words 2
    // and 11, both settled long before the record loads
    logic [23:0] z_bnd;
    always_ff @(posedge clk) begin
        logic signed [65:0] zs;
        zs = 66'(z_p0) + 66'(z_kbox);
        z_bnd <= zs[65] ? 24'd0 : (|zs[64:32]) ? 24'hFF_FFFF : zs[31:8];
    end
    logic [8:0]  zc_addr;
    logic [9:0]  zc_gen [4];
    logic [23:0] zc_z [4];
    logic [23:0] g_zd [2];
    logic        zw_v [2], zw_px [2];            // the lanes' bank writes
    logic [9:0]  zw_addr [2], zw_gen [2];
    logic [127:0] zw_zs [2];
    // min(0, 32 (ncol + 1) C1) + min(0, 32 (nrow + 1) C2) - 8 (C1 + C2) from the record registers,
    // in five stages: relative to z_p0, which is 8 (C1 + C2) + 128 from the quad's corner. They
    // are written at words 2 and 11 (z) of the 30 or more a record has, so the sum has settled
    // long before the record loads
    logic [4:0]  kb_n [2];
    logic signed [52:0] kb_a [2], kb_b [2], kb_w [2];
    logic signed [64:0] kb_m [2];
    always_ff @(posedge clk) begin
        kb_n[0] <= 5'((r_qx1 - r_qx0) >> 1) + 5'd1;
        kb_n[1] <= 5'((r_qy1 - r_qy0) >> 1) + 5'd1;
        for (int i = 0; i < 2; i++) begin
            logic signed [52:0] c;
            c = 53'(i == 0 ? r_pc1[0] : r_pc2[0]);
            kb_a[i] <= (kb_n[i][0] ? c : 53'sd0) + (kb_n[i][1] ? c <<< 1 : 53'sd0);
            kb_b[i] <= kb_n[i][4] ? c <<< 4 : (kb_n[i][2] ? c <<< 2 : 53'sd0) + (kb_n[i][3] ? c <<< 3 : 53'sd0);
            kb_w[i] <= kb_a[i] + kb_b[i];
            kb_m[i] <= (kb_w[i][52] ? 65'(kb_w[i]) <<< 5 : 65'sd0) - (65'(c) <<< 3);
        end
        z_kbox <= kb_m[0] + kb_m[1];
    end
    quad_coverage #(.NROW0(NP + 1)) u_walk (
        .clk(clk), .rst(rst), .load_ready(w_ready), .load(rec_load),
        .e_origin0(e_org[0]), .e_origin1(e_org[1]), .e_origin2(e_org[2]),
        .dedx0(r_dedx[0]), .dedx1(r_dedx[1]), .dedx2(r_dedx[2]),
        .dedy0(r_dedy[0]), .dedy1(r_dedy[1]), .dedy2(r_dedy[2]),
        .top_left(r_tl), .msaa(msaa), .qx0(r_qx0), .qy0(r_qy0), .qx1(r_qx1), .qy1(r_qy1),
        .bx0(r_bx0), .by0(r_by0), .bx1(r_bx1), .by1(r_by1),
        .stall(stall || (s_hold && q_valid)), .out_valid(q_valid), .out_qx(q_x), .out_qy(q_y), .out_mask(q_mask), .out_row0(q_row0), .done(q_done),
        .idle(w_idle),
        .z_en(z_en), .z_lt(z_lt), .z_buf(cur_buf), .z_bnd(z_bnd), .g_cur(g_cur), .g_z(g_zd),
        .zc_addr(zc_addr), .zc_gen(zc_gen), .zc_z(zc_z), .out_zrej(q_zrej));

    logic signed [47:0] s_cp1 [NP], s_cp2 [NP];
    always_comb for (int p = 0; p < NP; p++) begin s_cp1[p] = r_pc1[p + 1]; s_cp2[p] = r_pc2[p + 1]; end
    logic        px_valid [2];
    logic [11:0] px_x [2], px_y [2];
    logic [3:0]  px_cov [2];
    logic [95:0] px_z [2];
    logic [27:0] px_p [2][NO];             // mantissas {sign, magnitude}
    logic [2:0]  px_slot [2];
    logic [TAGW-1:0] px_tag [2];
    logic        px_rowv, px_row, s_hold;
    // the record's slot is {buffer, state slot}: the stepper tracks both
    quad_planes #(.NP(NP), .TAGW(TAGW)) u_step (
        .clk(clk), .rst(rst), .stall(stall), .load_ready(s_ready), .load(rec_load),
        .z_p0(z_p0), .cz1(r_pc1[0]), .cz2(r_pc2[0]), .p_p0(p_p0), .cp1(s_cp1), .cp2(s_cp2),
        .msaa(msaa), .slot({cur_buf, cur_slot}), .tag(r_tag), .hold(s_hold),
        .q_valid(q_valid), .q_x(q_x), .q_y(q_y), .q_mask(q_mask), .q_row0(q_row0), .q_done(q_done),
        .px_valid(px_valid), .px_x(px_x), .px_y(px_y), .px_cov(px_cov), .px_z(px_z), .px_p(px_p),
        .px_slot(px_slot), .px_tag(px_tag), .px_rowv(px_rowv), .px_row(px_row),
        .idle(s_idle), .slot_use(step_slots));

    // ---- state: the latest snapshot and four state slots ----
    // A record's pixels carry the slot of its state; the slot tables (fog/alpha, the lanes,
    // the texture unit) hold four states, taken in turn, so a state change waits only until the
    // oldest slot's last pixel has left, not for the whole pipeline. regs and tdesc are the latest snapshot,
    // the one the sequencer works with (clears, scissor).
    logic [31:0] regs [32];
    logic [31:0] tdesc [2][8];               // texture descriptors (snapshot words 16..23, SPEC §8.1)
    logic        st_wr;
    logic [1:0]  cur_slot;                   // slot of the records loaded now
    logic [1:0]  nsl;                        // slot a snapshot is being written to
    logic [7:0]  step_slots;                 // {buffer, slot} pairs the stepper still holds
    logic [9:0]  scnt [2][4];                // per lane, slot: pixels issued and not yet retired
    logic [3:0]  slot_free;                  // no record and no pixel of the slot left
    // the texture unit's configuration per {slot, stage}, and its level-base write port
    logic [3:0]  ts_log2w [8], ts_log2h [8], ts_maxlvl [8];
    logic [3:0]  ts_fmt [8];
    logic [2:0]  ts_minf [8];
    logic [1:0]  ts_wraps [8], ts_wrapt [8];
    logic        ts_magf [8], ts_three [8];
    logic signed [15:0] ts_bias [8];
    logic [21:0] ts_env_rgb [8], ts_env_a [8];
    logic [31:0] ts_envc [8];
    logic        lb_we;
    logic [3:0]  lb_level;
    logic [25:0] lb_data [2];
    // texture configuration derived from the latest snapshot
    logic [3:0]  lv_k;                       // level whose base is written next
    logic [3:0]  lv_last;                    // the last level either stage uses
    logic [25:0] lacc [2], linc [2];         // base and size of level lv_k - 1
    logic [3:0]  tc_log2w [2], tc_log2h [2], tc_maxlvl [2];
    logic [3:0]  tc_fmt [2];
    logic [2:0]  tc_minf [2];
    logic [1:0]  tc_wraps [2], tc_wrapt [2];
    logic        tc_magf [2];
    logic signed [15:0] tc_bias [2];
    logic [21:0] tc_env_rgb [2], tc_env_a [2];
    logic [31:0] tc_envc [2];
    logic        tex_inval, tex_idle, tex_qfull;
    logic [31:0] tex_misses;
    genvar sg;
    generate for (sg = 0; sg < 2; sg++) begin : g_tcfg
        assign tc_log2w[sg] = tdesc[sg][1][3:0];
        assign tc_log2h[sg] = tdesc[sg][1][7:4];
        assign tc_maxlvl[sg] = tdesc[sg][1][11:8];
        assign tc_fmt[sg] = tdesc[sg][1][15:12];
        assign tc_wraps[sg] = tdesc[sg][1][17:16];
        assign tc_wrapt[sg] = tdesc[sg][1][19:18];
        assign tc_minf[sg] = tdesc[sg][1][22:20];
        assign tc_magf[sg] = tdesc[sg][1][23];
        assign tc_bias[sg] = tdesc[sg][3][15:0];
        assign tc_envc[sg] = regs[19 + 4*sg];
        texenv_cfg u_ecfg (.clk(clk), .mode(regs[16 + 4*sg][2:0]), .cls(tdesc[sg][1][26:24]),
            .comb_rgb(regs[17 + 4*sg][21:0]), .comb_a(regs[18 + 4*sg][21:0]),
            .cfg_rgb(tc_env_rgb[sg]), .cfg_a(tc_env_a[sg]));
    end endgenerate

    // ---- pixel path: a divider per lane, the texture unit across both, fog/alpha and FIFO per lane ----
    localparam int PL = 17;                  // persp_divide latency (valid_in to valid_out)
    localparam int MW = 108;                 // metadata per pixel: {slot, z, {buffer, tile address}}
    logic [9:0]  cnt [2];                    // credits in use
    logic        lane_busy [2], lane_ready [2];
    logic [144:0] fifo_dout [2];
    logic        fifo_dvalid [2], fifo_pop [2], fifo_wr [2];
    logic [144:0] fifo_din [2];
    logic [9:0]  fifo_count [2];
    // direct-port drive
    logic        dir_mode;
    logic        dir_we [2];
    logic [9:0]  dir_raddr, dir_waddr;
    logic [127:0] dir_color [2], dir_zs [2];
    logic [127:0] dir_color_q [2], dir_zs_q [2];
    // the two tile buffers
    logic        cur_buf;                    // buffer of the tile being walked
    logic [9:0]  g_cur [2];                  // generation of each buffer's tile
    logic [31:0] g_color [2], g_zs [2];      // each buffer's start value
    logic [9:0]  bcnt [2][2];                // per lane, buffer: pixels issued and not yet written
    logic [1:0]  buf_done;                   // no record and no pixel of the buffer left
    // the resolve: reads of buffer rq between the lanes' pixels
    logic        rq;                         // the buffer whose tile resolves next (tiles resolve in order)
    logic        rs_rd;                      // entries of the tile are still to be read
    logic        rs_take;                    // a read of both lanes this clock (decided a clock before):
                                             // when something waits for the resolve (rs_urg), when neither
                                             // lane has a pixel, or else unless the lanes are behind (32
                                             // pixels in a FIFO) or the sequencer waits for their last
                                             // pixels of a state slot
    logic        rs_urg;
    logic [5:0]  rs_row, rs_i;
    logic        lane_hold [2], lane_hold_next [2], lane_front [2];
    wire         rs_go = rs_take && !lane_hold[0] && !lane_hold[1] && !lane_hold_next[0] && !lane_hold_next[1];
    wire  [9:0]  rs_addr = {rq, rs_row[4:0], rs_i[3:0]};
    // every entry of both buffers marked unwritten at a frame's start
    logic        inv_run;
    logic [9:0]  inv_a;

    // quad rows beside the dividers (helper rows too: the texture LOD needs them), one a row
    logic [3:0]  rvd [PL];                   // {row valid, row, texture stages}
    always_ff @(posedge clk) begin
        rvd[0] <= {px_rowv && !stall, px_row, px_tag[0][TAGW-1 -: 2]};
        for (int i = 1; i < PL; i++) rvd[i] <= rvd[i - 1];
        if (rst) for (int i = 0; i < PL; i++) rvd[i][3] <= 1'b0;
    end
    logic signed [31:0] d_s16 [2][4];        // s0, t0, s1, t1
    logic [7:0]  d_c8 [2][5];
    logic [MW-1:0] d_meta [2];
    logic [3:0]  d_cov [2];
    logic        t_v [2];
    logic [31:0] t_color [2];
    logic [7:0]  t_fog [2];
    logic [MW-1:0] t_meta [2];
    logic [3:0]  t_cov [2];

    wire         sh_due = 1'b0;
    genvar l;
    generate
        for (l = 0; l < 2; l++) begin : lane
            wire issue = px_valid[l] && !stall;
            // the divider takes the texture coordinates and the fog (class C); the colors r, g, b, a
            // (class A, D28) come from the stepper as they are and wait beside it with the metadata
            logic [27:0] pt [4], pf [1];
            logic signed [7:0]  dt [4], df [1];
            logic signed [31:0] s16 [4];
            logic [7:0]  f8 [1];
            logic        pv;
            always_comb begin
                for (int i = 0; i < 4; i++) begin pt[i] = px_p[l][6 + i]; dt[i] = px_tag[l][40 + 8*i +: 8]; end
                pf[0] = px_p[l][5]; df[0] = px_tag[l][32 +: 8];          // the fog's m_c
            end
            persp_divide #(.NT(4), .NC(1)) u_persp (
                .clk(clk), .valid_in(issue), .p_w(px_p[l][0]), .p_t(pt), .p_c(pf), .d_t(dt), .d_c(df),
                .valid_out(pv), .s16(s16), .c8(f8));
            // metadata beside the divider: {colors, coverage, slot, z, tile address}
            logic [MW+35:0] md_in, md_out;
            assign md_in = {px_p[l][4][7:0], px_p[l][3][7:0], px_p[l][2][7:0], px_p[l][1][7:0],
                            px_cov[l], px_slot[l][1:0], px_z[l], px_slot[l][2], px_y[l][4:0], px_x[l][4:1]};
            delay_ram #(.W(MW + 36), .D(PL)) u_md (.clk(clk), .din(md_in), .dout(md_out));
            always_comb begin
                d_s16[l] = s16;
                for (int i = 0; i < 4; i++) d_c8[l][i] = md_out[MW + 4 + 8*i +: 8];
                d_c8[l][4] = f8[0];
                d_meta[l] = md_out[MW-1:0];
                d_cov[l]  = md_out[MW +: 4];
            end
            // fog and alpha test after the texture unit
            logic        fv;
            logic [31:0] fcol;
            fog_alpha u_fog (
                .clk(clk), .st_wr(st_wr), .st_slot(nsl), .st_fog(regs[13]), .st_fog_color(regs[14]),
                .st_alpha_test(regs[8]),
                .in_valid(t_v[l]), .in_color(t_color[l]), .in_fog(t_fog[l]), .in_slot(t_meta[l][MW-1 -: 2]),
                .out_valid(fv), .out_color(fcol));
            logic [MW+3:0] mf [3];
            logic [2:0] pvd;
            always_ff @(posedge clk) begin
                mf[0] <= {t_cov[l], t_meta[l]}; mf[1] <= mf[0]; mf[2] <= mf[1];
                pvd <= rst ? 3'd0 : {pvd[1:0], t_v[l]};
            end
            assign fifo_wr[l]  = pvd[2];
            // {kill, address, color, z, coverage, slot}
            assign fifo_din[l] = {!fv, mf[2][9:0], fcol, mf[2][105:10], mf[2][MW +: 4], mf[2][MW-1 -: 2]};
            sync_fifo #(.W(145), .DEPTH(512)) u_fifo (
                .clk(clk), .rst(rst), .wr(fifo_wr[l]), .din(fifo_din[l]), .pop(fifo_pop[l]),
                .dout(fifo_dout[l]), .dvalid(fifo_dvalid[l]), .count(fifo_count[l]));
            wire kill = fifo_dout[l][144];
            assign fifo_pop[l] = fifo_dvalid[l] && (kill || lane_ready[l]);
            tile_pixel_lane u_lane (
                .clk(clk), .rst(rst),
                .st_wr(st_wr), .st_slot(nsl), .st_depth(regs[3]), .st_stencil_func(regs[6]), .st_stencil_op(regs[7]),
                .st_blend(regs[9]), .st_blend_alpha(regs[28]), .st_blend_color(regs[10]), .st_logic(regs[11]), .st_color_mask(regs[12][3:0]),
                .st_multisample(regs[15]), .st_msaa(msaa),
                .op_valid(fifo_dvalid[l] && !kill), .op_ready(lane_ready[l]),
                .op_addr(fifo_dout[l][143:134]), .op_color(fifo_dout[l][133:102]), .op_z(fifo_dout[l][101:6]),
                .op_cov(fifo_dout[l][5:2]), .op_slot(fifo_dout[l][1:0]), .busy(lane_busy[l]),
                .ret_v(ret_v), .ret_slot(ret_slot), .wb_v(wb_v), .wb_buf(wb_buf),
                .g_cur(g_cur), .g_color(g_color), .g_zs(g_zs),
                .rs_rd(rs_take), .rs_addr(rs_addr), .hold(lane_hold[l]), .hold_next(lane_hold_next[l]),
                .front_v(lane_front[l]),
                .direct(dir_mode || inv_run), .dir_we(dir_we[l] || inv_run), .dir_inval(inv_run), .dir_addr(dir_raddr),
                .dir_waddr(inv_run ? inv_a : dir_waddr),
                .dir_color(dir_color[l]), .dir_zs(dir_zs[l]), .dir_color_q(dir_color_q[l]), .dir_zs_q(dir_zs_q[l]),
                .zw_v(zw_v[l]), .zw_px(zw_px[l]), .zw_addr(zw_addr[l]), .zw_zs(zw_zs[l]), .zw_gen(zw_gen[l]));
            always_ff @(posedge clk) begin
                if (rst) cnt[l] <= 10'd0;
                else     cnt[l] <= cnt[l] + (issue ? 10'd1 : 10'd0) - (fifo_pop[l] ? 10'd1 : 10'd0);
            end
            // per slot: counted like the credits, given back when the lane has read the slot's
            // state for the last time (or at the pop for a pixel the alpha test killed)
            logic       ret_v;
            logic [1:0] ret_slot;
            always_ff @(posedge clk) begin
                for (int sl = 0; sl < 4; sl++) begin
                    if (rst) scnt[l][sl] <= 10'd0;
                    else scnt[l][sl] <= scnt[l][sl] + ((issue && px_slot[l][1:0] == sl[1:0]) ? 10'd1 : 10'd0)
                                      - ((fifo_pop[l] && kill && fifo_dout[l][1:0] == sl[1:0]) ? 10'd1 : 10'd0)
                                      - ((ret_v && ret_slot == sl[1:0]) ? 10'd1 : 10'd0);
                end
            end
            // per buffer: given back when the lane writes the pixel (or at the pop for a killed one)
            logic       wb_v, wb_buf;
            always_ff @(posedge clk) begin
                for (int b = 0; b < 2; b++) begin
                    if (rst) bcnt[l][b] <= 10'd0;
                    else bcnt[l][b] <= bcnt[l][b] + ((issue && px_slot[l][2] == b[0]) ? 10'd1 : 10'd0)
                                     - ((fifo_pop[l] && kill && fifo_dout[l][143] == b[0]) ? 10'd1 : 10'd0)
                                     - ((wb_v && wb_buf == b[0]) ? 10'd1 : 10'd0);
                end
            end
        end
    endgenerate

    // ---- early depth rejection: the depth copy, and the record's test ----
    depth_copy u_zcopy (
        .clk(clk), .rst(rst), .msaa(msaa), .zw_v(zw_v), .zw_px(zw_px), .zw_addr(zw_addr), .zw_zs(zw_zs),
        .zw_gen(zw_gen), .dpend(zc_dpend), .ra(zc_addr), .rd_gen(zc_gen), .rd_z(zc_z)
        );
    // the latest snapshot is the loading record's state; stencil must keep on a failed stencil or
    // depth test, since a pixel failing the depth test may fail the stencil test first
    assign z_en = EZ && regs[3][0] && (regs[3][3:1] == 3'd1 || regs[3][3:1] == 3'd3) &&
                  (!regs[6][0] || (regs[7][2:0] == 3'd0 && regs[7][5:3] == 3'd0)) && !ez_inc[cur_buf];
    assign z_lt = (regs[3][3:1] == 3'd1);
    always_comb for (int b = 0; b < 2; b++) g_zd[b] = g_zs[b][23:0];

    tex_unit #(.QD(256), .MW(MW)) u_tex (
        .clk(clk), .clk_2x(clk_2x), .rst(rst),
        .c_log2w(ts_log2w), .c_log2h(ts_log2h), .c_maxlvl(ts_maxlvl), .c_fmt(ts_fmt), .c_wraps(ts_wraps),
        .c_wrapt(ts_wrapt), .c_minf(ts_minf), .c_magf(ts_magf), .c_three(ts_three), .c_bias(ts_bias),
        .c_env_rgb(ts_env_rgb), .c_env_a(ts_env_a), .c_envc(ts_envc),
        .lb_we(lb_we), .lb_slot(nsl), .lb_level(lb_level), .lb_data(lb_data), .inval(tex_inval),
        .in_v(rvd[PL - 1][3]), .in_row(rvd[PL - 1][2]), .in_ten(rvd[PL - 1][1:0]),
        .in_cov(d_cov), .in_st(d_s16),
        .in_c8(d_c8), .in_meta(d_meta),
        .out_v(t_v), .out_color(t_color), .out_fog(t_fog), .out_meta(t_meta), .out_cov(t_cov),
        .m_rd(tm_rd), .m_addr(tm_addr), .m_bcnt(tm_bcnt), .m_busy(tm_busy), .m_dout(tm_dout),
        .m_dout_ready(tm_dout_ready), .idle(tex_idle), .qfull(tex_qfull), .st_misses(tex_misses));

    // registered (it enables every walker and stepper register): decided a clock early, so two
    // below the limit (a lane issues at most one pixel per clock)
    always_ff @(posedge clk)
        stall <= rst || (cnt[0] >= 10'(CREDIT_LIMIT - 2)) || (cnt[1] >= 10'(CREDIT_LIMIT - 2)) || tex_qfull;
    wire drained = w_idle && s_idle && (cnt[0] == 10'd0) && (cnt[1] == 10'd0) && !lane_busy[0] && !lane_busy[1];
    // a slot is free when the stepper holds none of its records or pixels and none is left behind it;
    // nothing new can take the slot before the sequencer reloads it, so a late "busy" only waits longer.
    // A buffer is done likewise; its tile has ended, but the stepper reports a record loaded just before
    // that end a few clocks late (the resolve waits rs_age clocks after the end)
    always_ff @(posedge clk) begin
        for (int sl = 0; sl < 4; sl++)
            slot_free[sl] <= !step_slots[sl] && !step_slots[sl + 4] && (scnt[0][sl] == 10'd0) && (scnt[1][sl] == 10'd0);
        for (int b = 0; b < 2; b++)
            buf_done[b] <= (step_slots[4*b +: 4] == 4'd0) && (bcnt[0][b] == 10'd0) && (bcnt[1][b] == 10'd0);
    end


    // ==================================================================
    // Sequencer
    // ==================================================================
    typedef enum logic [5:0] {
        S_IDLE, S_DESC, S_TILE, S_LOAD, S_ENTRY, S_REC, S_REC_END, S_SNAP, S_SNAP_SLOT,
        S_SNAP_WR, S_LVL, S_REC_LOAD, S_LDEC, S_LDRAIN, S_CLEAR_DEC, S_CLEAR_FOLD, S_CLEAR_DRAIN, S_CLEAR_SET,
        S_CLEAR, S_TEND,
        S_FENCE, S_DONE, S_SHADE
    } state_t;
    state_t state;
    // the sequencer uses the direct ports or is about to (the resolve does not start)
    wire dir_req = dir_mode || (state == S_LDRAIN) || (state == S_LOAD) || (state == S_CLEAR_DRAIN) ||
                   (state == S_CLEAR_SET) || (state == S_CLEAR);

    logic        pristine;                   // every entry of the tile reads as its buffer's start value
    logic        cl_fold;                    // the clear covers the tile and merges into the start value
    // the record reader: commands (tile, record, tile end, frame end) and record words
    logic        rf_start, rf_cv, rf_cpop, rf_dv, rf_dpop;
    logic [1:0]  rf_kind;
    logic [6:0]  rf_tx, rf_ty;
    logic [3:0]  rf_lines;
    logic [191:0] rf_d;
    logic [7:0]  r_left;                     // groups of the record still to take
    // the record's state snapshot (read ahead by the record reader): needed, its groups taken
    logic        r_snap, sf_v, sf_pop;
    logic [3:0]  sn_g;
    logic [191:0] sf_d;
    rec_fetch u_rf (.clk(clk), .rst(rst), .start(rf_start), .table_base(table_base), .tiles_x(tiles_x),
        .tiles_y(tiles_y), .state_base(state_base), .m_rd(rf_rd), .m_addr(rf_addr), .m_bcnt(rf_bcnt), .m_busy(rf_busy),
        .m_dout(ddr_dout), .m_dout_ready(rf_dout_ready), .c_v(rf_cv), .c_pop(rf_cpop), .c_kind(rf_kind), .c_tx(rf_tx),
        .c_ty(rf_ty), .c_lines(rf_lines), .d_v(rf_dv), .d_pop(rf_dpop), .d_out(rf_d), .s_v(sf_v), .s_pop(sf_pop),
        .s_out(sf_d));
    assign sf_pop = r_snap && (sn_g != 4'd8) && (state == S_REC || state == S_REC_END || state == S_SNAP);
    wire sf_take = sf_pop && sf_v;
    assign rf_dpop = (state == S_REC) && (r_left != 8'd0) && !(rg_v && rg_k == 4'd2 && es != 2'd2);
    assign rf_cpop = rf_cv && (((state == S_TILE) && (rf_kind == 2'd3 || 16'(rf_ty) == ty)) || (state == S_ENTRY));
    wire rf_take = rf_dpop && rf_dv;
    // record header
    logic [3:0]  r_kind;
    logic [2:0]  r_cmask;                    // clear buffer mask
    logic [15:0] r_state;
    logic        state_valid;
    logic [15:0] cur_state;
    logic [3:0]  g_k;                        // groups taken of the record
    // load / resolve / clear counters
    logic [5:0]  row;
    logic        issued;                     // command of the current step issued
    // resolved tile: a FIFO in RAM between the resolve and the write engine (a whole tile fits)
    logic        rb_wr, rb_v, rb_pop;
    logic [63:0] rb_din, rb_dout;
    logic [9:0]  rb_count;
    sync_fifo #(.W(64), .DEPTH(512)) u_rb (.clk(clk), .rst(rst), .wr(rb_wr), .din(rb_din), .pop(rb_pop),
        .dout(rb_dout), .dvalid(rb_v), .count(rb_count));
    assign rb_pop = wo_we && !wo_busy;
    assign wo_din = rb_dout;
    logic [63:0] res_q;                      // the averaged pixel pair
    logic        loaded;                     // the tile has content in the lanes (loaded or started)
    logic        discard;                    // descriptor: the frame's tiles start with color 0, no load
    logic        offscreen;                  // descriptor: the frame is not shown (SPEC §4.3, FRAME_END A bit 1)
    // per buffer: a finished tile waiting for its resolve
    logic [1:0]  res_pend;
    logic [31:0] res_base [2];               // byte address of its first row
    logic [5:0]  res_rows [2], res_cols [2];
    // the resolve
    logic        rs_run;                     // reading the tile of buffer rq
    logic [5:0]  rs_rows, rs_nb;             // its rows, pixel pairs per row
    logic [2:0]  rs_p;                       // a read's data: in the banks, out of the lanes, averaged
    logic [1:0]  rs_age;                     // clocks until a just finished tile's buffer state holds
    logic        wo_go, wo_run;              // write engine: start (with the tile's rows), running
    // clear sweep
    logic [11:0] cx0, cy0, cx1, cy1;         // tile-local rectangle, exclusive ends
    logic [5:0]  cl_y;
    logic [4:0]  cl_i, cl_i0, cl_i1;
    logic        cl_issue_done;
    logic [9:0]  cl_a1, cl_a2, cl_a3;
    logic [1:0]  cl_v1, cl_v2, cl_v3;        // per lane: pixel inside the rectangle
    logic [3:0]  cl_wait;

    // size of level k in lines (SPEC §8.1, §8.2): blocks per row times block rows, from the
    // descriptor's word 1 (log2 width, height, format)
    function automatic logic [25:0] lvl_size(input logic [31:0] d1, input logic [3:0] k);
        logic [3:0] lw, lh, bw, bh, ew, eh;
        logic [2:0] f;
        f = d1[14:12];
        lw = d1[3:0]; lh = d1[7:4];
        bw = (f == 3'd0) ? 4'd2 : 4'd3;                                   // log2 block width
        bh = (f == 3'd4 || f == 3'd5 || f == 3'd7) ? 4'd3 : 4'd2;          // log2 block height
        ew = (lw > k + bw) ? lw - k - bw : 4'd0;                           // log2 blocks per row
        eh = (lh > k + bh) ? lh - k - bh : 4'd0;
        // the shift amount is sized by itself: a 4-bit sum wraps at 16 (a level of 2^16 blocks,
        // 1024 x 1024 RGBA8888) and put every later level inside level 0
        return 26'd1 << (5'(ew) + 5'(eh));
    endfunction


    function automatic logic [31:0] fb_to_rgba(input logic [31:0] w);   // 0xAARRGGBB -> {a, b, g, r}
        return {w[31:24], w[7:0], w[15:8], w[23:16]};
    endfunction

    function automatic logic [31:0] resolve(input logic [127:0] s, input logic ms);   // -> 0xAARRGGBB
        logic [9:0] acc [4];
        logic [7:0] ch [4];
        for (int c = 0; c < 4; c++) begin
            acc[c] = 10'(s[8*c +: 8]) + 10'(s[32 + 8*c +: 8]) + 10'd1;       // two samples (SPEC §9.12, D29)
            ch[c]  = ms ? acc[c][8:1] : s[8*c +: 8];
        end
        return {ch[3], ch[0], ch[1], ch[2]};
    endfunction

    // stencil / depth / color merge for a clear (model clear_tile)
    function automatic logic [255:0] clear_merge(input logic [127:0] oc, input logic [127:0] oz,
                                                 input logic [2:0] m, input logic [31:0] cc, input logic [3:0] cmask,
                                                 input logic dwr, input logic [23:0] cd, input logic [7:0] cs,
                                                 input logic [7:0] swm);
        logic [127:0] nc, nz;
        nc = oc; nz = oz;
        for (int k = 0; k < 4; k++) begin
            if (m[0]) for (int c = 0; c < 4; c++) if (cmask[c]) nc[32*k + 8*c +: 8] = cc[8*c +: 8];
            if (m[1] && dwr) nz[32*k +: 24] = cd;
            if (m[2]) nz[32*k + 24 +: 8] = (oz[32*k + 24 +: 8] & ~swm) | (cs & swm);
        end
        return {nz, nc};
    endfunction

    assign busy = (state != S_IDLE);
    assign out_fb_base = fb_base;
    assign out_fb_w = fb_w;
    assign out_fb_h = fb_h;
    assign out_fb_stride = fb_stride[13:0];
    assign out_offscreen = offscreen;

    always_ff @(posedge clk) begin
        done <= 1'b0; prep_start <= 1'b0; rf_start <= 1'b0; item_valid <= 1'b0; item_last <= 1'b0; rec_load <= 1'b0; st_wr <= 1'b0;
        rb_wr <= 1'b0; wo_go <= 1'b0; lb_we <= 1'b0;
        tex_inval <= 1'b0;
        dir_we[0] <= 1'b0; dir_we[1] <= 1'b0;
        if (state != S_IDLE) stat_cycles <= stat_cycles + 32'd1;
        stat_pixels <= stat_pixels + 32'(fifo_pop[0] && !fifo_dout[0][144]) + 32'(fifo_pop[1] && !fifo_dout[1][144]);

        // ---- a state snapshot's groups (words 3 sn_g .. 3 sn_g + 2), into the sequencer's copy: from
        // the record's first group on, nothing reads that copy before the record ends ----
        if (sf_take) begin
            for (int i = 0; i < 3; i++) begin
                logic [4:0] j;
                j = 5'(3 * sn_g) + 5'(i);
                if (j < 5'd16) begin
                    regs[{j[3:0], 1'b0}] <= sf_d[64*i +: 32];
                    regs[{j[3:0], 1'b1}] <= sf_d[64*i + 32 +: 32];
                end else begin
                    tdesc[j[2]][{j[1:0], 1'b0}] <= sf_d[64*i +: 32];
                    tdesc[j[2]][{j[1:0], 1'b1}] <= sf_d[64*i + 32 +: 32];
                end
            end
            sn_g <= sn_g + 4'd1;
        end
        // ---- generic: drop the command once accepted; count beats ----
        if (cmd_accept && ddr_rd) ddr_rd <= 1'b0;
        if (rx_beat) begin
            rx_left <= rx_left - 8'd1;
            rx_k <= rx_k + 8'd1;
            if (rx_left == 8'd1) rx_busy <= 1'b0;
        end

        // ---- frame start: every entry unwritten ----
        if (inv_run) begin
            inv_a <= inv_a + 10'd1;
            if (inv_a == 10'h3FF) inv_run <= 1'b0;
        end

        // ---- the resolve, beside the sequencer: once a finished tile's last pixel is written and
        // the write engine is free, rows x pixel pairs of its buffer are read between pixels ----
        if (rs_age != 2'd0) rs_age <= rs_age - 2'd1;
        // the resolve yields the lanes' read port to pixels where a lost lane clock costs: the
        // lanes behind, or a state slot draining (TIMING.md §3.8)
        rs_urg <= (state == S_LDEC) || (state == S_LDRAIN) || (state == S_CLEAR_DRAIN) || (state == S_FENCE);
        begin
            logic nrd;
            nrd = rs_rd;
            if (!rs_run) begin
                if (res_pend[rq] && buf_done[rq] && rs_age == 2'd0 && !wo_run && !wo_go && !dir_req && !inv_run) begin
                    rs_run <= 1'b1; nrd = 1'b1; rs_row <= 6'd0; rs_i <= 6'd0;
                    rs_rows <= res_rows[rq]; rs_nb <= (res_cols[rq] + 6'd1) >> 1;
                    wo_go <= 1'b1;
                end
            end else if (rs_go) begin
                if (rs_i + 6'd1 == rs_nb) begin
                    rs_i <= 6'd0;
                    if (rs_row + 6'd1 == rs_rows) nrd = 1'b0;
                    else rs_row <= rs_row + 6'd1;
                end else rs_i <= rs_i + 6'd1;
            end
            rs_rd <= nrd;
            rs_take <= nrd && (rs_urg || (!lane_front[0] && !fifo_dvalid[0] && !lane_front[1] && !fifo_dvalid[1]) ||
                               (state != S_SNAP_SLOT && fifo_count[0] < 10'd32 && fifo_count[1] < 10'd32));
        end
        if (rs_run) begin
            if (!rs_rd && rs_p == 3'd0) begin
                rs_run <= 1'b0;
                res_pend[rq] <= 1'b0;
                rq <= !rq;
            end
        end
        rs_p <= {rs_p[1:0], rs_go};
        if (rs_p[1]) res_q <= {resolve(dir_color_q[1], msaa), resolve(dir_color_q[0], msaa)};
        if (rs_p[2]) begin rb_wr <= 1'b1; rb_din <= res_q; end

        case (state)
        // ----------------------------------------------------------
        S_IDLE: if (start) begin
            stat_cycles <= 32'd0;
            tex_inval <= 1'b1;
            inv_run <= 1'b1; inv_a <= 10'd0; g_cur[0] <= 10'd0; g_cur[1] <= 10'd0;
            ddr_rd <= 1'b1; ddr_addr <= desc_addr[31:3]; ddr_burstcnt <= 8'd8;
            rx_left <= 8'd8; rx_k <= 8'd0; rx_busy <= 1'b1;
            state_valid <= 1'b0;
            state <= S_DESC;
        end
        S_DESC: begin
            if (rx_beat && rx_k[2:0] == 3'd0) bad_desc <= (sq_dout[31:0] != 32'h4652_4D50);
            // the framebuffer parameters are taken only from a descriptor with the magic word
            if (rx_beat && rx_k[2:0] != 3'd0 && !bad_desc) case (rx_k[2:0])
                3'd1: begin fb_base <= sq_dout[31:0]; fb_w <= sq_dout[43:32]; fb_h <= sq_dout[59:48]; end
                3'd2: begin fb_stride <= sq_dout[31:0]; msaa <= sq_dout[32]; discard <= sq_dout[33]; offscreen <= sq_dout[34]; end
                3'd3: begin table_base <= sq_dout[31:0]; tiles_x <= sq_dout[47:32]; tiles_y <= sq_dout[63:48]; end
                3'd4: state_base <= sq_dout[31:0];
                3'd5: begin fence_addr <= sq_dout[31:0]; fence_val <= sq_dout[63:32]; end
                default: ;
            endcase
            if (!rx_busy) begin
                ty <= 16'd0; tile_row_base <= fb_base;
                rf_start <= !bad_desc;
                state <= bad_desc ? S_DONE : S_TILE;
            end
        end
        // ----------------------------------------------------------
        // ---- the next tile with records, from the record reader (its row base one tile row a clock) ----
        S_TILE: if (rf_cv) begin
            if (rf_kind == 2'd3) state <= S_FENCE;
            else if (16'(rf_ty) != ty) begin
                ty <= ty + 16'd1;
                tile_row_base <= tile_row_base + (fb_stride <<< 5);
            end else begin
                logic [11:0] cw, ch;
                cw = fb_w - {rf_tx[6:0], 5'd0}; ch = fb_h - {rf_ty[6:0], 5'd0};
                tx <= 16'(rf_tx);
                tile_x0 <= {rf_tx, 5'd0}; tile_y0 <= {rf_ty, 5'd0};
                cols <= (cw > 12'd32) ? 6'd32 : 6'(cw);
                rows <= (ch > 12'd32) ? 6'd32 : 6'(ch);
                issued <= 1'b0; loaded <= 1'b0;
                stat_tiles <= stat_tiles + 32'd1;
                state <= S_ENTRY;
            end
        end
        // ---- load the tile: one read burst per row, two pixels per beat ----
        S_LOAD: begin
            if (!issued) begin
                if (row == rows) begin
                    dir_mode <= 1'b0; loaded <= 1'b1;
                    state <= (r_kind == 4'd1) ? S_CLEAR_DRAIN : S_REC_LOAD;
                end else begin
                    ddr_rd <= 1'b1; ddr_addr <= row_addr[31:3]; ddr_burstcnt <= 8'((cols + 6'd1) >> 1);
                    rx_left <= 8'((cols + 6'd1) >> 1); rx_k <= 8'd0; rx_busy <= 1'b1;
                    issued <= 1'b1;
                end
            end else begin
                if (rx_beat) begin
                    for (int i = 0; i < 2; i++) begin
                        logic [31:0] c;
                        c = fb_to_rgba(ld_dout[32*i +: 32]);
                        dir_we[i]    <= 1'b1;
                        dir_color[i] <= {c, c, c, c};
                        dir_zs[i]    <= {4{8'd0, 24'hFF_FFFF}};
                    end
                    dir_waddr <= {cur_buf, row[4:0], rx_k[3:0]};
                end
                if (!rx_busy && !rx_beat) begin
                    row <= row + 6'd1; issued <= 1'b0;
                    row_addr <= row_addr + fb_stride;
                end
            end
        end
        // ---- the tile's next record, or its end ----
        S_ENTRY: if (rf_cv) begin
            if (rf_kind == 2'd2) state <= S_TEND;
            else begin
                r_left <= 8'd1;                // the header's group; it tells the rest
                r_snap <= 1'b0; sn_g <= 4'd0;
                stat_records <= stat_records + 32'd1;
                state <= S_REC;
            end
        end
        // ---- receive a record, a group of three words a clock; stream its items into record_prep ----
        S_REC: begin
            if (rg_v) begin
                logic [63:0] w0, w1, w2, w;
                w0 = rg[63:0]; w1 = rg[127:64]; w2 = rg[191:128];
                w = rg[64*es +: 64];
                case (rg_k)
                    4'd0: begin
                        r_kind <= w0[3:0]; r_cmask <= w0[10:8]; r_tl <= w0[12:10]; r_tex <= w0[9:8];
                        r_state <= w0[31:16]; r_bx0 <= w0[43:32]; r_by0 <= w0[55:44];
                        // a new state: its snapshot comes from the record reader, which read it
                        // ahead for the same records (the index differs from the record's before)
                        r_snap <= !state_valid || cur_state != w0[31:16];
                        r_bx1 <= w1[11:0]; r_by1 <= w1[23:12];
                        r_ew <= w1[31:24];
                        r_ec[0] <= w1[39:32]; r_ec[1] <= w1[47:40]; r_ec[2] <= w1[55:48]; r_ec[3] <= w1[63:56];
                        // the box clipped to this tile (one compare and select each)
                        q_a <= (w0[43:32] > tile_x0) ? w0[43:32] : tile_x0;
                        q_b <= (w0[55:44] > tile_y0) ? w0[55:44] : tile_y0;
                        q_c <= (w1[11:0] < tile_x0 + 12'd32) ? w1[11:0] : tile_x0 + 12'd32;
                        q_d <= (w1[23:12] < tile_y0 + 12'd32) ? w1[23:12] : tile_y0 + 12'd32;
                        r_ec[4] <= w2[7:0];
                        r_es[0] <= w2[15:8]; r_es[1] <= w2[23:16]; r_es[2] <= w2[31:24]; r_es[3] <= w2[39:32];
                    end
                    4'd1: begin
                        r_e[0] <= w0; r_e[1] <= w1; r_e[2] <= w2;
                        if (r_kind == 4'd0) prep_start <= 1'b1;
                        // first and last quads of the clipped box
                        r_qx0 <= {q_a[11:1], 1'b0}; r_qy0 <= {q_b[11:1], 1'b0};
                        r_qx1 <= {q_c[11:1] - (q_c[0] ? 11'd0 : 11'd1), 1'b0};
                        r_qy1 <= {q_d[11:1] - (q_d[0] ? 11'd0 : 11'd1), 1'b0};
                    end
                    4'd2: begin
                        r_dedx[es] <= w[23:0];
                        r_dedy[es] <= w[55:32];
                        item_valid <= 1'b1; item_idx <= 5'(es);
                        item_c0 <= 48'(r_e[es]);
                        item_c1 <= 48'($signed(w[31:0]));
                        item_c2 <= 48'($signed(w[63:32]));
                    end
                    default: begin
                        // plane rg_k - 3 as the stepper's plane rg_pp (decoded in R0); its slopes
                        // are written below
                        item_valid <= 1'b1; item_idx <= 5'd3 + 5'(rg_pp); item_last <= rg_lastp;
                        item_c0 <= w0[47:0]; item_c1 <= w1[47:0]; item_c2 <= w2[47:0];
                    end
                endcase
            end
            // the header's group gives the record's length: a clear is that group alone, a
            // triangle 10 groups, 2 more per textured stage
            if (rf_take) r_left <= (g_k == 4'd0) ? ((rf_d[3:0] == 4'd1) ? 8'd0 : 8'd9 + (rf_d[8] ? 8'd2 : 8'd0) + (rf_d[9] ? 8'd2 : 8'd0))
                                                 : r_left - 8'd1;
            if (r_left == 8'd0 && !rg_v) state <= S_REC_END;
        end
        S_REC_END: begin
            // persp constants: m_c = 61 - E_c + E_w, m_t = 68 - E_s + E_w; the record's texture stages
            for (int i = 0; i < 5; i++) r_tag[8*i +: 8] <= 8'(8'sd61 - r_ec[i] + r_ew);
            for (int i = 0; i < 4; i++) r_tag[40 + 8*i +: 8] <= 8'(8'sd68 - r_es[i] + r_ew);
            r_tag[TAGW-1 -: 2] <= (r_kind == 4'd0) ? r_tex : 2'b00;
            if (r_snap) state <= S_SNAP;
            else if (!loaded) state <= S_LDEC;
            else if (r_kind == 4'd1) state <= S_CLEAR_DEC;
            else state <= S_REC_LOAD;
        end
        // ---- state snapshot: into regs and tdesc as its groups come (nothing in flight reads
        // them), then into the other slot's tables once that slot's last pixel has left ----
        S_SNAP: if (sn_g == 4'd8) state <= S_SNAP_SLOT;
        S_SNAP_SLOT: begin
            // the levels the texture unit can read: up to max_level of either stage (tex_lod
            // clamps), at most the 12 the bases are kept for
            logic [3:0] ml;
            ml = (tc_maxlvl[0] > tc_maxlvl[1]) ? tc_maxlvl[0] : tc_maxlvl[1];
            lv_last <= (ml > 4'd11) ? 4'd11 : ml;
            if (slot_free[cur_slot + 2'd1]) begin
                nsl <= cur_slot + 2'd1;
                state <= S_SNAP_WR;
            end
        end
        S_SNAP_WR: begin
            st_wr <= 1'b1;                     // fog/alpha and lane state into slot nsl
            cur_state <= r_state; state_valid <= 1'b1;
            lb_we <= 1'b1; lb_level <= 4'd0;
            for (int st = 0; st < 2; st++) begin
                lb_data[st] <= tdesc[st][0][31:6]; lacc[st] <= tdesc[st][0][31:6];
                linc[st] <= lvl_size(tdesc[st][1], 4'd0);
            end
            lv_k <= 4'd1;
            state <= S_LVL;
        end
        // ---- texture level bases: level k+1 starts after level k (SPEC §8.1, §8.2); one level a
        // clock, the size of the next level beside the sum ----
        S_LVL: begin
            if (lv_k <= lv_last) begin
                for (int st = 0; st < 2; st++) begin
                    lacc[st] <= lacc[st] + linc[st];
                    lb_data[st] <= lacc[st] + linc[st];
                    linc[st] <= lvl_size(tdesc[st][1], lv_k);
                end
                lb_we <= 1'b1; lb_level <= lv_k;
                lv_k <= lv_k + 4'd1;
            end else begin
                // the slot's texture configuration; from now on records use the new slot
                for (int st = 0; st < 2; st++) begin
                    ts_log2w[{nsl, st[0]}] <= tc_log2w[st]; ts_log2h[{nsl, st[0]}] <= tc_log2h[st];
                    ts_maxlvl[{nsl, st[0]}] <= tc_maxlvl[st]; ts_fmt[{nsl, st[0]}] <= tc_fmt[st];
                    ts_wraps[{nsl, st[0]}] <= tc_wraps[st]; ts_wrapt[{nsl, st[0]}] <= tc_wrapt[st];
                    ts_minf[{nsl, st[0]}] <= tc_minf[st]; ts_magf[{nsl, st[0]}] <= tc_magf[st];
                    ts_three[{nsl, st[0]}] <= tdesc[st][1][27];
                    ts_bias[{nsl, st[0]}] <= tc_bias[st];
                    ts_env_rgb[{nsl, st[0]}] <= tc_env_rgb[st]; ts_env_a[{nsl, st[0]}] <= tc_env_a[st];
                    ts_envc[{nsl, st[0]}] <= tc_envc[st];
                end
                cur_slot <= nsl;
                state <= !loaded ? S_LDEC : (r_kind == 4'd1) ? S_CLEAR_DEC : S_REC_LOAD;
            end
        end
        // ---- triangle: wait for record_prep and a free walker/stepper ----
        S_REC_LOAD: begin
            if (prep_done_seen && w_ready && s_ready && !zc_dpend) begin
                rec_load <= 1'b1; pristine <= 1'b0;
                // a depth function that can raise the depth: no early rejection in the tile from now on
                if (regs[3][0] && regs[3][4] && regs[3][3:1] >= 3'd4) ez_inc[cur_buf] <= 1'b1;
                state <= S_ENTRY;
            end
        end
        // ---- the tile's first record: the tile takes the other buffer once the tile before the
        // last one has left it; load the tile unless it is a full color clear; under DISCARD never:
        // any clear of the whole tile is merged into the start value ----
        S_LDEC: if (!res_pend[!cur_buf] && !inv_run) begin
            logic [11:0] sx0, sy0, sx1, sy1;
            logic        whole, fill;
            logic [255:0] sv;
            sx0 = regs[0][11:0]; sy0 = regs[0][27:16]; sx1 = regs[1][11:0]; sy1 = regs[1][27:16];
            if (regs[1][15:12] != 4'd0) sx1 = 12'hFFF;       // scissor max beyond 4095: unlimited
            if (regs[1][31:28] != 4'd0) sy1 = 12'hFFF;
            whole = (r_kind == 4'd1) && sx0 <= tile_x0 && sy0 <= tile_y0 &&
                    sx1 >= tile_x0 + 12'(cols) && sy1 >= tile_y0 + 12'(rows);
            fill = discard || (whole && r_cmask[0] && regs[12][3:0] == 4'hF);
            // every sample alike; the area outside the framebuffer that the scissor may leave out
            // is never written out
            sv = clear_merge(128'd0, {4{8'd0, 24'hFF_FFFF}}, whole ? r_cmask : 3'b000, regs[24],
                             regs[12][3:0], regs[3][4], regs[25][23:0], regs[26][7:0], regs[6][31:24]);
            cur_buf <= !cur_buf;
            g_cur[!cur_buf] <= g_cur[!cur_buf] + 10'd1;
            ez_inc[!cur_buf] <= 1'b0;
            g_color[!cur_buf] <= sv[31:0]; g_zs[!cur_buf] <= sv[128 +: 32];
            pristine <= fill;
            if (fill) begin
                loaded <= 1'b1;
                if (whole) state <= S_ENTRY;
                else state <= (r_kind == 4'd1) ? S_CLEAR_DRAIN : S_REC_LOAD;
            end else begin
                row <= 6'd0; issued <= 1'b0;
                row_addr <= tile_row_base + {18'd0, tile_x0, 2'b00};
                state <= S_LDRAIN;
            end
        end
        // ---- a load writes through the direct ports: the pipeline drains, the resolve stops ----
        S_LDRAIN: if (drained && !rs_run) begin
            dir_mode <= 1'b1;
            state <= S_LOAD;
        end
        // ---- clear: merged into the start value while the tile holds nothing else and the
        // clear covers it (decided a clock ahead), otherwise drain, then read-modify-write
        // over the rectangle ----
        S_CLEAR_DEC: begin
            logic [11:0] sx0, sy0, sx1, sy1;
            sx0 = regs[0][11:0]; sy0 = regs[0][27:16]; sx1 = regs[1][11:0]; sy1 = regs[1][27:16];
            if (regs[1][15:12] != 4'd0) sx1 = 12'hFFF;       // scissor max beyond 4095: unlimited
            if (regs[1][31:28] != 4'd0) sy1 = 12'hFFF;
            cl_fold <= pristine && sx0 <= tile_x0 && sy0 <= tile_y0 &&
                       sx1 >= tile_x0 + 12'(cols) && sy1 >= tile_y0 + 12'(rows);
            state <= S_CLEAR_FOLD;
        end
        S_CLEAR_FOLD: begin
            if (cl_fold) begin
                logic [255:0] sv;
                sv = clear_merge({4{g_color[cur_buf]}}, {4{g_zs[cur_buf]}}, r_cmask, regs[24], regs[12][3:0],
                                 regs[3][4], regs[25][23:0], regs[26][7:0], regs[6][31:24]);
                g_color[cur_buf] <= sv[31:0]; g_zs[cur_buf] <= sv[128 +: 32];
                state <= S_ENTRY;
            end else state <= S_CLEAR_DRAIN;
        end
        S_CLEAR_DRAIN: if (drained && !rs_run) begin
            logic [11:0] sx0, sy0, sx1, sy1, a, b, c, d;
            sx0 = regs[0][11:0]; sy0 = regs[0][27:16]; sx1 = regs[1][11:0]; sy1 = regs[1][27:16];
            if (regs[1][15:12] != 4'd0) sx1 = 12'hFFF;       // scissor max beyond 4095: unlimited
            if (regs[1][31:28] != 4'd0) sy1 = 12'hFFF;
            a = (sx0 > tile_x0) ? sx0 - tile_x0 : 12'd0;
            b = (sy0 > tile_y0) ? sy0 - tile_y0 : 12'd0;
            c = (sx1 < tile_x0 + 12'd32) ? ((sx1 > tile_x0) ? sx1 - tile_x0 : 12'd0) : 12'd32;
            d = (sy1 < tile_y0 + 12'd32) ? ((sy1 > tile_y0) ? sy1 - tile_y0 : 12'd0) : 12'd32;
            cx0 <= a; cy0 <= b; cx1 <= c; cy1 <= d;
            state <= S_CLEAR_SET;
        end
        S_CLEAR_SET: begin
            pristine <= 1'b0;
            cl_y <= 6'(cy0); cl_i <= cx0[5:1]; cl_i0 <= cx0[5:1]; cl_i1 <= 5'((cx1 - 12'd1) >> 1);
            cl_issue_done <= (cx0 >= cx1) || (cy0 >= cy1);
            cl_v1 <= 2'b00; cl_v2 <= 2'b00; cl_v3 <= 2'b00; cl_wait <= 4'd0;
            dir_mode <= 1'b1;
            state <= S_CLEAR;
        end
        S_CLEAR: begin
            // stage 0: read address; stage 2: merge and write
            if (!cl_issue_done) begin
                logic [11:0] x0, x1;
                dir_raddr <= {cur_buf, cl_y[4:0], cl_i[3:0]};
                x0 = {6'd0, cl_i, 1'b0}; x1 = x0 + 12'd1;
                cl_a1 <= {cur_buf, cl_y[4:0], cl_i[3:0]};
                cl_v1 <= {(x1 >= cx0) && (x1 < cx1), (x0 >= cx0) && (x0 < cx1)};
                if (cl_i == cl_i1) begin
                    cl_i <= cl_i0;
                    if (cl_y + 6'd1 >= 6'(cy1)) cl_issue_done <= 1'b1;
                    else cl_y <= cl_y + 6'd1;
                end else begin
                    cl_i <= cl_i + 5'd1;
                end
            end else begin
                cl_v1 <= 2'b00;
                cl_wait <= cl_wait + 4'd1;
            end
            cl_a2 <= cl_a1; cl_v2 <= cl_v1;
            cl_a3 <= cl_a2; cl_v3 <= cl_v2;
            // dir_raddr is registered, the RAM registers it again, and the lane's data
            // register follows: the data for cl_a3's address is in dir_*_q now
            dir_waddr <= cl_a3;
            for (int i = 0; i < 2; i++) begin
                logic [255:0] m;
                m = clear_merge(dir_color_q[i], dir_zs_q[i], r_cmask, regs[24], regs[12][3:0], regs[3][4],
                                regs[25][23:0], regs[26][7:0], regs[6][31:24]);
                dir_we[i] <= cl_v3[i];
                dir_color[i] <= m[127:0];
                dir_zs[i] <= m[255:128];
            end
            if (cl_issue_done && cl_wait == 4'd6) begin
                dir_mode <= 1'b0;
                state <= S_ENTRY;
            end
        end
        // ---- tile end: the tile waits in its buffer for the resolve; the next tile goes on ----
        S_TEND: if (sh_due) begin
        end else begin
            if (loaded) begin
                res_pend[cur_buf] <= 1'b1;
                res_base[cur_buf] <= tile_row_base + {18'd0, tile_x0, 2'b00};
                res_rows[cur_buf] <= rows; res_cols[cur_buf] <= cols;
                rs_age <= 2'd3;
            end
            state <= S_TILE;
        end
        S_FENCE: if (res_pend == 2'b00 && !rs_run && !wo_run && !wo_go) begin   // after the last write-out
            if (fence_addr == 32'd0) begin
                state <= S_DONE;
            end else begin
                ddr_we <= 1'b1; ddr_addr <= fence_addr[31:3]; ddr_burstcnt <= 8'd1;
                ddr_din <= {fence_val, fence_val}; ddr_be <= fence_addr[2] ? 8'hF0 : 8'h0F;
                if (ddr_we && !ddr_busy) begin
                    ddr_we <= 1'b0;
                    state <= S_DONE;
                end
            end
        end
        S_DONE: begin
            done <= 1'b1;
            state <= S_IDLE;
        end
        default: state <= S_IDLE;
        endcase
        if (rst) begin
            state <= S_IDLE; done <= 1'b0; ddr_rd <= 1'b0; ddr_we <= 1'b0; rx_left <= 8'd0; rx_busy <= 1'b0; r_snap <= 1'b0;
            prep_start <= 1'b0; item_valid <= 1'b0; item_last <= 1'b0; rec_load <= 1'b0; st_wr <= 1'b0; dir_mode <= 1'b0;
            rb_wr <= 1'b0; wo_go <= 1'b0; loaded <= 1'b0;
            ez_inc <= 2'b00;
            cur_buf <= 1'b1; rq <= 1'b0; res_pend <= 2'b00; rs_run <= 1'b0; rs_rd <= 1'b0; rs_take <= 1'b0; rs_p <= 3'd0; rs_age <= 2'd0;
            inv_run <= 1'b0; g_cur[0] <= 10'd0; g_cur[1] <= 10'd0;
            lb_we <= 1'b0; cur_slot <= 2'd0; nsl <= 2'd0;
            tex_inval <= 1'b0;
            dir_we[0] <= 1'b0; dir_we[1] <= 1'b0; state_valid <= 1'b0; bad_desc <= 1'b0;
            fb_base <= 32'h3000_0000; fb_w <= 12'd640; fb_h <= 12'd480; fb_stride <= 32'd2560;
            stat_tiles <= 32'd0; stat_records <= 32'd0; stat_pixels <= 32'd0; stat_cycles <= 32'd0;
        end
    end

    // R0: register each received record group with its position; the sequencer uses it in R1
    always_ff @(posedge clk) begin
        logic [3:0] p, mp;
        // planes: z, w, r, g, b, a, fog, then s, t of each textured stage; the stepper
        // keeps stage 0 in planes 7, 8 and stage 1 in 9, 10
        p = g_k - 4'd3;
        mp = (p >= 4'd7 && !r_tex[0]) ? p + 4'd2 : p;
        rgp_pc <= '0;
        if (rf_take) begin
            rg_v <= 1'b1; rg <= rf_d; rg_k <= g_k; es <= 2'd0;
            rg_pp <= mp;
            rg_lastp <= (r_left == 8'd1);
            for (int c = 0; c < 3; c++) begin rg_p1[c] <= rf_d[111:64]; rg_p2[c] <= rf_d[175:128]; end
            for (int q = 0; q <= NP; q++) rgp_pc[q] <= (g_k >= 4'd3) && mp == 4'(q);
            g_k <= g_k + 4'd1;
        end else if (rg_v && rg_k == 4'd2 && es != 2'd2) begin
            es <= es + 2'd1;
        end else begin
            rg_v <= 1'b0;
        end
        if (state == S_ENTRY) g_k <= 4'd0;
        if (rst) begin
            rg_v <= 1'b0; rgp_pc <= '0;
        end
    end

    // R1 of the plane slopes (the sequencer's S_REC takes the rest of the group)
    always_ff @(posedge clk)
        for (int q = 0; q <= NP; q++) if (rgp_pc[q]) begin r_pc1[q] <= rg_p1[q / 4]; r_pc2[q] <= rg_p2[q / 4]; end

    // ==================================================================
    // Write engine: the resolved FIFO to the framebuffer, one burst per row,
    // each burst once its whole row is in the FIFO
    // ==================================================================
    logic [31:0] wo_row;                     // byte address of the next row
    logic [5:0]  wo_rows, wo_nb, wo_beat;    // rows left, beats per row, beat of the burst
    logic        wo_odd;                     // odd width: the last beat of a row writes one pixel
    always_ff @(posedge clk) begin
        if (!wo_run) begin
            if (wo_go) begin
                wo_run  <= 1'b1;
                wo_row  <= res_base[rq];
                wo_rows <= res_rows[rq]; wo_nb <= (res_cols[rq] + 6'd1) >> 1; wo_odd <= res_cols[rq][0];
            end
        end else if (!wo_we) begin
            if (wo_rows == 6'd0) wo_run <= 1'b0;
            else if (rb_count >= 10'(wo_nb)) begin
                wo_we <= 1'b1; wo_addr <= wo_row[31:3]; wo_bcnt <= 8'(wo_nb); wo_beat <= 6'd0;
                wo_be <= (wo_odd && wo_nb == 6'd1) ? 8'h0F : 8'hFF;
            end
        end else if (!wo_busy) begin
            if (wo_beat + 6'd1 == wo_nb) begin
                wo_we <= 1'b0;
                wo_rows <= wo_rows - 6'd1;
                wo_row <= wo_row + fb_stride;
            end else begin
                wo_beat <= wo_beat + 6'd1;
                wo_be <= (wo_odd && wo_beat + 6'd2 == wo_nb) ? 8'h0F : 8'hFF;
            end
        end
        if (rst) begin
            wo_run <= 1'b0; wo_we <= 1'b0;
        end
    end

    // record_prep completion for the current record (prep_done is a pulse)
    logic prep_done_seen;
    always_ff @(posedge clk) begin
        if (rst || prep_start) prep_done_seen <= 1'b0;
        else if (prep_done) prep_done_seen <= 1'b1;
    end
endmodule
