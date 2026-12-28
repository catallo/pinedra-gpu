// binner.sv - Binning (SPEC §9.4) into the bin heap formats of doc/CORE.md
//
// Takes completed records from setup_unit and clear requests from the
// command processor, in submission order, and writes for each:
//   the record into the heap (64-byte lines, from the half's end down),
//   its address into the list of every tile its box touches.
// Tile lists are chains of 64-byte chunks (15 record addresses + next). The
// per-tile state (first chunk, current chunk, entries in it) lives in an
// M10K table, in 64-byte lines relative to the heap base, so a frame's
// lists cost one beat per record reference plus eight per new chunk. At
// FRAME_END the tile table is written from the same state, which is
// cleared on the way.
//
// Heap layout (offsets from bin_base, the half of the bin heap the frame
// takes; doc/CORE.md §6):
//   0x000000  state snapshots (written by the command processor)
//   0x100000  tile table, 4 bytes per tile (up to 2,048 tiles)
//   0x104000  list chunks, upwards
//   ...       records, downwards from the half's end (bin_lines)
// The tile state holds a chunk as an 18-bit line offset, so the chunks stay in
// the half's first 16 MB; records are placed by a 22-bit one (a half of up to
// 256 MB) that never goes into that table (identity level 14; until then
// records and chunks shared one 18-bit pointer and a half ended at 16 MB). A
// record or chunk that does not fit sets `overflow` and is dropped (the spill
// path of SPEC §9.4 is not implemented).
//
// All writes go through one FIFO; a burst is issued only when all its beats
// are in the FIFO, so the shared DDR port is never held by a stalled burst.
//
// With BINNER_TILE_TEST a triangle record is listed only in the tiles of its box that the
// triangle can reach. Per edge the largest value over a tile is its value at
// the tile's top-left corner plus 8192 (max(dEdx, 0) + max(dEdy, 0)) (the edge
// in 1/256 px, as quad_coverage.sv's, whose quad bound this is for 32 x 32
// pixels); a negative one leaves every sample of the tile outside that edge,
// and the tile gets no entry.
// The bound is kept in units of 8192, floor(B /
// 8192), which is negative exactly when B is and steps exactly by dEdx a tile
// and dEdy a row; with |E| < 2^47 and 24-bit slopes (CORE.md's record) it fits
// 41 bits. The box's first tile's is formed while the record streams (its
// edges are words 3 to 8): E(R) / 256, minus the slopes times the box origin's
// place in its tile, plus 32 times the rising slopes, then / 32. The box is
// walked in serpentine order (right along a row, back along the next; a tile's
// list gets the same records in the same order), so one adder an edge steps
// it by dEdx, -dEdx or dEdy. Clears keep their box's tiles.

// With COMPS (doc/SPEC_ES2.md §4) a triangle record is 12 + 2 COMPS words at most, two for each component that its
// header names, and the edges are words 2 to 7.

