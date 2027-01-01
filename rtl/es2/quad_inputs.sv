// From the records and the walker's quads to the shader core's input registers (SPEC_ES2 §3.1, §4).
//
// A record takes one of four contexts, in turn, when its planes arrive. The walker's quads wait in a queue, so that it
// can pass the quads without a pixel while the planes of others are worked out. A quad then gets one register at a time,
// two clocks each, a row of two pixels a clock: first the varyings, then gl_FragCoord and gl_FrontFacing as the state
// asks for them. A quad without any still takes one register.
//
//   queue -> issue -> planes (plane_eval: four components, 1/w, depth) -> varying_div for each pixel -> queue -> core
//
// Nothing between the issue and the second queue can wait; a quad is issued when that queue and the pixels' way behind the core
// (`room`) have the space. Depth and place of each row leave through another queue, in step with the core's output.
module quad_inputs #(parameter int NB = 2, BW = $clog2(NB)) (    // tile buffers, bits of their number
    input  logic        clk, rst,
    // ---- a record's planes: `start`, then its items (plane_prep.sv) with the varying and component they belong to ----
    output logic        ctx_free,               // `start` may come
    input  logic        start,
    input  logic [11:0] bx0, by0, qx0, qy0,
    input  logic        item_v,
    input  logic [5:0]  item_i,
    input  logic [2:0]  item_tl,                // the edges that own the points on them
    input  logic [2:0]  item_var,
    input  logic [1:0]  item_comp,
    input  logic signed [47:0] item_c0, item_c1, item_c2,
    input  logic signed [7:0]  item_e,
    output logic signed [47:0] e_org [3],       // for the walker
    output logic signed [64:0] z_p0,
    // ---- with the record's load into the walker ----
    input  logic        load,
    input  logic [BW+1:0] l_slot,                 // {buffer, state slot}
    input  logic [3:0]  l_nvar,
    input  logic        l_front,
    // ---- the walker's quads ----
    output logic        q_stall,
    input  logic        q_v, q_done,
    input  logic [11:0] q_x, q_y,
    input  logic [3:0]  q_cov,
    // ---- a state slot's part of the inputs ----
    input  logic        st_wr,
    input  logic [1:0]  st_slot,
    input  logic [15:0] st_sizes,               // VARYING_SIZE
    input  logic [15:0] st_early,               // its upper half: two of {keep, on, unit, varying}
    input  logic        st_coord, st_face,
    input  logic [31:0] st_window,
    // ---- pixels begun: for the renderer's counts ----
    input  logic        room,
    output logic [1:0]  is_px,
    output logic [BW+1:0] is_slot,
    output logic [4*NB-1:0] slot_use,               // {buffer, slot} of the records still here
    output logic        idle,
    // ---- the shader core's inputs ----
    output logic        in_v,
    input  logic        in_rdy,
    output logic        in_row, in_last,
    output logic [3:0]  in_reg, in_cov,
    output logic [1:0]  in_slot,
    output logic [1:0][95:0] in_d,
    output logic        in_tex,                 // the row's texels go to a register (early_tex.sv):
    output logic [3:0]  in_treg,                // the same one, or one behind the inputs
    // ---- vertex programs (vert_unit.sv): while `vtx` the queue takes registers from here; in_cov names the pixel ----
    input  logic        vtx, v_wr, v_row, v_last,
    input  logic [3:0]  v_r,
    input  logic [1:0]  v_px, v_slot,
    input  logic [95:0] v_d,
    // ---- such a row on its way into the queue: its coordinates ----
    output logic        rq_v, rq_row,
    output logic [1:0]  rq_slot,
    output logic [2:0]  rq_samp,
    output logic [1:0][71:0] rq_c,
    // ---- a row's pixels, one entry for every row the core gives out ----
    input  logic        m_pop,
    output logic        m_v,
    output logic [BW+1:0] m_slot,
    output logic [8:0]  m_at,                   // {row of the tile, pixel pair}
    output logic [1:0]  m_cov,
    output logic        m_front,
    output logic [1:0][23:0] m_z
);
    localparam int QD = 32, BD = 256;           // quads waiting, rows of registers waiting: as many as wait for texels
    localparam int MD = 256;                    // rows of pixels behind the core
    localparam int PL = 7;                      // from the planes' slopes to the pixels' values
    localparam int DL = 19;                     // varying_div

    // ------------------------------------------------------------------ contexts
    logic [1:0]  cw, cl, cq;                    // the context being filled, the next to load, that of the walker's quads
    logic [2:0]  used;                          // contexts taken
    logic [3:0]  live;                          // loaded and not finished
    logic [BW+1:0] x_slot [4]; logic [3:0] x_nvar [4]; logic x_front [4];
    logic [3:0]  x_i0 [4], x_j0 [4]; logic signed [7:0] x_ew [4];
    logic        fin; logic [1:0] fin_c;        // the context's last quad has been issued
    assign ctx_free = used < 3'd4;
    always_ff @(posedge clk) begin
        if (start) begin cw <= cw + 2'd1; x_i0[cw + 2'd1] <= qx0[4:1]; x_j0[cw + 2'd1] <= qy0[4:1]; end
        if (load) begin
            cl <= cl + 2'd1; live[cl] <= 1'b1; x_slot[cl] <= l_slot; x_nvar[cl] <= l_nvar; x_front[cl] <= l_front;
        end
        if (fin) live[fin_c] <= 1'b0;
        used <= used + {2'd0, start} - {2'd0, fin};
        if (rst) begin cw <= 2'd3; cl <= 2'd0; used <= 3'd0; live <= 4'd0; end
    end

    // ------------------------------------------------------------------ planes into memory
    logic pv; logic [5:0] pi; logic signed [64:0] pp; logic signed [47:0] pc1, pc2;
    plane_prep u_prep (.clk, .rst, .start, .bx0, .by0, .qx0, .qy0, .item_v, .item_i, .tl(item_tl), .c0(item_c0), .c1(item_c1), .c2(item_c2),
        .v(pv), .i(pi), .p(pp), .p_c1(pc1), .p_c2(pc2), .e_org, .z_p0);
    // what goes with an item beside plane_prep's five clocks
    typedef struct packed { logic [2:0] n; logic [1:0] c; logic signed [7:0] e; } tag_t;
    tag_t t [1:5]; logic signed [7:0] ew;
    always_ff @(posedge clk) begin
        t[1] <= {item_var, item_comp, item_e};
        for (int n = 2; n <= 5; n++) t[n] <= t[n-1];
        if (pv && pi == 6'd4) begin ew <= t[5].e; x_ew[cw] <= t[5].e; end
    end
    wire w_comp = pv && pi >= 6'd5;
    logic wc_v [4]; logic [4:0] wc_a; logic [160:0] wc_d; logic [9:0] wc_e;
    logic ww_v, wz_v; logic [1:0] wx_a;
    always_ff @(posedge clk) begin
        for (int n = 0; n < 4; n++) wc_v[n] <= w_comp && t[5].c == n[1:0];
        wc_a <= {cw, t[5].n}; wc_d <= {pp, pc1, pc2}; wc_e <= 10'(t[5].e) - 10'(ew);
        wz_v <= pv && pi == 6'd3; ww_v <= pv && pi == 6'd4; wx_a <= cw;
    end

    // ------------------------------------------------------------------ quads waiting
    typedef struct packed { logic [1:0] ctx; logic [10:0] x, y; logic [3:0] cov; logic done; } quad_t;
    quad_t qi, q; logic q_wr, q_pop, qv; logic [$clog2(QD):0] q_n;
    assign qi = {cq, q_x[11:1], q_y[11:1], q_cov, q_done};
    assign q_wr = q_v && !q_stall && (q_cov != 4'd0 || q_done);
    sync_fifo #(.W($bits(quad_t)), .DEPTH(QD), .RAMSTYLE("MLAB, no_rw_check")) u_q (.clk, .rst, .wr(q_wr), .din(qi), .pop(q_pop), .dout(q), .dvalid(qv), .count(q_n));
    always_ff @(posedge clk) begin
        q_stall <= rst || q_n >= ($clog2(QD) + 1)'(QD - 3);
        if (q_v && !q_stall && q_done) cq <= cq + 2'd1;
        if (rst) cq <= 2'd0;
    end

    // ------------------------------------------------------------------ issue: a register for two clocks
    logic [15:0] s_sizes [4], s_early [4]; logic s_coord [4], s_face [4]; logic [31:0] s_window [4];
    always_ff @(posedge clk) if (st_wr) begin
        s_sizes[st_slot] <= st_sizes; s_early[st_slot] <= st_early; s_coord[st_slot] <= st_coord; s_face[st_slot] <= st_face; s_window[st_slot] <= st_window;
    end
    // the quad at work, with what its state says
    typedef struct packed {
        quad_t q; logic [BW+1:0] slot; logic [3:0] nvar, last; logic [3:0] i, j; logic front, coord, face; logic [15:0] sizes, early; logic [31:0] win;
    } work_t;
    work_t wk, wn; logic wv; logic [3:0] wr;    // wr: the register
    logic ph, go;
    wire  empty = q.cov == 4'd0;                // only says that its record is finished
    wire  w_end = wv && ph && go_r && wr == wk.last;
    logic go_r;                                 // this register is issued: decided with ph 0
    always_comb begin
        logic [1:0] sl; logic [4:0] n;
        sl = x_slot[q.ctx][1:0];
        n = 5'(x_nvar[q.ctx]) + 5'(s_coord[sl]) + 5'(s_face[sl]);
        wn = {q, x_slot[q.ctx], x_nvar[q.ctx], n == 5'd0 ? 4'd0 : 4'(n - 5'd1), q.x[3:0] - x_i0[q.ctx], q.y[3:0] - x_j0[q.ctx],
              x_front[q.ctx], s_coord[sl], s_face[sl], s_sizes[sl], s_early[sl], s_window[sl]};
    end
    assign q_pop = qv && (empty ? !wv : ph && (!wv || w_end));
    logic [8:0] owed;                           // rows issued and not yet taken from the queue
    logic [8:0] rows;                           // rows of pixels issued and not yet behind the core
    wire  beat = wv && (ph ? go_r : go);
    always_ff @(posedge clk) begin
        ph <= !ph && !rst;
        go <= room && owed < 9'(BD - 4) && rows < 9'(MD - 6);
        if (!ph) go_r <= go;
        if (w_end) begin wv <= 1'b0; wr <= 4'd0; end
        else if (beat && ph) wr <= wr + 4'd1;
        if (q_pop && !empty) begin wk <= wn; wv <= 1'b1; end
        fin <= (q_pop && empty) || (w_end && wk.q.done); fin_c <= empty && q_pop ? q.ctx : wk.q.ctx;
        owed <= owed + {8'd0, beat} - {8'd0, in_v && in_rdy && !vtx};
        rows <= rows + {8'd0, beat && wr == 4'd0} - {8'd0, m_pop};
        if (rst) begin wv <= 1'b0; wr <= 4'd0; owed <= 9'd0; rows <= 9'd0; fin <= 1'b0; end
    end
    assign is_px = beat && wr == 4'd0 ? (ph ? wk.q.cov[3:2] : wk.q.cov[1:0]) : 2'b00;
    assign is_slot = wk.slot;

    // ------------------------------------------------------------------ the planes' memories, read in two clocks
    logic [4:0] ra0; logic ph1, ph2, ph3; logic [3:0] i1, i2, j1, j2, d3;
    logic signed [47:0] c3 [6]; logic signed [64:0] p5 [6];
    always_ff @(posedge clk) begin
        ph1 <= ph; ph2 <= ph1; ph3 <= ph2; i1 <= wk.i; j1 <= wk.j; i2 <= i1; j2 <= j1; d3 <= ph2 ? j2 : i2;
    end
    assign ra0 = {wk.q.ctx, wr[2:0]};
    // the value at the quad's first pixel is added three clocks after the slopes are multiplied, so its part of the memory is
    // read three clocks later. A context is written again at the earliest nine clocks after its last quad was issued
    logic [4:0] rp1, rp2, rp3; always_ff @(posedge clk) begin rp1 <= ra0; rp2 <= rp1; rp3 <= rp2; end
    logic signed [64:0] val [6][2];
    genvar g, l;
    generate for (g = 0; g < 6; g = g + 1) begin : pl          // 0 to 3 the components, 4 1/w, 5 depth
        logic [95:0] a1, a2; logic [64:0] q1;
        if (g < 4) begin : m
            (* ramstyle = "M10K, no_rw_check" *) logic [95:0] mem [32];
            (* ramstyle = "M10K, no_rw_check" *) logic [64:0] mep [32];
            always_ff @(posedge clk) begin if (wc_v[g]) begin mem[wc_a] <= wc_d[95:0]; mep[wc_a] <= wc_d[160:96]; end a1 <= mem[ra0]; q1 <= mep[rp3]; end
        end else begin : m
            (* ramstyle = "MLAB, no_rw_check" *) logic [95:0] mem [4];
            (* ramstyle = "MLAB, no_rw_check" *) logic [64:0] mep [4];
            always_ff @(posedge clk) begin if (g == 4 ? ww_v : wz_v) begin mem[wx_a] <= wc_d[95:0]; mep[wx_a] <= wc_d[160:96]; end a1 <= mem[ra0[4:3]]; q1 <= mep[rp3[4:3]]; end
        end
        always_ff @(posedge clk) begin
            a2 <= a1; c3[g] <= ph2 ? a2[47:0] : a2[95:48];
            p5[g] <= q1;
        end
        plane_eval u (.clk, .ph(ph3), .d(d3), .c(c3[g]), .p00(p5[g]), .p(val[g]));
    end endgenerate

    // ------------------------------------------------------------------ what goes with a row of a register
    typedef struct packed {
        logic v, row, first, last, coord, front; logic [3:0] r, cov; logic [BW+1:0] slot; logic [3:0][1:0] fix; logic [10:0] x, y;
        logic [31:0] win; logic [1:0] ctx; logic tex; logic [2:0] samp; logic [3:0] tr;
    } row_t;
    localparam int RL = 3 + PL;                 // issue to `val`, and the clock that makes the dividers' inputs
    localparam logic [1:0] F_DIV = 2'd0, F_0 = 2'd1, F_1 = 2'd2, F_M1 = 2'd3;
    row_t r0, rr [1:RL];
    always_comb begin
        logic is_var, is_face; logic [1:0] sz;
        is_var = wr < wk.nvar; is_face = !is_var && wk.face && !(wk.coord && wr == wk.nvar);
        sz = wk.sizes[{wr[2:0], 1'b0} +: 2];
        r0 = '0; r0.v = beat; r0.row = ph; r0.first = wr == 4'd0; r0.last = ph && wr == wk.last;
        r0.coord = !is_var && wk.coord && wr == wk.nvar; r0.front = wk.front;
        r0.r = wr; r0.cov = wk.q.cov; r0.slot = wk.slot; r0.x = wk.q.x; r0.y = wk.q.y; r0.win = wk.win; r0.ctx = wk.q.ctx;
        for (int c = 0; c < 4; c++)
            r0.fix[c] = is_var && c[1:0] <= sz || r0.coord ? F_DIV : c == 3 ? F_1 : F_0;
        if (is_face) r0.fix[0] = wk.front ? F_1 : F_M1;
        r0.tr = wr;
        for (int k = 0; k < 2; k++) if (is_var && wk.early[8*k + 6] && wk.early[8*k +: 3] == wr[2:0]) begin
            r0.tex = 1'b1; r0.samp = wk.early[8*k + 3 +: 3];
            if (wk.early[8*k + 7]) r0.tr = wk.last + 4'd1 + 4'(k);
        end
    end
    always_ff @(posedge clk) begin
        rr[1] <= r0; for (int n = 2; n <= RL; n++) rr[n] <= rr[n-1];
        if (rst) for (int n = 1; n <= RL; n++) rr[n].v <= 1'b0;
    end
    logic [39:0] e1, e2, e [3:RL-1];            // the components' exponents less that of 1/w
    (* ramstyle = "MLAB, no_rw_check" *) logic [9:0] em0 [32], em1 [32], em2 [32], em3 [32];
    always_ff @(posedge clk) begin
        if (wc_v[0]) em0[wc_a] <= wc_e;
        if (wc_v[1]) em1[wc_a] <= wc_e;
        if (wc_v[2]) em2[wc_a] <= wc_e;
        if (wc_v[3]) em3[wc_a] <= wc_e;
        e1 <= {em3[ra0], em2[ra0], em1[ra0], em0[ra0]}; e2 <= e1; e[3] <= e2;
        for (int n = 4; n < RL; n++) e[n] <= e[n-1];
    end

    // ------------------------------------------------------------------ the dividers
    function automatic logic [27:0] mant28(input logic signed [64:0] p);      // SATS_28(P >> 5): sign, magnitude
        logic signed [59:0] v;
        v = 60'(p >>> 5);
        if (!v[59]) return {1'b0, (|v[58:27]) ? 27'h7FF_FFFF : v[26:0]};
        if (!(&v[58:27]) || v[26:0] == 27'd0) return {1'b1, 27'h7FF_FFFF};
        return {1'b1, 27'(-v[26:0])};
    endfunction
    function automatic logic [23:0] zsat(input logic signed [64:0] v);        // SATU_24(v >> 8), v already + 128
        if (v[64]) return 24'd0;
        if (|v[63:32]) return 24'hFF_FFFF;
        return v[31:8];
    endfunction
    // the planes' values as mantissas, then gl_FragCoord in their place
    logic [27:0] mn [2][5], dv [2][4], dw [2]; logic [23:0] zz [2];
    row_t rm, rd; logic [39:0] em, ed; logic signed [7:0] ewm;
    assign rm = rr[RL];
    logic [17:0] fx [2], fy;                        // the pixel's place in the whole picture, in halves
    always_ff @(posedge clk) begin
        em <= e[RL-1]; ewm <= x_ew[rr[RL-1].ctx];
        for (int n = 0; n < 2; n++) fx[n] <= 18'({rr[RL-1].x, n[0], 1'b1}) + {1'b0, rr[RL-1].win[15:0], 1'b0};
        fy <= 18'({rr[RL-1].y, rr[RL-1].row, 1'b1}) + {1'b0, rr[RL-1].win[31:16], 1'b0};
    end
    always_ff @(posedge clk) begin
        rd <= rm; ed <= rm.coord ? {10'(ewm) - 10'd26, -10'd24, -10'd1, -10'd1} : em;
        for (int n = 0; n < 2; n++) begin
            for (int c = 0; c < 4; c++) dv[n][c] <= mn[n][c];
            dw[n] <= mn[n][4];
            if (rm.coord) begin
                dv[n][0] <= 28'(fx[n]); dv[n][1] <= 28'(fy);
                dv[n][2] <= {4'd0, zz[n]}; dv[n][3] <= mn[n][4][27] ? 28'd0 : mn[n][4];
            end
        end
        if (rst) rd.v <= 1'b0;
    end
    // `val` is out at RL - 1: registered here for both
    always_ff @(posedge clk) for (int n = 0; n < 2; n++) begin
        for (int c = 0; c < 5; c++) mn[n][c] <= mant28(val[c][n]);
        zz[n] <= zsat(val[5][n]);
    end

    typedef struct packed { logic row, last; logic [3:0] r, cov; logic [1:0] slot; logic [3:0][1:0] fix; logic tex; logic [2:0] samp; logic [3:0] tr; } side_t;
    side_t si, so; assign si = {rd.row, rd.last, rd.r, rd.cov, rd.slot[1:0], rd.fix, rd.tex, rd.samp, rd.tr};
    delay_ram #(.W($bits(side_t)), .D(DL)) u_side (.clk, .din(si), .dout(so));
    logic [1:0] ov; logic [1:0][3:0][23:0] vd, vf;
    generate for (l = 0; l < 2; l = l + 1) begin : dv_
        logic signed [9:0] de [4];
        always_comb for (int c = 0; c < 4; c++) de[c] = $signed(ed[10*c +: 10]);
        varying_div u (.clk, .valid_in(rd.v), .whole(rd.coord), .p_w(dw[l]), .p_a(dv[l]), .d_e(de), .valid_out(ov[l]), .v(vd[l]));
        always_comb for (int c = 0; c < 4; c++)
            vf[l][c] = so.fix[c] == F_DIV ? vd[l][c] : so.fix[c] == F_0 ? 24'd0 : {so.fix[c] == F_M1, 23'h3F0000};
    end endgenerate
    logic b_wr; logic [208:0] b_di; logic [2:0] b_samp;
    always_ff @(posedge clk) begin
        b_wr <= (vtx ? v_wr : ov[0]) && !rst;
        b_samp <= so.samp;
        b_di <= {so.tr, so.tex, so.row, so.last, so.r, so.cov, so.slot, vf};
        if (vtx) b_di <= {5'd0, v_row, v_last, v_r, 2'b00, v_px, v_slot, v_d, v_d};
    end
    assign rq_v = b_wr && b_di[204]; assign rq_row = b_di[203]; assign rq_slot = b_di[193:192]; assign rq_samp = b_samp;
    assign rq_c = {b_di[167:96], b_di[71:0]};
    sync_fifo #(.W(209), .DEPTH(BD)) u_b (.clk, .rst, .wr(b_wr), .din(b_di), .pop(in_v && in_rdy),
        .dout({in_treg, in_tex, in_row, in_last, in_reg, in_cov, in_slot, in_d}), .dvalid(in_v), .count());

    // ------------------------------------------------------------------ rows for the pixels behind the core
    logic mw; logic [BW+61:0] md;
    always_ff @(posedge clk) begin
        mw <= rm.v && rm.first && !rst;
        md <= {rm.slot, rm.y[3:0], rm.row, rm.x[3:0], rm.row ? rm.cov[3:2] : rm.cov[1:0], rm.front, zz[1], zz[0]};
    end
    sync_fifo #(.W(BW + 62), .DEPTH(MD)) u_m (.clk, .rst, .wr(mw), .din(md), .pop(m_pop), .dout({m_slot, m_at, m_cov, m_front, m_z}),
        .dvalid(m_v), .count());

    logic [4*NB-1:0] u;
    always_comb begin
        u = '0;
        for (int n = 0; n < 4; n++) if (live[n]) u[x_slot[n]] = 1'b1;
        if (load) u[l_slot] = 1'b1;
    end
    always_ff @(posedge clk) begin
        slot_use <= rst ? '0 : u;
        idle <= live == 4'd0 && !load && !rst;         // not the record on its way in: it waits for this
    end
endmodule
