// rec_fetch.sv - The tile renderer's record reader (doc/CORE.md §2, §3):
// reads a frame's tile lists and records ahead of the sequencer, on a DDR
// master of its own.
//
// From `start` it walks the tile table in order. For a tile with records it
// reads the list chunk by chunk, and every record in one burst (its length
// is in the list entry) into a FIFO (GD groups of three words), as long as the FIFO has room
// for the whole record and fewer than RO reads are out. The sequencer takes,
// in order, commands from a second FIFO:
//   TILE  a tile with records starts (its position)
//   REC   a record: its lines x 8 words follow in the word FIFO
//   TEND  the tile's last record was the one before
//   DONE  the frame's last tile was the one before
// so a record's fetch costs the sequencer only the clocks its words take,
// not the memory's latency. A table entry and a chunk are read one at a time
// and waited for (their beats come after the records issued before them).
//
// The record words are kept in groups of three, which the sequencer takes one
// a clock: a triangle record is 30, 36 or 42 words (doc/CORE.md §3.2), and
// every plane is a group of its own (C0, C1, C2). The padding to whole lines
// is dropped as it arrives: the header beat (kind, textured stages) gives the
// record's length, and a clear record is a group with its header alone.
//
// State snapshots (doc/CORE.md §4) are read here as well, ahead: a record
// whose snapshot index differs from the record's before it (in the stream
// order, so exactly the records for which the sequencer changes state) has
// its snapshot read as soon as its header is in, into a FIFO of its own, in
// groups of three words too; the sequencer takes them beside the record's.

