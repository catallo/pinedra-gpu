// The perspective division of one varying of one pixel (SPEC_ES2 §4): four components to f24, one varying a clock.
// Bit-exact with quotient() in model/pinedra/es2/interp.py.
//
//   w' = 0 if negative                 (k, r) = recip27(w')       the GL core's reciprocal
//   p  = |a'| * r                      54 bits, one DSP block for each component
//   result = p * 2^(k - 52 + E_a - E_w), rounded half up to 17 bits; 0 where w' is 0 or the exponent is too small,
//            the largest f24 where it is too large
// With `whole` the quotient is a' * 2^E_a itself, rounded likewise: for gl_FragCoord.
// The inputs are the mantissas that the GL core's divider takes: {sign, 27-bit magnitude} = SATS_28(P >> 5).
// 19 clocks from valid_in to valid_out. Not stallable.
module varying_div (
    input  logic        clk,
    input  logic        valid_in,
    input  logic        whole,
    input  logic [27:0] p_w,
    input  logic [27:0] p_a [4],
    input  logic signed [9:0] d_e [4],          // E_a - E_w
    output logic        valid_out,
    output logic [3:0][23:0] v
);
    localparam int RL = 13;                     // recip27, from its input to its outputs

    logic [4:0] k; logic [26:0] r; logic zr, vr;
    recip27 u_recip (.clk(clk), .w_in(p_w[27] ? 27'd0 : p_w[26:0]), .valid_in(valid_in), .k_out(k), .r_out(r),
                     .zero_out(zr), .valid_out(vr));

    // the components wait for the reciprocal in a RAM
    logic [152:0] wait_in, wait_out;
    assign wait_in[152] = whole;
    always_comb for (int i = 0; i < 4; i++) wait_in[38*i +: 38] = {d_e[i], p_a[i]};
    delay_ram #(.W(153), .D(RL)) u_wait (.clk(clk), .din(wait_in), .dout(wait_out));

    // a whole number: the reciprocal is 2^26, and k takes it out again
    logic wh; logic [26:0] r1; logic [4:0] k1;
    assign wh = wait_out[152];
    assign r1 = wh ? 27'h400_0000 : r;
    assign k1 = wh ? 5'd26 : k;

    logic [4:0] val, zero;                      // beside the five stages below
    always_ff @(posedge clk) begin
        val <= {val[3:0], vr}; zero <= {zero[3:0], zr && !wh};
        valid_out <= val[4];
    end

    function automatic logic [5:0] clz54(input logic [53:0] x);
        clz54 = 6'd54;
        for (int i = 0; i < 54; i++) if (x[i]) clz54 = 6'(53 - i);
    endfunction

    genvar n;
    generate for (n = 0; n < 4; n = n + 1) begin : c
        logic [27:0] a; logic signed [9:0] de;
        assign {de, a} = wait_out[38*n +: 38];
        // 1: product, and the exponent it has without leading zeros
        logic [53:0] p1; logic signed [10:0] e1; logic s1;
        // 2: leading zeros
        logic [53:0] p2; logic signed [10:0] e2; logic s2; logic [5:0] lz2;
        // 3, 4: shifted to the top, first by eights; 18 bits are enough
        logic [24:0] m3; logic signed [10:0] e3; logic s3; logic [2:0] lz3;
        logic [17:0] m4; logic signed [10:0] e4; logic s4;
        // 5: rounded
        logic [17:0] m5; logic signed [10:0] e5; logic s5, z5;
        logic [53:0] by8;
        assign by8 = p2 << {lz2[5:3], 3'd0};
        logic [17:0] m4s;
        assign m4s = 18'((m3 << lz3) >> 7);
        always_ff @(posedge clk) begin
            p1 <= a[26:0] * r1; e1 <= 11'sd64 + 11'(de) + $signed({6'd0, k1}); s1 <= a[27];
            p2 <= p1; e2 <= e1; s2 <= s1; lz2 <= clz54(p1);
            m3 <= by8[53:29]; e3 <= e2 - $signed({5'd0, lz2}); s3 <= s2; lz3 <= lz2[2:0];
            m4 <= m4s; e4 <= e3; s4 <= s3;
            m5 <= {1'b0, m4[17:1]} + {17'd0, m4[0]}; e5 <= e4; s5 <= s4; z5 <= !m4[17];
        end
        logic signed [10:0] e;
        assign e = e5 + $signed({10'd0, m5[17]});
        always_ff @(posedge clk)
            if (zero[4] || z5 || e <= 11'sd0) v[n] <= 24'd0;
            else if (e > 11'sd127)            v[n] <= {s5, 23'h7FFFFF};
            else                              v[n] <= {s5, e[6:0], m5[15:0]};
    end endgenerate
endmodule
