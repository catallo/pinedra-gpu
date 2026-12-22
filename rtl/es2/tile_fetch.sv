// The profile's record reader (SPEC_ES2 §4, doc/CORE.md §2, §3): reads a frame's tile lists and records ahead of the
// sequencer, on a DDR master of its own. The commands and words that it gives are those of rtl/core/rec_fetch.sv:
//
//   TILE  a tile with records starts (its position)
//   REC   a record: its groups of three words follow in the word FIFO
//   TEND  the tile's last record was the one before
//   DONE  the frame's last tile was the one before
//
// Three walks, each ahead of the next, so that no tile waits for the memory twice:
//
//   table    the tile table in bursts of eight beats, into a FIFO
//   lists    a tile with records gets one of four places, and its list's first chunk is read into it
//   records  the entries of the oldest place, a read for each. A list's further chunks (15 records each) are read into the
//            same place, and waited for
//
// The answers come in the order of the reads; a tag says what each is. A triangle's record is 15 words and three for each
// component that its header names; what the last line has beyond them is not read, as far as the entry says, or dropped.
//
// State snapshots (doc/CORE.md §4) are read here as well: a record whose snapshot index differs from the record's before it
// has its snapshot read as soon as its header is in, into a FIFO of its own.
module tile_fetch #(
    parameter int GD = 128,                 // record groups buffered (a power of two), 3 words each
    parameter int RO = 4,                   // reads out when a record's may follow
    parameter int AO = 8,                   // ... when one of the table or of a list may
    parameter int SNAP_GROUPS = 19,         // groups of three words read of a state snapshot, 21 at most
    parameter int SNAP_BYTES = 512          // from one snapshot to the next, a power of two
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,              // pulse: walk the frame's tile table
    input  logic [31:0] table_base,
    input  logic [15:0] tiles_x, tiles_y,
    input  logic [31:0] state_base,
    // DDR master, reads only
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    // commands: {kind, tile x, tile y, lines}
    output logic        c_v,
    input  logic        c_pop,
    output logic [1:0]  c_kind,
    output logic [6:0]  c_tx, c_ty,
    output logic [3:0]  c_lines,
    // record words, a group of three at a time: word 3g in [63:0], 3g + 1, 3g + 2 above it
    output logic        d_v,
    input  logic        d_pop,
    output logic [191:0] d_out,
    // state snapshots, likewise: SNAP_GROUPS groups each, from word 0
    output logic        s_v,
    input  logic        s_pop,
    output logic [191:0] s_out
);
    localparam logic [1:0] K_TILE = 2'd0, K_REC = 2'd1, K_TEND = 2'd2, K_DONE = 2'd3;
    localparam logic [1:0] T_REC = 2'd0, T_SNAP = 2'd1, T_LIST = 2'd2, T_TABLE = 2'd3;
    localparam int RW = $clog2(3 * GD + 1);

    // ------------------------------------------------------------------ FIFOs of commands and of read tags
    logic        cq_wr;
    logic [19:0] cq_din, cq_dout;
    logic [4:0]  cq_count;
    sync_fifo #(.W(20), .DEPTH(16), .RAMSTYLE("MLAB, no_rw_check")) u_cq (.clk, .rst, .wr(cq_wr), .din(cq_din), .pop(c_pop),
        .dout(cq_dout), .dvalid(c_v), .count(cq_count));
    assign {c_kind, c_tx, c_ty, c_lines} = cq_dout;

    typedef struct packed { logic [1:0] kind, place; logic [6:0] beats; } tag_t;
    logic        tq_wr, tq_v, tq_pop; tag_t tq_din, tag;
    logic [4:0]  tq_count;
    sync_fifo #(.W($bits(tag_t)), .DEPTH(16), .RAMSTYLE("MLAB, no_rw_check")) u_tq (.clk, .rst, .wr(tq_wr), .din(tq_din), .pop(tq_pop),
        .dout(tag), .dvalid(tq_v), .count(tq_count));

    // ------------------------------------------------------------------ beats in: records and snapshots into groups
    logic [6:0]  ub;                        // beat of the current read
    logic [6:0]  nw;                        // words of the record being received
    logic [1:0]  gm;                        // place of the next word in its group
    logic [127:0] gb;                       // the group's words so far
    wire         rec_beat = m_dout_ready && tag.kind == T_REC;
    wire         snap_beat = m_dout_ready && tag.kind == T_SNAP;
    wire         header = rec_beat && ub == 7'd0;
    wire         is_clr = m_dout[3:0] == 4'd1;
    wire  [6:0]  nw0 = is_clr ? 7'd1 : 7'd15 + 7'(m_dout[62:57]) + 7'({m_dout[62:57], 1'b0});
    wire  [6:0]  ncur = (ub == 7'd0) ? nw0 : nw;
    wire         keep = (rec_beat && (ub < ncur)) || snap_beat;
    wire         gend = keep && (gm == 2'd2 || (rec_beat && ub + 7'd1 == ncur));
    wire [191:0] dq_din = (gm == 2'd0) ? {128'd0, m_dout} : (gm == 2'd1) ? {64'd0, m_dout, gb[63:0]} : {m_dout, gb};
    // the words reserved for the read and not kept, as the groups count them: a clear's group counts three
    logic [6:0]  hrel;
    always_ff @(posedge clk) begin
        hrel <= !header ? 7'd0 : tag.beats - (is_clr ? 7'd3 : nw0);
        if (header) nw <= nw0;
        if (keep) begin
            if (gend) gm <= 2'd0;
            else begin gm <= gm + 2'd1; gb[64*gm +: 64] <= m_dout; end
        end
        if (rst) begin gm <= 2'd0; hrel <= 7'd0; end
    end
    sync_fifo #(.W(192), .DEPTH(GD)) u_dq (.clk, .rst, .wr(gend && rec_beat), .din(dq_din), .pop(d_pop),
        .dout(d_out), .dvalid(d_v), .count());
    sync_fifo #(.W(192), .DEPTH(32)) u_sq (.clk, .rst, .wr(gend && snap_beat), .din(dq_din), .pop(s_pop),
        .dout(s_out), .dvalid(s_v), .count());

    // the snapshots to read: a header whose index differs from the one before it
    logic [15:0] pst;                       // the snapshot index of the record before
    logic        pv;                        // ... there was one in this frame
    logic        sr_v, sr_pop;
    logic [15:0] sr_idx;
    logic [4:0]  sr_count;
    wire         sr_wr = header && (!pv || m_dout[31:16] != pst);
    sync_fifo #(.W(16), .DEPTH(16), .RAMSTYLE("MLAB, no_rw_check")) u_sr (.clk, .rst, .wr(sr_wr), .din(m_dout[31:16]),
        .pop(sr_pop), .dout(sr_idx), .dvalid(sr_v), .count(sr_count));
    logic [5:0]  sres;                      // snapshot groups reserved: in their FIFO or on the way

    // ------------------------------------------------------------------ ... the table and the lists
    logic        tb_v, tb_pop; logic [63:0] tb_q;
    sync_fifo #(.W(64), .DEPTH(32), .RAMSTYLE("MLAB, no_rw_check")) u_tb (.clk, .rst, .wr(m_dout_ready && tag.kind == T_TABLE), .din(m_dout),
        .pop(tb_pop), .dout(tb_q), .dvalid(tb_v), .count());
    (* ramstyle = "MLAB, no_rw_check" *) logic [63:0] list [32];    // {place, beat}
    logic [4:0]  la; logic [63:0] lq;
    logic [3:0]  have;                      // the place's chunk is in
    assign tq_pop = m_dout_ready && (ub + 7'd1 == tag.beats);
    always_ff @(posedge clk) begin
        if (m_dout_ready) ub <= tq_pop ? 7'd0 : ub + 7'd1;
        if (m_dout_ready && tag.kind == T_LIST) list[{tag.place, ub[2:0]}] <= m_dout;
        lq <= list[la];
        if (rst) ub <= 7'd0;
    end

    // ------------------------------------------------------------------ the table's walk
    logic [28:0] ta;                        // the next beat
    logic [13:0] tb_left;                   // beats to ask for
    logic [5:0]  tb_res;                    // beats in the FIFO or on the way
    wire  [3:0]  tb_n = (tb_left > 14'd8) ? 4'd8 : tb_left[3:0];
    wire         tb_want = tb_left != 14'd0 && tb_res <= 6'd24;

    // ------------------------------------------------------------------ the lists' walk: a tile a clock
    logic        lw_on, half;               // the odd tile of the table's beat
    logic [6:0]  tx, ty;
    logic [2:0]  held;                      // places taken
    logic [1:0]  pw, pr;                    // the next place to fill, the oldest
    logic [13:0] at [4];                    // each place's tile
    logic        l_req; logic [25:0] l_line; logic [1:0] l_place;   // a chunk to read
    wire  [31:0] tent = half ? tb_q[63:32] : tb_q[31:0];
    wire         lw_go = lw_on && tb_v && (tent == 32'd0 || (held != 3'd4 && !l_req));
    wire         row_end = tx + 7'd1 == 7'(tiles_x);
    wire         lw_end = row_end && ty + 7'd1 == 7'(tiles_y);
    assign tb_pop = lw_go && (half || lw_end);

    // ------------------------------------------------------------------ the records' walk
    typedef enum logic [2:0] { F_IDLE, F_PLACE, F_WAIT, F_LIST, F_ENTRY, F_ENT } fst_t;
    fst_t        st;
    logic [3:0]  k;                         // entry of the chunk
    logic [31:0] e; logic e0;               // it; it is 0; the beats of its record
    logic [6:0]  eb;
    logic [RW-1:0] res;                     // words reserved: in the FIFO (3 a group) or on the way
    wire  [31:0] ew = k[0] ? lq[63:32] : lq[31:0];
    assign la = {pr, k[3:1]};
    // a command is pushed two clocks before the count shows it: every push waits below 12 of 16
    wire         cq_room = (cq_count < 5'd12);
    wire         room = ({1'b0, res} + (RW+1)'(eb) <= (RW+1)'(3 * GD));

    // one read a time: a snapshot's, then a list's or the table's, which are short, then a record's, only while every header
    // on its way still finds a place for its snapshot request
    wire         s_issue = sr_v && !m_rd && (tq_count < 5'(RO)) && (sres <= 6'(32 - SNAP_GROUPS));
    wire         a_issue = !m_rd && !s_issue && (tq_count < 5'(AO));
    wire         l_issue = a_issue && l_req;
    wire         t_issue = a_issue && !l_req && tb_want;
    wire         r_issue = st == F_ENT && cq_room && k != 4'd15 && !e0 && room && !m_rd && !s_issue && !l_req && !tb_want &&
                           (tq_count < 5'(RO)) && (sr_count + tq_count < 5'd14);
    assign       sr_pop = s_issue;

    always_ff @(posedge clk) begin
        logic place;
        logic [31:0] sa;
        cq_wr <= 1'b0; tq_wr <= 1'b0;
        if (m_rd && !m_busy) m_rd <= 1'b0;
        place = 1'b0;

        if (lw_go) begin
            half <= !half;
            if (tent != 32'd0) begin
                l_req <= 1'b1; l_line <= tent[31:6]; l_place <= pw;
                at[pw] <= {tx, ty}; pw <= pw + 2'd1; place = 1'b1;
            end
            tx <= row_end ? 7'd0 : tx + 7'd1;
            if (row_end) ty <= ty + 7'd1;
            if (lw_end) lw_on <= 1'b0;
        end
        if (tq_pop && tag.kind == T_LIST) have[tag.place] <= 1'b1;

        case (st)
        F_IDLE: if (start) begin
            tx <= 7'd0; ty <= 7'd0; half <= 1'b0; lw_on <= 1'b1; pv <= 1'b0;
            ta <= table_base[31:3]; tb_left <= 14'((14'(7'(tiles_x)) * 14'(7'(tiles_y)) + 14'd1) >> 1);
            st <= F_PLACE;
        end
        F_PLACE: if (cq_room) begin             // the oldest place's tile, or the end
            if (held != 3'd0) begin
                cq_wr <= 1'b1; cq_din <= {K_TILE, at[pr], 4'd0};
                k <= 4'd0; st <= F_WAIT;
            end else if (!lw_on) begin
                cq_wr <= 1'b1; cq_din <= {K_DONE, 18'd0};
                st <= F_IDLE;
            end
        end
        F_WAIT: if (have[pr]) st <= F_LIST;
        F_LIST: st <= F_ENTRY;                  // the entry's beat is read
        F_ENTRY: begin
            e <= ew; e0 <= ew == 32'd0; eb <= {ew[3:0], 3'd0} - 7'({ew[5:4], 1'b0});
            st <= F_ENT;
        end
        F_ENT: if (cq_room) begin
            if (e0) begin
                cq_wr <= 1'b1; cq_din <= {K_TEND, 18'd0};
                have[pr] <= 1'b0; pr <= pr + 2'd1; held <= held - 3'd1;
                st <= F_PLACE;
            end else if (k == 4'd15) begin      // the list goes on in another chunk
                if (!l_req && !lw_go) begin
                    l_req <= 1'b1; l_line <= e[31:6]; l_place <= pr;
                    have[pr] <= 1'b0; k <= 4'd0; st <= F_WAIT;
                end
            end else if (r_issue) begin
                cq_wr <= 1'b1; cq_din <= {K_REC, 14'd0, e[3:0]};
                k <= k + 4'd1; st <= F_LIST;
            end
        end
        default: st <= F_IDLE;
        endcase
        held <= held + 3'(place) - 3'(st == F_ENT && cq_room && e0);

        if (r_issue) begin
            m_rd <= 1'b1; m_addr <= {e[31:6], 3'd0}; m_bcnt <= {1'b0, eb};
            tq_wr <= 1'b1; tq_din <= {T_REC, 2'd0, eb};
        end
        if (l_issue) begin
            m_rd <= 1'b1; m_addr <= {l_line, 3'd0}; m_bcnt <= 8'd8;
            tq_wr <= 1'b1; tq_din <= {T_LIST, l_place, 7'd8};
            l_req <= 1'b0;
        end
        if (t_issue) begin
            m_rd <= 1'b1; m_addr <= ta; m_bcnt <= {4'd0, tb_n};
            tq_wr <= 1'b1; tq_din <= {T_TABLE, 2'd0, 3'd0, tb_n};
            ta <= ta + 29'(tb_n); tb_left <= tb_left - 14'(tb_n);
        end
        tb_res <= tb_res + (t_issue ? 6'(tb_n) : 6'd0) - 6'(tb_pop);
        res <= res + (r_issue ? RW'(eb) : '0) - RW'(hrel) - ((d_pop && d_v) ? RW'(3) : '0);
        // a snapshot read: 3 SNAP_GROUPS words at state_base + SNAP_BYTES * index
        if (s_issue) begin
            sa = state_base + {sr_idx, {$clog2(SNAP_BYTES){1'b0}}};
            m_rd <= 1'b1; m_addr <= sa[31:3]; m_bcnt <= 8'(3 * SNAP_GROUPS);
            tq_wr <= 1'b1; tq_din <= {T_SNAP, 2'd0, 7'(3 * SNAP_GROUPS)};
        end
        sres <= sres + (s_issue ? 6'(SNAP_GROUPS) : 6'd0) - ((s_pop && s_v) ? 6'd1 : 6'd0);
        if (sr_wr) begin pst <= m_dout[31:16]; pv <= 1'b1; end
        if (rst) begin
            st <= F_IDLE; m_rd <= 1'b0; res <= '0; sres <= '0; pv <= 1'b0; lw_on <= 1'b0; l_req <= 1'b0;
            tb_left <= 14'd0; tb_res <= 6'd0; held <= 3'd0; pw <= 2'd0; pr <= 2'd0; have <= 4'd0;
        end
    end
endmodule
