// tile_renderer.sv - Renders one binned frame from DDR: the profile's (SPEC_ES2), chosen by the file list in place of
// rtl/core/tile_renderer.sv.
//
// The sequencer, the tile buffers (three here), clears, early depth rejection, resolve and write engine are those of the GL
// core's renderer, and its header describes them; what is said there about them is not repeated. Different are
//   - the records (SPEC_ES2 §4) and the state snapshots (§8),
//   - the way of a pixel:  walker -> quad_inputs -> sh_core (<-> texel_unit) -> sync_fifo -> pixel_lane.
// quad_inputs issues a quad only when the lanes' queues have room for its pixels, so nothing behind it waits. The
// shader core gives the quads out in the order they went in, so pixels stay in submission order.
// One sample a pixel: the descriptor's bit for two has no effect.
//
// Programs and uniforms (SPEC_ES2 §3.3) are loaded when the first triangle of a state comes and sh_banks.sv does not know
// them, through the sequencer's own port to the memory. They wait until no quad uses the banks they go to.
// A state's texture descriptors go from its snapshot into texel_unit.sv, once the state slot that they are for is free.
// Depth and stencil stay in memory between frames on request (SPEC_ES2 §7): a second pass of the load and of the
// resolve moves them.
// The clear map (SPEC_ES2 §7, descriptor word 6): a bit a tile, read before the first tile and written back before the
// fence. A tile that ends plain (not loaded, nothing but clears of the whole tile) in the map's colour sets its bit;
// with the bit already set, its colour is in memory, and the tile is not written out; nor read: a tile to be loaded
// starts with that colour. With signatures (word 6 bit 1) the map has a CRC-32C of each tile's colour as stored after
// its bits; the resolve computes it, and a colour pass whose CRC is the one there is taken back from the resolve FIFO
// instead of written. So the write engine takes a pass once it is complete, and the FIFO holds two tiles, so that the
// resolve of a tile goes on while the one before is written.

