// recip27.sv - Reciprocal unit (SPEC §9.7.1 at 27 bits, D17; TIMING.md §3.5)
//
// Fully pipelined, one operand per clock. Input: the U1.26 mantissa w' of
// 1/w (27 bits, may be zero). Output, NUM_STAGES clocks later: k (leading
// zeros of w'), r = recip(w' << k) as U1.26, and a zero flag for w' == 0.
//
//   m   = w' << k                         bit 26 set, U1.26 in [1, 2)
//   idx = (m >> 18) & 0xFF
//   r0  = RECIP_TABLE[idx]                U1.16, 17 bits
//   e   = (m * r0) >> 16                  U2.26
//   r1  = (r0 * (2^27 - e)) >> 16         U1.26
//   e2  = (m * r1) >> 26                  U2.26
//   r   = (r1 * (2^27 - e2)) >> 26        U1.26, then min(r, 2^27 - 1)
//
// Every product is at most 27 x 27 bits and lands in a register and nothing
// else (rule 4); the subtractions and the saturation are their own stages.
// Stage plan (s = cycle after the input register):
//   0 input register        1 leading-zero count     2 normalize (shift)
//   3 ROM address register  4 ROM data register       5 e = m*r0
//   6 t1 = 2^27 - e         7 r1 = r0*t1              8 e2 = m*r1
//   9 t2 = 2^27 - e2       10 r = r1*t2              11 saturate -> output

module recip27 (
    input  logic        clk,
    input  logic [26:0] w_in,
    input  logic        valid_in,
    output logic [4:0]  k_out,
    output logic [26:0] r_out,
    output logic        zero_out,       // w' == 0: the consumer produces 0 (SPEC §9.7)
    output logic        valid_out
);
    // leading zeros of a 27-bit value (27 for zero)
    function automatic logic [4:0] clz27(input logic [26:0] v);
        for (int i = 26; i >= 0; i--)
            if (v[i]) return 5'(26 - i);
        return 5'd27;
    endfunction

    logic [26:0] w0, w1;
    logic [4:0]  k1, k2, k3, k4, k5, k6, k7, k8, k9, k10, k11;
    logic        z1, z2, z3, z4, z5, z6, z7, z8, z9, z10, z11;
    logic        v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11;
    logic [26:0] m2, m3, m4, m5, m6, m7, m8;
    logic [7:0]  idx3;
    logic [16:0] r0_4, r0_5, r0_6;
    logic [43:0] p_e;        // m * r0: 27 x 17
    logic [26:0] t1_6;       // 2^27 - e, 27 bits (e > 2^26 always)
    logic [43:0] p_r1;       // r0 * t1
    logic [26:0] r1_8, r1_9, r1_10;
    logic [53:0] p_e2;       // m * r1: 27 x 27
    logic [26:0] t2_9;
    logic [53:0] p_r;        // r1 * t2
    logic [27:0] r_11;

    recip_table table_inst (.clk(clk), .idx(idx3), .r0(r0_4));

    always_ff @(posedge clk) begin
        // 0: input register
        w0 <= w_in; v0 <= valid_in;
        // 1: leading-zero count
        w1 <= w0; k1 <= clz27(w0); z1 <= (w0 == 27'd0); v1 <= v0;
        // 2: normalize
        m2 <= w1 << k1; k2 <= k1; z2 <= z1; v2 <= v1;
        // 3: ROM address
        idx3 <= m2[25:18]; m3 <= m2; k3 <= k2; z3 <= z2; v3 <= v2;
        // 4: ROM data arrives in r0_4 (registered inside recip_table)
        m4 <= m3; k4 <= k3; z4 <= z3; v4 <= v3;
        // 5: e = m * r0 (product register)
        p_e <= m4 * r0_4; r0_5 <= r0_4; m5 <= m4; k5 <= k4; z5 <= z4; v5 <= v4;
        // 6: t1 = 2^27 - (p_e >> 16)
        t1_6 <= 27'((28'd1 << 27) - p_e[43:16]);
        r0_6 <= r0_5; m6 <= m5; k6 <= k5; z6 <= z5; v6 <= v5;
        // 7: r1 = (r0 * t1) >> 16
        p_r1 <= r0_6 * t1_6; m7 <= m6; k7 <= k6; z7 <= z6; v7 <= v6;
        // 8: e2 = (m * r1) >> 26 — r1 taken from the product register
        r1_8 <= p_r1[42:16]; m8 <= m7; k8 <= k7; z8 <= z7; v8 <= v7;
        // 9: product m * r1
        p_e2 <= m8 * r1_8; r1_9 <= r1_8; k9 <= k8; z9 <= z8; v9 <= v8;
        // 10: t2 = 2^27 - e2 (e2 = p_e2 >> 26)
        t2_9 <= 27'((28'd1 << 27) - p_e2[53:26]);
        r1_10 <= r1_9; k10 <= k9; z10 <= z9; v10 <= v9;
        // 11: r = (r1 * t2) >> 26
        p_r <= r1_10 * t2_9; k11 <= k10; z11 <= z10; v11 <= v10;
        // 12: saturate and output
        r_out     <= (p_r[53:26] > 28'h7FFFFFF) ? 27'h7FFFFFF : p_r[52:26];
        k_out     <= k11;
        zero_out  <= z11;
        valid_out <= v11;
    end
endmodule
