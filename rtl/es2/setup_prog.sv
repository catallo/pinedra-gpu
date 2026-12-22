// The binary32 part of triangle setup in the profile (SPEC_ES2 §4): planes of Z, 1/w and 0 to 32 components of
// varyings. Takes the place of rtl/setup/setup_fp.sv, with the same units and the same timing:
//
//   issue t; operands at the units in t + 3; product in t + 8, sum in t + 10, scaled value in t + 5, written to the
//   registers; a quantized coefficient leaves 3 clocks after its product or sum
//
// The program is a loop over the components of one triangle after the other, pipelined: setup_prog.py says how. A round of 11
// clocks starts a component; its tag says whose it is and moves on a place each round, so an operation with stage s finds the
// component it belongs to s places on. 15 is an operation outside the loop, of a triangle with polygon offset, which is alone
// in here when it starts. The exponent of a component goes into the spare bits of its C0.
//
// `busy` lets three triangles in at a time: IN has four parts, and setup_int fills the fourth.
module setup_prog #(parameter UCODE = "setup_prog.hex") (
    input  logic        clk, rst,
    input  logic        in_we,
    input  logic [8:0]  in_waddr,           // {part, index}
    input  logic [31:0] in_wdata,
    input  logic        go,                 // accepted when !busy
    input  logic [1:0]  go_half,            // part of IN, which is the slot too: both count triangles
    input  logic        go_offset,          // polygon offset
    input  logic        go_swap,            // corners 1 and 2 changed places
    input  logic [1:0]  go_slot,
    input  logic [5:0]  go_n,               // components
    output logic        busy,
    output logic        done,
    output logic        rec_we,
    output logic [8:0]  rec_waddr,          // {slot, word}
    output logic [55:0] rec_wdata           // {exponent of a C0, coefficient}
);
    localparam int LW_MUL = 8, LW_ADD = 10, LW_AUX = 5;
    typedef struct packed {                 // FIELDS of setup_prog.py, the last one first
        logic jmp, rnd;
        logic [3:0] xs; logic xw; logic [5:0] xd; logic [8:0] xa; logic [2:0] xo;
        logic [3:0] as; logic [1:0] aj; logic aq, aw; logic [5:0] ad; logic [8:0] ab, aa; logic asub, av;
        logic [3:0] ms; logic [1:0] mj; logic mq, mw; logic [5:0] md; logic [8:0] mb, ma; logic mv;
    } ins_t;

    // ---- the triangle that waits, the one whose components start, and the components on their way ----
    typedef struct packed { logic v, last, z, w; logic [1:0] slot; logic swap; logic [4:0] vi; logic [5:0] c; } comp_t;
    typedef struct packed { logic [1:0] slot; logic swap; logic [5:0] n; } tri_t;
    logic pend, p_off, feed; tri_t p_t, f_t, o_t; logic [5:0] f_c; logic [1:0] held; comp_t next, tg [0:10];
    logic [3:0] round;                      // names the registers of the component that starts in it
    logic off_go;
    // component c of a triangle: 0 is Z, 1 is 1/w, then n varyings
    function automatic comp_t tag(input tri_t t, input logic [5:0] c);
        return {1'b1, c == t.n + 6'd1, c == 6'd0, c == 6'd1, t.slot, t.swap, 5'(c - 6'd2), c};
    endfunction
    assign next = feed ? tag(f_t, f_c) : pend && !p_off ? tag(p_t, 6'd0) : '0;
    assign busy = pend || held == 2'd3;
    assign off_go = pend && p_off && held == 2'd1;    // alone

    // ---- program: the loop is at 0, an instruction says two ahead that it starts again ----
    (* ramstyle = "M10K" *) logic [91:0] rom [256];
    initial $readmemh(UCODE, rom);
    logic [7:0] pc; logic [91:0] rq; ins_t i1; logic v0, v1;
    wire jmp = rq[91];
    wire turn = v1 && i1.rnd;
    always_ff @(posedge clk) begin
        rq <= rom[pc]; i1 <= ins_t'(rq);
        pc <= (v0 && jmp) ? 8'd0 : pc + 8'd1;
        v0 <= 1'b1; v1 <= v0;
        if (turn) begin
            round <= round + 4'd1;
            tg[0] <= next; for (int k = 1; k <= 10; k++) tg[k] <= tg[k-1];
            if (feed) begin f_c <= f_c + 6'd1; if (next.last) feed <= 1'b0; end
            else if (pend && !p_off) begin pend <= 1'b0; feed <= 1'b1; f_t <= p_t; f_c <= 6'd1; end
        end
        if (off_go) begin                   // its first component is 1/w; what is in the pipeline belongs to nothing
            pc <= 8'd88; v0 <= 1'b0; v1 <= 1'b0;
            tg[0] <= tag(p_t, 6'd1); for (int k = 1; k <= 10; k++) tg[k].v <= 1'b0;
            pend <= 1'b0; f_t <= p_t; o_t <= p_t; f_c <= 6'd2; feed <= p_t.n != 6'd0;
        end
        if (go && !busy) begin pend <= 1'b1; p_off <= go_offset; p_t <= {go_slot, go_swap, go_n}; end
        held <= held + 2'(go && !busy) - 2'(done);
        if (rst) begin
            pc <= 8'd0; v0 <= 1'b0; v1 <= 1'b0; pend <= 1'b0; feed <= 1'b0; held <= 2'd0;
            for (int k = 0; k <= 10; k++) tg[k].v <= 1'b0;
        end
    end

    // ---- which component ----
    function automatic comp_t comp(input logic [3:0] s);        // a fixed operation belongs to the last triangle with offset
        comp_t c;
        c = tg[s > 4'd10 ? 4'd0 : s];
        if (s == 4'd15) begin c.v = 1'b1; c.last = 1'b0; c.z = 1'b1; c.w = 1'b0; c.c = 6'd0; c.slot = o_t.slot; c.swap = o_t.swap; end
        return c;
    endfunction
    function automatic logic [5:0] areg(input logic rel, input logic [5:0] x, input logic [2:0] c);
        return rel ? {x[5:3], x[2] | (x[0] & c[2]), c[1:0]} : x;
    endfunction
    // bank and address of a source. Bank 3: a corner's value of the component; that of 1/w is 1. Z is not multiplied by 1/w
    function automatic logic [8:0] addr(input logic [8:0] x, input comp_t c, input logic [2:0] rd);
        logic [6:0] a; a = x[6:0];
        if (x[8:7] == 2'd1 || x[8:7] == 2'd2) return {x[8:7], 1'b0, areg(x[6], x[5:0], rd)};
        if (x[8:7] == 2'd3) a = c.w ? 7'd115 : c.z ? {3'b110, x[1:0], 2'd2} : {x[1:0], c.vi};
        else if (c.z && a[6:4] == 3'b110 && a[1:0] == 2'd3 && a[3:2] != 2'd3) a = 7'd115;
        if (c.swap) begin                   // corners 1 and 2
            if (a[6:5] == 2'd1 || a[6:5] == 2'd2) a[6:5] = ~a[6:5];
            if (a[6:4] == 3'b110 && (a[3:2] == 2'd1 || a[3:2] == 2'd2)) a[3:2] = ~a[3:2];
        end
        return {2'd0, a};
    endfunction
    comp_t mc, ac, xc, mk, ak, xk; logic [3:0] mr, ar, xr, mr1, ar1, xr1; logic [8:0] s_ma, s_mb, s_aa, s_ab, s_xa; ins_t ui;
    logic mv, av; logic [2:0] xo;
    assign mc = comp(i1.ms); assign ac = comp(i1.as); assign xc = comp(i1.xs);
    assign mr = round - i1.ms; assign ar = round - i1.as; assign xr = round - i1.xs;
    always_ff @(posedge clk) begin
        ui <= i1; mk <= mc; ak <= ac; xk <= xc; mr1 <= mr; ar1 <= ar; xr1 <= xr;
        mv <= v1 && i1.mv && mc.v; av <= v1 && i1.av && ac.v; xo <= v1 && xc.v ? i1.xo : 3'd0;
        s_ma <= addr(i1.ma, mc, mr[2:0]); s_mb <= addr(i1.mb, mc, mr[2:0]);
        s_aa <= addr(i1.aa, ac, ar[2:0]); s_ab <= addr(i1.ab, ac, ar[2:0]);
        s_xa <= addr(i1.xa, xc, xr[2:0]);
        ui.md <= areg(i1.ms != 4'd15, i1.md, mr[2:0]); ui.ad <= areg(i1.as != 4'd15, i1.ad, ar[2:0]);
        ui.xd <= areg(i1.xs != 4'd15, i1.xd, xr[2:0]);
        if (off_go || rst) begin mv <= 1'b0; av <= 1'b0; xo <= 3'd0; end
    end

    // ---- registers: each port has its copies ----
    logic m_we, a_we; logic [5:0] m_waddr, a_waddr; logic [31:0] m_wdata, a_wdata, op_ma, op_mb, op_aa, op_ab, op_xa;
    setup_prog_port p_ma (.src(s_ma), .half(mk.slot), .neg(1'b0), .q(op_ma), .*);
    setup_prog_port p_mb (.src(s_mb), .half(mk.slot), .neg(1'b0), .q(op_mb), .*);
    setup_prog_port p_aa (.src(s_aa), .half(ak.slot), .neg(1'b0), .q(op_aa), .*);
    setup_prog_port p_ab (.src(s_ab), .half(ak.slot), .neg(ui.asub), .q(op_ab), .*);
    setup_prog_port p_xa (.src(s_xa), .half(xk.slot), .neg(1'b0), .q(op_xa), .*);
    logic [31:0] mul_r, add_r;
    f32_mul u_mul (.clk, .a(op_ma), .b(op_mb), .r(mul_r));
    f32_add u_add (.clk, .a(op_aa), .b(op_ab), .r(add_r));

    typedef struct packed { logic w; logic [5:0] d; logic q; logic [1:0] j; logic z, last; logic [1:0] slot; logic [5:0] c; logic [3:0] e; } tag_t;
    typedef struct packed { logic [2:0] o; logic [5:0] d; logic w, z; logic [3:0] e; } xtag_t;
    tag_t tm [1:LW_MUL], ta [1:LW_ADD]; xtag_t tx [1:LW_AUX];
    always_ff @(posedge clk) begin
        tm[1] <= {mv && ui.mw, ui.md, mv && ui.mq, ui.mj, mk.z, mk.last, mk.slot, mk.c, mr1};
        ta[1] <= {av && ui.aw, ui.ad, av && ui.aq, ui.aj, ak.z, ak.last, ak.slot, ak.c, ar1};
        tx[1] <= {xo, ui.xd, ui.xw, xk.z, xr1};
        for (int k = 2; k <= LW_MUL; k++) tm[k] <= tm[k-1];
        for (int k = 2; k <= LW_ADD; k++) ta[k] <= ta[k-1];
        for (int k = 2; k <= LW_AUX; k++) tx[k] <= tx[k-1];
        if (rst) begin
            for (int k = 1; k <= LW_MUL; k++) begin tm[k].w <= 1'b0; tm[k].q <= 1'b0; end
            for (int k = 1; k <= LW_ADD; k++) begin ta[k].w <= 1'b0; ta[k].q <= 1'b0; end
            for (int k = 1; k <= LW_AUX; k++) tx[k].o <= 3'd0;
        end
    end

    // ---- auxiliary unit: the largest magnitude of a group, its exponent, scaling by it (as in setup_fp.sv) ----
    localparam logic [2:0] X_FIRST = 3'd1, X_ACC = 3'd2, X_LAST_E = 3'd3, X_LAST_V = 3'd4, X_SCALE = 3'd5;
    logic [30:0] acc; logic [31:0] aux_r; logic x_sc, x_zero, x_ones, x_s; logic [22:0] x_m; logic signed [9:0] x_ne;
    (* ramstyle = "MLAB, no_rw_check" *) logic signed [9:0] ereg [16];
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] ereg2 [16];
    wire signed [9:0] acc_e = acc == 31'd0 ? 10'sd0 : $signed({2'b00, acc[30:23]}) - 10'sd126;
    always_ff @(posedge clk) begin
        if (tx[3].o == X_FIRST) acc <= op_xa[30:0];
        else if (tx[3].o == X_ACC || tx[3].o == X_LAST_E || tx[3].o == X_LAST_V)
            acc <= op_xa[30:0] > acc ? op_xa[30:0] : acc;
        x_sc <= tx[3].o == X_SCALE; x_s <= op_xa[31]; x_zero <= op_xa[30:23] == 8'd0; x_ones <= &op_xa[22:0];
        x_m <= op_xa[22:0]; x_ne <= $signed({2'b00, op_xa[30:23]}) - ereg[tx[3].e];
        if (tx[4].o == X_LAST_E) begin ereg[tx[4].e] <= tx[4].z ? 10'sd0 : acc_e; ereg2[tx[4].e] <= acc_e[7:0]; end
        if (!x_sc) aux_r <= {1'b0, acc};
        else if (x_zero) aux_r <= 32'd0;
        else if (x_ne >= 10'sd1) aux_r <= {x_s, x_ne[7:0], x_m};
        else if (x_ne == 10'sd0 && x_ones) aux_r <= {x_s, 8'd1, 23'd0};
        else aux_r <= 32'd0;
    end
    assign m_we = tm[LW_MUL].w; assign m_waddr = tm[LW_MUL].d; assign m_wdata = mul_r;
    assign a_we = ta[LW_ADD].w || (tx[LW_AUX].w && (tx[LW_AUX].o == X_SCALE || tx[LW_AUX].o == X_LAST_V));
    assign a_waddr = ta[LW_ADD].w ? ta[LW_ADD].d : tx[LW_AUX].d;
    assign a_wdata = ta[LW_ADD].w ? add_r : aux_r;

    // ---- quantizer (SPEC §9.3.7): 8 fraction bits for Z, 31 for the rest. Decode; shift; round, sign, saturate ----
    logic q1_v, q1_s, q1_zero, q1_inf, q2_v, q2_s, q2_sat, q2_g, q2_st; logic [23:0] q1_m; logic signed [10:0] q1_sh;
    logic [46:0] q2_mag; logic [6:0] q1_w, q2_w; logic [7:0] q1_e, q2_e; logic q1_last, q2_last; logic [1:0] q1_slot, q2_slot;
    logic [31:0] v; tag_t t; logic [71:0] win; logic signed [10:0] k; logic inc; logic [47:0] x, coef;
    always_comb begin
        t = tm[LW_MUL].q ? tm[LW_MUL] : ta[LW_ADD]; v = tm[LW_MUL].q ? mul_r : add_r;
        k = q1_sh + 11'sd25;
        win = q1_zero || k < 11'sd0 ? 72'd0 : {48'd0, q1_m} << k[5:0];
        inc = q2_g & (q2_st | q2_mag[0]);
        x = q2_s ? ~{1'b0, q2_mag} : {1'b0, q2_mag};
        coef = q2_sat ? {q2_s, {47{!q2_s}}} : x + {47'd0, q2_s ^ inc};
    end
    always_ff @(posedge clk) begin
        q1_v <= t.q; q1_s <= v[31]; q1_zero <= v[30:23] == 8'd0; q1_inf <= v[30:23] == 8'hFF; q1_m <= {1'b1, v[22:0]};
        q1_sh <= $signed({3'b000, v[30:23]}) - 11'sd150 + (t.z ? 11'sd8 : 11'sd31);
        q1_w <= 7'd9 + 7'(t.c) + {t.c, 1'b0} + 7'(t.j); q1_slot <= t.slot;
        q1_e <= t.z || t.j != 2'd0 ? 8'd0 : ereg2[t.e];
        q1_last <= t.q && t.last && t.j == 2'd0;      // a component's C0 comes after its slopes

        q2_v <= q1_v; q2_s <= q1_s; q2_w <= q1_w; q2_e <= q1_e; q2_last <= q1_last; q2_slot <= q1_slot;
        q2_sat <= !q1_zero && (q1_inf || q1_sh >= 11'sd24);
        q2_mag <= win[71:25]; q2_g <= win[24]; q2_st <= |win[23:0] || (!q1_zero && k < 11'sd0);

        rec_we <= q2_v; rec_waddr <= {q2_slot, q2_w};
        rec_wdata <= {q2_e, coef};
        done <= q2_last;
        if (rst) begin q1_v <= 1'b0; q2_v <= 1'b0; rec_we <= 1'b0; q1_last <= 1'b0; q2_last <= 1'b0; done <= 1'b0; end
    end
endmodule

// a read port: address at the end of t, operand in t + 3
module setup_prog_port (
    input  logic        clk,
    input  logic        in_we, m_we, a_we,
    input  logic [1:0]  half,
    input  logic [8:0]  in_waddr,
    input  logic [5:0]  m_waddr, a_waddr,
    input  logic [31:0] in_wdata, m_wdata, a_wdata,
    input  logic [8:0]  src,                // {bank, index}
    input  logic        neg,
    output logic [31:0] q
);
    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] mi [512];
    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] mm [64];
    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] ma [64];
    logic [31:0] i0, i1, m0, m1, a0, a1; logic [1:0] b1, b2; logic n1, n2;
    always_ff @(posedge clk) begin if (in_we) mi[in_waddr] <= in_wdata; i0 <= mi[{half, src[6:0]}]; i1 <= i0; end
    always_ff @(posedge clk) begin if (m_we) mm[m_waddr] <= m_wdata; m0 <= mm[src[5:0]]; m1 <= m0; end
    always_ff @(posedge clk) begin if (a_we) ma[a_waddr] <= a_wdata; a0 <= ma[src[5:0]]; a1 <= a0; end
    always_ff @(posedge clk) begin
        b1 <= src[8:7]; b2 <= b1; n1 <= neg; n2 <= n1;
        q <= b2 == 2'd0 ? i1 : b2 == 2'd1 ? m1 : a1;
        q[31] <= (b2 == 2'd0 ? i1[31] : b2 == 2'd1 ? m1[31] : a1[31]) ^ n2;
    end
endmodule
