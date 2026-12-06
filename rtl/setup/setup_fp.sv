// setup_fp.sv - the binary32 part of triangle setup (SPEC §9.3.5 - §9.3.7;
// TIMING.md §3.2)
//
// Executes the statically scheduled programs of rtl/setup/setup_ucode.py:
// one instruction per clock, each driving up to one multiply, one add or
// subtract, one auxiliary operation and one header-word write. There is no
// interlock; the schedule guarantees every operand is written before it is
// read (the generator's cycle-accurate executor checks this against the
// model). Results carry their destination through delay lines matching the
// unit latencies:
//
//   issue t:      instruction register; register-file addresses sampled
//   t + 3:        operands in the units' input registers
//   t + 8:        multiplier result, written to bank M (and the quantizer)
//   t + 10:       adder result, written to bank A (and the quantizer)
//   t + 5:        auxiliary result (SCALE, ACC_LAST_V), written to bank A
//   t + 4:        ACC_LAST_E writes its E register
//   result + 3:   quantized coefficient written to the record buffer
//   t + 3:        header word 1 or 2 written to the record buffer
//
// The integer front end (setup_int.sv) loads the IN bank half it does not
// own, then starts a program with `go`; `done` pulses when the last
// instruction has issued, which is also when its last write has landed.

module setup_fp
    import setup_ucode_pkg::*;