module binner #(
    parameter int MAXT = 2048,
    parameter int COMPS = 0,                // components of varyings in a record at most; 0: the GL core's records
    parameter int RW = COMPS != 0 ? $clog2(12 + 2 * COMPS) : 6     // bits for a record's word
) (
    input  logic        clk,
    input  logic        rst,
    // configuration, stable within a frame
    input  logic [31:0] bin_base,            // 64-byte aligned
    input  logic [21:0] bin_lines,           // the half's size / 64, stable from a frame's first record to its end
    input  logic [6:0]  tiles_x, tiles_y,
    // records from setup_unit
    input  logic        rec_valid,
    input  logic [1:0]  rec_slot,
    output logic        rec_release,
    output logic [RW+1:0] rd_addr,
    input  logic [63:0] rd_data,             // three clocks after rd_addr
    // clear records from the command processor (rectangle clamped and non-empty)
    input  logic        clr_valid,
    output logic        clr_ready,
    input  logic [11:0] clr_x0, clr_y0, clr_x1, clr_y1,
    input  logic [2:0]  clr_mask,
    input  logic [15:0] clr_state,
    // frame end: write the tile table, reset the heap
    input  logic        fe_req,
    output logic        fe_done,             // one pulse when the table is in DDR's queue
    output logic [31:0] table_base,
    input  logic        ovf_clear,           // pulse: a new session (the binner idle), the overflow flag cleared
    // DDR master, writes only
    output logic        m_we,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    output logic [63:0] m_din,
    output logic [7:0]  m_be,
    input  logic        m_busy,
    // status
    output logic        idle,
    output logic        overflow,
    output logic [31:0] st_records,
    output logic [31:0] st_refs,
    output logic [31:0] st_skips             // BINNER_TILE_TEST: a triangle's tiles of its box it misses (no entry)
);
    localparam int TA = $clog2(MAXT);
    localparam logic [18:0] CHUNK_START = 19'h4100;    // 0x104000 / 64: the first chunk
    localparam logic [18:0] TABLE_LINE = 19'h4000;      // 0x100000 / 64

    assign table_base = bin_base + {TABLE_LINE, 6'd0};

    // ------------------------------------------------------------------ write FIFOs and the DDR writer
    logic        df_wr, df_pop, df_v;
    logic [71:0] df_din, df_dout;
    localparam bit VC = COMPS != 0;
    localparam int DD = VC ? 256 : 64;      // room for the longest record and what may be in it already
    logic [$clog2(DD):0] df_count;
    logic        qf_wr, qf_pop, qf_v;
    logic [36:0] qf_din, qf_dout;            // {len, word address}
    logic [4:0]  qf_count;

    sync_fifo #(.W(72), .DEPTH(DD)) u_df (.clk, .rst, .wr(df_wr), .din(df_din), .pop(df_pop),
        .dout(df_dout), .dvalid(df_v), .count(df_count));
    sync_fifo #(.W(37), .DEPTH(16), .RAMSTYLE("M10K")) u_qf (.clk, .rst, .wr(qf_wr), .din(qf_din), .pop(qf_pop),
        .dout(qf_dout), .dvalid(qf_v), .count(qf_count));

    logic [7:0] w_left;
    assign m_din  = df_dout[63:0];
    assign m_be   = df_dout[71:64];
    assign df_pop = m_we && !m_busy;
    assign qf_pop = m_we && !m_busy && (w_left == 8'd1);

    always_ff @(posedge clk) begin
        if (!m_we) begin
            if (qf_v && {1'b0, df_count} >= qf_dout[36:29] && df_v) begin
                m_we <= 1'b1; m_addr <= qf_dout[28:0]; m_bcnt <= qf_dout[36:29]; w_left <= qf_dout[36:29];
            end
        end else if (!m_busy) begin
            w_left <= w_left - 8'd1;
            if (w_left == 8'd1) m_we <= 1'b0;
        end
        if (rst) begin
            m_we <= 1'b0; w_left <= 8'd0;
        end
    end

    // ------------------------------------------------------------------ tile state RAM
    // {count[3:0], tail[17:0], head[17:0]}; count 0 = empty tile
    (* ramstyle = "M10K" *) logic [39:0] tmem [MAXT];
    logic [TA-1:0] t_raddr, t_waddr;
    logic          t_we;
    logic [39:0]   t_wdata, t_q0, t_q;
    always_ff @(posedge clk) begin
        if (t_we) tmem[t_waddr] <= t_wdata;
        t_q0 <= tmem[t_raddr];
        t_q  <= t_q0;
    end

    // ------------------------------------------------------------------ sequencer
    typedef enum logic [4:0] {
        B_INIT, B_IDLE, B_HDR0, B_HDR1, B_HDR2, B_HDR3, B_REC, B_RECDRAIN, B_TILE, B_TRD1, B_TRD2, B_TACT,
        B_TPUSH, B_TNEXT, B_FE, B_FE_DRAIN, B_FE_DONE, B_DROP
    } bst_t;
    bst_t st;

    logic [18:0] cp;                         // the next chunk's line ([18]: beyond the tile state's offsets)
    logic [21:0] rtop;                       // the lowest record's line (the half's end before the first)
    logic [21:0] rline;                      // the line of the record being placed
    logic [21:0] room;                       // free lines between the chunks and the records (rtop - cp)
    logic        fresh;                      // no record in this frame yet: rtop and room from bin_lines
    logic [3:0]  lines;
    logic [RW-1:0] nwords;                     // words of the record before the zero padding
    wire  [2:0]  pad = 3'd0 - nwords[2:0];          // words of padding behind it
    logic        is_clear;
    logic [63:0] clr_w0;
    logic [11:0] bx0, by0, bx1, by1;
    logic [6:0]  tx0, tx1, ty0, ty1, tx, ty;
    logic [TA-1:0] row_base, ti;
    logic [31:0] rec_addr;                   // list entry of the current record: byte address | padding | lines
    logic [RW-1:0] rw;                       // record word being requested
    logic [3:0]  rv;                         // read pipeline: valid, aligned with rd_data at [3]
    logic [RW-1:0] rw_p [4];                   // ... and the word index
    logic [3:0]  pc;                         // push counter within a tile action
    logic [17:0] newc;                       // new chunk line
    logic [17:0] head, tail;
    logic [3:0]  cnt;
    logic        need_new, need_link;
    logic [TA:0] fe_i;                       // frame end: next tile
    logic [5:0]  fe_burst;                   // beats left in the current table burst
    logic [2:0]  fe_rv;                      // tile-state read pipeline, aligned with t_q at [2]
    logic [TA-1:0] fe_a [3];
    logic [TA:0] fe_n;
    logic [31:0] fe_lo;
    logic        fe_half, fe_lo_full;
    logic [1:0]  hw;                         // header wait
`ifdef BINNER_TILE_TEST
    // the triangle's tiles (above): per edge the largest value over the current tile, in units of 8192 (in units of
    // 256 while the first tile's is formed)
    logic signed [40:0] et [3];
    logic signed [23:0] edx [3], edy [3];
    logic        e_tri;                      // a triangle record: its tiles tested
    logic [3:0]  e_sp;                       // the first tile's bound: its step (0 idle; 1..12 running)
    logic        t_left;                     // the row is walked to the left
    // the adder's controls, all registers (timing): the setup step's (set a clock ahead), the walk's direction (from
    // tx, ty and t_left, which change only in B_TNEXT, never twice in a row: current whenever B_TNEXT uses it)
    logic        o_set, o_y, o_en, o_pm, o_neg, o_fin;
    logic [2:0]  o_sh;
    logic [1:0]  e_dir;                      // B_TNEXT's step: 1 right, 2 left, 3 down, 0 none
    logic [2:0]  dxp, dyp;                   // the slopes above zero
`endif

    // a record with few components may end before the first tile's bound is there, or before its edges are (at 16 words; GL's
    // have 32 and more)
`ifdef BINNER_TILE_TEST
    logic e_wait;                            // from a record's start until the bound is there
    wire e_ready = !VC || !e_wait;
`else
    wire e_ready = 1'b1;
`endif

    wire [TA:0] ntiles = TA'(tiles_x) * TA'(tiles_y);
`ifdef BINNER_TILE_TEST
    // the controls of setup step k (1..12; 13: none): minus the slope times bit k-1 of the box origin's place in its tile
    // (x for 1..5, y for 6..10), then plus 32 times each slope above zero, then / 32
    task automatic set_op(input logic [3:0] k);
        o_set <= k >= 4'd1 && k <= 4'd12;
        o_y   <= (k >= 4'd6 && k <= 4'd10) || k == 4'd12;
        o_sh  <= (k <= 4'd5) ? 3'(k - 4'd1) : (k <= 4'd10) ? 3'(k - 4'd6) : 3'd5;
        o_en  <= (k <= 4'd5) ? bx0[3'(k - 4'd1)] : (k <= 4'd10) ? by0[3'(k - 4'd6)] : 1'b1;
        o_pm  <= k >= 4'd11;
        o_neg <= k <= 4'd10;
        o_fin <= k == 4'd12;
    endtask
`endif

    function automatic logic [28:0] line_word(input logic [21:0] ln, input logic [2:0] beat);
        return 29'((bin_base >> 3) + {4'd0, ln, beat});
    endfunction
    function automatic logic [31:0] line_byte(input logic [21:0] ln);
        return bin_base + {4'd0, ln, 6'd0};
    endfunction

    // the next word of the record in the setup unit's slot
    task automatic word();
        rd_addr <= {rec_slot, rw}; rv[0] <= 1'b1; rw_p[0] <= rw; rw <= rw + RW'(1);
    endtask
    // the box's tiles
    task automatic range();
        tx0 <= 7'(bx0 >> 5); tx1 <= 7'((bx1 - 12'd1) >> 5);
        ty0 <= 7'(by0 >> 5); ty1 <= 7'((by1 - 12'd1) >> 5);
        tx <= 7'(bx0 >> 5); ty <= 7'(by0 >> 5);
        row_base <= TA'(7'(by0 >> 5) * tiles_x);
`ifdef BINNER_TILE_TEST
        t_left <= 1'b0;
`endif
    endtask
    logic low;                               // too few lines free for the longest record (with COMPS)
    always_ff @(posedge clk) low <= room < 22'd16;

    assign idle = (st == B_IDLE) && !qf_v && !m_we && (df_count == '0) && !rec_valid;
    assign clr_ready = (st == B_IDLE) && !rec_valid;

    always_ff @(posedge clk) begin
        df_wr <= 1'b0;
        qf_wr <= 1'b0;
        t_we <= 1'b0;
        rec_release <= 1'b0;
        fe_done <= 1'b0;
        rv <= {rv[2:0], 1'b0};
        rw_p[1] <= rw_p[0]; rw_p[2] <= rw_p[1]; rw_p[3] <= rw_p[2];
        fe_rv <= {fe_rv[1:0], 1'b0};
        fe_a[1] <= fe_a[0]; fe_a[2] <= fe_a[1];
        case (st)
        B_INIT: begin                    // clear the tile state
            t_we <= 1'b1; t_waddr <= fe_i[TA-1:0]; t_wdata <= 40'd0;
            fe_i <= fe_i + 1'b1;
            if (fe_i == (TA+1)'(MAXT - 1)) st <= B_IDLE;
        end
        B_IDLE: begin
            if (VC && rec_valid) begin       // its words from the first one on, once there is room for the longest record
                is_clear <= 1'b0; hw <= 2'd0;
                if (fresh) begin
                    rtop <= bin_lines; fresh <= 1'b0; st <= B_DROP;     // `low` follows
                    room <= (bin_lines > 22'(CHUNK_START)) ? bin_lines - 22'(CHUNK_START) : 22'd0;
                end else if (low) begin
                    overflow <= 1'b1; rec_release <= 1'b1; st <= B_DROP;
                end else if (qf_count < 5'd15 && df_count <= (RW+2)'(DD - 112)) begin
                    word();
                    st <= B_HDR0;
                end
            end else if (rec_valid) begin
                is_clear <= 1'b0;
                rd_addr <= {rec_slot, RW'(0)};
                hw <= 2'd0;
                if (fresh) begin
                    rtop <= bin_lines; fresh <= 1'b0;
                    room <= (bin_lines > 22'(CHUNK_START)) ? bin_lines - 22'(CHUNK_START) : 22'd0;
                end
                st <= B_HDR0;
            end else if (clr_valid) begin
                is_clear <= 1'b1;
                lines <= 4'd1; nwords <= RW'(1);
                rline <= (fresh ? bin_lines : rtop) - 22'd1;
                if (fresh) begin
                    rtop <= bin_lines; fresh <= 1'b0;
                    room <= (bin_lines > 22'(CHUNK_START)) ? bin_lines - 22'(CHUNK_START) : 22'd0;
                end
                clr_w0 <= {32'd0, clr_state, 5'd0, clr_mask, 4'd1, 4'd1};
                bx0 <= clr_x0; by0 <= clr_y0; bx1 <= clr_x1; by1 <= clr_y1;
                st <= B_HDR3;
            end else if (fe_req) begin
                fe_i <= '0; fe_burst <= 6'd0; fe_n <= ntiles; fe_half <= 1'b0;
                st <= B_FE;
            end
        end
        // word w is requested in cycle c (rd_addr valid in c + 1) and arrives in c + 4
        B_HDR0: begin rd_addr <= {rec_slot, RW'(1)}; if (VC) word(); st <= B_HDR1; end
        B_HDR1: begin hw <= hw + 2'd1; if (VC) word(); if (hw == 2'd1) st <= B_HDR2; end
        B_HDR2: begin                    // word 0 arrives
            lines <= rd_data[7:4];
            rline <= rtop - 22'(rd_data[7:4]);
            nwords <= VC ? RW'(12) + RW'({rd_data[62:57], 1'b0})
                          : RW'(6'd30 + 6'd6 * 6'(rd_data[7:4] - 4'd4));
            bx0 <= rd_data[43:32]; by0 <= rd_data[55:44];
`ifdef BINNER_TILE_TEST
            e_tri <= rd_data[3:0] == 4'd0;
`endif
            if (VC) word();
            st <= B_HDR3;
        end
        B_HDR3: begin                    // word 1 arrives (records); tile range
            if (!is_clear) begin bx1 <= rd_data[11:0]; by1 <= rd_data[23:12]; end
            st <= B_REC;
            if (VC && !is_clear) word(); else rw <= '0;
            if ((!VC || is_clear) && room < 22'(lines)) begin
                overflow <= 1'b1;
                if (!is_clear) rec_release <= 1'b1;
                // one clock before B_IDLE: the setup unit's release count (p_rel) moves the clock
                // after rec_release, and B_IDLE would see the dropped record still valid, take it
                // again and release it twice; the count then ran ahead of the records done and
                // rec_valid stayed high, the binner looping on empty slots and never taking the
                // frame end (a hang of the whole core: Jedi Academy, 2026-11-01)
                st <= B_DROP;
            end else if ((!VC || is_clear) && !(qf_count < 5'd15 && df_count <= (VC ? (RW+2)'(DD - 112) : (RW+2)'(16))))
                st <= B_HDR3;            // wait for room for the whole record
            else begin
                // list entry: address | lines; with COMPS also how many pairs of words of the last line are not to be read: a triangle's
                // padding, and half of a clear's line
                rec_addr <= line_byte(rline) | {26'd0, !VC ? 2'd0 : is_clear ? 2'd2 : pad[2:1], lines};
                qf_wr <= 1'b1; qf_din <= {VC && !is_clear ? 8'(nwords) : 8'({lines, 3'd0}), line_word(rline, 3'd0)};
                rtop <= rline;
                room <= room - 22'(lines);
                st_records <= st_records + 32'd1;
            end
        end
        B_REC: begin                     // stream the record words into the FIFO
            if (!is_clear) word();
            else begin
                df_wr <= 1'b1; df_din <= {8'hFF, (rw == '0) ? clr_w0 : 64'd0};
                rw <= rw + RW'(1);
            end
            if (rw == RW'({lines, 3'd0}) - RW'(1)) st <= B_RECDRAIN;
            // with COMPS the padding is not written, and the tiles begin at once: the first entry goes into the FIFO five
            // clocks later at the earliest, behind the record's last word
            if (VC) range();
            if (VC && !is_clear && rw == nwords - RW'(1)) begin
                rec_release <= e_ready;
                st <= e_ready ? B_TILE : B_RECDRAIN;
            end
        end
        B_RECDRAIN: if ((rv == 4'd0 && e_ready) || is_clear) begin
            if (!is_clear) rec_release <= 1'b1;
            range();
            st <= B_TILE;
        end
        // ---------------------------------------------------------- per tile
        B_TILE: begin
            if (VC) rw <= '0;                // for the next record
            ti <= row_base + TA'(tx);
            t_raddr <= row_base + TA'(tx);
            st <= B_TRD1;
`ifdef BINNER_TILE_TEST
            if (!is_clear && e_tri && (et[0] < 0 || et[1] < 0 || et[2] < 0)) begin
                st <= B_TNEXT;               // the triangle misses this tile
                st_skips <= st_skips + 32'd1;
            end
`endif
        end
        B_TRD1: st <= B_TRD2;
        B_TRD2: st <= B_TACT;
        B_TACT: begin
            // room for the largest action: a link beat and a new chunk
            if (qf_count < 5'd14 && df_count <= (RW+2)'(DD - 12)) begin
                cnt <= t_q[39:36]; tail <= t_q[35:18]; head <= t_q[17:0];
                need_new <= (t_q[39:36] == 4'd0) || (t_q[39:36] == 4'd15);
                need_link <= (t_q[39:36] == 4'd15);
                newc <= cp[17:0];
                pc <= 4'd0;
                st <= B_TPUSH;
                if (((t_q[39:36] == 4'd0) || (t_q[39:36] == 4'd15)) && (cp[18] || room == 22'd0)) begin
                    overflow <= 1'b1;
                    st <= B_TNEXT;
                end else if ((t_q[39:36] == 4'd0) || (t_q[39:36] == 4'd15)) begin
                    cp <= cp + 19'd1;
                    room <= room - 22'd1;
                end
                st_refs <= st_refs + 32'd1;
            end
        end
        B_TPUSH: begin
            pc <= pc + 4'd1;
            if (!need_new) begin
                // entry `cnt` of the current chunk
                qf_wr <= 1'b1; qf_din <= {8'd1, line_word(22'(tail), 3'(cnt >> 1))};
                df_wr <= 1'b1; df_din <= {cnt[0] ? 8'hF0 : 8'h0F, rec_addr, rec_addr};
                t_we <= 1'b1; t_waddr <= ti; t_wdata <= {cnt + 4'd1, tail, head};
                st <= B_TNEXT;
            end else if (need_link && pc == 4'd0) begin
                // entry 15 of the full chunk points to the new one
                qf_wr <= 1'b1; qf_din <= {8'd1, line_word(22'(tail), 3'd7)};
                df_wr <= 1'b1; df_din <= {8'hF0, line_byte(22'(newc)), 32'd0};
            end else begin
                logic [3:0] b;
                b = need_link ? pc - 4'd1 : pc;
                if (b == 4'd0) begin qf_wr <= 1'b1; qf_din <= {8'd8, line_word(22'(newc), 3'd0)}; end
                df_wr <= 1'b1; df_din <= {8'hFF, 32'd0, (b == 4'd0) ? rec_addr : 32'd0};
                if (b == 4'd7) begin
                    t_we <= 1'b1; t_waddr <= ti;
                    t_wdata <= {4'd1, newc, (cnt == 4'd0) ? newc : head};
                    st <= B_TNEXT;
                end
            end
        end
        B_TNEXT: begin
`ifdef BINNER_TILE_TEST
            // serpentine (above); the bounds step with e_step
            if (!t_left && tx != tx1) begin
                tx <= tx + 7'd1;
                st <= B_TILE;
            end else if (t_left && tx != tx0) begin
                tx <= tx - 7'd1;
                st <= B_TILE;
            end else if (ty != ty1) begin
                ty <= ty + 7'd1; t_left <= !t_left;
                row_base <= row_base + TA'(tiles_x);
                st <= B_TILE;
            end else
                st <= B_IDLE;
`else
            if (tx != tx1) begin
                tx <= tx + 7'd1;
                st <= B_TILE;
            end else if (ty != ty1) begin
                tx <= tx0; ty <= ty + 7'd1;
                row_base <= row_base + TA'(tiles_x);
                st <= B_TILE;
            end else
                st <= B_IDLE;
`endif
        end
        // ---------------------------------------------------------- frame end: tile table
        B_FE: begin
            // read tile fe_i; two entries per beat, bursts of up to 32 beats
            if (fe_i < fe_n || fe_half) begin
                if (fe_burst == 6'd0 && !fe_half) begin
                    // start a burst when its beats fit
                    logic [TA:0] left;
                    logic [5:0]  nb;
                    left = (fe_n - fe_i + 1'b1) >> 1;
                    nb = (left > 32) ? 6'd32 : 6'(left);
                    if (qf_count < 5'd15 && df_count <= 7'd32) begin
                        qf_wr <= 1'b1;
                        qf_din <= {8'(nb), 29'((table_base >> 3) + 32'(fe_i >> 1))};
                        fe_burst <= nb;
                    end
                end else begin
                    t_raddr <= fe_i[TA-1:0];
                    fe_rv[0] <= 1'b1;
                    fe_a[0] <= fe_i[TA-1:0];
                    fe_i <= fe_i + 1'b1;
                    fe_half <= ~fe_half;
                    if (fe_half) fe_burst <= fe_burst - 6'd1;
                end
            end else if (fe_rv == 3'd0) begin
                st <= B_FE_DRAIN;
            end
        end
        B_FE_DRAIN: if (!qf_v && !m_we && df_count == '0) begin
            cp <= CHUNK_START; fresh <= 1'b1;
            fe_done <= 1'b1;
            st <= B_IDLE;
        end
        B_DROP: st <= B_IDLE;
        default: st <= B_IDLE;
        endcase
        if (ovf_clear) overflow <= 1'b0;
        if (rst) begin
            st <= B_INIT; fe_i <= '0; cp <= CHUNK_START; fresh <= 1'b1; room <= 22'd0;
            overflow <= 1'b0; rv <= 4'd0; fe_rv <= 3'd0;
            if (VC) rw <= '0;
            st_records <= 32'd0; st_refs <= 32'd0; st_skips <= 32'd0;
        end
        // record words arriving from setup_unit (three clocks after the address)
        if (rv[3]) begin
            df_wr <= 1'b1;
            df_din <= {8'hFF, (VC || rw_p[3] < nwords) ? rd_data : 64'd0};       // with COMPS no padding is asked for
        end
`ifdef BINNER_TILE_TEST
        // the triangle's edges as they stream (words 3 to 8, with COMPS 2 to 7: E(R) / 256), then the box's first tile's bound in twelve
        // steps (one add an edge a clock): minus the slopes times the box origin's place in its tile (x, then y),
        // plus 32 times the rising slopes, then / 32 (units of 8192); done long before the record's last word. Then
        // the walk's steps: dEdx right, -dEdx left, dEdy down. One adder an edge: et + (b ^ neg) + neg, its operand's
        // controls registers (above)
        if (rv[3] && !is_clear) begin
            case (rw_p[3] + RW'(VC))
                RW'(3): et[0] <= 41'($signed(rd_data[47:8]));
                RW'(4): et[1] <= 41'($signed(rd_data[47:8]));
                RW'(5): et[2] <= 41'($signed(rd_data[47:8]));
                RW'(6): begin edx[0] <= rd_data[23:0]; edy[0] <= rd_data[55:32];
                            dxp[0] <= $signed(rd_data[23:0]) > 0; dyp[0] <= $signed(rd_data[55:32]) > 0; end
                RW'(7): begin edx[1] <= rd_data[23:0]; edy[1] <= rd_data[55:32];
                            dxp[1] <= $signed(rd_data[23:0]) > 0; dyp[1] <= $signed(rd_data[55:32]) > 0; end
                RW'(8): begin edx[2] <= rd_data[23:0]; edy[2] <= rd_data[55:32];
                            dxp[2] <= $signed(rd_data[23:0]) > 0; dyp[2] <= $signed(rd_data[55:32]) > 0;
                            e_sp <= 4'd1; set_op(4'd1); end
                default: ;
            endcase
        end
        e_dir <= (!t_left && tx != tx1) ? 2'd1 : (t_left && tx != tx0) ? 2'd2 : (ty != ty1) ? 2'd3 : 2'd0;
        if (o_set || (st == B_TNEXT && e_dir != 2'd0)) begin
            for (int e = 0; e < 3; e++) begin
                logic signed [40:0] b, s;
                logic neg, en;
                if (o_set) begin
                    b = 41'(o_y ? edy[e] : edx[e]) <<< o_sh;
                    en = o_pm ? (o_y ? dyp[e] : dxp[e]) : o_en;
                    neg = o_neg;
                end else begin
                    b = 41'((e_dir == 2'd3) ? edy[e] : edx[e]);
                    en = 1'b1;
                    neg = e_dir == 2'd2;
                end
                if (!en) b = '0;
                s = et[e] + (b ^ {41{neg}}) + 41'(neg);
                et[e] <= (o_set && o_fin) ? (s >>> 5) : s;
            end
        end
        if (e_sp != 4'd0) begin
            e_sp <= (e_sp == 4'd12) ? 4'd0 : e_sp + 4'd1;
            if (e_sp == 4'd12) e_wait <= 1'b0;
            set_op(e_sp + 4'd1);
        end
        if (st == B_HDR0) e_wait <= 1'b1;
        if (rst) begin e_sp <= 4'd0; o_set <= 1'b0; e_wait <= 1'b0; end
`endif
        // tile table entries arriving from the tile state (address register, M10K, output
        // register: valid three clocks after t_raddr is set); the entry is cleared then
        if (fe_rv[2]) begin
            logic [31:0] e;
            e = (t_q[39:36] != 4'd0) ? line_byte(22'(t_q[17:0])) : 32'd0;
            t_we <= 1'b1; t_waddr <= fe_a[2]; t_wdata <= 40'd0;
            if (!fe_lo_full) begin fe_lo <= e; fe_lo_full <= 1'b1; end
            else begin
                df_wr <= 1'b1; df_din <= {8'hFF, e, fe_lo};
                fe_lo_full <= 1'b0;
            end
        end
        if (rst) fe_lo_full <= 1'b0;
    end
endmodule
