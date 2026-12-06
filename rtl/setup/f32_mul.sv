// f32_mul.sv - binary32 multiply (SPEC §2: RNE, FTZ/DAZ, no FMA, NaN -> +0)
//
// Five stages, one result per clock:
//   1 unpack, specials (zero, inf, subnormal-as-zero)
//   2 24 x 24 significand product (one 27x27 DSP block, registered alone)
//   3 normalize by the product's top bit, exponent sum, guard/sticky
//   4 round to nearest even (24-bit increment), renormalize on carry
//   5 pack, overflow to inf, underflow to +0, special cases
// Matches model/pinedra/f32.py bit for bit: results that IEEE would make
// NaN are +0; zero and subnormal results are +0 (no signed zeros);
// infinities keep their sign.

module f32_mul (
    input  logic        clk,
    input  logic [31:0] a, b,
    output logic [31:0] r
);
    // stage 1
    logic        s1_sign, s1_zero, s1_inf, s1_nan;
    logic [9:0]  s1_exp;          // ea + eb (biased twice)
    logic [23:0] s1_ma, s1_mb;
    // stage 2
    logic        s2_sign, s2_zero, s2_inf, s2_nan;
    logic [9:0]  s2_exp;
    logic [47:0] s2_prod;
    // stage 3
    logic        s3_sign, s3_zero, s3_inf, s3_nan;
    logic [10:0] s3_exp;          // signed-ish: ea + eb - 127 + norm
    logic [23:0] s3_mant;         // 1.xxx, 24 bits
    logic        s3_guard, s3_sticky;
    // stage 4
    logic        s4_sign, s4_zero, s4_inf, s4_nan;
    logic [10:0] s4_exp;
    logic [24:0] s4_mant;         // after increment, may carry into bit 24

    wire a_zero = (a[30:23] == 8'd0);               // zero or subnormal: treated as zero (DAZ)
    wire b_zero = (b[30:23] == 8'd0);
    wire a_inf  = (a[30:23] == 8'hFF) && (a[22:0] == 23'd0);
    wire b_inf  = (b[30:23] == 8'hFF) && (b[22:0] == 23'd0);
    wire a_nan  = (a[30:23] == 8'hFF) && (a[22:0] != 23'd0);
    wire b_nan  = (b[30:23] == 8'hFF) && (b[22:0] != 23'd0);

    always_ff @(posedge clk) begin
        // ---- 1 ----
        s1_sign <= a[31] ^ b[31];
        s1_nan  <= a_nan | b_nan | (a_inf & b_zero) | (b_inf & a_zero);
        s1_inf  <= (a_inf | b_inf);
        s1_zero <= a_zero | b_zero;
        s1_exp  <= {2'b00, a[30:23]} + {2'b00, b[30:23]};
        s1_ma   <= {1'b1, a[22:0]};
        s1_mb   <= {1'b1, b[22:0]};
        // ---- 2: product alone ----
        s2_prod <= s1_ma * s1_mb;
        s2_sign <= s1_sign; s2_zero <= s1_zero; s2_inf <= s1_inf; s2_nan <= s1_nan; s2_exp <= s1_exp;
        // ---- 3: normalize ----
        if (s2_prod[47]) begin
            s3_mant   <= s2_prod[47:24];
            s3_guard  <= s2_prod[23];
            s3_sticky <= |s2_prod[22:0];
            s3_exp    <= {1'b0, s2_exp} - 11'd127 + 11'd1;
        end else begin
            s3_mant   <= s2_prod[46:23];
            s3_guard  <= s2_prod[22];
            s3_sticky <= |s2_prod[21:0];
            s3_exp    <= {1'b0, s2_exp} - 11'd127;
        end
        s3_sign <= s2_sign; s3_zero <= s2_zero; s3_inf <= s2_inf; s3_nan <= s2_nan;
        // ---- 4: round to nearest even ----
        s4_mant <= {1'b0, s3_mant} + {24'd0, s3_guard & (s3_sticky | s3_mant[0])};
        s4_exp  <= s3_exp;
        s4_sign <= s3_sign; s4_zero <= s3_zero; s4_inf <= s3_inf; s4_nan <= s3_nan;
        // ---- 5: pack ----
        begin
            logic [10:0] e;
            logic [22:0] m;
            if (s4_mant[24]) begin e = s4_exp + 11'd1; m = s4_mant[23:1]; end
            else             begin e = s4_exp;         m = s4_mant[22:0]; end
            if (s4_nan)                      r <= 32'h0000_0000;
            else if (s4_inf)                 r <= {s4_sign, 8'hFF, 23'd0};
            else if (s4_zero)                r <= 32'h0000_0000;                 // zeros carry no sign
            else if ($signed(e) >= 11'sd255) r <= {s4_sign, 8'hFF, 23'd0};       // overflow
            else if ($signed(e) <= 11'sd0)   r <= 32'h0000_0000;                 // underflow: FTZ to +0
            else                             r <= {s4_sign, e[7:0], m};
        end
    end
endmodule