#(
    parameter UCODE = "setup_ucode.hex"          // $readmemh path, relative to the tool's working directory
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        in_we,
    input  logic [6:0]  in_waddr,            // {half, index}
    input  logic [31:0] in_wdata,
    input  logic        go,                  // accepted when !busy
    input  logic        go_half,
    input  logic [2:0]  go_variant,          // {offset, tex1, tex0}
    input  logic        go_swap,
    input  logic [1:0]  go_slot,
    output logic        busy,
    output logic        done,
    output logic [1:0]  done_slot,
    output logic        rec_we,
    output logic [7:0]  rec_waddr,           // {slot, word}
    output logic [63:0] rec_wdata
);
    // ---------------------------------------------------------------- sequencer
    (* ramstyle = "M10K" *) logic [UWIDTH-1:0] rom [UDEPTH];
    initial $readmemh(UCODE, rom);

    logic [UAW-1:0]    pc;
    logic [7:0]        left;
    logic              fetching, vq, vu;
    logic [UWIDTH-1:0] rom_q, ui;
    logic              cur_half, cur_swap;
    logic [2:0]        cur_var;
    logic [1:0]        cur_slot;

    always_ff @(posedge clk) begin
        rom_q <= rom[pc];
        ui    <= rom_q;
    end

    assign busy = fetching | vq | vu;

    always_ff @(posedge clk) begin
        vq <= fetching;
        vu <= vq;
        done <= vu && ui[F_END];
        done_slot <= cur_slot;
        if (fetching) begin
            pc <= pc + 1'b1;
            left <= left - 8'd1;
            if (left == 8'd1) fetching <= 1'b0;
        end else if (go && !busy) begin
            pc <= START[go_variant];
            left <= 8'(PLEN[go_variant]);
            fetching <= 1'b1;
            cur_half <= go_half; cur_swap <= go_swap; cur_var <= go_variant; cur_slot <= go_slot;
        end
        if (rst) begin
            fetching <= 1'b0; vq <= 1'b0; vu <= 1'b0; done <= 1'b0;
        end
    end

    function automatic logic [W_MA-1:0] fld8(input logic [UWIDTH-1:0] u, input int lsb);
        return u[lsb +: 8];
    endfunction

    wire       i_mv   = vu & ui[F_MV];
    wire       i_av   = vu & ui[F_AV];
    wire [2:0] i_xo   = vu ? ui[F_XO +: 3] : 3'd0;
    wire       i_hv   = vu & ui[F_HV];

    // ---------------------------------------------------------------- register files
    logic        m_we, a_we;
    logic [5:0]  m_waddr, a_waddr;
    logic [31:0] m_wdata, a_wdata;
    logic [31:0] op_ma, op_mb, op_aa, op_ab, op_xa;

    setup_rf_port #(.HAS_A(1)) p_ma (.clk, .in_we, .in_waddr, .in_wdata, .m_we, .m_waddr, .m_wdata,
        .a_we, .a_waddr, .a_wdata, .src(fld8(ui, F_MA)), .neg(1'b0), .cur_half, .cur_swap, .q(op_ma));
    setup_rf_port #(.HAS_A(1)) p_mb (.clk, .in_we, .in_waddr, .in_wdata, .m_we, .m_waddr, .m_wdata,
        .a_we, .a_waddr, .a_wdata, .src(fld8(ui, F_MB)), .neg(1'b0), .cur_half, .cur_swap, .q(op_mb));
    setup_rf_port #(.HAS_A(1)) p_aa (.clk, .in_we, .in_waddr, .in_wdata, .m_we, .m_waddr, .m_wdata,
        .a_we, .a_waddr, .a_wdata, .src(fld8(ui, F_AA)), .neg(1'b0), .cur_half, .cur_swap, .q(op_aa));
    setup_rf_port #(.HAS_A(1)) p_ab (.clk, .in_we, .in_waddr, .in_wdata, .m_we, .m_waddr, .m_wdata,
        .a_we, .a_waddr, .a_wdata, .src(fld8(ui, F_AB)), .neg(ui[F_ASUB]), .cur_half, .cur_swap, .q(op_ab));
    setup_rf_port #(.HAS_A(0)) p_xa (.clk, .in_we, .in_waddr, .in_wdata, .m_we, .m_waddr, .m_wdata,
        .a_we, .a_waddr, .a_wdata, .src(fld8(ui, F_XA)), .neg(1'b0), .cur_half, .cur_swap, .q(op_xa));

    // ---------------------------------------------------------------- units
    logic [31:0] mul_r, add_r;
    f32_mul u_mul (.clk, .a(op_ma), .b(op_mb), .r(mul_r));
    f32_add u_add (.clk, .a(op_aa), .b(op_ab), .r(add_r));

    // destination tags, index k = valid in issue + k
    typedef struct packed {
        logic       w;
        logic [5:0] d;
        logic       q;
        logic [1:0] qc;                     // quantizer class: setup_ucode.py QC_*
        logic [5:0] qs;
        logic [1:0] slot;
    } tag_t;
    tag_t tm [1:LW_MUL];
    tag_t ta [1:LW_ADD];
    typedef struct packed {
        logic [2:0] o;
        logic [3:0] e;
        logic [5:0] d;
        logic       w;
    } xtag_t;
    xtag_t tx [1:LW_AUX];

    always_ff @(posedge clk) begin
        tm[1].w <= i_mv & ui[F_MW]; tm[1].d <= ui[F_MD +: 6];
        tm[1].q <= i_mv & ui[F_MQ]; tm[1].qc <= ui[F_MQC +: 2]; tm[1].qs <= ui[F_MQS +: 6]; tm[1].slot <= cur_slot;
        ta[1].w <= i_av & ui[F_AW]; ta[1].d <= ui[F_AD +: 6];
        ta[1].q <= i_av & ui[F_AQ]; ta[1].qc <= ui[F_AQC +: 2]; ta[1].qs <= ui[F_AQS +: 6]; ta[1].slot <= cur_slot;
        tx[1].o <= i_xo; tx[1].e <= ui[F_XE +: 4]; tx[1].d <= ui[F_XD +: 6]; tx[1].w <= ui[F_XW];
        for (int k = 2; k <= LW_MUL; k++) tm[k] <= tm[k-1];
        for (int k = 2; k <= LW_ADD; k++) ta[k] <= ta[k-1];
        for (int k = 2; k <= LW_AUX; k++) tx[k] <= tx[k-1];
        if (rst) begin
            for (int k = 1; k <= LW_MUL; k++) begin tm[k].w <= 1'b0; tm[k].q <= 1'b0; end
            for (int k = 1; k <= LW_ADD; k++) begin ta[k].w <= 1'b0; ta[k].q <= 1'b0; end
            for (int k = 1; k <= LW_AUX; k++) begin tx[k].o <= 3'd0; end
        end
    end

    // ---------------------------------------------------------------- auxiliary unit
    localparam logic [2:0] X_ACC_FIRST = 3'd1, X_ACC = 3'd2, X_ACC_LAST_E = 3'd3, X_ACC_LAST_V = 3'd4,
                           X_SCALE = 3'd5;
    logic [30:0] acc;
    logic signed [9:0] ereg [10];
    logic        x1_scale, x1_ex0, x1_ones, x1_s;
    logic signed [9:0] x1_ne;
    logic [22:0] x1_m;
    logic [31:0] aux_r;

    always_ff @(posedge clk) begin
        // stage 1: operand valid in issue + 3 (tag tx[3])
        if (tx[3].o == X_ACC_FIRST)
            acc <= op_xa[30:0];
        else if (tx[3].o == X_ACC || tx[3].o == X_ACC_LAST_E || tx[3].o == X_ACC_LAST_V)
            acc <= (op_xa[30:0] > acc) ? op_xa[30:0] : acc;
        x1_scale <= (tx[3].o == X_SCALE);
        x1_s     <= op_xa[31];
        x1_ex0   <= (op_xa[30:23] == 8'd0);
        x1_ones  <= &op_xa[22:0];
        x1_m     <= op_xa[22:0];
        x1_ne    <= $signed({2'b00, op_xa[30:23]}) - ereg[tx[3].e];
        // stage 2 (tag tx[4]): E registers, result register
        if (tx[4].o == X_ACC_LAST_E)
            ereg[tx[4].e] <= (acc == 31'd0) ? 10'sd0 : $signed({2'b00, acc[30:23]}) - 10'sd126;
        if (x1_scale) begin
            if (x1_ex0)                      aux_r <= 32'd0;
            else if (x1_ne >= 10'sd1)        aux_r <= {x1_s, x1_ne[7:0], x1_m};
            else if (x1_ne == 10'sd0 && x1_ones) aux_r <= {x1_s, 8'd1, 23'd0};
            else                             aux_r <= 32'd0;
        end else
            aux_r <= {1'b0, acc};
    end

    // ---------------------------------------------------------------- register-file writes
    assign m_we    = tm[LW_MUL].w;
    assign m_waddr = tm[LW_MUL].d;
    assign m_wdata = mul_r;
    assign a_we    = ta[LW_ADD].w | (tx[LW_AUX].w && (tx[LW_AUX].o == X_SCALE || tx[LW_AUX].o == X_ACC_LAST_V));
    assign a_waddr = ta[LW_ADD].w ? ta[LW_ADD].d : tx[LW_AUX].d;
    assign a_wdata = ta[LW_ADD].w ? add_r : aux_r;

    // ---------------------------------------------------------------- quantizer (SPEC §9.3.7)
    // Q1: decode; Q2: shift (one 24 -> 72 bit window); Q3: round, sign, saturate.
    // Classes: 0 Z (8 fraction bits), 1 W, T, C (31), 2 a color's C0 (17), 3 a color's slope (17,
    // saturated at 26 bits instead of 48: SPEC §9.3.7, D28)
    logic        q1_v, q1_s, q1_zero, q1_sat, q1_s26, q2_s26;
    logic [23:0] q1_m;
    logic signed [10:0] q1_sh;
    logic [7:0]  q1_addr;
    logic        q2_v, q2_s, q2_sat, q2_g, q2_st;
    logic [46:0] q2_mag;
    logic [7:0]  q2_addr;
    // header words 1 and 2 (see below)
    logic        h0_v, h0_k, h1_v;
    logic [5:0]  h1_word;
    logic [1:0]  h0_slot, h1_slot;
    logic [63:0] h1_data;

    always_ff @(posedge clk) begin
        logic [31:0] v;
        logic [1:0]  cls;
        logic [7:0]  ad;
        logic        qv;
        if (tm[LW_MUL].q) begin
            v = mul_r; cls = tm[LW_MUL].qc; ad = {tm[LW_MUL].slot, tm[LW_MUL].qs}; qv = 1'b1;
        end else begin
            v = add_r; cls = ta[LW_ADD].qc; ad = {ta[LW_ADD].slot, ta[LW_ADD].qs}; qv = ta[LW_ADD].q;
        end
        q1_v    <= qv;
        q1_addr <= ad;
        q1_s    <= v[31];
        q1_zero <= (v[30:23] == 8'd0);
        q1_m    <= {1'b1, v[22:0]};
        // value = m * 2^(e - 150 + F); a shift of 24 or more (or infinity) saturates
        q1_sh   <= $signed({3'b000, v[30:23]}) - 11'sd150 + ((cls == 2'd0) ? 11'sd8 : (cls == 2'd1) ? 11'sd31 : 11'sd17);
        q1_sat  <= (v[30:23] == 8'hFF);
        q1_s26  <= (cls == 2'd3);
    end

    always_ff @(posedge clk) begin
        logic [71:0] win;
        logic signed [10:0] k;
        q2_v    <= q1_v;
        q2_addr <= q1_addr;
        q2_s    <= q1_s;
        // the magnitude m 2^sh (m in [2^23, 2^24)) reaches 2^47 iff sh >= 24, 2^25 iff sh >= 2
        q2_sat  <= !q1_zero && (q1_sat || q1_sh >= (q1_s26 ? 11'sd2 : 11'sd24));
        q2_s26  <= q1_s26;
        k = q1_sh + 11'sd25;                         // window = m * 2^(sh + 25): integer part [71:25]
        if (q1_zero || k < 11'sd0)
            win = 72'd0;
        else
            win = {48'd0, q1_m} << k[5:0];
        q2_mag <= win[71:25];
        q2_g   <= win[24];
        q2_st  <= |win[23:0] || (!q1_zero && k < 11'sd0);
    end

    always_ff @(posedge clk) begin
        logic        inc;
        logic [47:0] x, s;
        inc = q2_g & (q2_st | q2_mag[0]);
        x = q2_s ? ~{1'b0, q2_mag} : {1'b0, q2_mag};
        s = x + (q2_s ? {47'd0, ~inc} : {47'd0, inc});
        rec_we <= 1'b0;
        if (q2_v) begin
            rec_we    <= 1'b1;
            rec_waddr <= q2_addr;
            if (q2_sat && q2_s26) rec_wdata <= q2_s ? {{39{1'b1}}, 25'd0} : {39'd0, {25{1'b1}}};
            else if (q2_sat)      rec_wdata <= q2_s ? {{17{1'b1}}, 47'd0} : {17'd0, {47{1'b1}}};
            else        rec_wdata <= {{16{s[47]}}, s};
        end else if (h1_v) begin
            rec_we    <= 1'b1;
            rec_waddr <= {h1_slot, h1_word};
            rec_wdata <= h1_data;
        end
        if (rst) begin
            rec_we <= 1'b0;
        end
    end

    // ---------------------------------------------------------------- header words 1 and 2
    always_ff @(posedge clk) begin
        h0_v <= i_hv; h0_k <= ui[F_HK]; h0_slot <= cur_slot;
        h1_v <= h0_v; h1_word <= h0_k ? 6'd2 : 6'd1;   // hk 0 -> word 1, hk 1 -> word 2
        h1_slot <= h0_slot;
        if (!h0_k)          // the colors' E fields are 0: class A has no exponent (SPEC §9.3.5, D28)
            h1_data <= {32'd0, ereg[0][7:0], 24'd0};
        else
            h1_data <= {24'd0, cur_var[1] ? ereg[9][7:0] : 8'd0, cur_var[1] ? ereg[8][7:0] : 8'd0,
                        cur_var[0] ? ereg[7][7:0] : 8'd0, cur_var[0] ? ereg[6][7:0] : 8'd0, ereg[5][7:0]};
        if (rst) begin h0_v <= 1'b0; h1_v <= 1'b0; end
    end
endmodule
