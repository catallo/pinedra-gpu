// yc_enc.sv - Colour for composite and S-Video screens (doc/FRAMEWORK_INTERFACE.md section 19)
//
// A TV with a composite or an S-Video input takes its colour from a carrier. With main's
// command 0x41 (ctl_system.sv) this stage puts the core's own video onto one, between the
// analog path's overlay and its two outputs (analog_out.sv for the pins, dv_out.sv for direct
// video), on the core's video clock:
//
//   S-Video    green: the luma Y; red: 128 + the colour signal; blue: 0
//   composite  green: the mean of those two, (Y + 128 + the colour signal) / 2; red, blue: 0
//
//   Y = 0.299 R + 0.587 G + 0.114 B, U = 0.492 (B - Y), V = 0.877 (R - Y), R, G and B black
//   wherever data enable is low;
//   the colour signal is k (U sin + V cos) of the carrier in the picture, the burst in its
//   place behind the horizontal sync, and nothing elsewhere.
//
// The carrier's phase goes on by `inc` / 2^40 of a cycle with every clock, always: whether the
// encoder is on or off, through every sync, with any picture. A TV follows it from burst to
// burst and takes seconds to find it again.
//
// The burst is the carrier itself, cut out between the `burst` word's two counts of clocks
// after the horizontal sync's end (the first clock after the sync is 0), and never where data
// enable is high. It goes through the same two products as the picture, as a colour of its own:
// U = -BURST_N, V = 0 for NTSC (the carrier turned round), U = -BURST_P / sqrt 2,
// V = +BURST_P / sqrt 2 for PAL. PAL turns V round with every horizontal sync, the picture's
// and the burst's alike (here: the cosine's sign), which swings the burst between 135 and 225
// degrees; that goes on through the vertical sync and from field to field.
//
// K, BURST_N and BURST_P are the three numbers a TV may ask to have changed: one factor for
// picture and burst, and the two bursts' heights with white at 255.
//
// With `on` clear the stage is not there: the outputs are the inputs, with no clock between.
// With it set, colours and syncs leave six clocks after they came, together:
//
//   1  the picture's colours, black outside it; the clocks since the sync's end, the line's sign
//   2  R - G and B - G
//   3  Y - G, k U and k V as sums of two products each (U and V are 0 for every grey)
//   4  Y; the picture's k U and k V or the burst's; sine and cosine with their signs
//   5  the colour signal: k U sin + k V cos
//   6  rounded, 128 added, kept within 0 to 255; composite's mean
//
// The sine is a quarter wave of 1024 steps in one memory block, read through its two ports
// (yc_sin_rom below, its content from mk_yc_sin.py): 4096 steps a cycle, full scale 1023. The products are the DSP
// blocks'. All of it is on the video clock, where a step has 40 ns.
//
// on, cvbs, pal, inc and burst come from the 100 MHz clock's registers and change only when
// main sends them; they go through one register here before anything is done with them.

