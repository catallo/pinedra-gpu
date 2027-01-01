// The texture unit behind the shader core (SPEC_ES2 §5). Bit-exact with sample_quad() in model/pinedra/es2/texture.py.
//
// Requests come from the core as a quad's two rows of results; texels go back in the same order, a row of two a clock.
//
//   tex_request   coordinates with 18 fraction bits, each pixel's level bias and face
//   texel_coord   texel coordinates of level 0. The rows wait in a queue for their quad's level of detail
//   texel_lod     one for a quad, from pixels 0 to 2
//   texel_level   the levels of each pixel, with its bias
//   passes        a row takes one, or two if one of its pixels blends two levels
//   texel_addr    the lines and bytes of four texels a pixel
//   tex_cache     the GL core's cache, then its decoders and filters (rtl/texture/)
//
// Where a level begins is computed for each pass, so a change of state has no table of levels to fill: the levels before
// level l have blocks(0) + ... + blocks(l - 1) lines, and for sides 2^p and 2^q blocks long these are powers of two.
//
// Descriptors are kept for four state slots of eight units. A slot may change when no quad of it is inside.
module texel_unit #(
    parameter int FD = 256                  // rows in the cache's queue
) (
    input  logic        clk, rst,
    // three 64-bit words of descriptors a clock: word k of one at {slot, unit}, for k = 0, 1, 2
    input  logic [2:0]  d_we,
    input  logic [4:0]  d_at [3],
    input  logic [63:0] d_w [3],
    input  logic        inval,              // texture memory may have changed (a frame's start)
    // ---- the shader core ----
    input  logic        tq_v,
    output logic        tq_rdy,
    input  logic        tq_row,
    input  logic [1:0]  tq_slot,
    input  logic [2:0]  tq_samp,
    input  logic        tq_bias,
    input  logic [1:0][95:0] tq_c,
    output logic        tr_v,
    output logic [1:0][31:0] tr_rgba,
    // ---- memory (cache fills) ----
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    output logic [31:0] st_misses
);
    // ------------------------------------------------------------------ descriptors
    typedef struct packed { logic [11:0] wm1, hm1; } size_t;
    typedef struct packed { logic mag; logic [2:0] min; logic [1:0] wt, ws; logic [3:0] fmt, top, lh, lw; } mode_t;
    (* ramstyle = "MLAB, no_rw_check" *) logic [49:0] cf_a [32];     // base line, mode
    (* ramstyle = "MLAB, no_rw_check" *) logic [49:0] cf_b [32];     // the same for the other two readers
    (* ramstyle = "MLAB, no_rw_check" *) logic [49:0] cf_c [32];
    (* ramstyle = "MLAB, no_rw_check" *) logic [15:0] cf_l [32];     // level bias
    (* ramstyle = "MLAB, no_rw_check" *) logic [24:0] cf_s [32];     // {sides in here, sides}
    (* ramstyle = "MLAB, no_rw_check" *) logic [24:0] cf_t [32];
    // cube has a reset only so that Quartus keeps it in registers. As a memory it took the output register of sh_core's
    // request FIFO for its address, and that FIFO (199 bits by 32) was then built from registers
    logic [31:0] cube;
    wire  [49:0] dw0 = {d_w[0][31:6], d_w[0][55:32]};
    wire  [24:0] dw2 = {d_w[2][31], d_w[2][11:0], d_w[2][27:16]};
    always_ff @(posedge clk) begin
        if (d_we[0]) begin cf_a[d_at[0]] <= dw0; cf_b[d_at[0]] <= dw0; cf_c[d_at[0]] <= dw0; end
        if (d_we[1]) cf_l[d_at[1]] <= d_w[1][47:32];
        if (d_we[2]) begin cf_s[d_at[2]] <= dw2; cf_t[d_at[2]] <= dw2; cube[d_at[2]] <= d_w[2][30]; end
        if (rst) cube <= 32'd0;
    end
    function automatic size_t sides(input logic [24:0] s, input logic [3:0] lw, input logic [3:0] lh);
        size_t r;
        r.wm1 = s[24] ? s[23:12] : 12'((13'd1 << lw) - 13'd1);
        r.hm1 = s[24] ? s[11:0]  : 12'((13'd1 << lh) - 13'd1);
        return r;
    endfunction
    function automatic logic [1:0] bpp_of(input logic [3:0] fmt);
        case (fmt)
            4'd0:       return 2'd0;
            4'd4, 4'd5: return 2'd2;
            4'd8:       return 2'd3;
            default:    return 2'd1;
        endcase
    endfunction

    // ------------------------------------------------------------------ requests to texel coordinates
    localparam int RQ = 64;
    logic        rq_room, a_v, a_step, a_row; logic [1:0] a_slot; logic [2:0] a_samp;
    logic signed [32:0] a_s [2], a_t [2]; logic [2:0] a_face [2]; logic signed [21:0] a_bias [2];
    tex_request u_req (.clk, .rst, .cube, .tq_v, .tq_rdy, .tq_row, .tq_slot, .tq_samp, .tq_bias, .tq_c, .room(rq_room),
        .out_v(a_v), .out_step(a_step), .out_row(a_row), .out_slot(a_slot), .out_samp(a_samp), .out_s(a_s), .out_t(a_t),
        .out_face(a_face), .out_bias(a_bias));

    // b: with the sides; c: texel coordinates, 3 clocks later
    typedef struct packed { logic step, row; logic [4:0] at; logic [1:0][2:0] face; logic [1:0][21:0] bias; } tag_t;
    logic b_v; logic [3:1] bv; tag_t b, bt [1:3]; size_t bs;
    logic signed [32:0] b_s [2], b_t [2];
    logic signed [42:0] c_u [2], c_v [2];
    wire  [49:0] a_cf = cf_a[{a_slot, a_samp}];
    always_ff @(posedge clk) begin
        b_v <= a_v && !rst;
        b.step <= a_step; b.row <= a_row; b.at <= {a_slot, a_samp};
        for (int i = 0; i < 2; i++) begin b.face[i] <= a_face[i]; b.bias[i] <= a_bias[i]; end
        b_s <= a_s; b_t <= a_t;
        bs <= sides(cf_s[{a_slot, a_samp}], a_cf[3:0], a_cf[7:4]);
        bv <= rst ? 3'd0 : {bv[2:1], b_v};
        bt[1] <= b; bt[2] <= bt[1]; bt[3] <= bt[2];
    end
    genvar n, k;
    generate for (n = 0; n < 2; n = n + 1) begin : g_co
        texel_coord u (.clk, .s(b_s[n]), .t(b_t[n]), .wm1(bs.wm1), .hm1(bs.hm1), .u(c_u[n]), .v(c_v[n]));
    end endgenerate
    wire  c_v_ = bv[3];
    tag_t c; assign c = bt[3];

    // ------------------------------------------------------------------ rows wait; their quad's level of detail
    logic        rq_pop, rq_v; logic [$clog2(RQ):0] rq_n;
    logic [1:0][2:0] r_face; logic [1:0][42:0] r_u, r_v; logic [4:0] r_at;
    wire         row_in = c_v_ && !c.step;
    sync_fifo #(.W(5 + 2 * 89), .DEPTH(RQ), .RAMSTYLE("M10K, no_rw_check")) u_rq (.clk, .rst, .wr(row_in), .din({c.at, c.face, c_u[1], c_u[0], c_v[1], c_v[0]}),
        .pop(rq_pop), .dout({r_at, r_face, r_u, r_v}), .dvalid(rq_v), .count(rq_n));
    // a quad's three rows and what is between the request and the queue
    always_ff @(posedge clk) rq_room <= !rst && rq_n < ($clog2(RQ) + 1)'(RQ - 16);

    logic        stepped;                   // the quad's largest step came before its rows: no other level of detail
    logic signed [42:0] h_u [2], h_v [2];   // pixels 0 and 1
    logic        l_v; logic signed [42:0] lu [3], lv [3]; logic signed [15:0] l_bias;
    logic        lam_v, lf_v, lf_pop; logic signed [15:0] lam, lf;
    always_ff @(posedge clk) begin
        l_v <= 1'b0;
        l_bias <= cf_l[c.at];
        if (c_v_) begin
            if (c.step || !c.row) begin h_u <= c_u; h_v <= c_v; end
            lu[0] <= c.step ? 43'sd0 : h_u[0]; lv[0] <= c.step ? 43'sd0 : h_v[0];
            lu[1] <= c.step ? c_u[0] : h_u[1]; lv[1] <= c.step ? 43'sd0 : h_v[1];
            lu[2] <= c.step ? 43'sd0 : c_u[0]; lv[2] <= c.step ? 43'sd0 : c_v[0];
            l_v <= c.step || (c.row && !stepped);
            if (c.step) stepped <= 1'b1;
            else if (c.row) stepped <= 1'b0;
        end
        if (rst) begin l_v <= 1'b0; stepped <= 1'b0; end
    end
    texel_lod u_lod (.clk, .valid_in(l_v), .u0(lu[0]), .v0(lv[0]), .u1(lu[1]), .v1(lv[1]), .u2(lu[2]), .v2(lv[2]), .bias(l_bias),
        .valid_out(lam_v), .lambda(lam));
    sync_fifo #(.W(16), .DEPTH(RQ), .RAMSTYLE("MLAB, no_rw_check")) u_lf (.clk, .rst, .wr(lam_v), .din(lam), .pop(lf_pop), .dout(lf), .dvalid(lf_v),
        .count());

    // ------------------------------------------------------------------ the levels of a row's pixels
    logic        bq_v, bq_row; logic [1:0][21:0] bq_bias; logic [4:0] bq_at;
    logic        lg;                        // a row's levels are asked for
    sync_fifo #(.W(50), .DEPTH(RQ), .RAMSTYLE("M10K, no_rw_check")) u_bq (.clk, .rst, .wr(row_in), .din({c.row, c.at, c.bias}), .pop(lg), .dout({bq_row, bq_at, bq_bias}),
        .dvalid(bq_v), .count());
    assign lg = bq_v && lf_v;
    assign lf_pop = lg && bq_row;
    wire  [49:0] b_cf = cf_b[bq_at];
    mode_t       e_m; logic [3:0] ev; logic signed [15:0] e_lam; logic [1:0][21:0] e_bias;
    always_ff @(posedge clk) begin
        ev <= rst ? 4'd0 : {ev[2:0], lg};
        e_m <= b_cf[23:0]; e_lam <= lf; e_bias <= bq_bias;
    end
    typedef struct packed { logic [3:0] l0, l1; logic [7:0] f; logic lin; } lev_t;
    lev_t  e_l [2], s_l [2];
    logic  lq_v;
    generate for (n = 0; n < 2; n = n + 1) begin : g_lev
        texel_level u (.clk, .lambda(e_lam), .bias(e_bias[n]), .min_filter(e_m.min), .mag_filter(e_m.mag), .max_level(e_m.top),
            .l0(e_l[n].l0), .l1(e_l[n].l1), .f(e_l[n].f), .linear(e_l[n].lin));
    end endgenerate
    sync_fifo #(.W(34), .DEPTH(RQ), .RAMSTYLE("MLAB, no_rw_check")) u_lq (.clk, .rst, .wr(ev[3]), .din({e_l[1], e_l[0]}), .pop(rq_pop),
        .dout({s_l[1], s_l[0]}), .dvalid(lq_v), .count());

    // ------------------------------------------------------------------ passes
    typedef struct packed { logic last, second; logic [3:0] fmt; logic [1:0][7:0] f; logic [1:0] lin; } pass_t;
    localparam int AL = 12;                 // clocks from a pass to its addresses
    logic        second, go, sk_ok;
    wire         two = s_l[0].f != 8'd0 || s_l[1].f != 8'd0;
    assign go = rq_v && lq_v && sk_ok;
    assign rq_pop = go && (second || !two);
    always_ff @(posedge clk) second <= !rst && (go ? two && !second : second);
    // p: the pass with its texture
    logic [AL:0] pv; pass_t p; mode_t pm; logic [25:0] pb; size_t ps; logic pc; logic [7:0] pq; logic [20:0] pf [3];
    logic [1:0][42:0] p_u, p_v; logic [1:0][2:0] p_face; logic [1:0][3:0] p_lev;
    wire  [49:0] r_cf = cf_c[r_at];
    always_ff @(posedge clk) begin
        pv <= rst ? '0 : {pv[AL-1:0], go};
        p.last <= second || !two; p.second <= second; p.fmt <= r_cf[15:12];
        for (int i = 0; i < 2; i++) begin
            p.f[i] <= second ? s_l[i].f : 8'd0; p.lin[i] <= s_l[i].lin;
            p_lev[i] <= second ? s_l[i].l1 : s_l[i].l0;
        end
        {pb, pm} <= r_cf; pc <= cube[r_at]; pq <= cf_q[r_at]; pf[0] <= cf_f[r_at]; pf[1] <= pf[0]; pf[2] <= pf[1]; ps <= sides(cf_t[r_at], r_cf[3:0], r_cf[7:4]);
        p_u <= r_u; p_v <= r_v; p_face <= r_face;
    end

    // ------------------------------------------------------------------ where a level begins, in lines: 3 clocks
    // The level has 2^max(p - i, 0) * 2^max(q - i, 0) blocks. Up to the shorter side's last halving these are every other
    // bit from p + q down, then every bit from the difference down, and then a block each
    typedef struct packed { logic [20:0] bits; logic [3:0] ones; } sum_t;
    function automatic sum_t sum_below(input logic [3:0] pp, input logic [3:0] qq, input logic [3:0] l);
        logic [3:0] hi, lo, d;
        sum_t r;
        hi = pp > qq ? pp : qq; lo = pp > qq ? qq : pp; d = hi - lo;
        r.bits = '0;
        for (int i = 0; i < 21; i++) begin
            // bit i = p + q - 2j for a level j up to lo, or hi - j for a level j from lo + 1 to hi
            if (5'(i) >= {1'b0, d}) begin
                if (5'(i) <= {1'b0, hi} + {1'b0, lo} && !((5'(i) ^ {1'b0, hi} ^ {1'b0, lo}) & 5'd1)
                    && {1'b0, hi} + {1'b0, lo} - 5'(i) < {l, 1'b0}) r.bits[i] = 1'b1;
            end else if ({1'b0, hi} - 5'(i) < {1'b0, l}) r.bits[i] = 1'b1;
        end
        r.ones = l > hi ? l - hi - 4'd1 : 4'd0;
        return r;
    endfunction
    // of each texture, when its descriptor comes: log2 of the blocks in a row and of the rows of blocks, and the lines of
    // all its levels, which a face of a cube map takes. No quad needs them before 3 clocks have passed
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0]  cf_q [32];
    (* ramstyle = "MLAB, no_rw_check" *) logic [20:0] cf_f [32];
    mode_t dm; logic [3:0] bp, bq, dt; logic [3:1] dv; logic [4:0] da [1:3]; logic [7:0] dq; sum_t gf; logic [20:0] face_len;
    always_ff @(posedge clk) begin
        dv <= rst ? 3'd0 : {dv[2:1], d_we[0]};
        da[1] <= d_at[0]; da[2] <= da[1]; da[3] <= da[2];
        dm <= dw0[23:0];
        dq <= {bp, bq}; dt <= dm.top + 4'd1;
        gf <= sum_below(dq[7:4], dq[3:0], dt);
        if (dv[2]) cf_q[da[2]] <= dq;
        if (dv[3]) cf_f[da[3]] <= face_len;
    end
    assign face_len = gf.bits + 21'(gf.ones);
    always_comb begin
        logic [2:0] x, y;
        case (bpp_of(dm.fmt))
            2'd0:    begin x = 3'd2; y = 3'd2; end
            2'd1:    begin x = 3'd3; y = 3'd2; end
            2'd2:    begin x = 3'd3; y = 3'd3; end
            default: begin x = 3'd4; y = 3'd0; end
        endcase
        bp = dm.lw > {1'b0, x} ? dm.lw - {1'b0, x} : 4'd0;
        bq = dm.lh > {1'b0, y} ? dm.lh - {1'b0, y} : 4'd0;
    end
    sum_t g1 [2]; logic [1:0][2:0] face1; logic [25:0] pb1, pb2; 
    logic [20:0] g2 [2]; logic [23:0] fo2 [2]; logic [25:0] base [2]; logic [1:0][2:0] face2;
    always_ff @(posedge clk) begin
        for (int i = 0; i < 2; i++) begin
            g1[i] <= sum_below(pq[7:4], pq[3:0], p_lev[i]);
            g2[i] <= g1[i].bits + 21'(g1[i].ones);
            base[i] <= pb2 + 26'(g2[i]) + 26'(fo2[i]);
        end
        face1 <= pc ? p_face : 6'd0; pb1 <= pb; pb2 <= pb1;
    end
    // a face is as long as all its levels
    wire [20:0] gf2 = pf[2];
    always_ff @(posedge clk) face2 <= face1;
    always_comb for (int i = 0; i < 2; i++)
        fo2[i] = (face2[i][0] ? 24'(gf2) : 24'd0) + (face2[i][1] ? {2'd0, gf2, 1'b0} : 24'd0) + (face2[i][2] ? {1'd0, gf2, 2'b00} : 24'd0);

    // ------------------------------------------------------------------ addresses
    logic [1:0][42:0] q_u, q_v; logic [1:0][3:0] q_lev; size_t qs; mode_t qm; pass_t q; logic qc;
    logic [25:0] ad_line [2][4]; logic [5:0] ad_off [2][4]; logic [7:0] ad_fu [2], ad_fv [2];
    pass_t ad_p;
    delay_ram #(.W(172 + 8 + 24 + 24 + 1), .D(3)) u_pd (.clk, .din({p_u, p_v, p_lev, ps, pm, pc}), .dout({q_u, q_v, q_lev, qs, qm, qc}));
    logic [1:0] p_lin1, p_lin2, q_lin;
    always_ff @(posedge clk) begin p_lin1 <= p.lin; p_lin2 <= p_lin1; q_lin <= p_lin2; end
    generate for (n = 0; n < 2; n = n + 1) begin : g_ad
        texel_addr u (.clk, .valid_in(1'b0), .u(q_u[n]), .v(q_v[n]), .level(q_lev[n]), .linear(q_lin[n]), .wm1(qs.wm1), .hm1(qs.hm1),
            .bpp_class(bpp_of(qm.fmt)), .wrap_s(qc ? 2'd1 : qm.ws), .wrap_t(qc ? 2'd1 : qm.wt), .base(base[n]), .valid_out(),
            .line(ad_line[n]), .offset(ad_off[n]), .fu(ad_fu[n]), .fv(ad_fv[n]));
    end endgenerate
    delay_ram #(.W($bits(pass_t)), .D(AL)) u_pp (.clk, .din(p), .dout(ad_p));

    // ------------------------------------------------------------------ a queue before the cache, which may refuse
    localparam int SKD = 32, PAY = 54, SW = 8 * 32 + 8 + PAY;
    logic [5:0]  sk_fly, sk_n; logic sk_v, sk_rdy;
    logic [SW-1:0] sk_din, sk_dout;
    always_comb begin
        for (int i = 0; i < 2; i++) for (int t = 0; t < 4; t++) sk_din[32*(4*i + t) +: 32] = {ad_off[i][t], ad_line[i][t]};
        // a level of weight 0 is not read
        for (int i = 0; i < 2; i++)
            sk_din[256 + 4*i +: 4] = ad_p.second && ad_p.f[i] == 8'd0 ? 4'h0 : ad_p.lin[i] ? 4'hF : 4'h1;
        sk_din[264 +: PAY] = {ad_p.last, ad_p.second, ad_p.fmt, ad_p.f, ad_fv[1], ad_fu[1], ad_fv[0], ad_fu[0]};
    end
    sync_fifo #(.W(SW), .DEPTH(SKD)) u_sk (.clk, .rst, .wr(pv[AL]), .din(sk_din), .pop(sk_v && sk_rdy), .dout(sk_dout), .dvalid(sk_v),
        .count(sk_n));
    always_ff @(posedge clk) begin
        sk_fly <= rst ? 6'd0 : sk_fly + 6'(go) - 6'(pv[AL]);
        sk_ok <= !rst && sk_n + sk_fly < 6'(SKD - 3);
    end

    // ------------------------------------------------------------------ cache, decoders, filters
    logic [25:0] c_line [8]; logic [5:0] c_off [8];
    logic        o_v, o_rdy; logic [31:0] o_word [8]; logic [1:0] o_byte [8]; logic [PAY-1:0] o_pay;
    always_comb for (int t = 0; t < 8; t++) {c_off[t], c_line[t]} = sk_dout[32*t +: 32];
    wire  [PAY-1:0] c_pay = sk_dout[264 +: PAY];
    tex_cache #(.PW(PAY), .FD(FD)) u_cache (.clk, .rst, .in_valid(sk_v), .in_ready(sk_rdy), .in_use(sk_dout[263:256]), .in_line(c_line),
        .in_off(c_off), .in_bpp(bpp_of(c_pay[51:48])), .in_pay(c_pay), .inval, .out_valid(o_v), .out_ready(1'b1), .out_word(o_word),
        .out_byte(o_byte), .out_bpp(), .out_pay(o_pay), .m_rd, .m_addr, .m_bcnt, .m_busy, .m_dout, .m_dout_ready, .st_pairs(),
        .st_misses, .idle());
    logic [31:0] de [2][4], bil [2], held [2], la [2];
    logic [31:0] d1, d2, d3;                // weights beside the decoders
    logic [12:1] fv; logic [17:0] fp [1:9];  // {last, second, weights of the second level} beside decoders and filter
    always_ff @(posedge clk) begin
        d1 <= o_pay[31:0]; d2 <= d1; d3 <= d2;
        fv <= rst ? '0 : {fv[11:1], o_v};
        fp[1] <= {o_pay[53:52], o_pay[47:32]};
        for (int i = 2; i <= 9; i++) fp[i] <= fp[i-1];
        if (fv[9] && !fp[9][16]) held <= bil;
    end
    logic [2:0]  last;
    always_ff @(posedge clk) begin last <= {last[1:0], fp[9][17]}; end
    generate for (n = 0; n < 2; n = n + 1) begin : g_f
        for (k = 0; k < 4; k = k + 1) begin : g_d
            tex_decode #(.PAL(0)) u (.clk, .fmt(o_pay[51:48]), .word(o_word[4*n + k]), .byte_ofs(o_byte[4*n + k]), .pal_we(1'b0), .pal_waddr(8'd0),
                .pal_wdata(32'd0), .rgba(de[n][k]));
        end
        bilinear #(.MULTSTYLE("dsp")) u_b (.clk, .t00(de[n][0]), .t10(de[n][1]), .t01(de[n][2]), .t11(de[n][3]), .fu(d3[16*n +: 8]),
            .fv(d3[16*n + 8 +: 8]), .result(bil[n]));
        assign la[n] = fp[9][16] ? held[n] : bil[n];
        for (k = 0; k < 4; k = k + 2) begin : g_t
            lerp8x2 #(.MULTSTYLE("dsp")) u_l (.clk, .a0(la[n][8*k +: 8]), .b0(bil[n][8*k +: 8]), .a1(la[n][8*k + 8 +: 8]),
                .b1(bil[n][8*k + 8 +: 8]), .f(fp[9][8*n +: 8]), .r0(tr_rgba[n][8*k +: 8]), .r1(tr_rgba[n][8*k + 8 +: 8]));
        end
    end endgenerate
    assign tr_v = fv[12] && last[2];
endmodule