module tile_renderer #(
    parameter bit EZ = 1'b1,                // early depth rejection
    parameter int NB = 3, BW = $clog2(NB)   // tile buffers, bits of their number
) (
    input  logic        clk,
    input  logic        clk_2x,             // not used: the GL core's renderer has it for its cache at 125 MHz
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

    // record reader (a second master): tile table, lists and records ahead of the sequencer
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

    // texture reads (a fourth master)
    output logic        tm_rd,
    output logic [28:0] tm_addr,
    output logic [7:0]  tm_bcnt,
    input  logic        tm_busy,
    input  logic [63:0] tm_dout,            // the DDR read data, a copy next to the cache
    input  logic        tm_dout_ready,

    // a VERTS packet (SPEC_ES2 §4.1): its words 1 to 6 as they come, then v_start with word 0 and VARYING_SIZE. v_done: a
    // pulse, all vertices are in memory. The next packet's words come after it
    input  logic        v_we,
    input  logic [2:0]  v_i,
    input  logic [31:0] v_w,
    input  logic        v_start,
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
    localparam int FD = 256;                 // pixels a lane's queue holds

    // ==================================================================
    // Frame descriptor and per-frame registers
    // ==================================================================
    logic        keep_z, load_z;             // depth and stencil are stored at the tile's end, loaded at its start
    logic [31:0] depth_base, z_off, zrow_base;   // where; from a colour address to the depth's; tile_row_base for depth
    logic [31:0] fb_base, fb_stride, table_base, state_base, fence_addr, fence_val;
    logic [11:0] fb_w, fb_h;
    logic [15:0] tiles_x, tiles_y;
    // the clear map: on, its address (word 6 [31:3]), FORGET (old bits are 0), its colour as stored
    logic        cm_on, cm_forget, cm_sigs;
    logic [11:0] cm_nt;                      // tiles of the target (at most 2,048)
    logic [10:0] cm_ns;                      // the signatures' words (two a word)
    logic        cm_ph;                      // loading or writing back: the bits, then the signatures
    logic [10:0] sg_k;                       // signature word being loaded, cleared or written back
    logic [10:0] sg_left;                    // signature words still to ask for (loading)
    logic [31:0] cm_addr, cm_color;
    logic [10:0] cm_row, cm_t;               // index of the tile row's first tile; of the current tile
    logic [5:0]  cm_k;                       // word being loaded, cleared or written back
    logic [1:0]  cm_wait;                    // clocks until cm_q holds word cm_k
    logic        cm_match;                   // the current buffer's start value is the map's colour
    logic [4:0]  cm_ra, cm_wa;               // the bits' RAM: read address, write address
    logic        cm_we;
    logic [63:0] cm_wd, cm_q;
    logic [63:0] cm_ram [32];
    logic        cm_bit;                     // the tile's bit, two clocks after the tile is taken (before S_LDEC)
    always_ff @(posedge clk) begin
        if (cm_we) cm_ram[cm_wa] <= cm_wd;
        cm_q <= cm_ram[cm_ra];
        cm_bit <= cm_q[cm_t[5:0]];
    end
    // the signatures, tile 2k in sig_lo[k], 2k + 1 in sig_hi[k] (a memory word); 0: none
    logic [31:0] sig_lo [1024], sig_hi [1024];
    logic [9:0]  sig_ra, sig_wa;
    logic [1:0]  sig_we;
    logic [31:0] sig_wlo, sig_whi, sig_lo_q, sig_hi_q;
    always_ff @(posedge clk) begin
        if (sig_we[0]) sig_lo[sig_wa] <= sig_wlo;
        if (sig_we[1]) sig_hi[sig_wa] <= sig_whi;
        sig_lo_q <= sig_lo[sig_ra];
        sig_hi_q <= sig_hi[sig_ra];
    end
    always_ff @(posedge clk) begin
        logic [13:0] n;
        n = 14'(tiles_x[6:0]) * 14'(tiles_y[6:0]);
        cm_nt <= (tiles_x > 16'd64 || tiles_y > 16'd64 || n > 14'd2048) ? 12'd2048 : 12'(n);
        cm_ns <= 11'((cm_nt + 12'd1) >> 1);
    end
    // CRC-32C (reflected, 0x82F63B78) of a resolved word, low pixel first
    function automatic logic [31:0] crc_step(input logic [31:0] c, input logic [63:0] d);
        logic [31:0] r;
        r = c;
        for (int i = 0; i < 64; i++) r = (r >> 1) ^ ((r[0] ^ d[i]) ? 32'h82F6_3B78 : 32'd0);
        return r;
    endfunction

    // tile position
    logic [15:0] tx, ty;
    logic [31:0] tile_row_base;              // fb_base + tile_y0 * stride
    logic [31:0] row_addr;                   // byte address of the current row of the tile
    logic [11:0] q_a, q_b, q_c, q_d;         // record box clipped to the tile (first step of the quad range)
    // received record groups (two or three words, tile_fetch.sv), registered with their place (stage R0) before use (R1):
    // group 0 words 0-2 (header), 1 the edges' values, 2 their slopes (one item a clock: the group stays three clocks),
    // 3 depth, 4 1/w, 5 and later the components
    logic        rg_v;
    logic [191:0] rg;
    logic [5:0]  rg_k;
    logic [1:0]  es;                         // group 2: the edge whose item goes out
    logic [2:0]  rg_var, nx_var;             // the varying and component of this group, and of the next
    logic [1:0]  rg_comp, nx_comp;
    logic        nx_wrap;                    // the eighth varying is complete: nx_var is 0 again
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
    // ---- the record on its way into quad_inputs ----
    logic        prep_start, item_valid, ctx_free;
    logic [5:0]  item_idx;
    logic [2:0]  item_var;
    logic [1:0]  item_comp;
    logic signed [7:0]  item_e;
    logic signed [47:0] item_c0, item_c1, item_c2;
    logic [11:0] r_bx0, r_by0, r_bx1, r_by1, r_qx0, r_qy0, r_qx1, r_qy1;
    logic signed [47:0] e_org [3];
    logic signed [64:0] z_p0;               // z at the first quad's pixel 0 center, + 128

    // ---- record holding registers (until the walker's load) ----
    logic signed [63:0] r_e [3];
    logic signed [23:0] r_dedx [3], r_dedy [3];
    logic [2:0]  r_tl;
    logic signed [47:0] r_zc1, r_zc2;        // depth's slopes
    logic        r_front;
    logic [3:0]  r_nvar;                     // the record's varyings

    // ---- walker ----
    logic        rec_load, w_ready, w_idle, s_idle, q_stall;
    logic        q_valid, q_done;
    logic [11:0] q_x, q_y;
    logic [3:0]  q_mask;
    // early depth rejection: the record's test (from the latest snapshot at its load), its depth
    // bound's offset over the box, the depth copy
    logic        z_en, z_lt, q_zrej, zc_dpend;
    logic [NB-1:0] ez_inc;                     // per buffer: a record of its tile may raise the depth
    logic signed [64:0] z_kbox;
    // the walker's depth bound, summed and saturated here: 24 bits to the walker instead of two
    // 65-bit values (2026-11-17); z_p0 is plane_prep's fourth item and z_kbox comes from the
    // depth's slopes; the record loads once both have settled (zb_seen)
    logic [23:0] z_bnd;
    always_ff @(posedge clk) begin
        logic signed [65:0] zs;
        zs = 66'(z_p0) + 66'(z_kbox);
        z_bnd <= zs[65] ? 24'd0 : (|zs[64:32]) ? 24'hFF_FFFF : zs[31:8];
    end
    logic [BW+7:0] zc_addr;
    logic [9:0]  zc_gen [4];
    logic [23:0] zc_z [4];
    logic [23:0] g_zd [NB];
    logic        zw_v [2], zw_px [2];            // the lanes' bank writes
    logic [BW+8:0] zw_addr [2];
    logic [9:0]  zw_gen [2];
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
            c = 53'(i == 0 ? r_zc1 : r_zc2);
            kb_a[i] <= (kb_n[i][0] ? c : 53'sd0) + (kb_n[i][1] ? c <<< 1 : 53'sd0);
            kb_b[i] <= kb_n[i][4] ? c <<< 4 : (kb_n[i][2] ? c <<< 2 : 53'sd0) + (kb_n[i][3] ? c <<< 3 : 53'sd0);
            kb_w[i] <= kb_a[i] + kb_b[i];
            kb_m[i] <= (kb_w[i][52] ? 65'(kb_w[i]) <<< 5 : 65'sd0) - (65'(c) <<< 3);
        end
        z_kbox <= kb_m[0] + kb_m[1];
    end
    quad_walk #(.NB(NB)) u_walk (
        .clk(clk), .rst(rst), .load_ready(w_ready), .load(rec_load),
        .e_org(e_org), .dedx(r_dedx), .dedy(r_dedy), .qx0(r_qx0), .qy0(r_qy0), .qx1(r_qx1), .qy1(r_qy1),
        .bx0(r_bx0), .by0(r_by0), .bx1(r_bx1), .by1(r_by1),
        .stall(q_stall), .out_valid(q_valid), .out_qx(q_x), .out_qy(q_y), .out_mask(q_mask), .done(q_done), .idle(w_idle),
        .z_en(z_en), .z_lt(z_lt), .z_buf(cur_buf), .z_bnd(z_bnd), .g_cur(g_cur), .g_z(g_zd),
        .zc_addr(zc_addr), .zc_gen(zc_gen), .zc_z(zc_z), .out_zrej(q_zrej));

    // ---- the shader core's inputs, the core, and the pixels behind it ----
    logic        room, in_v, in_rdy, in_row, in_last, m_v, m_front, sh_v, sh_row, sh_idle;
    logic        prog_we, uni_we, cfg_we;    // a program or uniforms on their way into the core
    logic [9:0]  ld_a;
    logic [63:0] ld_lo;                      // the first of an instruction's or a uniform slot's two words
    logic [73:0] prog_d;
    logic [95:0] uni_d;
    logic [1:0]  is_px, in_slot, m_cov, sh_alive;
    logic [BW+1:0] is_slot, m_slot;
    logic [3:0]  in_reg, in_cov;
    logic [8:0]  m_at;
    logic [1:0][95:0] in_d;
    logic [1:0][23:0] m_z;
    logic [1:0][31:0] sh_rgba;
    quad_inputs #(.NB(NB)) u_in (
        .clk(clk), .rst(rst), .ctx_free(ctx_free), .start(prep_start), .bx0(r_bx0), .by0(r_by0), .qx0(r_qx0), .qy0(r_qy0),
        .item_v(item_valid), .item_i(item_idx), .item_tl(r_tl), .item_var(item_var), .item_comp(item_comp),
        .item_c0(item_c0), .item_c1(item_c1), .item_c2(item_c2), .item_e(item_e),
        .e_org(e_org), .z_p0(z_p0),
        .load(rec_load), .l_slot({cur_buf, cur_slot}), .l_nvar(r_nvar), .l_front(r_front),
        .q_stall(q_stall), .q_v(q_valid), .q_done(q_done), .q_x(q_x), .q_y(q_y),
        .q_cov(q_mask),
        .st_wr(st_wr), .st_slot(nsl), .st_sizes(regs2[3][15:0]), .st_early(regs2[3][31:16]), .st_coord(regs2[1][22]), .st_face(regs2[1][23]), .st_window(regs2[4]),
        .room(room), .is_px(is_px), .is_slot(is_slot), .slot_use(step_slots), .idle(s_idle),
        .in_v(b_v), .in_rdy(b_rdy), .in_row(b_row), .in_last(b_last), .in_reg(b_reg), .in_cov(b_cov), .in_slot(b_slot), .in_d(b_d),
        .in_tex(b_tex), .in_treg(b_treg), .rq_v(rq_v), .rq_row(rq_row), .rq_slot(rq_slot), .rq_samp(rq_samp), .rq_c(rq_c),
        .vtx(vm), .v_wr(vi_wr), .v_row(vi_row), .v_last(vi_last), .v_r(vi_r), .v_px(vi_px), .v_slot(cur_slot), .v_d(vi_q),
        .m_pop(sh_v), .m_v(m_v), .m_slot(m_slot), .m_at(m_at), .m_cov(m_cov), .m_front(m_front), .m_z(m_z));
    logic        b_v, b_rdy, b_tex, b_row, b_last, rq_v, rq_row;
    logic [1:0]  b_slot, rq_slot;
    logic [2:0]  rq_samp;
    logic [3:0]  b_reg, b_treg, b_cov, in_treg;
    logic        in_tex;
    logic [1:0][95:0] in_td, cr_d;
    logic [1:0][95:0] b_d;
    logic [1:0][71:0] rq_c;
    logic        cq_v, cq_rdy, cq_row, cq_bias, cr_v;
    logic [1:0]  cq_slot;
    logic [2:0]  cq_samp;
    logic [1:0][95:0] cq_c;
    early_tex u_early (
        .clk(clk), .rst(rst), .rq_v(rq_v), .rq_row(rq_row), .rq_slot(rq_slot), .rq_samp(rq_samp), .rq_c(rq_c),
        .b_v(b_v), .b_rdy(b_rdy), .b_tex(b_tex), .b_row(b_row), .b_last(b_last), .b_reg(b_reg), .b_treg(b_treg), .b_cov(b_cov), .b_slot(b_slot), .b_d(b_d),
        .in_v(in_v), .in_rdy(in_rdy), .in_row(in_row), .in_last(in_last), .in_reg(in_reg), .in_cov(in_cov), .in_slot(in_slot), .in_d(in_d),
        .in_tex(in_tex), .in_treg(in_treg), .in_td(in_td), .cr_d(cr_d),
        .cq_v(cq_v), .cq_rdy(cq_rdy), .cq_row(cq_row), .cq_slot(cq_slot), .cq_samp(cq_samp), .cq_bias(cq_bias), .cq_c(cq_c), .cr_v(cr_v),
        .tq_v(tq_v), .tq_rdy(tq_rdy), .tq_row(tq_row), .tq_slot(tq_slot), .tq_samp(tq_samp), .tq_bias(tq_bias), .tq_c(tq_c),
        .tr_v(tr_v), .tr_rgba(tr_rgba));
    sh_core u_core (
        .clk(clk), .rst(rst), .prog_we(prog_we), .prog_a(ld_a), .prog_d(prog_d), .uni_we(uni_we), .uni_a(ld_a[7:0]), .uni_d(uni_d),
        .cfg_we(cfg_we), .cfg_slot(cur_slot), .cfg_pc(vm ? 10'd0 : {pb_bank, 8'd0}), .cfg_u(vm ? 8'd0 : {ub_bank, 6'd0}), .cfg_half(regs2[1][24] && !vm), .cfg_nar(regs2[1][25] && !vm),
        .in_v(in_v), .in_rdy(in_rdy), .in_row(in_row), .in_reg(in_reg), .in_d(in_d), .in_last(in_last), .in_cov(in_cov), .in_slot(in_slot),
        .in_tex(in_tex), .in_treg(in_treg), .in_td(in_td),
        .tq_v(cq_v), .tq_rdy(cq_rdy), .tq_row(cq_row), .tq_slot(cq_slot), .tq_samp(cq_samp), .tq_bias(cq_bias), .tq_c(cq_c),
        .tr_v(cr_v), .tr_d(cr_d),
        .out_v(sh_v), .out_row(sh_row), .out_alive(sh_alive), .out_rgba(sh_rgba), .idle(sh_idle),
        .vtx(vm), .vo_we(vo_we), .vo_row(vo_row), .vo_q(vo_q), .vo_dst(vo_dst), .vo_d(vo_d), .v_done(vq_done), .v_q(vq_q), .v_free(vq_free));

    // ---- vertex programs: the packet, and what is beside the core (vert_unit.sv) ----
    logic        v_req, vm;                  // a packet waits or is at work; at work: the core is the vertices'
    logic        v_go, v_flush;              // its program is loaded; it has ended
    logic [27:0] v_prog, v_uni;
    logic [28:0] v_src, v_dst;
    logic [9:0]  v_n;
    logic [6:0]  v_slots;
    logic [16:0] v_count;
    logic [15:0] v_in, v_out;
    logic [2:0]  v_nin;
    logic [3:0]  v_nvar;
    logic        vi_req, vi_ack, vi_wr, vi_row, vi_last;
    logic [28:0] vi_addr;
    logic [7:0]  vi_n;
    logic [3:0]  vi_r;
    logic [1:0]  vi_px;
    logic [95:0] vi_q;
    logic [1:0]  vo_we;
    logic        vo_row, vq_done, vq_free, vo_wr, vo_end;
    logic [3:0]  vo_q, vo_dst, vq_q;
    logic [1:0][95:0] vo_d;
    logic [63:0] vo_w;
    logic [9:0]  v_up;                       // words in the FIFO that the write engine has not been told of
    always_ff @(posedge clk) begin
        if (v_we) case (v_i)
            3'd1: v_prog <= v_w[31:4];
            3'd2: begin v_n <= v_w[9:0]; v_slots <= v_w[16:10]; end
            3'd3: v_uni <= v_w[31:4];
            3'd4: v_src <= v_w[31:3];
            3'd6: v_count <= v_w[16:0];
            default: ;
        endcase
        if (v_start) begin v_in <= v_w0[23:8]; v_nin <= v_w0[6:4]; v_nvar <= v_w0[3:0]; v_out <= v_vsize; end
    end
    vert_in u_vin (.clk(clk), .rst(rst), .start(v_go), .src(v_src), .count(v_count), .nin(v_nin), .sizes(v_in),
        .req(vi_req), .addr(vi_addr), .n(vi_n), .ack(vi_ack), .d_v(rx_beat && vm && state == S_VRUN), .d(sq_dout),
        .wr(vi_wr), .row(vi_row), .last(vi_last), .r(vi_r), .px(vi_px), .q(vi_q), .pop(vm && b_v && b_rdy));
    vert_out u_vout (.clk(clk), .rst(rst), .start(v_go), .count(v_count), .nvar(v_nvar), .sizes(v_out),
        .o_we(vo_we), .o_row(vo_row), .o_q(vo_q), .o_dst(vo_dst), .o_d(vo_d), .v_done(vq_done), .v_q(vq_q), .v_free(vq_free),
        .room(rb_room), .w_v(vo_wr), .w(vo_w), .done(vo_end));

    logic        tq_v, tq_rdy, tq_row, tq_bias, tr_v;
    logic [1:0]  tq_slot;
    logic [2:0]  tq_samp, d_we;
    logic [1:0][95:0] tq_c;
    logic [1:0][31:0] tr_rgba;
    logic [4:0]  d_at [3];
    logic [63:0] d_w [3];
    texel_unit u_tex (
        .clk(clk), .rst(rst), .d_we(d_we), .d_at(d_at), .d_w(d_w), .inval(rf_start),
        .tq_v(tq_v), .tq_rdy(tq_rdy), .tq_row(tq_row), .tq_slot(tq_slot), .tq_samp(tq_samp), .tq_bias(tq_bias), .tq_c(tq_c),
        .tr_v(tr_v), .tr_rgba(tr_rgba), .m_rd(tm_rd), .m_addr(tm_addr), .m_bcnt(tm_bcnt), .m_busy(tm_busy), .m_dout(tm_dout),
        .m_dout_ready(tm_dout_ready), .st_misses());

    // ---- state: the latest snapshot and four state slots ----
    // A record's pixels carry the slot of its state; the slot tables (quad_inputs, the
    // shader core, the lanes) hold four states, taken in turn, so a state change waits only until the
    // oldest slot's last pixel has left, not for the whole pipeline. regs and regs2 are the latest snapshot,
    // the one the sequencer works with (clears, scissor).
    logic [31:0] regs [32];
    logic [31:0] regs2 [8];                  // registers 0x40 to 0x47
    logic        st_wr;
    logic [1:0]  cur_slot;                   // slot of the records loaded now
    logic [1:0]  nsl;                        // slot a snapshot is being written to
    logic [4*NB-1:0] step_slots;                 // {buffer, slot} pairs quad_inputs still holds
    logic [9:0]  scnt [2][4];                // per lane, slot: pixels issued and not yet retired
    logic [3:0]  slot_free;                  // no record and no pixel of the slot left
    // ---- what the core's memories hold ----
    logic        bk_look, pb_take, ub_take, pb_known, pb_free, ub_known, ub_free;
    logic [1:0]  pb_bank, ub_bank;
    wire  [9:0]  sh_n = regs2[1][9:0];       // instructions - 1
    wire  [6:0]  sh_u = regs2[1][16:10];     // uniform slots
    sh_banks #(.KW(38)) u_pb (.clk(clk), .rst(rst), .flush(rf_start || v_flush), .look(bk_look), .take(pb_take), .key({regs2[0][31:4], sh_n}),
        .size(sh_n[9] ? 2'd2 : {1'b0, sh_n[8]}), .slot(cur_slot), .slot_free(slot_free), .known(pb_known), .free(pb_free), .bank(pb_bank));
    sh_banks #(.KW(35)) u_ub (.clk(clk), .rst(rst), .flush(rf_start || v_flush), .look(bk_look), .take(ub_take), .key({regs2[2][31:4], sh_u}),
        .size({1'b0, sh_u > 7'd64}), .slot(cur_slot), .slot_free(slot_free), .known(ub_known), .free(ub_free), .bank(ub_bank));

    // ---- pixels from the core to the lanes ----
    localparam int PW = 69 + BW;                // {kill, address, front, color, z, slot}
    logic [9:0]  cnt [2];                    // credits in use
    logic        lane_busy [2], lane_ready [2];
    logic [PW-1:0] fifo_dout [2];
    logic        fifo_dvalid [2], fifo_pop [2], fifo_wr [2];
    logic [PW-1:0] fifo_din [2];
    logic [$clog2(FD):0] fifo_count [2];
    // direct-port drive
    logic        dir_mode;
    logic [31:0] ld_sc;                      // a load of depth alone: the colour it writes (the start value)
    logic        dir_we [2], dir_keep;       // dir_keep: the write leaves the colour
    logic [BW+8:0] dir_raddr, dir_waddr;
    logic [31:0] dir_color [2], dir_zs [2];
    logic [31:0] dir_color_q [2], dir_zs_q [2];
    // the tile buffers: tiles take them in turn
    logic [BW-1:0] cur_buf;                  // buffer of the tile being walked
    function automatic logic [BW-1:0] after(input logic [BW-1:0] b); return b == BW'(NB - 1) ? '0 : b + 1'b1; endfunction
    wire  [BW-1:0] nxt_buf = after(cur_buf);
    logic [9:0]  g_cur [NB];                  // generation of each buffer's tile
    logic [31:0] g_color [NB], g_zs [NB];      // each buffer's start value
    logic [9:0]  bcnt [2][NB];                // per lane, buffer: pixels issued and not yet written
    logic [NB-1:0] buf_done;                   // no record and no pixel of the buffer left
    // the resolve: reads of buffer rq, beside the lanes' pixels, which are in others
    logic [BW-1:0] rq;                         // the buffer whose tile resolves next (tiles resolve in order)
    logic        rs_rd;                      // entries of the tile are still to be read
    logic        rs_take;                    // a read of both lanes this clock: rs_rd, a register of its own
    logic [5:0]  rs_row, rs_i;
    wire  [BW+8:0] rs_addr = {rq, rs_row[4:0], rs_i[3:0]};
    // every entry of all buffers marked unwritten at a frame's start
    logic        inv_run;
    logic [BW+8:0] inv_a;

    logic [31:0] st_sf [2], st_so [2];       // stencil registers: back, front
    assign st_sf[0] = regs2[5]; assign st_sf[1] = regs[6];
    assign st_so[0] = regs2[6]; assign st_so[1] = regs[7];

    genvar l;
    generate
        for (l = 0; l < 2; l++) begin : lane
            wire issue = is_px[l];
            assign fifo_wr[l]  = sh_v && m_cov[l];
            assign fifo_din[l] = {!sh_alive[l], m_slot[BW+1:2], m_at, m_front, sh_rgba[l], m_z[l], m_slot[1:0]};
            sync_fifo #(.W(PW), .DEPTH(FD)) u_fifo (
                .clk(clk), .rst(rst), .wr(fifo_wr[l]), .din(fifo_din[l]), .pop(fifo_pop[l]),
                .dout(fifo_dout[l]), .dvalid(fifo_dvalid[l]), .count(fifo_count[l]));
            wire kill = fifo_dout[l][PW-1];
            assign fifo_pop[l] = fifo_dvalid[l] && (kill || lane_ready[l]);
            pixel_lane #(.NB(NB)) u_lane (
                .clk(clk), .rst(rst),
                .st_wr(st_wr), .st_slot(nsl), .st_depth(regs[3]), .st_stencil_func(st_sf), .st_stencil_op(st_so),
                .st_blend(regs[9]), .st_blend_alpha(regs2[7]), .st_blend_color(regs[10]), .st_color_mask(regs[12][3:0]),
                .op_valid(fifo_dvalid[l] && !kill), .op_ready(lane_ready[l]),
                .op_addr(fifo_dout[l][PW-2 -: BW + 9]), .op_color(fifo_dout[l][57:26]), .op_z(fifo_dout[l][25:2]),
                .op_front(fifo_dout[l][58]), .op_slot(fifo_dout[l][1:0]), .busy(lane_busy[l]),
                .ret_v(ret_v), .ret_slot(ret_slot), .wb_v(wb_v), .wb_buf(wb_buf),
                .g_cur(g_cur), .g_color(g_color), .g_zs(g_zs),
                .rs_rd(rs_take), .rs_addr(rs_addr),
                .direct(dir_mode || inv_run), .dir_we(dir_we[l] || inv_run), .dir_keep(dir_keep && !inv_run), .dir_inval(inv_run), .dir_addr(dir_raddr),
                .dir_waddr(inv_run ? inv_a : dir_waddr),
                .dir_color(dir_color[l]), .dir_zs(dir_zs[l]), .dir_color_q(dir_color_q[l]), .dir_zs_q(dir_zs_q[l]),
                .zw_v(zw_v[l]), .zw_px(zw_px[l]), .zw_addr(zw_addr[l]), .zw_zs(zw_zs[l][31:0]), .zw_gen(zw_gen[l]));
            assign zw_zs[l][127:32] = 96'd0;   // one sample
            always_ff @(posedge clk) begin
                if (rst) cnt[l] <= 10'd0;
                else     cnt[l] <= cnt[l] + (issue ? 10'd1 : 10'd0) - (fifo_pop[l] ? 10'd1 : 10'd0);
            end
            // per slot: counted like the credits, given back when the lane has read the slot's
            // state for the last time (or at the pop for a pixel its program discarded)
            logic       ret_v;
            logic [1:0] ret_slot;
            always_ff @(posedge clk) begin
                for (int sl = 0; sl < 4; sl++) begin
                    if (rst) scnt[l][sl] <= 10'd0;
                    else scnt[l][sl] <= scnt[l][sl] + ((issue && is_slot[1:0] == sl[1:0]) ? 10'd1 : 10'd0)
                                      - ((fifo_pop[l] && kill && fifo_dout[l][1:0] == sl[1:0]) ? 10'd1 : 10'd0)
                                      - ((ret_v && ret_slot == sl[1:0]) ? 10'd1 : 10'd0);
                end
            end
            // per buffer: given back when the lane writes the pixel (or at the pop for a killed one)
            logic       wb_v;
            logic [BW-1:0] wb_buf;
            always_ff @(posedge clk) begin
                for (int b = 0; b < NB; b++) begin
                    if (rst) bcnt[l][b] <= 10'd0;
                    else bcnt[l][b] <= bcnt[l][b] + ((issue && is_slot[BW+1:2] == b[BW-1:0]) ? 10'd1 : 10'd0)
                                     - ((fifo_pop[l] && kill && fifo_dout[l][PW-2 -: BW] == b[BW-1:0]) ? 10'd1 : 10'd0)
                                     - ((wb_v && wb_buf == b[BW-1:0]) ? 10'd1 : 10'd0);
                end
            end
        end
    endgenerate

    // ---- early depth rejection: the depth copy, and the record's test ----
    depth_copy #(.BW(BW)) u_zcopy (
        .clk(clk), .rst(rst), .msaa(1'b0), .zw_v(zw_v), .zw_px(zw_px), .zw_addr(zw_addr), .zw_zs(zw_zs),
        .zw_gen(zw_gen), .dpend(zc_dpend), .ra(zc_addr), .rd_gen(zc_gen), .rd_z(zc_z)
        );
    // the latest snapshot is the loading record's state; stencil must keep on a failed stencil or
    // depth test, since a pixel failing the depth test may fail the stencil test first
    assign z_en = EZ && regs[3][0] && (regs[3][3:1] == 3'd1 || regs[3][3:1] == 3'd3) &&
                  (!st_sf[r_front][0] || st_so[r_front][5:0] == 6'd0) && !ez_inc[cur_buf];
    assign z_lt = (regs[3][3:1] == 3'd1);
    always_comb for (int b = 0; b < NB; b++) g_zd[b] = g_zs[b][23:0];

    // registered; two pixels a lane are on their way to the counts when it falls
    always_ff @(posedge clk) room <= !rst && cnt[0] < 10'(FD - 8) && cnt[1] < 10'(FD - 8);
    wire drained = w_idle && s_idle && (cnt[0] == 10'd0) && (cnt[1] == 10'd0) && !lane_busy[0] && !lane_busy[1];
    // a slot is free when quad_inputs holds none of its records or pixels and none is left behind it;
    // nothing new can take the slot before the sequencer reloads it, so a late "busy" only waits longer.
    // A buffer is done likewise; its tile has ended, but quad_inputs reports a record loaded just before
    // that end a few clocks late (the resolve waits rs_age clocks after the end)
    always_ff @(posedge clk) begin
        for (int sl = 0; sl < 4; sl++) begin
            logic any;
            any = 1'b0;
            for (int b = 0; b < NB; b++) any |= step_slots[4*b + sl];
            slot_free[sl] <= !any && (scnt[0][sl] == 10'd0) && (scnt[1][sl] == 10'd0);
        end
        for (int b = 0; b < NB; b++)
            buf_done[b] <= (step_slots[4*b +: 4] == 4'd0) && (bcnt[0][b] == 10'd0) && (bcnt[1][b] == 10'd0);
    end


    // ==================================================================
    // Sequencer
    // ==================================================================
    typedef enum logic [5:0] {
        S_IDLE, S_DESC, S_TILE, S_LOAD, S_ENTRY, S_REC, S_REC_END, S_SNAP, S_SNAP_SLOT,
        S_SNAP_WR, S_BANK, S_PROG, S_PROG_RD, S_REC_LOAD, S_LDEC, S_LDRAIN, S_CLEAR_DEC, S_CLEAR_FOLD, S_CLEAR_DRAIN, S_CLEAR_SET,
        S_CLEAR, S_TEND,
        S_CMAP, S_FENCE, S_CMAP_WB, S_DONE,
        S_VWAIT, S_VRUN
    } state_t;
    state_t state, v_ret;
    // the sequencer uses the direct ports or is about to (the resolve does not start)
    wire dir_req = dir_mode || (state == S_LDRAIN) || (state == S_LOAD) || (state == S_CLEAR_DRAIN) ||
                   (state == S_CLEAR_SET) || (state == S_CLEAR) || (state == S_VWAIT) || vm;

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
    localparam logic [4:0] SN = 5'd19;       // groups of a snapshot: registers to group 9, texture units 2 to 7 from 10
    logic [4:0]  sn_g;
    logic [191:0] sf_d;
    tile_fetch u_rf (.clk(clk), .rst(rst), .start(rf_start), .table_base(table_base), .tiles_x(tiles_x),
        .tiles_y(tiles_y), .state_base(state_base), .m_rd(rf_rd), .m_addr(rf_addr), .m_bcnt(rf_bcnt), .m_busy(rf_busy),
        .m_dout(ddr_dout), .m_dout_ready(rf_dout_ready), .c_v(rf_cv), .c_pop(rf_cpop), .c_kind(rf_kind), .c_tx(rf_tx),
        .c_ty(rf_ty), .c_lines(rf_lines), .d_v(rf_dv), .d_pop(rf_dpop), .d_out(rf_d), .s_v(sf_v), .s_pop(sf_pop),
        .s_out(sf_d));
    // the descriptors (from group 5 on) go straight to the next slot: they wait until no quad of it is left
    assign sf_pop = r_snap && (sn_g != SN) && (sn_g < 5'd5 || slot_free[cur_slot + 2'd1]) &&
                    (state == S_REC || state == S_REC_END || state == S_SNAP);
    wire sf_take = sf_pop && sf_v;
    // a triangle waits for a context before it takes one, and the components for VARYING_SIZE in a new snapshot
    assign rf_dpop = (state == S_REC) && (r_left != 8'd0) && !(rg_v && rg_k == 6'd2 && es != 2'd2) &&
                     (g_k != 6'd1 || ctx_free) && (g_k < 6'd5 || !r_snap || sn_g >= 5'd10);
    assign rf_cpop = rf_cv && !v_req && (((state == S_TILE) && (rf_kind == 2'd3 || 16'(rf_ty) == ty)) || (state == S_ENTRY));
    wire rf_take = rf_dpop && rf_dv;
    // record header
    logic [3:0]  r_kind;
    logic [2:0]  r_cmask;                    // clear buffer mask
    logic [15:0] r_state;
    logic        state_valid;
    logic        sh_ok;                      // the current slot's program and uniforms are in the core
    logic [2:0]  bk_wait;                    // clocks until the banks' answer
    logic        ld_uni;                     // uniforms are being loaded, not a program
    logic [10:0] ld_n;                       // instructions or slots still to ask for
    logic [27:0] ld_at;                      // where they are, in units of 16 bytes
    logic [15:0] cur_state;
    logic [5:0]  g_k;                        // groups taken of the record
    // load / resolve / clear counters
    logic [5:0]  row;
    logic        issued;                     // command of the current step issued
    logic        ld_v; logic [3:0] ld_k; logic [63:0] ld_q;     // a beat of ld_dout, its number in the row
    logic        ld_c, ld_z, ld_zn;          // the load takes the colour; is at the depth; takes the depth
    // resolved passes: a FIFO in RAM between the resolve and the write engine, two tiles deep. The words of a pass
    // are the write engine's once the pass is committed; a pass taken back leaves the FIFO as it was before it
    logic        rb_wr, rb_v, rb_pop, rb_commit, rb_drop, rb_room;
    logic [63:0] rb_din, rb_dout;
    (* ramstyle = "M10K" *) logic [63:0] rb_mem [1024];
    logic [10:0] rb_wp, rb_cwp, rb_rp;       // written, committed, read out of the memory
    logic [10:0] rb_nmem;                    // committed words in the memory
    logic [10:0] rb_count;                   // committed words not yet popped, the one in rb_dout too
    wire         rb_rd = (rb_nmem != 11'd0) && (!rb_v || rb_pop);
    always_ff @(posedge clk) begin
        if (rb_wr) rb_mem[rb_wp[9:0]] <= rb_din;
        if (rb_rd) rb_dout <= rb_mem[rb_rp[9:0]];
        if (rst) begin
            rb_wp <= '0; rb_cwp <= '0; rb_rp <= '0; rb_nmem <= '0; rb_count <= '0; rb_v <= 1'b0; rb_room <= 1'b1;
        end else begin
            if (rb_drop) rb_wp <= rb_cwp;
            else if (rb_wr) rb_wp <= rb_wp + 11'd1;
            if (rb_commit) rb_cwp <= rb_wp;
            if (rb_rd) rb_rp <= rb_rp + 11'd1;
            rb_nmem <= rb_nmem + (rb_commit ? rb_wp - rb_cwp : 11'd0) - (rb_rd ? 11'd1 : 11'd0);
            rb_count <= rb_count + (rb_commit ? rb_wp - rb_cwp : 11'd0) - ((rb_pop && rb_v) ? 11'd1 : 11'd0);
            rb_v <= rb_rd ? 1'b1 : (rb_pop ? 1'b0 : rb_v);
            rb_room <= (rb_wp - rb_rp) + (rb_v ? 11'd1 : 11'd0) <= 11'd512;    // a whole tile fits
        end
    end
    assign rb_pop = wo_we && !wo_busy;
    assign wo_din = rb_dout;
    // the committed passes, for the write engine: where, rows, columns
    logic        q_push;
    logic [31:0] q_pbase;
    logic [5:0]  q_prows, q_pcols;
    logic [31:0] q_base [2];
    logic [5:0]  q_rows [2], q_cols [2];
    logic        q_wi, q_ri;
    logic [1:0]  q_n;
    // the pass that has just been resolved: its signature is compared, then it is committed or taken back
    logic        sg_busy, sg_z;
    logic [1:0]  sg_wait;
    logic [31:0] sg_base;
    logic [5:0]  sg_rows, sg_cols;
    logic [10:0] sg_t;
    logic [31:0] crc;
    logic [5:0]  cw_i;                       // word of the row the CRC takes next
    logic        rs_odd;                     // the tile's width is odd: the last word of a row has one pixel
    logic [10:0] res_t [NB];                  // per buffer: the tile's number (the clear map's)
    logic [63:0] res_q;                      // a pixel pair as it is stored
    logic        loaded;                     // the tile has content in the lanes (loaded or started)
    logic        discard;                    // descriptor: the frame's tiles start with color 0, no load
    logic        offscreen;                  // descriptor: the frame is not shown (SPEC §4.3, FRAME_END A bit 1)
    // per buffer: a finished tile waiting for its resolve
    logic [NB-1:0] res_pend;
    logic [31:0] res_base [NB];               // byte address of its first row
    logic [5:0]  res_rows [NB], res_cols [NB];
    // the resolve
    logic        rs_run;                     // reading the tile of buffer rq
    logic [5:0]  rs_rows, rs_nb;             // its rows, pixel pairs per row
    logic [2:0]  rs_p;                       // a read's data: in the banks, out of the lanes, in res_q
    logic        rs_z;                       // this pass is the tile's depth and stencil, after its colour
    logic [1:0]  rs_age;                     // clocks until a just finished tile's buffer state holds
    logic        wo_run;                     // write engine: running (a committed pass from the queue)
    // clear sweep
    logic [11:0] cx0, cy0, cx1, cy1;         // tile-local rectangle, exclusive ends
    logic [5:0]  cl_y;
    logic [4:0]  cl_i, cl_i0, cl_i1;
    logic        cl_issue_done;
    logic [BW+8:0] cl_a1, cl_a2, cl_a3;
    logic [1:0]  cl_v1, cl_v2, cl_v3;        // per lane: pixel inside the rectangle
    logic [3:0]  cl_wait;

    function automatic logic [31:0] fb_to_rgba(input logic [31:0] w);   // 0xAARRGGBB -> {a, b, g, r}
        return {w[31:24], w[7:0], w[15:8], w[23:16]};
    endfunction

    function automatic logic [31:0] resolve(input logic [31:0] s);    // and back
        return {s[31:24], s[7:0], s[15:8], s[23:16]};
    endfunction

    // stencil / depth / color merge for a clear (model clear_tile)
    function automatic logic [63:0] clear_merge(input logic [31:0] oc, input logic [31:0] oz,
                                                 input logic [2:0] m, input logic [31:0] cc, input logic [3:0] cmask,
                                                 input logic dwr, input logic [23:0] cd, input logic [7:0] cs,
                                                 input logic [7:0] swm);
        logic [31:0] nc, nz;
        nc = oc; nz = oz;
        if (m[0]) for (int c = 0; c < 4; c++) if (cmask[c]) nc[8*c +: 8] = cc[8*c +: 8];
        if (m[1] && dwr) nz[23:0] = cd;
        if (m[2]) nz[31:24] = (oz[31:24] & ~swm) | (cs & swm);
        return {nz, nc};
    endfunction

    assign busy = (state != S_IDLE);
    assign out_fb_base = fb_base;
    assign out_fb_w = fb_w;
    assign out_fb_h = fb_h;
    assign out_fb_stride = fb_stride[13:0];
    assign out_offscreen = offscreen;

    always_ff @(posedge clk) begin
        done <= 1'b0; prep_start <= 1'b0; rf_start <= 1'b0; rec_load <= 1'b0; st_wr <= 1'b0;
        v_done <= 1'b0; v_go <= 1'b0; v_flush <= 1'b0; vi_ack <= 1'b0;
        if (v_start) v_req <= 1'b1;
        if (v_we && v_i == 3'd5) v_dst <= v_w[31:3];
        rb_wr <= 1'b0; cm_we <= 1'b0; sig_we <= 2'b00; rb_commit <= 1'b0; rb_drop <= 1'b0; q_push <= 1'b0;
        cm_match <= resolve(g_color[cur_buf]) == cm_color;
        bk_look <= 1'b0; pb_take <= 1'b0; ub_take <= 1'b0; cfg_we <= 1'b0; prog_we <= 1'b0; uni_we <= 1'b0;
        if (bk_wait != 3'd0) bk_wait <= bk_wait - 3'd1;
        if (prog_we || uni_we) ld_a <= ld_a + 10'd1;
        dir_we[0] <= 1'b0; dir_we[1] <= 1'b0;
        ld_v <= rx_beat; ld_k <= rx_k[3:0]; ld_q <= ld_dout;
        z_off <= depth_base - fb_base; zrow_base <= tile_row_base + z_off;      // both settle long before their use
        if (state != S_IDLE) stat_cycles <= stat_cycles + 32'd1;
        stat_pixels <= stat_pixels + 32'(fifo_pop[0] && !fifo_dout[0][PW-1]) + 32'(fifo_pop[1] && !fifo_dout[1][PW-1]);

        // ---- a state snapshot's groups (words 3 sn_g .. 3 sn_g + 2), into the sequencer's copy: from
        // the record's first group on, nothing reads that copy before the record ends ----
        d_we <= 3'd0;
        if (sf_take) begin
            for (int i = 0; i < 3; i++) begin
                logic [5:0] j;
                j = 6'(3 * sn_g) + 6'(i);
                if (j < 6'd16) begin
                    regs[{j[3:0], 1'b0}] <= sf_d[64*i +: 32];
                    regs[{j[3:0], 1'b1}] <= sf_d[64*i + 32 +: 32];
                end else if (j[5:2] == 4'd6) begin
                    regs2[{j[1:0], 1'b0}] <= sf_d[64*i +: 32];
                    regs2[{j[1:0], 1'b1}] <= sf_d[64*i + 32 +: 32];
                end else if (j[1:0] != 2'd3) begin            // units 0 and 1 at 16 and 20, the others from 32 to 55
                    d_we[j[1:0]] <= j[5] ? j[4:3] != 2'b11 : j[4:3] == 2'b10;
                    d_at[j[1:0]] <= {cur_slot + 2'd1, j[5] ? j[4:2] + 3'd2 : {2'b00, j[2]}};
                    d_w[j[1:0]] <= sf_d[64*i +: 64];
                end
            end
            sn_g <= sn_g + 5'd1;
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
            inv_a <= inv_a + 1'b1;
            if (inv_a == {BW'(NB - 1), 9'h1FF}) inv_run <= 1'b0;
        end

        // ---- the resolve, beside the sequencer: once a finished tile's last pixel is written and
        // the write engine is free, rows x pixel pairs of its buffer are read, one a clock ----
        if (rs_age != 2'd0) rs_age <= rs_age - 2'd1;
        begin
            logic nrd;
            nrd = rs_rd;
            if (!rs_run) begin
                if (res_pend[rq] && buf_done[rq] && rs_age == 2'd0 && rb_room && 3'(q_n) + 3'(q_push) < 3'd2 &&
                    !sg_busy && !dir_req && !inv_run) begin
                    rs_run <= 1'b1; nrd = 1'b1; rs_row <= 6'd0; rs_i <= 6'd0;
                    rs_rows <= res_rows[rq]; rs_nb <= (res_cols[rq] + 6'd1) >> 1; rs_odd <= res_cols[rq][0];
                    crc <= 32'hFFFF_FFFF; cw_i <= 6'd0;
                end else if (!res_pend[rq] && res_pend != '0) begin
                    // the tile before was not written out (the clear map): the next one is in the next buffer
                    rq <= after(rq);
                end
            end else if (rs_take) begin
                if (rs_i + 6'd1 == rs_nb) begin
                    rs_i <= 6'd0;
                    if (rs_row + 6'd1 == rs_rows) nrd = 1'b0;
                    else rs_row <= rs_row + 6'd1;
                end else rs_i <= rs_i + 6'd1;
            end
            rs_rd <= nrd;
            rs_take <= nrd;
        end
        if (rs_run) begin
            if (!rs_rd && rs_p == 3'd0) begin
                rs_run <= 1'b0;
                // the pass to the signature's step (its last word goes into the FIFO and the CRC next clock)
                sg_busy <= 1'b1; sg_wait <= 2'd3; sg_z <= rs_z;
                sg_base <= res_base[rq] + (rs_z ? z_off : 32'd0); sg_rows <= res_rows[rq]; sg_cols <= res_cols[rq];
                sg_t <= res_t[rq]; sig_ra <= res_t[rq][10:1];
                rs_z <= keep_z && !rs_z;
                if (!keep_z || rs_z) begin
                    res_pend[rq] <= 1'b0;
                    rq <= after(rq);
                end
            end
        end
        rs_p <= {rs_p[1:0], rs_take};
        if (rs_p[1]) res_q <= rs_z ? {dir_zs_q[1], dir_zs_q[0]} : {resolve(dir_color_q[1]), resolve(dir_color_q[0])};
        if (rs_p[2]) begin rb_wr <= 1'b1; rb_din <= res_q; end
        // the CRC of the colour as stored: in a row of odd width, the last word's second pixel is outside and counts 0
        if (rb_wr) begin
            crc <= crc_step(crc, (rs_odd && cw_i + 6'd1 == rs_nb) ? {32'd0, rb_din[31:0]} : rb_din);
            cw_i <= (cw_i + 6'd1 == rs_nb) ? 6'd0 : cw_i + 6'd1;
        end
        // a resolved pass: a colour pass whose signature is that in memory is taken back, any other is committed
        if (sg_busy) begin
            if (sg_wait != 2'd0) sg_wait <= sg_wait - 2'd1;
            else begin
                logic [31:0] ns, os;
                logic        on;
                ns = {crc[31:1], 1'b1};
                os = sg_t[0] ? sig_hi_q : sig_lo_q;
                on = cm_on && cm_sigs && !sg_z;
                if (on && os == ns) rb_drop <= 1'b1;
                else begin
                    rb_commit <= 1'b1;
                    q_push <= 1'b1; q_pbase <= sg_base; q_prows <= sg_rows; q_pcols <= sg_cols;
                end
                if (on) begin
                    sig_we <= sg_t[0] ? 2'b10 : 2'b01; sig_wa <= sg_t[10:1]; sig_wlo <= ns; sig_whi <= ns;
                end
                sg_busy <= 1'b0;
            end
        end

        case (state)
        // ----------------------------------------------------------
        S_IDLE: if (start) begin
            stat_cycles <= 32'd0;
            inv_run <= 1'b1; inv_a <= '0; for (int b = 0; b < NB; b++) g_cur[b] <= 10'd0;
            ddr_rd <= 1'b1; ddr_addr <= desc_addr[31:3]; ddr_burstcnt <= 8'd8;
            rx_left <= 8'd8; rx_k <= 8'd0; rx_busy <= 1'b1;
            state_valid <= 1'b0; cm_on <= 1'b0;
            state <= S_DESC;
        end else if (v_req) begin v_ret <= S_IDLE; bk_wait <= 3'd7; state <= S_VWAIT; end
        S_DESC: begin
            if (rx_beat && rx_k[2:0] == 3'd0) bad_desc <= (sq_dout[31:0] != 32'h4652_4D50);
            // the framebuffer parameters are taken only from a descriptor with the magic word
            if (rx_beat && rx_k[2:0] != 3'd0 && !bad_desc) case (rx_k[2:0])
                3'd1: begin fb_base <= sq_dout[31:0]; fb_w <= sq_dout[43:32]; fb_h <= sq_dout[59:48]; end
                3'd2: begin fb_stride <= sq_dout[31:0]; discard <= sq_dout[33]; offscreen <= sq_dout[34];
                           keep_z <= sq_dout[35]; load_z <= sq_dout[36]; end
                3'd3: begin table_base <= sq_dout[31:0]; tiles_x <= sq_dout[47:32]; tiles_y <= sq_dout[63:48]; end
                3'd4: begin state_base <= sq_dout[31:0]; depth_base <= sq_dout[63:32]; end
                3'd5: begin fence_addr <= sq_dout[31:0]; fence_val <= sq_dout[63:32]; end
                3'd6: begin cm_on <= sq_dout[31:3] != 29'd0; cm_forget <= sq_dout[0]; cm_sigs <= sq_dout[1];
                           cm_addr <= {sq_dout[31:3], 3'b000}; cm_color <= sq_dout[63:32]; end
                default: ;
            endcase
            if (!rx_busy) begin
                ty <= 16'd0; tile_row_base <= fb_base; cm_row <= 11'd0;
                rf_start <= !bad_desc;
                cm_k <= 6'd0; cm_ph <= 1'b0; sg_k <= 11'd0;
                // the map's 32 words: read, or 0 under FORGET
                if (!bad_desc && cm_on && !cm_forget) begin
                    ddr_rd <= 1'b1; ddr_addr <= cm_addr[31:3]; ddr_burstcnt <= 8'd32;
                    rx_left <= 8'd32; rx_k <= 8'd0; rx_busy <= 1'b1;
                end
                state <= bad_desc ? S_DONE : cm_on ? S_CMAP : S_TILE;
            end
        end
        // the map's bits, then with signatures its signature words (cm_ns, after the 32 words of bits), in bursts of 64
        S_CMAP: begin
            if (!cm_ph) begin
                if (cm_forget) begin
                    cm_we <= 1'b1; cm_wa <= cm_k[4:0]; cm_wd <= 64'd0;
                    cm_k <= cm_k + 6'd1;
                    if (cm_k == 6'd31) begin cm_ph <= 1'b1; sg_left <= cm_ns; end
                end else begin
                    if (rx_beat) begin cm_we <= 1'b1; cm_wa <= rx_k[4:0]; cm_wd <= sq_dout; end
                    if (!rx_busy && !rx_beat) begin cm_ph <= 1'b1; sg_left <= cm_ns; end
                end
                if (!cm_sigs && (cm_forget ? cm_k == 6'd31 : !rx_busy && !rx_beat)) state <= S_TILE;
            end else if (cm_forget) begin
                sig_we <= 2'b11; sig_wa <= sg_k[9:0]; sig_wlo <= 32'd0; sig_whi <= 32'd0;
                sg_k <= sg_k + 11'd1;
                if (sg_k + 11'd1 >= cm_ns) state <= S_TILE;
            end else begin
                if (rx_beat) begin
                    sig_we <= 2'b11; sig_wa <= sg_k[9:0]; sig_wlo <= sq_dout[31:0]; sig_whi <= sq_dout[63:32];
                    sg_k <= sg_k + 11'd1;
                end
                if (!rx_busy && !rx_beat) begin
                    if (sg_left == 11'd0) state <= S_TILE;
                    else begin
                        logic [7:0] n;
                        n = (sg_left > 11'd64) ? 8'd64 : 8'(sg_left);
                        ddr_rd <= 1'b1; ddr_addr <= cm_addr[31:3] + 29'd32 + 29'(sg_k); ddr_burstcnt <= n;
                        rx_left <= n; rx_k <= 8'd0; rx_busy <= 1'b1;
                        sg_left <= sg_left - 11'(n);
                    end
                end
            end
        end
        // ----------------------------------------------------------
        // ---- the next tile with records, from the record reader (its row base one tile row a clock) ----
        S_TILE: if (v_req) begin v_ret <= S_TILE; bk_wait <= 3'd7; state <= S_VWAIT; end else if (rf_cv) begin
            if (rf_kind == 2'd3) state <= S_FENCE;
            else if (16'(rf_ty) != ty) begin
                ty <= ty + 16'd1;
                tile_row_base <= tile_row_base + (fb_stride <<< 5);
                cm_row <= cm_row + 11'(tiles_x);
            end else begin
                logic [11:0] cw, ch;
                cm_t <= cm_row + 11'(rf_tx); cm_ra <= 5'((cm_row + 11'(rf_tx)) >> 6);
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
        // ---- load the tile: one read burst per row, two pixels per beat; its colour, then its depth and stencil ----
        S_LOAD: begin
            if (!issued) begin
                if (row == rows && !ld_z && ld_zn) begin
                    ld_z <= 1'b1; row <= 6'd0;
                    row_addr <= zrow_base + {18'd0, tile_x0, 2'b00};
                end else if (row == rows) begin
                    dir_mode <= 1'b0; loaded <= 1'b1;
                    state <= (r_kind == 4'd1) ? S_CLEAR_DRAIN : S_REC_LOAD;
                end else begin
                    ddr_rd <= 1'b1; ddr_addr <= row_addr[31:3]; ddr_burstcnt <= 8'((cols + 6'd1) >> 1);
                    rx_left <= 8'((cols + 6'd1) >> 1); rx_k <= 8'd0; rx_busy <= 1'b1;
                    issued <= 1'b1;
                end
            end else begin
                if (ld_v) begin                // a beat, a clock later
                    for (int i = 0; i < 2; i++) begin
                        logic [31:0] c;            // (Verilator 5.032 loses a write with the call inside the ?:)
                        c = fb_to_rgba(ld_q[32*i +: 32]);
                        dir_we[i]    <= 1'b1;
                        dir_color[i] <= ld_z ? ld_sc : c;   // depth alone: the colour is the start value
                        dir_zs[i]    <= ld_z ? ld_q[32*i +: 32] : 32'h00FF_FFFF;
                    end
                    dir_keep <= ld_z && ld_c;
                    dir_waddr <= {cur_buf, row[4:0], ld_k};
                end
                if (!rx_busy && !rx_beat) begin
                    row <= row + 6'd1; issued <= 1'b0;
                    row_addr <= row_addr + fb_stride;
                end
            end
        end
        // ---- the tile's next record, or its end ----
        S_ENTRY: if (v_req) begin v_ret <= S_ENTRY; bk_wait <= 3'd7; state <= S_VWAIT; end else if (rf_cv) begin
            if (rf_kind == 2'd2) state <= S_TEND;
            else begin
                r_left <= 8'd1;                // the header's group; it tells the rest
                r_snap <= 1'b0; sn_g <= 5'd0;
                stat_records <= stat_records + 32'd1;
                state <= S_REC;
            end
        end
        // ---- receive a record, a group a clock; stream its items into record_prep ----
        S_REC: begin
            if (rg_v) begin
                logic [63:0] w0, w1, w2, w;
                w0 = rg[63:0]; w1 = rg[127:64]; w2 = rg[191:128];
                w = rg[64*es +: 64];
                case (rg_k)
                    6'd0: begin
                        r_kind <= w0[3:0]; r_cmask <= w0[10:8]; r_tl <= w0[12:10]; r_front <= w0[56];
                        r_state <= w0[31:16]; r_bx0 <= w0[43:32]; r_by0 <= w0[55:44];
                        // a new state: its snapshot comes from the record reader, which read it
                        // ahead for the same records (the index differs from the record's before)
                        r_snap <= !state_valid || cur_state != w0[31:16];
                        r_bx1 <= w1[11:0]; r_by1 <= w1[23:12];
                        // the box clipped to this tile (one compare and select each)
                        q_a <= (w0[43:32] > tile_x0) ? w0[43:32] : tile_x0;
                        q_b <= (w0[55:44] > tile_y0) ? w0[55:44] : tile_y0;
                        q_c <= (w1[11:0] < tile_x0 + 12'd32) ? w1[11:0] : tile_x0 + 12'd32;
                        q_d <= (w1[23:12] < tile_y0 + 12'd32) ? w1[23:12] : tile_y0 + 12'd32;
                    end
                    6'd1: begin
                        r_e[0] <= w0; r_e[1] <= w1; r_e[2] <= w2;
                        if (r_kind == 4'd0) prep_start <= 1'b1;
                        // first and last quads of the clipped box
                        r_qx0 <= {q_a[11:1], 1'b0}; r_qy0 <= {q_b[11:1], 1'b0};
                        r_qx1 <= {q_c[11:1] - (q_c[0] ? 11'd0 : 11'd1), 1'b0};
                        r_qy1 <= {q_d[11:1] - (q_d[0] ? 11'd0 : 11'd1), 1'b0};
                    end
                    6'd2: begin
                        r_dedx[es] <= w[23:0];
                        r_dedy[es] <= w[55:32];
                    end
                    default: ;                 // planes: into coef_fix
                endcase
            end
            // the header's group gives the record's length: a clear is that group alone, a
            // triangle 5 groups and one for each component
            if (rf_take) r_left <= (g_k == 6'd0) ? ((rf_d[3:0] == 4'd1) ? 8'd0 : 8'd4 + 8'(rf_d[62:57])) : r_left - 8'd1;
            if (r_left == 8'd0 && !rg_v) state <= S_REC_END;
        end
        S_REC_END: begin
            r_nvar <= nx_wrap ? 4'd8 : {1'b0, nx_var};
            if (r_snap) state <= S_SNAP;
            else if (r_kind != 4'd1 && !sh_ok) begin      // the state came with a clear
                bk_look <= 1'b1; bk_wait <= 3'd5;
                state <= S_BANK;
            end else if (!loaded) state <= S_LDEC;
            else if (r_kind == 4'd1) state <= S_CLEAR_DEC;
            else state <= S_REC_LOAD;
        end
        // ---- state snapshot: into regs and regs2 as its groups come (nothing in flight reads
        // them), then into the other slot's tables once that slot's last pixel has left ----
        S_SNAP: if (sn_g == SN) state <= S_SNAP_SLOT;
        S_SNAP_SLOT: begin
            if (slot_free[cur_slot + 2'd1]) begin
                nsl <= cur_slot + 2'd1;
                state <= S_SNAP_WR;
            end
        end
        S_SNAP_WR: begin
            st_wr <= 1'b1;                     // into slot nsl's tables; from now on records use that slot
            cur_state <= r_state; state_valid <= 1'b1;
            cur_slot <= nsl; sh_ok <= 1'b0;
            bk_look <= 1'b1; bk_wait <= 3'd5;
            state <= (r_kind != 4'd1) ? S_BANK : !loaded ? S_LDEC : S_CLEAR_DEC;
        end
        // ---- the state's program and uniforms: in the core, or loaded into banks that no quad uses ----
        S_BANK: if (bk_wait == 3'd0) begin
            ld_n <= {1'b0, sh_n} + 11'd1; ld_at <= regs2[0][31:4]; ld_uni <= 1'b0; ld_a <= {pb_bank, 8'd0};
            if (pb_known) begin pb_take <= 1'b1; state <= S_PROG; ld_n <= 11'd0; end
            else if (pb_free) begin pb_take <= 1'b1; state <= S_PROG; end
        end
        S_PROG: begin                          // a burst of up to 32, then the uniforms, then on
            rx_left <= (ld_n > 11'd32) ? 8'd64 : {ld_n[6:0], 1'b0}; rx_k <= 8'd0;
            if (ld_n != 11'd0) begin
                ddr_rd <= 1'b1; ddr_addr <= {ld_at, 1'b0}; ddr_burstcnt <= (ld_n > 11'd32) ? 8'd64 : {ld_n[6:0], 1'b0};
                rx_busy <= 1'b1;
                ld_at <= ld_at + 28'd32; ld_n <= (ld_n > 11'd32) ? ld_n - 11'd32 : 11'd0;
                state <= S_PROG_RD;
            end else if (vm && ld_uni) begin
                cfg_we <= 1'b1; v_go <= 1'b1; v_up <= 10'd0;
                state <= S_VRUN;
            end else if (vm) begin
                ld_uni <= 1'b1; ld_at <= v_uni; ld_a <= 10'd0; ld_n <= {4'd0, v_slots};
            end else if (ld_uni) begin
                cfg_we <= 1'b1; sh_ok <= 1'b1;
                state <= !loaded ? S_LDEC : S_REC_LOAD;
            end else if (sh_u == 7'd0 || ub_known || ub_free) begin
                ub_take <= sh_u != 7'd0; ld_uni <= 1'b1;
                ld_at <= regs2[2][31:4]; ld_a <= {2'd0, ub_bank, 6'd0}; ld_n <= ub_known ? 11'd0 : {4'd0, sh_u};
            end
        end
        S_PROG_RD: begin
            if (rx_beat) begin
                ld_lo <= sq_dout;
                prog_d <= {sq_dout[9:0], ld_lo}; uni_d <= {sq_dout[55:32], sq_dout[23:0], ld_lo[55:32], ld_lo[23:0]};
                prog_we <= rx_k[0] && !ld_uni; uni_we <= rx_k[0] && ld_uni;
            end
            if (!rx_busy) state <= S_PROG;
        end
        // ---- triangle: wait for its depth bound and a free walker. Its last planes are in memory before its first quad
        // is issued, 8 clocks from here at the earliest (quad_inputs.sv) ----
        S_REC_LOAD: begin
            if (zb_seen && w_ready && !zc_dpend) begin
                rec_load <= 1'b1; pristine <= 1'b0;
                // a depth function that can raise the depth: no early rejection in the tile from now on
                if (regs[3][0] && regs[3][4] && regs[3][3:1] >= 3'd4) ez_inc[cur_buf] <= 1'b1;
                state <= S_ENTRY;
            end
        end
        // ---- the tile's first record: the tile takes the next buffer once the tile that had it
        // has left it; load the tile unless it is a full color clear; under DISCARD never:
        // any clear of the whole tile is merged into the start value ----
        S_LDEC: if (!res_pend[nxt_buf] && !inv_run) begin
            logic [11:0] sx0, sy0, sx1, sy1;
            logic        whole, fill, lc, lz, mf;
            logic [63:0] sv;
            sx0 = regs[0][11:0]; sy0 = regs[0][27:16]; sx1 = regs[1][11:0]; sy1 = regs[1][27:16];
            if (regs[1][15:12] != 4'd0) sx1 = 12'hFFF;       // scissor max beyond 4095: unlimited
            if (regs[1][31:28] != 4'd0) sy1 = 12'hFFF;
            whole = (r_kind == 4'd1) && sx0 <= tile_x0 && sy0 <= tile_y0 &&
                    sx1 >= tile_x0 + 12'(cols) && sy1 >= tile_y0 + 12'(rows);
            lc = !discard && !(whole && r_cmask[0] && regs[12][3:0] == 4'hF);
            // the clear map: a tile whose bit is set holds the map's colour, which it starts with instead of a load
            mf = lc && cm_on && !cm_forget && cm_bit;
            lc = lc && !mf;
            lz = load_z && !(whole && r_cmask[2:1] == 2'b11 && regs[3][4] && regs[6][31:24] == 8'hFF);
            fill = !lc && !lz;
            // the area outside the framebuffer that the scissor may leave out is never written out
            sv = clear_merge(mf ? fb_to_rgba(cm_color) : 32'd0, 32'h00FF_FFFF, whole ? r_cmask : 3'b000, regs[24],
                             regs[12][3:0], regs[3][4], regs[25][23:0], regs[26][7:0], regs[6][31:24]);
            cur_buf <= nxt_buf;
            g_cur[nxt_buf] <= g_cur[nxt_buf] + 10'd1;
            ez_inc[nxt_buf] <= 1'b0;
            g_color[nxt_buf] <= sv[31:0]; g_zs[nxt_buf] <= sv[63:32];
            ld_c <= lc; ld_z <= !lc; ld_zn <= lz; ld_sc <= sv[31:0];
            pristine <= fill;
            if (fill) begin
                loaded <= 1'b1;
                if (whole) state <= S_ENTRY;
                else state <= (r_kind == 4'd1) ? S_CLEAR_DRAIN : S_REC_LOAD;
            end else begin
                row <= 6'd0; issued <= 1'b0;
                row_addr <= (lc ? tile_row_base : zrow_base) + {18'd0, tile_x0, 2'b00};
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
                logic [63:0] sv;
                sv = clear_merge(g_color[cur_buf], g_zs[cur_buf], r_cmask, regs[24], regs[12][3:0],
                                 regs[3][4], regs[25][23:0], regs[26][7:0], regs[6][31:24]);
                g_color[cur_buf] <= sv[31:0]; g_zs[cur_buf] <= sv[63:32];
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
            dir_keep <= 1'b0;
            for (int i = 0; i < 2; i++) begin
                logic [63:0] m;
                m = clear_merge(dir_color_q[i], dir_zs_q[i], r_cmask, regs[24], regs[12][3:0], regs[3][4],
                                regs[25][23:0], regs[26][7:0], regs[6][31:24]);
                dir_we[i] <= cl_v3[i];
                dir_color[i] <= m[31:0];
                dir_zs[i] <= m[63:32];
            end
            if (cl_issue_done && cl_wait == 4'd6) begin
                dir_mode <= 1'b0;
                state <= S_ENTRY;
            end
        end
        // ---- tile end: the tile waits in its buffer for the resolve; the next tile goes on ----
        S_TEND: begin
            if (loaded) begin
                logic plain;
                plain = pristine && cm_match;
                // the clear map: a plain tile whose bit was set is in memory already
                if (!(cm_on && plain && cm_bit && !keep_z)) begin
                    res_pend[cur_buf] <= 1'b1;
                    res_base[cur_buf] <= tile_row_base + {18'd0, tile_x0, 2'b00};
                    res_rows[cur_buf] <= rows; res_cols[cur_buf] <= cols; res_t[cur_buf] <= cm_t;
                    rs_age <= 2'd3;
                end
                if (cm_on) begin
                    cm_we <= 1'b1; cm_wa <= cm_t[10:6]; cm_wd <= cm_q;
                    cm_wd[cm_t[5:0]] <= plain;
                end
            end
            state <= S_TILE;
        end
        S_FENCE: if (res_pend == '0 && !rs_run && !sg_busy && !q_push && q_n == 2'd0 && !wo_run) begin
            // after the last write-out
            if (cm_on) begin
                cm_k <= 6'd0; cm_ra <= 5'd0; cm_wait <= 2'd2; cm_ph <= 1'b0; sg_k <= 11'd0; sig_ra <= 10'd0;
                state <= S_CMAP_WB;
            end else if (fence_addr == 32'd0) begin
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
        // ---- the clear map back to memory, a word a write, before the fence ----
        S_CMAP_WB: begin
            if (ddr_we) begin
                if (!ddr_busy) begin
                    ddr_we <= 1'b0; cm_wait <= 2'd2;
                    if (!cm_ph) begin
                        cm_k <= cm_k + 6'd1; cm_ra <= cm_k[4:0] + 5'd1;
                        if (cm_k == 6'd31) begin
                            if (cm_sigs && cm_ns != 11'd0) cm_ph <= 1'b1;
                            else begin cm_on <= 1'b0; state <= S_FENCE; end
                        end
                    end else begin
                        sg_k <= sg_k + 11'd1; sig_ra <= sg_k[9:0] + 10'd1;
                        if (sg_k + 11'd1 >= cm_ns) begin cm_on <= 1'b0; state <= S_FENCE; end
                    end
                end
            end else if (cm_wait != 2'd0) cm_wait <= cm_wait - 2'd1;
            else begin
                ddr_we <= 1'b1; ddr_burstcnt <= 8'd1; ddr_be <= 8'hFF;
                ddr_addr <= cm_addr[31:3] + (cm_ph ? 29'd32 + 29'(sg_k) : 29'(cm_k));
                ddr_din <= cm_ph ? {sig_hi_q, sig_lo_q} : cm_q;
            end
        end
        S_DONE: begin
            done <= 1'b1;
            state <= S_IDLE;
        end
        // ---- vertices: once no pixel is in the core and no resolve uses its FIFO; the program goes where the pixels' were,
        // so what the core's memories hold is forgotten, and the next triangle has its own loaded ----
        S_VWAIT: if (bk_wait == 3'd0 && drained && sh_idle && !rs_run && !sg_busy && !rb_commit && !rb_drop && !q_push) begin
            vm <= 1'b1;
            ld_n <= {1'b0, v_n} + 11'd1; ld_at <= v_prog; ld_uni <= 1'b0; ld_a <= 10'd0;
            state <= S_PROG;
        end
        S_VRUN: begin
            logic [4:0] nb;
            if (vi_req && !vi_ack && !ddr_rd) begin
                ddr_rd <= 1'b1; ddr_addr <= vi_addr; ddr_burstcnt <= vi_n; vi_ack <= 1'b1;
            end
            // the results' words to the write engine, 16 at a time
            rb_wr <= vo_wr; rb_din <= vo_w; rb_commit <= 1'b1;
            nb = v_up >= 10'd16 ? 5'd16 : v_up[4:0];
            if (!q_push && q_n == 2'd0 && !v_go && (v_up >= 10'd16 || (vo_end && !vo_wr && v_up != 10'd0))) begin
                q_push <= 1'b1; q_pbase <= {v_dst, 3'd0}; q_prows <= 6'd1; q_pcols <= {nb, 1'b0};
                v_dst <= v_dst + 29'(nb);
                v_up <= v_up - 10'(nb) + 10'(vo_wr);
            end else v_up <= v_up + 10'(vo_wr);
            if (!v_go && vo_end && !vo_wr && v_up == 10'd0 && !q_push && q_n == 2'd0 && !wo_run) begin
                vm <= 1'b0; v_req <= 1'b0; v_done <= 1'b1; v_flush <= 1'b1; sh_ok <= 1'b0; rb_commit <= 1'b0;
                state <= v_ret;
            end
        end
        default: state <= S_IDLE;
        endcase
        if (rst) begin
            v_req <= 1'b0; vm <= 1'b0; v_done <= 1'b0; v_go <= 1'b0; v_flush <= 1'b0; vi_ack <= 1'b0;
            state <= S_IDLE; done <= 1'b0; ddr_rd <= 1'b0; cm_on <= 1'b0; cm_we <= 1'b0; ddr_we <= 1'b0; rx_left <= 8'd0; rx_busy <= 1'b0; r_snap <= 1'b0;
            prep_start <= 1'b0; rec_load <= 1'b0; st_wr <= 1'b0; dir_mode <= 1'b0;
            rb_wr <= 1'b0; loaded <= 1'b0; sg_busy <= 1'b0; q_push <= 1'b0; rb_commit <= 1'b0; rb_drop <= 1'b0;
            sig_we <= 2'b00;
            ez_inc <= '0;
            cur_buf <= BW'(NB - 1); rq <= '0; res_pend <= '0; rs_run <= 1'b0; rs_rd <= 1'b0; rs_take <= 1'b0; rs_p <= 3'd0; rs_age <= 2'd0; rs_z <= 1'b0;
            inv_run <= 1'b0; for (int b = 0; b < NB; b++) g_cur[b] <= 10'd0;
            cur_slot <= 2'd0; nsl <= 2'd0; sh_ok <= 1'b0; bk_wait <= 3'd0;
            dir_we[0] <= 1'b0; dir_we[1] <= 1'b0; state_valid <= 1'b0; bad_desc <= 1'b0;
            fb_base <= 32'h3000_0000; fb_w <= 12'd640; fb_h <= 12'd480; fb_stride <= 32'd2560;
            stat_tiles <= 32'd0; stat_records <= 32'd0; stat_pixels <= 32'd0; stat_cycles <= 32'd0;
        end
    end

    // R0: register each received record group with its position; the sequencer uses it in R1.
    // Components are counted through the varyings, whose sizes the state gives
    wire         comp_last = nx_comp == regs2[3][{1'b0, nx_var, 1'b0} +: 2];
    always_ff @(posedge clk) begin
        if (rf_take) begin
            rg_v <= 1'b1; rg <= rf_d; rg_k <= g_k; es <= 2'd0;
            rg_var <= nx_var; rg_comp <= nx_comp;
            if (g_k >= 6'd5) begin
                nx_comp <= comp_last ? 2'd0 : nx_comp + 2'd1;
                if (comp_last) begin nx_var <= nx_var + 3'd1; nx_wrap <= nx_var == 3'd7; end
            end
            g_k <= g_k + 6'd1;
        end else if (rg_v && rg_k == 6'd2 && es != 2'd2) begin
            es <= es + 2'd1;
        end else begin
            rg_v <= 1'b0;
        end
        if (state == S_ENTRY) begin g_k <= 6'd0; nx_var <= 3'd0; nx_comp <= 2'd0; nx_wrap <= 1'b0; end
        if (rst) rg_v <= 1'b0;
    end

    // The items of a record: the edges from their registers, a plane through coef_fix. Three clocks from a group to its item
    typedef struct packed { logic v, z, plane; logic [5:0] i; logic [2:0] n; logic [1:0] c; logic signed [7:0] e; } item_t;
    item_t       it [0:2];
    logic signed [47:0] fx [3];
    assign it[0] = {rg_v && rg_k >= 6'd2, rg_k == 6'd3, rg_k != 6'd2, rg_k == 6'd2 ? 6'(es) : rg_k, rg_var, rg_comp, rg[103:96]};
    coef_fix u_c0 (.clk, .v(rg[95:64]), .z(it[0].z), .c(fx[0]));
    coef_fix u_c1 (.clk, .v(rg[31:0]),  .z(it[0].z), .c(fx[1]));
    coef_fix u_c2 (.clk, .v(rg[63:32]), .z(it[0].z), .c(fx[2]));
    always_ff @(posedge clk) begin
        it[1] <= it[0]; it[2] <= it[1];
        item_valid <= it[2].v; item_idx <= it[2].i; item_var <= it[2].n; item_comp <= it[2].c; item_e <= it[2].e;
        item_c0 <= it[2].plane ? fx[0] : 48'(r_e[it[2].i[1:0]]);
        item_c1 <= it[2].plane ? fx[1] : 48'(r_dedx[it[2].i[1:0]]);
        item_c2 <= it[2].plane ? fx[2] : 48'(r_dedy[it[2].i[1:0]]);
        if (it[2].v && it[2].z) begin r_zc1 <= fx[1]; r_zc2 <= fx[2]; end
        if (rst) begin it[1].v <= 1'b0; it[2].v <= 1'b0; item_valid <= 1'b0; end
    end

    // ==================================================================
    // Write engine: the resolved FIFO to the framebuffer, one burst per row,
    // each burst once its whole row is in the FIFO
    // ==================================================================
    logic [31:0] wo_row;                     // byte address of the next row
    logic [5:0]  wo_rows, wo_nb, wo_beat;    // rows left, beats per row, beat of the burst
    logic        wo_odd;                     // odd width: the last beat of a row writes one pixel
    wire wo_take = !wo_run && q_n != 2'd0;
    always_ff @(posedge clk) begin
        if (q_push) begin
            q_base[q_wi] <= q_pbase; q_rows[q_wi] <= q_prows; q_cols[q_wi] <= q_pcols; q_wi <= !q_wi;
        end
        if (wo_take) q_ri <= !q_ri;
        q_n <= q_n + (q_push ? 2'd1 : 2'd0) - (wo_take ? 2'd1 : 2'd0);
        if (rst) begin q_wi <= 1'b0; q_ri <= 1'b0; q_n <= 2'd0; end
    end
    always_ff @(posedge clk) begin
        if (!wo_run) begin
            if (wo_take) begin
                wo_run  <= 1'b1;
                wo_row  <= q_base[q_ri];
                wo_rows <= q_rows[q_ri]; wo_nb <= (q_cols[q_ri] + 6'd1) >> 1; wo_odd <= q_cols[q_ri][0];
            end
        end else if (!wo_we) begin
            if (wo_rows == 6'd0) wo_run <= 1'b0;
            else if (rb_count >= 11'(wo_nb)) begin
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

    // the current record's edges and depth bound are what the walker takes with rec_load: z_bnd has settled 7 clocks after
    // the depth's item, the edges before it
    logic zb_seen; logic [4:0] zb_d;
    always_ff @(posedge clk) begin
        zb_d <= {zb_d[3:0], item_valid && item_idx == 6'd3};
        if (rst || prep_start) zb_seen <= 1'b0;
        else if (zb_d[4]) zb_seen <= 1'b1;
        if (rst) zb_d <= 5'd0;
    end
endmodule
