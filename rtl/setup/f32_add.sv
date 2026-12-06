// f32_add.sv - binary32 add (SPEC §2: RNE, FTZ/DAZ, NaN -> +0)
//
// Seven stages, one result per clock:
//   1 unpack, specials, order the operands by magnitude
//   2 align: shift the smaller significand right (sticky), effective op
//   3 add or subtract (28-bit)
//   4 leading-zero count of the result
//   5 normalize left (barrel shift), exponent adjust
//   6 round to nearest even (24-bit increment), renormalize on carry
//   7 pack, overflow to inf, underflow to +0, special cases
// Zero results of an exact cancellation are +0 (RNE), as in the model.

module f32_add (
    input  logic        clk,
    input  logic [31:0] a, b,
    output logic [31:0] r
);
    // stage 1
    logic        s1_sign_big, s1_sub, s1_nan, s1_inf, s1_inf_sign, s1_big_zero, s1_small_zero;
    logic [7:0]  s1_exp_big;
    logic [7:0]  s1_shift;
    logic [23:0] s1_m_big, s1_m_small;
    // stage 2
    logic        s2_sign, s2_sub, s2_nan, s2_inf, s2_inf_sign, s2_zero;
    logic [7:0]  s2_exp;
    logic [26:0] s2_m_big, s2_m_small;    // 1.xxx + guard, round, sticky (27 bits)
    // stage 3
    logic        s3_sign, s3_nan, s3_inf, s3_inf_sign, s3_zero;
    logic [7:0]  s3_exp;
    logic [27:0] s3_sum;
    // stage 4
    logic        s4_sign, s4_nan, s4_inf, s4_inf_sign, s4_zero;
    logic [7:0]  s4_exp;
    logic [27:0] s4_sum;
    logic [4:0]  s4_lz;
    // stage 5
    logic        s5_sign, s5_nan, s5_inf, s5_inf_sign, s5_zero;
    logic [9:0]  s5_exp;
    logic [27:0] s5_norm;
    // stage 6
    logic        s6_sign, s6_nan, s6_inf, s6_inf_sign, s6_zero;
    logic [9:0]  s6_exp;
    logic [24:0] s6_mant;

    wire a_zero = (a[30:23] == 8'd0);
    wire b_zero = (b[30:23] == 8'd0);
    wire a_inf  = (a[30:23] == 8'hFF) && (a[22:0] == 23'd0);
    wire b_inf  = (b[30:23] == 8'hFF) && (b[22:0] == 23'd0);
    wire a_nan  = (a[30:23] == 8'hFF) && (a[22:0] != 23'd0);
    wire b_nan  = (b[30:23] == 8'hFF) && (b[22:0] != 23'd0);
    wire a_big  = (a[30:0] >= b[30:0]);           // compare magnitudes

    function automatic logic [4:0] clz28(input logic [27:0] v);
        for (int i = 27; i >= 0; i--)
            if (v[i]) return 5'(27 - i);
        return 5'd28;
    endfunction

    always_ff @(posedge clk) begin
        // ---- 1: order by magnitude ----
        s1_sign_big   <= a_big ? a[31] : b[31];
        s1_sub        <= a[31] ^ b[31];
        s1_exp_big    <= a_big ? a[30:23] : b[30:23];
        s1_shift      <= a_big ? (a[30:23] - b[30:23]) : (b[30:23] - a[30:23]);
        s1_m_big      <= a_big ? {1'b1, a[22:0]} : {1'b1, b[22:0]};
        s1_m_small    <= a_big ? {1'b1, b[22:0]} : {1'b1, a[22:0]};
        s1_big_zero   <= a_big ? a_zero : b_zero;
        s1_small_zero <= a_big ? b_zero : a_zero;
        s1_nan        <= a_nan | b_nan | (a_inf & b_inf & (a[31] ^ b[31]));
        s1_inf        <= a_inf | b_inf;
        s1_inf_sign   <= a_inf ? a[31] : b[31];
        // ---- 2: align ----
        begin
            logic [26:0] bg, sm;
            logic [50:0] wide;
            logic        sticky;
            bg    = {s1_m_big, 3'b000};
            wide  = {s1_m_small, 27'd0} >> (s1_shift > 8'd26 ? 8'd26 : s1_shift);   // 24 bits + 27 guard
            sm    = wide[50:24];
            sticky = |wide[23:0] | (s1_shift > 8'd26);
            s2_m_big   <= s1_big_zero ? 27'd0 : bg;
            s2_m_small <= s1_small_zero ? 27'd0 : (sm | {26'd0, sticky});
            s2_zero    <= s1_big_zero & s1_small_zero;
            // a zero operand contributes nothing; if the big one is zero so is the small one
        end
        s2_sign <= s1_sign_big; s2_sub <= s1_sub; s2_exp <= s1_exp_big;
        s2_nan <= s1_nan; s2_inf <= s1_inf; s2_inf_sign <= s1_inf_sign;
        // ---- 3: add or subtract ----
        s3_sum  <= s2_sub ? ({1'b0, s2_m_big} - {1'b0, s2_m_small}) : ({1'b0, s2_m_big} + {1'b0, s2_m_small});
        s3_sign <= s2_sign; s3_exp <= s2_exp; s3_zero <= s2_zero;
        s3_nan <= s2_nan; s3_inf <= s2_inf; s3_inf_sign <= s2_inf_sign;
        // ---- 4: leading zeros ----
        s4_lz  <= clz28(s3_sum);
        s4_sum <= s3_sum; s4_sign <= s3_sign; s4_exp <= s3_exp; s4_zero <= s3_zero;
        s4_nan <= s3_nan; s4_inf <= s3_inf; s4_inf_sign <= s3_inf_sign;
        // ---- 5: normalize so that bit 27 is the leading one ----
        s5_norm <= s4_sum << s4_lz;
        s5_exp  <= {2'b00, s4_exp} + 10'd1 - {5'd0, s4_lz};     // bit 27 corresponds to exp + 1
        s5_zero <= s4_zero | (s4_sum == 28'd0);
        s5_sign <= s4_sign; s5_nan <= s4_nan; s5_inf <= s4_inf; s5_inf_sign <= s4_inf_sign;
        // ---- 6: round to nearest even: keep 24 bits (27..4), guard 3, sticky 2..0 ----
        s6_mant <= {1'b0, s5_norm[27:4]} + {24'd0, s5_norm[3] & ((|s5_norm[2:0]) | s5_norm[4])};
        s6_exp  <= s5_exp;
        s6_sign <= s5_sign; s6_zero <= s5_zero; s6_nan <= s5_nan; s6_inf <= s5_inf; s6_inf_sign <= s5_inf_sign;
        // ---- 7: pack ----
        begin
            logic [9:0]  e;
            logic [22:0] m;
            if (s6_mant[24]) begin e = s6_exp + 10'd1; m = s6_mant[23:1]; end
            else             begin e = s6_exp;         m = s6_mant[22:0]; end
            if (s6_nan)                      r <= 32'h0000_0000;
            else if (s6_inf)                 r <= {s6_inf_sign, 8'hFF, 23'd0};
            else if (s6_zero)                r <= 32'h0000_0000;                 // exact zero: +0 under RNE
            else if ($signed(e) >= 10'sd255) r <= {s6_sign, 8'hFF, 23'd0};
            else if ($signed(e) <= 10'sd0)   r <= 32'h0000_0000;                 // FTZ
            else                             r <= {s6_sign, e[7:0], m};
        end
    end
endmodule