(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF", multstyle = "dsp" *)
module yc_enc #(
    parameter int K       = 768,                     // k in 1024ths: 0.75 (0.788 is the most that fits)
    parameter int BURST_N = 51,                      // NTSC's burst: 40 % of white from peak to peak
    parameter int BURST_P = 55,                      // PAL's: 3/7 of white from peak to peak
    parameter     HEX     = "yc_sin.hex"             // simulation: the sine's file
) (
    input  logic        clk,                         // the core's video clock
    input  logic        on,                          // steady, as are the four below
    input  logic        cvbs,                        // composite on green
    input  logic        pal,                         // PAL's rules for the colour
    input  logic [39:0] inc,                         // the carrier's step a clock, in 2^-40 cycles
    input  logic [16:0] burst,                       // [16:10] the burst's first clock, [9:0] its last

    input  logic [23:0] i_rgb,                       // the core's video behind its overlay, positive syncs
    input  logic        i_hs, i_vs, i_de,
    output logic [23:0] o_rgb,
    output logic        o_hs, o_vs, o_de,
    output logic        o_enc,                       // the outputs are the encoder's
    output logic        o_ph                         // the carrier as a square wave, on or off (section 32)
);
    // The standard's numbers times 65536. Those of U and V also times 1024/1023: the sine's
    // full scale is 1023 and the sum of the products is divided by 1024.
    localparam int Y_R = 19595;                      // 0.299
    localparam int Y_B = 7471;                       // 0.114
    localparam int U_B = 28596;                      // 0.492 * (1 - 0.114)
    localparam int U_R = 9650;                       // 0.492 * 0.299
    localparam int V_R = 40329;                      // 0.877 * (1 - 0.299)
    localparam int V_B = 6559;                       // 0.877 * 0.114
    localparam logic signed [17:0] KY_R = 18'(Y_R);
    localparam logic signed [17:0] KY_B = 18'(Y_B);
    localparam logic signed [17:0] KU_B = 18'((K * U_B + 512) / 1024);
    localparam logic signed [17:0] KU_R = 18'((K * U_R + 512) / 1024);
    localparam logic signed [17:0] KV_R = 18'((K * V_R + 512) / 1024);
    localparam logic signed [17:0] KV_B = 18'((K * V_B + 512) / 1024);
    // The bursts as k U and k V, in 32nds like the picture's: k * BURST_N, and k * BURST_P /
    // sqrt 2 (11585 / 16384), both times 1024/1023
    localparam int BN = (K * BURST_N * 32 + 511) / 1023;
    localparam int BP = (K * BURST_P * 11585 / 512 + 511) / 1023;
    localparam logic signed [12:0] UB_N = 13'(-BN);
    localparam logic signed [12:0] UB_P = 13'(-BP);
    localparam logic signed [12:0] VB_P = 13'(BP);

    // ---- main's settings, into this clock ----
    logic        on_r, cvbs_r, pal_r;
    logic [39:0] inc_r;
    logic [6:0]  first_r;
    logic [9:0]  last_r;
    always_ff @(posedge clk) begin
        on_r    <= on;
        cvbs_r  <= cvbs;
        pal_r   <= pal;
        inc_r   <= inc;
        first_r <= burst[16:10];
        last_r  <= burst[9:0];
    end

    // ---- the carrier: its phase, and sine and cosine of it three clocks later ----
    logic [39:0] ph;
    always_ff @(posedge clk) ph <= ph + inc_r;

    // The phase's top two bits are the quarter, the ten below the step in it. In the second
    // and the fourth quarter the sine runs back down the table, the cosine in the others.
    logic [9:0] s_mag, c_mag;
    logic [1:0] q1, q2;                              // the quarter, beside the table's two clocks
    yc_sin_rom #(.HEX(HEX)) u_sin (.clk, .addr_a(ph[38] ? ~ph[37:28] : ph[37:28]), .q_a(s_mag),
                                         .addr_b(ph[38] ? ph[37:28] : ~ph[37:28]), .q_b(c_mag));
    always_ff @(posedge clk) begin
        q1 <= ph[39:38];
        q2 <= q1;
    end

    // ---- the picture ----
    logic [5:0]  hs_d, vs_d, de_d;                   // [0] beside step 1 ... [5] beside step 6
    logic [7:0]  r1, g1, b1;
    logic [10:0] n;                                  // clocks since the horizontal sync's end, stopping at 2047
    logic        sw, sw2, sw3;                       // PAL: this line's V is turned round
    logic        bst2, bst3;                         // the burst's place
    logic signed [8:0]  d_r, d_b;                    // R - G, B - G
    logic [7:0]  g2, g3;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [26:0] p_y, p_u, p_v;               // (Y - G), k U, k V times 65536
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [12:0] u4, v4;                      // k U, k V in 32nds
    logic [11:0] y4, y5;                             // Y in 16ths
    logic signed [10:0] sin4, cos4;                  // 1023 is one
    logic signed [24:0] mix;                         // the colour signal times 32768
    logic [23:0] e6;

    wire in_burst = !hs_d[0] && !de_d[0] && !n[10] && n[9:0] >= {3'd0, first_r} && n[9:0] <= last_r;

    wire signed [26:0] m_yr = d_r * KY_R;
    wire signed [26:0] m_yb = d_b * KY_B;
    wire signed [26:0] m_ub = d_b * KU_B;
    wire signed [26:0] m_ur = d_r * KU_R;
    wire signed [26:0] m_vr = d_r * KV_R;
    wire signed [26:0] m_vb = d_b * KV_B;
    wire signed [23:0] m_us = u4 * sin4;
    wire signed [23:0] m_vc = v4 * cos4;

    // (where a sum is wider than its signed parts, their sign bits are written out)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [27:0] y_sum = {4'd0, g3, 16'd0} + {p_y[26], p_y} + 28'd2048;   // Y times 65536, and half a 16th
    // red: 128 + the colour signal, and a half; composite: Y + 128 + the colour signal, and
    // one (it is halved); both times 32768
    wire [25:0] c_s = {mix[24], mix} + 26'd4210688;
    wire [25:0] c_c = {mix[24], mix} + {3'd0, y5, 11'd0} + 26'd4227072;
    wire [12:0] y_r = {1'b0, y5} + 13'd8;                                // Y and a half, in 16ths
    /* verilator lint_on UNUSEDSIGNAL */

    function automatic logic [7:0] lim(input logic signed [10:0] v);     // kept within 0 to 255
        lim = v[10] ? 8'd0 : (v[9:8] != 2'd0) ? 8'd255 : v[7:0];
    endfunction

    always_ff @(posedge clk) begin
        hs_d <= {hs_d[4:0], i_hs};
        vs_d <= {vs_d[4:0], i_vs};
        de_d <= {de_d[4:0], i_de};

        // 1
        {r1, g1, b1} <= i_de ? i_rgb : 24'd0;
        if (hs_d[0]) n <= 11'd0;
        else if (n != 11'h7FF) n <= n + 11'd1;
        if (i_hs && !hs_d[0]) sw <= ~sw;

        // 2
        d_r  <= $signed({1'b0, r1}) - $signed({1'b0, g1});
        d_b  <= $signed({1'b0, b1}) - $signed({1'b0, g1});
        g2   <= g1;
        bst2 <= in_burst;
        sw2  <= sw;

        // 3
        p_y  <= m_yr + m_yb;
        p_u  <= m_ub - m_ur;
        p_v  <= m_vr - m_vb;
        g3   <= g2;
        bst3 <= bst2;
        sw3  <= sw2;

        // 4
        y4   <= y_sum[23:12];
        u4   <= bst3 ? (pal_r ? UB_P : UB_N) : p_u[23:11];
        v4   <= bst3 ? (pal_r ? VB_P : 13'sd0) : p_v[23:11];
        sin4 <= q2[1] ? -$signed({1'b0, s_mag}) : $signed({1'b0, s_mag});
        cos4 <= (q2[1] ^ q2[0] ^ (pal_r & sw3)) ? -$signed({1'b0, c_mag}) : $signed({1'b0, c_mag});

        // 5
        mix <= {m_us[23], m_us} + {m_vc[23], m_vc};
        y5  <= y4;

        // 6
        e6 <= cvbs_r ? {8'd0, lim({c_c[25], c_c[25:16]}), 8'd0}
                     : {lim(c_s[25:15]), y_r[12] ? 8'd255 : y_r[11:4], 8'd0};
    end

    assign o_rgb = on_r ? e6 : i_rgb;
    assign o_hs  = on_r ? hs_d[5] : i_hs;
    assign o_vs  = on_r ? vs_d[5] : i_vs;
    assign o_de  = on_r ? de_d[5] : i_de;
    assign o_enc = on_r;
    assign o_ph  = ph[39];
endmodule

// A quarter of the sine wave: word i is round(1023 sin((i + 1/2) pi / 2048)). One memory block
// read at two places at once (the sine's and the cosine's), each port's word following its
// address by two clocks (the block's address register, its data register). The content is
// yc_sin.mif, which build.sh makes with mk_yc_sin.py before a compile. (Two blocks of one port
// each until 2026-11-24: the scaler's line memory took the block this frees, section 24.)
module yc_sin_rom #(
    parameter HEX = "yc_sin.hex"                     // simulation: the same words for $readmemh
) (
    input  logic       clk,
    input  logic [9:0] addr_a, addr_b,
    output logic [9:0] q_a, q_b
);
`ifdef VERILATOR
    logic [9:0] mem [0:1023];
    logic [9:0] ma, mb;
    initial $readmemh(HEX, mem);
    always_ff @(posedge clk) begin
        ma  <= mem[addr_a];
        mb  <= mem[addr_b];
        q_a <= ma;
        q_b <= mb;
    end
`else
    altsyncram #(
        .operation_mode("BIDIR_DUAL_PORT"),
        .width_a(10), .widthad_a(10), .numwords_a(1024),
        .width_b(10), .widthad_b(10), .numwords_b(1024),
        .init_file("yc_sin.mif"),
        .outdata_reg_a("CLOCK0"), .outdata_reg_b("CLOCK0"),
        .address_reg_b("CLOCK0"), .indata_reg_b("CLOCK0"), .wrcontrol_wraddress_reg_b("CLOCK0"),
        .address_aclr_a("NONE"), .outdata_aclr_a("NONE"), .address_aclr_b("NONE"), .outdata_aclr_b("NONE"),
        .clock_enable_input_a("BYPASS"), .clock_enable_output_a("BYPASS"),
        .clock_enable_input_b("BYPASS"), .clock_enable_output_b("BYPASS"),
        .read_during_write_mode_port_a("NEW_DATA_NO_NBE_READ"), .read_during_write_mode_port_b("NEW_DATA_NO_NBE_READ"),
        .ram_block_type("M10K"), .power_up_uninitialized("FALSE"),
        .intended_device_family("Cyclone V"),
        .lpm_type("altsyncram")
    ) u_mem (
        .clock0(clk), .clock1(1'b1),
        .address_a(addr_a), .address_b(addr_b),
        .wren_a(1'b0), .wren_b(1'b0),
        .data_a(10'd0), .data_b(10'd0),
        .q_a(q_a), .q_b(q_b),
        .aclr0(1'b0), .aclr1(1'b0), .addressstall_a(1'b0), .addressstall_b(1'b0),
        .byteena_a(1'b1), .byteena_b(1'b1), .clocken0(1'b1), .clocken1(1'b1), .clocken2(1'b1), .clocken3(1'b1),
        .eccstatus(), .rden_a(1'b1), .rden_b(1'b1)
    );
`endif
endmodule
