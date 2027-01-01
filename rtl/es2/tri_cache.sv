// The vertex fetch of the ES 2 profile's core: in place of rtl/core/vtx_fetch.sv, with the same words to setup_unit.
//
// The last vertices read stay here, so a corner that a triangle shares with one shortly before it is not read again. With the
// three positions at hand a triangle that setup would drop (no area, facing away, no pixel in the box) goes no further.
//
//   indices   lines of 32, one ahead; an index is compared with those of the last W vertices read; a new one is read whole
//   ring      triangles wait for their corners in one ring with three places on it: next to come (tw), to test (tc), to send (tr)
//   test      four clocks a triangle, setup_int's arithmetic
//   words     a triangle that stays leaves a word a clock
//
// A vertex takes the place of the one read 2 W before. A triangle's corners are at most W + 2 vertices back when it enters the
// ring, so a read waits while the oldest triangle in the ring might still need that place (`safe`).
module tri_cache #(
    parameter int COMPS = 32,
    parameter int PB = 4,                       // 2^PB vertices kept, indices of half as many compared
    parameter int FW = $clog2(COMPS + 1)
) (
    input  logic        clk, rst,
    input  logic        d_valid,
    output logic        d_ready,
    input  logic [31:0] d_vbase, d_count, d_ibase,
    input  logic [FW-1:0] d_fmt,
    // the draw's context, as setup_unit has it
    input  logic [15:0] ctx_sx0, ctx_sy0, ctx_sx1, ctx_sy1,
    input  logic [2:0]  ctx_cull,
    input  logic [11:0] ctx_fbw, ctx_fbh,
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    output logic        vw_valid,
    input  logic        vw_ready,
    output logic [31:0] vw_data,
    output logic        idle
);
    localparam int W = 1 << (PB - 1), NT = 8;   // indices compared; triangles in the ring
    localparam int CB = PB + 2;                 // counts of vertices, modulo 4 times the places

    // ------------------------------------------------------------------ the draw
    logic        busy; logic [31:0] vbase, nvert, vi, iaddr; logic indexed; logic [FW-1:0] fmt;
    logic [25:0] ln_req, ln_last; logic ln_more; logic [1:0] ln_out, iv;    // index lines: next to read, last; begun; here
    wire         skip = vbase[2];               // the stride is a multiple of 8, so every vertex begins at the same half
    wire  [5:0]  nw = 6'd4 + 6'(fmt);
    wire  [4:0]  vbeats = 5'((7'(nw) + 7'(skip) + 7'd1) >> 1);
    wire         odd_end = nw[0] ^ skip;        // the last beat has one word
    wire  [4:0]  st8 = 5'd2 + 5'((7'(fmt) + 7'd1) >> 1);
    assign d_ready = !busy;
    assign idle = !busy && !d_valid;

    // ------------------------------------------------------------------ reads in flight, in order: index lines, vertices
    logic t_wr, t_din, t_pop, t_dout, t_v; logic [4:0] t_n; logic [4:0] rx;
    sync_fifo #(.W(1), .DEPTH(16), .RAMSTYLE("MLAB, no_rw_check")) u_tags (.clk, .rst, .wr(t_wr), .din(t_din), .pop(t_pop), .dout(t_dout),
        .dvalid(t_v), .count(t_n));
    assign t_pop = m_dout_ready && rx == (t_dout ? 5'd7 : vbeats - 5'd1);

    // ------------------------------------------------------------------ an index: read, select, compare, multiply, take
    (* ramstyle = "MLAB, no_rw_check" *) logic [63:0] ibuf [16];
    logic [63:0] ib_q; logic ln_got;            // ln_got: the half of ibuf that the next line fills
    logic [31:0] idx;
    logic [15:0] tag [W]; logic [W-1:0] tag_v; logic [CB-1:0] tag_n [W]; logic [W-1:0] eq; logic hit; logic [PB-1:0] hit_s;
    logic [31:0] m01, m23, m4, voff, vaddr;
    typedef enum logic [2:0] { F_READ, F_SEL, F_CMP, F_HIT, F_ADDR, F_TAKE } f_t;
    f_t f;
    logic [1:0]  corner; logic [PB-1:0] cs [2];
    logic [CB-1:0] va, vr;                      // vertices asked for, vertices here
    // ---- the ring ----
    logic [3:0]  tw, tc, tr;
    (* ramstyle = "logic" *) logic [PB-1:0] ts [NT][3]; logic [CB-1:0] tb [NT]; logic [NT-1:0] keep;
    logic [CB-1:0] old; logic none;             // the oldest triangle's count of vertices; none there
    wire  [CB-1:0] ahead = va - old;
    logic safe, ring_room, out_idle;
    logic [1:0] wait_n;                         // until safe and ring_room have seen the last step
    wire  settled = wait_n == 2'd0;
    always_ff @(posedge clk) begin
        old <= tb[tr[2:0]]; none <= tr == tw;
        safe <= none || ahead <= CB'(W - 3); ring_room <= 4'(tw - tr) < 4'(NT);
    end
    wire  [PB-1:0] slot = hit ? hit_s : va[PB-1:0];
    wire  take = busy && f == F_TAKE && (hit || (!m_rd && safe && t_n < 5'd13)) && (corner != 2'd2 || ring_room) && settled;
    wire  [31:0] inext = iaddr + 32'd2;

    always_ff @(posedge clk) begin
        t_wr <= 1'b0;
        if (wait_n != 2'd0) wait_n <= wait_n - 2'd1;
        ln_more <= ln_req <= ln_last && ln_out < 2'd2;
        if (m_rd && !m_busy) m_rd <= 1'b0;
        ib_q <= ibuf[iaddr[6:3]];
        for (int k = 0; k < W; k++) eq[k] <= tag_v[k] && tag[k] == idx[15:0];
        m01 <= (st8[0] ? idx : 32'd0) + (st8[1] ? {idx[30:0], 1'b0} : 32'd0);
        m23 <= (st8[2] ? {idx[29:0], 2'b0} : 32'd0) + (st8[3] ? {idx[28:0], 3'b0} : 32'd0);
        m4  <= st8[4] ? {idx[27:0], 4'b0} : 32'd0;
        voff <= m01 + m23 + m4;
        vaddr <= vbase + {voff[28:0], 3'd0};
        if (!busy) begin
            if (d_valid) begin
                busy <= 1'b1; vbase <= d_vbase; fmt <= d_fmt; nvert <= d_count; vi <= 32'd0; indexed <= 1'b1;
                iaddr <= d_ibase; ln_req <= d_ibase[31:6]; ln_last <= 26'((d_ibase + {d_count[30:0], 1'b0} - 32'd2) >> 6);
                ln_out <= 2'd0; iv <= 2'b00; tag_v <= '0; corner <= 2'd0; f <= F_READ; ln_more <= 1'b0; wait_n <= 2'd3;
            end
        end else begin
            case (f)
                F_READ: if (vi == nvert) begin
                    if (tw == tr && out_idle && t_n == 5'd0 && !t_v && !t_wr && !m_rd && settled) busy <= 1'b0;
                end else if (iv[iaddr[6]]) f <= F_SEL;
                F_SEL: begin idx <= {16'd0, ib_q[16 * iaddr[2:1] +: 16]}; f <= F_CMP; end
                F_CMP: f <= F_HIT;
                F_HIT: begin
                    hit <= eq != '0; hit_s <= '0;
                    for (int k = 0; k < W; k++) if (eq[k]) hit_s <= tag_n[k][PB-1:0];
                    f <= F_ADDR;
                end
                F_ADDR: f <= F_TAKE;
                default: if (take) begin
                    if (!hit) begin
                        m_rd <= 1'b1; m_addr <= vaddr[31:3]; m_bcnt <= {3'd0, vbeats}; t_wr <= 1'b1; t_din <= 1'b0;
                        tag[va[PB-2:0]] <= idx[15:0]; tag_n[va[PB-2:0]] <= va; tag_v[va[PB-2:0]] <= 1'b1;   // indices have 16 bits; without them no vertex comes twice
                        va <= va + CB'(1);
                    end
                    if (corner == 2'd2) begin
                        ts[tw[2:0]][0] <= cs[0]; ts[tw[2:0]][1] <= cs[1]; ts[tw[2:0]][2] <= slot;
                        tb[tw[2:0]] <= hit ? va : va + CB'(1); tw <= tw + 4'd1; corner <= 2'd0;
                    end else begin cs[corner[0]] <= slot; corner <= corner + 2'd1; end
                    vi <= vi + 32'd1; iaddr <= inext; f <= F_READ; wait_n <= 2'd3;
                    if (iaddr[5:1] == 5'd31) begin iv[iaddr[6]] <= 1'b0; ln_out <= ln_out - 2'd1; end
                end
            endcase
            // a line of indices ahead of the vertices
            if (ln_more && !m_rd && !take && t_n < 5'd13) begin
                m_rd <= 1'b1; m_addr <= {ln_req, 3'd0}; m_bcnt <= 8'd8; t_wr <= 1'b1; t_din <= 1'b1;
                ln_req <= ln_req + 26'd1; ln_out <= ln_out + 2'd1; ln_more <= 1'b0;
            end
        end
        if (m_dout_ready) begin
            rx <= t_pop ? 5'd0 : rx + 5'd1;
            if (t_dout) begin
                ibuf[{ln_got, rx[2:0]}] <= m_dout;
                if (t_pop) begin iv[ln_got] <= 1'b1; ln_got <= !ln_got; end
            end else if (t_pop) vr <= vr + CB'(1);
        end
        if (!busy && d_valid) ln_got <= d_ibase[6];
        if (rst) begin
            busy <= 1'b0; m_rd <= 1'b0; va <= '0; vr <= '0; tw <= 4'd0; rx <= 5'd0; f <= F_READ; wait_n <= 2'd3; iv <= 2'b00; ln_out <= 2'd0;
        end
    end

    // ------------------------------------------------------------------ the vertices
    (* ramstyle = "M10K, no_rw_check" *) logic [63:0] mem [32 << PB];
    (* ramstyle = "MLAB, no_rw_check" *) logic signed [23:0] px [1 << PB], py [1 << PB];
    logic [PB+4:0] ra; logic [63:0] q1, q2;
    wire  vx = m_dout_ready && !t_dout;
    always_ff @(posedge clk) begin
        if (vx) mem[{vr[PB-1:0], rx}] <= m_dout;
        q1 <= mem[ra]; q2 <= q1;
        if (vx && rx == 5'd0) px[vr[PB-1:0]] <= skip ? m_dout[55:32] : m_dout[23:0];
        if (vx && rx == {4'd0, skip}) py[vr[PB-1:0]] <= skip ? m_dout[23:0] : m_dout[55:32];
    end

    // ------------------------------------------------------------------ the test, as setup_int's C_A0 to C_A5
    logic [1:0]  ph; logic [7:0] a; logic [2:0] an [8]; logic signed [23:0] pxq, pyq, x0, y0, x1, y1;
    logic [PB-1:0] ps; logic [CB-1:0] lack;
    assign lack = vr - tb[tc[2:0]];             // not negative: all its corners are here
    always_comb ps = ts[tc[2:0]][ph];
    logic signed [24:0] d1x, d1y, d2x, d2y; logic signed [23:0] xmin01, xmax01, ymin01, ymax01, xmin, xmax, ymin, ymax;
    logic signed [26:0] ma, mb; logic signed [53:0] prod, p0; logic signed [17:0] lox, hix, loy, hiy;
    logic [11:0] bx0, by0, bx1, by1;
    logic [3:0] tk;                             // tested
    logic signed [23:0] x2, y2; logic signed [51:0] area; logic fresh;
    always_ff @(posedge clk) begin
        pxq <= px[ps]; pyq <= py[ps];
        // ph 0, 1, 2: a corner each; 3: on to the next triangle
        a <= {a[6:0], 1'b0};
        for (int k = 1; k < 8; k++) an[k] <= an[k-1];
        if (ph == 2'd0) begin
            if (tc != tw && !lack[CB-1] && !fresh) ph <= 2'd1;
        end else begin
            ph <= ph + 2'd1;
            if (ph == 2'd2) begin a[0] <= 1'b1; an[0] <= tc[2:0]; end
            if (ph == 2'd3) tc <= tc + 4'd1;
        end
        if (ph == 2'd1) begin x0 <= pxq; y0 <= pyq; end
        if (ph == 2'd2) begin x1 <= pxq; y1 <= pyq; end
        if (a[0]) begin                         // pxq: corner 2
            d1x <= 25'(x1) - 25'(x0); d1y <= 25'(y1) - 25'(y0); d2x <= 25'(pxq) - 25'(x0); d2y <= 25'(pyq) - 25'(y0);
            xmin01 <= x1 < x0 ? x1 : x0; xmax01 <= x1 > x0 ? x1 : x0; ymin01 <= y1 < y0 ? y1 : y0; ymax01 <= y1 > y0 ? y1 : y0;
            x2 <= pxq; y2 <= pyq;
        end
        if (a[1]) begin
            ma <= 27'(d1x); mb <= 27'(d2y);
            xmin <= x2 < xmin01 ? x2 : xmin01; xmax <= x2 > xmax01 ? x2 : xmax01;
            ymin <= y2 < ymin01 ? y2 : ymin01; ymax <= y2 > ymax01 ? y2 : ymax01;
        end
        if (a[2]) begin
            ma <= 27'(d2x); mb <= 27'(d1y);
            lox <= 18'(xmin >>> 8); hix <= 18'((25'(xmax) + 25'sd256) >>> 8);
            loy <= 18'(ymin >>> 8); hiy <= 18'((25'(ymax) + 25'sd256) >>> 8);
        end
        prod <= ma * mb;
        if (a[3]) begin
            p0 <= prod;
            lox <= lox > $signed({2'b0, ctx_sx0}) ? lox : $signed({2'b0, ctx_sx0}); loy <= loy > $signed({2'b0, ctx_sy0}) ? loy : $signed({2'b0, ctx_sy0});
            hix <= hix < $signed({2'b0, ctx_sx1}) ? hix : $signed({2'b0, ctx_sx1}); hiy <= hiy < $signed({2'b0, ctx_sy1}) ? hiy : $signed({2'b0, ctx_sy1});
        end
        if (a[4]) begin
            bx0 <= lox < 0 ? 12'd0 : lox > 18'sd4095 ? 12'd4095 : 12'(lox); by0 <= loy < 0 ? 12'd0 : loy > 18'sd4095 ? 12'd4095 : 12'(loy);
            bx1 <= hix < 0 ? 12'd0 : hix > $signed({6'b0, ctx_fbw}) ? ctx_fbw : 12'(hix);
            by1 <= hiy < 0 ? 12'd0 : hiy > $signed({6'b0, ctx_fbh}) ? ctx_fbh : 12'(hiy);
            area <= 52'(p0) - 52'(prod);
        end
        if (a[5]) begin
            keep[an[5]] <= area != 52'sd0 && !(ctx_cull[1:0] == 2'd3 || (ctx_cull[1:0] == 2'd1 && !(area[51] ^ ctx_cull[2]))
                || (ctx_cull[1:0] == 2'd2 && (area[51] ^ ctx_cull[2]))) && bx1 > bx0 && by1 > by0;
            tk <= tk + 4'd1;
        end
        fresh <= take && corner == 2'd2;        // tb and ts of a triangle that has just come
        if (rst) begin ph <= 2'd0; a <= 8'd0; tc <= 4'd0; tk <= 4'd0; end
    end

    // ------------------------------------------------------------------ the words of those that stay
    logic [1:0]  sv; logic [4:0] sb; logic [2:1] s_v; logic [1:0] sm1, sm2; logic [4:0] bn; logic bf_v, bf_pop; logic [65:0] bf; logic half;
    logic [1:0]  sm0; logic s_v0;
    wire  sroom = bn <= 5'd10;
    wire  last_b = sb == vbeats - 5'd1;
    always_ff @(posedge clk) begin
        s_v0 <= 1'b0;
        if (tr != tk) begin
            if (!keep[tr[2:0]]) tr <= tr + 4'd1;
            else if (sroom) begin
                s_v0 <= 1'b1; ra <= {ts[tr[2:0]][sv], sb};
                sm0 <= {!(last_b && odd_end), !(sb == 5'd0 && skip)};
                sb <= last_b ? 5'd0 : sb + 5'd1;
                if (last_b) begin sv <= sv == 2'd2 ? 2'd0 : sv + 2'd1; if (sv == 2'd2) tr <= tr + 4'd1; end
            end
        end
        s_v <= {s_v[1], s_v0}; sm1 <= sm0; sm2 <= sm1;
        if (rst) begin tr <= 4'd0; sv <= 2'd0; sb <= 5'd0; s_v0 <= 1'b0; s_v <= 2'b00; end
    end
    sync_fifo #(.W(66), .DEPTH(16), .RAMSTYLE("MLAB, no_rw_check")) u_beats (.clk, .rst, .wr(s_v[2]), .din({sm2, q2}), .pop(bf_pop), .dout(bf),
        .dvalid(bf_v), .count(bn));
    assign out_idle = !s_v0 && s_v == 2'b00 && !bf_v && bn == 5'd0;
    always_comb begin
        vw_valid = 1'b0; vw_data = 32'd0; bf_pop = 1'b0;
        if (bf_v) begin
            if (!half && bf[64]) begin vw_valid = 1'b1; vw_data = bf[31:0]; bf_pop = vw_ready && !bf[65]; end
            else begin vw_valid = bf[65]; vw_data = bf[63:32]; bf_pop = vw_ready || !bf[65]; end
        end
    end
    always_ff @(posedge clk) begin
        if (rst) half <= 1'b0;
        else if (bf_v) begin
            if (bf_pop) half <= 1'b0;
            else if (!half && bf[64] && vw_ready) half <= 1'b1;
        end
    end
endmodule
