// vtx_fetch.sv - Vertex fetch (SPEC §9.2)
//
// Executes one DRAW at a time: for triangle t and corner j the vertex index
// is 3t + j, or the 16-bit index at ibase + 2 (3t + j) for indexed draws;
// the vertex is read from vbase + index * stride (32 or 40 bytes, format 0 or
// 1, 4-byte aligned) and its words (8 or 10) are streamed to setup_unit with
// the draw context. Index beats are read in bursts of eight (32 indices).
// Vertex reads are issued ahead while the beat FIFO has room; a tag queue
// remembers per read whether its first beat starts at the upper word and
// how many words the last beat carries.
//
// With COMPS (doc/SPEC_ES2.md §4) d_fmt is the number of components of varyings, 0 to COMPS: a vertex is 4 words and the
// components, 4 to 36 words streamed, at a stride rounded up to 8 bytes.

module vtx_fetch #(
    parameter int COMPS = 0,                 // components of varyings in a vertex at most; 0: the GL core's two formats
    parameter int FW = COMPS != 0 ? $clog2(COMPS + 1) : 1, NW = COMPS != 0 ? $clog2(COMPS + 5) : 4
) (
    input  logic        clk,
    input  logic        rst,
    // DRAW dispatch (held until taken)
    input  logic        d_valid,
    output logic        d_ready,
    input  logic [31:0] d_vbase,
    input  logic [31:0] d_count,
    input  logic [31:0] d_ibase,
    input  logic [FW-1:0] d_fmt,
    // DDR master, reads only
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    // vertex words to setup_unit
    output logic        vw_valid,
    input  logic        vw_ready,
    output logic [31:0] vw_data,
    output logic        idle
);
    // ------------------------------------------------------------------ draw state
    localparam bit VC = COMPS != 0;
    logic        busy;
    logic [31:0] vbase, ibase, nvert, vi;    // vertices to fetch, next vertex
    logic [FW-1:0] fmt;
    assign d_ready = !busy;

    // ------------------------------------------------------------------ index buffer: 8 beats
    logic [63:0] ibuf [8];
    logic        ib_valid;                   // ibuf holds indices of the burst at ib_beat
    logic [28:0] ib_beat;                    // first beat address of the buffered burst
    logic        ib_pending;                 // index burst in flight
    logic [2:0]  ib_k;

    // ------------------------------------------------------------------ outstanding reads
    // tags: {index read, skip first word, last beat has two words}
    logic        tg_v, tg_pop;
    logic [2:0]  tg_dout;
    logic [4:0]  tg_count;
    logic        tg_wr;
    logic [2:0]  tg_din;
    sync_fifo #(.W(3), .DEPTH(16), .RAMSTYLE(VC ? "MLAB, no_rw_check" : "M10K")) u_tags (.clk, .rst, .wr(tg_wr), .din(tg_din),
        .pop(tg_pop), .dout(tg_dout), .dvalid(tg_v), .count(tg_count));

    // beat FIFO to the output: {word mask, data}
    logic        bf_wr, bf_pop, bf_v;
    logic [65:0] bf_din, bf_dout;
    logic [6:0]  bf_count;
    sync_fifo #(.W(66), .DEPTH(64)) u_beats (.clk, .rst, .wr(bf_wr), .din(bf_din), .pop(bf_pop),
        .dout(bf_dout), .dvalid(bf_v), .count(bf_count));

    // beats reserved by vertex reads in flight
    logic [6:0]  inflight;
    logic [7:0]  rx_beat;                    // beat number within the current read
    logic [7:0]  rx_len;

    // ------------------------------------------------------------------ issue
    // The address of vertex vi is prepared in registered stages (index address,
    // index lookup, times stride, plus base); an issue waits until the stages
    // have seen the current vi and index buffer (pr_settle).
    wire [NW-1:0] nw = VC ? NW'(4) + NW'(fmt) : fmt[0] ? NW'(10) : NW'(8);
    logic [31:0] iaddr;                      // byte address of index vi
    logic        a_hit;
    logic [31:0] a_vidx;
    logic [31:0] b_off;
    logic [31:0] c_vaddr;
    logic [2:0]  pr_settle;
    // with COMPS: the index times 2 to 18 (the stride / 8), in two stages
    wire  [4:0]  st8 = 5'd2 + 5'((7'(fmt) + 7'd1) >> 1);
    logic [31:0] m01, m23, m4;
    always_ff @(posedge clk) if (VC) begin
        m01 <= (st8[0] ? a_vidx : 32'd0) + (st8[1] ? {a_vidx[30:0], 1'b0} : 32'd0);
        m23 <= (st8[2] ? {a_vidx[29:0], 2'b0} : 32'd0) + (st8[3] ? {a_vidx[28:0], 3'b0} : 32'd0);
        m4  <= st8[4] ? {a_vidx[27:0], 4'b0} : 32'd0;
    end
    wire  [31:0] eoff = m01 + m23 + m4;
    always_ff @(posedge clk) begin
        a_hit  <= ib_valid && (iaddr[31:6] == ib_beat[28:3]);
        a_vidx <= (ibase == 32'd0) ? vi : {16'd0, ibuf[iaddr[5:3]][16 * iaddr[2:1] +: 16]};
        b_off  <= VC ? {eoff[28:0], 3'd0} : fmt[0] ? ({a_vidx[26:0], 5'd0} + {a_vidx[28:0], 3'd0}) : {a_vidx[26:0], 5'd0};
        c_vaddr <= vbase + b_off;
    end
    wire        vskip = c_vaddr[2];
    wire [NW-1:0] vbeats = NW'((NW'(vskip) + nw + NW'(1)) >> 1);
    wire        need_idx = (ibase != 32'd0) && !a_hit;
    wire        room = ({1'b0, bf_count} + {1'b0, inflight} + (VC ? 8'd19 : 8'd6) <= 8'd60) && (tg_count < 5'd14);
    wire        settled = (pr_settle == 3'd0);
    wire        issue_v = busy && !m_rd && (vi != nvert) && settled && !need_idx && room;

    always_ff @(posedge clk) begin
        tg_wr <= 1'b0;
        if (pr_settle != 3'd0) pr_settle <= pr_settle - 3'd1;
        if (!busy) begin
            if (d_valid) begin
                busy <= 1'b1;
                vbase <= d_vbase; ibase <= d_ibase; fmt <= d_fmt;
                nvert <= d_count;              // a multiple of 3 (SPEC §7.2)
                vi <= 32'd0;
                iaddr <= d_ibase;
                ib_valid <= 1'b0;
                pr_settle <= 3'd4;
            end
        end else if (m_rd) begin
            if (!m_busy) m_rd <= 1'b0;
        end else if (vi == nvert) begin
            // all reads issued; the draw ends when the words are out
            if (tg_count == 5'd0 && !tg_v && !bf_v && bf_count == 7'd0 && inflight == 7'd0) busy <= 1'b0;
        end else if (settled && need_idx) begin
            // index burst. With COMPS behind the vertex reads in flight, whose words setup takes meanwhile; else once there are none
            if (!ib_pending && (VC ? tg_count < 5'd14 : tg_count == 5'd0 && !tg_v)) begin
                m_rd <= 1'b1; m_addr <= {iaddr[31:6], 3'd0}; m_bcnt <= 8'd8;
                ib_beat <= {iaddr[31:6], 3'd0};
                ib_pending <= 1'b1; ib_valid <= 1'b0; ib_k <= 3'd0;
                tg_wr <= 1'b1; tg_din <= 3'b100;
            end
        end else if (issue_v) begin
            m_rd <= 1'b1; m_addr <= c_vaddr[31:3]; m_bcnt <= 8'(vbeats);
            tg_wr <= 1'b1;
            tg_din <= {1'b0, vskip, vskip == nw[0]};
            vi <= vi + 32'd1;
            iaddr <= iaddr + 32'd2;
            pr_settle <= 3'd4;
        end
        // data
        if (m_dout_ready) begin
            if (tg_dout[2]) begin
                ibuf[ib_k] <= m_dout;
                ib_k <= ib_k + 3'd1;
                if (ib_k == 3'd7) begin ib_pending <= 1'b0; ib_valid <= 1'b1; pr_settle <= 3'd4; end
            end
        end
        inflight <= inflight + (issue_v ? 7'(vbeats) : 7'd0) - ((m_dout_ready && !tg_dout[2]) ? 7'd1 : 7'd0);
        if (rst) begin
            busy <= 1'b0; m_rd <= 1'b0; ib_valid <= 1'b0; ib_pending <= 1'b0; inflight <= 7'd0; pr_settle <= 3'd4;
        end
    end

    // returning beats: count within the read, pop the tag after the last
    wire [7:0] cur_len = tg_dout[2] ? 8'd8 : 8'(((NW+1)'(tg_dout[1]) + {1'b0, nw} + (NW+1)'(1)) >> 1);
    assign tg_pop = m_dout_ready && (rx_beat + 8'd1 == cur_len);
    always_ff @(posedge clk) begin
        bf_wr <= 1'b0;
        if (rst) rx_beat <= 8'd0;
        else if (m_dout_ready) begin
            rx_beat <= tg_pop ? 8'd0 : rx_beat + 8'd1;
            if (!tg_dout[2]) begin
                logic [1:0] mask;
                mask = 2'b11;
                if (rx_beat == 8'd0 && tg_dout[1]) mask[0] = 1'b0;
                if (rx_beat + 8'd1 == cur_len && !tg_dout[0]) mask[1] = 1'b0;
                bf_wr <= 1'b1; bf_din <= {mask, m_dout};
            end
        end
    end

    // ------------------------------------------------------------------ word output
    logic half;                              // 1: the low word of the head beat was sent
    always_comb begin
        vw_valid = 1'b0; vw_data = 32'd0; bf_pop = 1'b0;
        if (bf_v) begin
            if (!half && bf_dout[64]) begin
                vw_valid = 1'b1; vw_data = bf_dout[31:0];
                bf_pop = vw_ready && !bf_dout[65];
            end else begin
                vw_valid = bf_dout[65]; vw_data = bf_dout[63:32];
                bf_pop = vw_ready || !bf_dout[65];
            end
        end
    end
    always_ff @(posedge clk) begin
        if (rst) half <= 1'b0;
        else if (bf_v) begin
            if (bf_pop) half <= 1'b0;
            else if (!half && bf_dout[64] && vw_ready) half <= 1'b1;
        end
    end

    assign idle = !busy && !d_valid;
endmodule