module rec_fetch #(
    parameter int GD = 128,                 // record groups buffered (a power of two), 3 words each
    parameter int RO = 2,                   // reads out at a time (more only lengthen the queue ahead of
                                            // snapshots and texture fills)
    parameter int SNAP_GROUPS = 8,          // groups of three words read of a state snapshot, 21 at most
    parameter int SNAP_BYTES = 256,         // from one snapshot to the next, a power of two
    parameter int COMPS = 0                 // components of varyings in a record at most, counted in its header
                                            // (doc/SPEC_ES2.md §4); 0: the GL core's records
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
    localparam bit VC = COMPS != 0;
    localparam int BW = VC ? 7 : 6;        // bits for the beats of a read

    // ------------------------------------------------------------------ FIFOs
    logic        cq_wr;
    logic [19:0] cq_din, cq_dout;
    logic [4:0]  cq_count;
    sync_fifo #(.W(20), .DEPTH(16), .RAMSTYLE("MLAB")) u_cq (.clk, .rst, .wr(cq_wr), .din(cq_din), .pop(c_pop),
        .dout(cq_dout), .dvalid(c_v), .count(cq_count));
    assign {c_kind, c_tx, c_ty, c_lines} = cq_dout;

    // read tags: {snapshot, table or chunk, beats}
    logic        tq_wr, tq_v, tq_pop;
    logic [BW+1:0] tq_din, tq_dout;
    logic [4:0]  tq_count;
    sync_fifo #(.W(BW + 2), .DEPTH(16), .RAMSTYLE("MLAB")) u_tq (.clk, .rst, .wr(tq_wr), .din(tq_din), .pop(tq_pop),
        .dout(tq_dout), .dvalid(tq_v), .count(tq_count));

    // a record's beats into groups: its length from the header beat (beat 0), the padding dropped;
    // a snapshot's beats likewise
    logic [BW-1:0] ub;                      // beat of the current read
    logic [BW-1:0] nw;                      // words of the record being received
    logic [1:0]  gm;                        // place of the next word in its group
    logic [127:0] gb;                       // the group's words so far
    wire         rec_beat = m_dout_ready && !tq_dout[BW] && !tq_dout[BW+1];
    wire         snap_beat = m_dout_ready && tq_dout[BW+1];
    wire  [BW-1:0] nw0 = (m_dout[3:0] == 4'd1) ? BW'(1) : VC ? BW'(15) + BW'(m_dout[62:57]) + BW'({m_dout[62:57], 1'b0})
                         : BW'(30) + (m_dout[8] ? BW'(6) : BW'(0)) + (m_dout[9] ? BW'(6) : BW'(0));
    wire  [BW-1:0] ncur = (ub == '0) ? nw0 : nw;
    wire         keep = (rec_beat && (ub < ncur)) || snap_beat;
    wire         gend = keep && (gm == 2'd2 || (rec_beat && ub + BW'(1) == ncur));
    wire         dq_wr = gend && rec_beat;
    wire         sq_wr = gend && snap_beat;
    wire [191:0] dq_din = (gm == 2'd0) ? {128'd0, m_dout} : (gm == 2'd1) ? {64'd0, m_dout, gb[63:0]} : {m_dout, gb};
    // at the header: the words reserved for the read and not kept, as the groups count them
    wire  [3:0]  ng0 = (m_dout[3:0] == 4'd1) ? 4'd1 : 4'd10 + (m_dout[8] ? 4'd2 : 4'd0) + (m_dout[9] ? 4'd2 : 4'd0);
    logic [6:0]  hrel;
    generate if (VC) begin : g_len
        assign hrel = (rec_beat && ub == '0) ? 7'(tq_dout[BW-1:0]) - ((m_dout[3:0] == 4'd1) ? 7'd3 : 7'd15 + 7'(m_dout[62:57]) + 7'({m_dout[62:57], 1'b0})) : 7'd0;
    end else begin : g_len
        assign hrel = (rec_beat && ub == '0) ? 7'(tq_dout[5:0]) - 7'(ng0) * 7'd3 : 7'd0;
    end endgenerate
    always_ff @(posedge clk) begin
        if (rec_beat && ub == '0) nw <= nw0;
        if (keep) begin
            if (gend) gm <= 2'd0;
            else begin gm <= gm + 2'd1; gb[64*gm +: 64] <= m_dout; end
        end
        if (rst) gm <= 2'd0;
    end
    sync_fifo #(.W(192), .DEPTH(GD)) u_dq (.clk, .rst, .wr(dq_wr), .din(dq_din), .pop(d_pop),
        .dout(d_out), .dvalid(d_v), .count());
    sync_fifo #(.W(192), .DEPTH(32)) u_sq (.clk, .rst, .wr(sq_wr), .din(dq_din), .pop(s_pop),
        .dout(s_out), .dvalid(s_v), .count());

    // the snapshots to read: a header whose index differs from the one before it
    logic [15:0] pst;                       // the snapshot index of the record before
    logic        pv;                        // ... there was one in this frame
    logic        sr_v, sr_pop;
    logic [15:0] sr_idx;
    logic [4:0]  sr_count;
    wire         sr_wr = rec_beat && ub == '0 && (!pv || m_dout[31:16] != pst);
    sync_fifo #(.W(16), .DEPTH(16), .RAMSTYLE("MLAB")) u_sr (.clk, .rst, .wr(sr_wr), .din(m_dout[31:16]),
        .pop(sr_pop), .dout(sr_idx), .dvalid(sr_v), .count(sr_count));
    logic [5:0]  sres;                      // snapshot groups reserved: in their FIFO or on the way

    // ------------------------------------------------------------------ beats in
    logic [31:0] ent [16];                  // the chunk (or the table beat in 0, 1)
    logic        meta_done;                 // the table or chunk read is in (pulse)
    assign tq_pop = m_dout_ready && (ub + BW'(1) == tq_dout[BW-1:0]);
    always_ff @(posedge clk) begin
        meta_done <= 1'b0;
        if (m_dout_ready) begin
            ub <= tq_pop ? '0 : ub + BW'(1);
            if (tq_dout[BW]) begin
                ent[{ub[2:0], 1'b0}] <= m_dout[31:0];
                ent[{ub[2:0], 1'b1}] <= m_dout[63:32];
                if (tq_pop) meta_done <= 1'b1;
            end
        end
        if (rst) ub <= '0;
    end

    // ------------------------------------------------------------------ the walk
    typedef enum logic [3:0] { F_IDLE, F_TBL, F_TBL_W, F_TBL_E, F_CHUNK, F_CHUNK_W, F_ENT0, F_ENT, F_NEXT, F_EMPTY } fst_t;
    fst_t        st;
    logic [6:0]  tx, ty;
    logic [15:0] idx;                       // ty * tiles_x + tx
    logic [31:0] caddr;                     // the next chunk
    logic [3:0]  k;                         // entry of the chunk
    logic [$clog2(GD) + 2:0] res;           // words reserved: in the FIFO (3 a group) or on the way
    logic        last_tile;
    logic [31:0] e;                         // entry k, registered (F_ENT0) before it is used
    // with COMPS a triangle's entry says how many pairs of words of the last line are padding: they are not read
    wire  [6:0]  rbeats = {e[3:0], 3'd0} - (VC ? 7'({e[5:4], 1'b0}) : 7'd0);
    // a command is pushed two clocks before the count shows it: every push waits below 12 of 16
    wire         cq_room = (cq_count < 5'd12);
    wire         room = ({1'b0, res} + ($clog2(GD)+4)'(rbeats) <= ($clog2(GD)+4)'(3 * GD));
    // a snapshot read goes first; a record read only while every header on its way still finds
    // a place for its snapshot request
    wire         s_issue = sr_v && !m_rd && (tq_count < 5'(RO)) && (sres <= 6'(32 - SNAP_GROUPS));
    wire         can_issue = !m_rd && (tq_count < 5'(RO)) && !s_issue && (sr_count + tq_count < 5'd14);
    assign       sr_pop = s_issue;

    always_ff @(posedge clk) begin
        logic issue_rec;
        logic [31:0] ta;
        cq_wr <= 1'b0; tq_wr <= 1'b0;
        issue_rec = 1'b0;
        if (m_rd && !m_busy) m_rd <= 1'b0;
        last_tile <= (tx + 7'd1 == 7'(tiles_x)) && (ty + 7'd1 == 7'(tiles_y));
        case (st)
        F_IDLE: if (start) begin
            tx <= 7'd0; ty <= 7'd0; idx <= 16'd0; pv <= 1'b0;
            st <= F_TBL;
        end
        F_TBL: if (can_issue) begin             // one table beat: entries idx & ~1 and idx | 1
            ta = table_base + {14'd0, idx, 2'b00};
            m_rd <= 1'b1; m_addr <= ta[31:3]; m_bcnt <= 8'd1;
            tq_wr <= 1'b1; tq_din <= {2'b01, BW'(1)};
            st <= F_TBL_W;
        end
        F_TBL_W: if (meta_done) st <= F_TBL_E;
        F_TBL_E: if (cq_room) begin             // (no read of the table or a chunk is out: ent holds)
            caddr <= idx[0] ? ent[1] : ent[0];
            st <= (idx[0] ? ent[1] : ent[0]) == 32'd0 ? F_NEXT : F_CHUNK;
            if ((idx[0] ? ent[1] : ent[0]) != 32'd0) begin
                cq_wr <= 1'b1; cq_din <= {K_TILE, tx, ty, 4'd0};
            end
        end
        F_CHUNK: if (can_issue) begin
            m_rd <= 1'b1; m_addr <= {caddr[31:6], 3'd0}; m_bcnt <= 8'd8;
            tq_wr <= 1'b1; tq_din <= {2'b01, BW'(8)};
            st <= F_CHUNK_W;
        end
        F_CHUNK_W: if (meta_done) begin k <= 4'd0; st <= F_ENT0; end
        F_ENT0: begin
            e <= ent[k]; st <= F_ENT;
        end
        F_ENT: if (cq_room) begin
            if (k == 4'd15) begin
                if (e == 32'd0) begin cq_wr <= 1'b1; cq_din <= {K_TEND, 18'd0}; st <= F_NEXT; end
                else begin caddr <= e; st <= F_CHUNK; end
            end else if (e == 32'd0) begin
                cq_wr <= 1'b1; cq_din <= {K_TEND, 18'd0}; st <= F_NEXT;
            end else if (can_issue && room) begin
                m_rd <= 1'b1; m_addr <= {e[31:6], 3'd0}; m_bcnt <= {1'b0, rbeats};
                tq_wr <= 1'b1; tq_din <= {2'b00, rbeats[BW-1:0]};
                cq_wr <= 1'b1; cq_din <= {K_REC, 14'd0, e[3:0]};
                issue_rec = 1'b1;
                k <= k + 4'd1;
                st <= F_ENT0;
            end
        end
        F_NEXT: if (cq_room) begin
            if (last_tile) begin
                cq_wr <= 1'b1; cq_din <= {K_DONE, 18'd0};
                st <= F_IDLE;
            end else begin
                idx <= idx + 16'd1;
                if (tx + 7'd1 == 7'(tiles_x)) begin tx <= 7'd0; ty <= ty + 7'd1; end
                else tx <= tx + 7'd1;
                st <= F_TBL;
            end
        end
        default: st <= F_IDLE;
        endcase
        res <= res + (issue_rec ? ($clog2(GD)+3)'(rbeats) : '0) - ($clog2(GD)+3)'(hrel)
                   - ((d_pop && d_v) ? ($clog2(GD)+3)'(3) : '0);
        // a snapshot read: 3 SNAP_GROUPS words at state_base + SNAP_BYTES * index
        if (s_issue) begin
            ta = state_base + {sr_idx, {$clog2(SNAP_BYTES){1'b0}}};
            m_rd <= 1'b1; m_addr <= ta[31:3]; m_bcnt <= 8'(3 * SNAP_GROUPS);
            tq_wr <= 1'b1; tq_din <= {2'b10, BW'(3 * SNAP_GROUPS)};
        end
        sres <= sres + (s_issue ? 6'(SNAP_GROUPS) : 6'd0) - ((s_pop && s_v) ? 6'd1 : 6'd0);
        if (sr_wr) begin pst <= m_dout[31:16]; pv <= 1'b1; end
        if (rst) begin
            st <= F_IDLE; m_rd <= 1'b0; res <= '0; sres <= '0; pv <= 1'b0;
        end
    end
endmodule
