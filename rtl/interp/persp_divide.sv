// persp_divide.sv - Perspective division of one pixel (SPEC §9.6, §9.7 at
// 27 bits, D17; TIMING.md §3.5)
//
// Input per pixel: the mantissas of the W plane, NT texture-coordinate planes
// and NC color/fog planes as {sign, 27-bit magnitude} = SATS_28(P >> 5)
// (SPEC §9.6; the stepper, rtl/raster/quad_planes.sv, computes them), plus
// the per-record shift constants in the form the shifters use:
//   m_t = 68 - E_s + E_w   (texture coordinates: q = (prod << 32) >> (m_t - k))
//   m_c = 61 - E_c + E_w   (colors:  t = (prod << 10) >> (m_c - k))
// i.e. the model's sh = k + E_s - E_w - 36 becomes a right shift by 32 - sh of
// the product extended by 32 zero bits, and sh + 1 = k + E_c - E_w - 51 a
// right shift by 10 - (sh + 1) of the product extended by 10 bits.
// Output: NT texture coordinates in S16.16 and NC UNORM8 values, exactly as
// model/pinedra/interp.py computes them:
//   w'  = SATU_27(P_w >> 5) (0 for a negative W)     a' = SATS_28(P_a >> 5)
//   (k, r) = reciprocal(w')                  r = recip27(w' << k), 12 stages
//   prod = |a'| * r                          one 27x27 unsigned DSP product
//   s16  = SAT_32( sign * floor(prod * 2^(k + E_s - E_w - 36)) )
//   c8   = SATU_8( (floor(prod * 2^(k + E_c - E_w - 51)) + 1) >> 1 ),  0 if a' <= 0
//   w' == 0 gives 0 everywhere.
// One pixel per clock, 17 clocks from valid_in to valid_out. The attribute
// mantissas wait for the reciprocal in a RAM delay.

module persp_divide #(
    parameter int NT = 4,
    parameter int NC = 5
) (
    input  logic        clk,
    input  logic        valid_in,
    input  logic [27:0] p_w,                 // {sign, magnitude}
    input  logic [27:0] p_t [NT],
    input  logic [27:0] p_c [NC],
    input  logic signed [7:0]  d_t [NT],     // m_t per attribute (see above)
    input  logic signed [7:0]  d_c [NC],     // m_c per attribute
    output logic        valid_out,
    output logic signed [31:0] s16 [NT],
    output logic [7:0]  c8 [NC]
);
    localparam int NA = NT + NC;        // attributes
    localparam int RL = 13;             // recip27 latency from w_in to r_out (registers)

    // ---------------- reciprocal (12 stages) and delay line ----------------
    logic [4:0]  k_r;
    logic [26:0] r_r;
    logic        zero_r, v_r;
    recip27 u_recip (.clk(clk), .w_in(p_w[27] ? 27'd0 : p_w[26:0]), .valid_in(valid_in), .k_out(k_r), .r_out(r_r),
                     .zero_out(zero_r), .valid_out(v_r));

    // the attributes wait for the reciprocal in a RAM delay (TIMING.md: no long flip-flop lines)
    logic        neg_dl [NA];
    logic [26:0] mag_dl [NA];
    logic signed [7:0] d_dl [NA];
    logic [36*NA-1:0] dl_in, dl_out;
    always_comb for (int i = 0; i < NA; i++) begin
        dl_in[36*i +: 36] = (i < NT) ? {p_t[i][27], d_t[i], p_t[i][26:0]} : {p_c[i - NT][27], d_c[i - NT], p_c[i - NT][26:0]};
        {neg_dl[i], d_dl[i], mag_dl[i]} = dl_out[36*i +: 36];
    end
    delay_ram #(.W(36 * NA), .D(RL)) u_dl (.clk(clk), .din(dl_in), .dout(dl_out));

    // ---------------- stage P: products and shift amounts ----------------
    // m = d - k is the right-shift amount of the extended product (clamped to
    // 127: any amount of 86 or more gives zero). Overflow is decided from the
    // product's leading zeros next stage.
    logic        vP, zeroP;
    logic        negP [NA];
    logic [53:0] prodP [NA];
    logic [6:0]  mP [NA];
    always_ff @(posedge clk) begin
        vP <= v_r; zeroP <= zero_r;
        for (int i = 0; i < NA; i++) begin
            logic signed [9:0] m;
            m = 10'(d_dl[i]) - 10'(signed'({5'd0, k_r}));
            prodP[i] <= mag_dl[i] * r_r;
            mP[i]    <= (m < 10'sd0) ? 7'd0 : (m > 10'sd127) ? 7'd127 : 7'(m);
            negP[i]  <= neg_dl[i];
        end
    end

    // ---------------- stage S1: coarse shift (multiples of 8), leading zeros ----------------
    // texcoords: window of 32 + 7 bits of (prod << 32) >> 8*j; colors: window of 10 + 7 bits of (prod << 10) >> 8*j
    logic        vS1, zeroS1;
    logic        negS1 [NA];
    logic [2:0]  fineS1 [NA];
    logic [6:0]  mS1 [NA];
    logic [5:0]  lzS1 [NA];
    logic [38:0] wtS1 [NT];
    logic [16:0] wcS1 [NC];

    function automatic logic [5:0] clz54(input logic [53:0] v);
        for (int i = 53; i >= 0; i--)
            if (v[i]) return 6'(53 - i);
        return 6'd54;
    endfunction

    always_ff @(posedge clk) begin
        vS1 <= vP; zeroS1 <= zeroP;
        for (int i = 0; i < NA; i++) begin
            negS1[i]  <= negP[i];
            fineS1[i] <= mP[i][2:0];
            mS1[i]    <= mP[i];
            lzS1[i]   <= clz54(prodP[i]);
        end
        for (int i = 0; i < NT; i++) begin
            logic [85:0] v;
            logic [85:0] sh;
            v  = {prodP[i], 32'd0};
            sh = v >> {mP[i][6:3], 3'b000};
            wtS1[i] <= sh[38:0];
        end
        for (int i = 0; i < NC; i++) begin
            logic [63:0] v;
            logic [63:0] sh;
            v  = {prodP[NT + i], 10'd0};
            sh = v >> {mP[NT + i][6:3], 3'b000};
            wcS1[i] <= sh[16:0];
        end
    end

    // ---------------- stage S2: fine shift, overflow from the leading zeros ----------------
    logic        vS2, zeroS2;
    logic        negS2 [NA];
    logic [31:0] qS2 [NT];
    logic        ovfS2 [NT];
    logic [9:0]  tS2 [NC];
    logic        tovfS2 [NC];
    always_ff @(posedge clk) begin
        vS2 <= vS1; zeroS2 <= zeroS1;
        for (int i = 0; i < NA; i++) negS2[i] <= negS1[i];
        for (int i = 0; i < NT; i++) begin
            logic [38:0] f;
            f = wtS1[i] >> fineS1[i];
            qS2[i]   <= f[31:0];
            // q = (prod << 32) >> m has 86 - lz - m bits; q >= 2^31 <=> lz + m < 55 (and prod != 0)
            ovfS2[i] <= (lzS1[i] != 6'd54) && (({1'b0, lzS1[i]} + {1'b0, mS1[i]}) < 8'd55);
        end
        for (int i = 0; i < NC; i++) begin
            logic [16:0] f;
            f = wcS1[i] >> fineS1[NT + i];
            tS2[i]    <= f[9:0];
            // t = (prod << 10) >> m has 64 - lz - m bits; t >= 2^10 <=> lz + m < 54 (and prod != 0)
            tovfS2[i] <= (lzS1[NT + i] != 6'd54) && (({1'b0, lzS1[NT + i]} + {1'b0, mS1[NT + i]}) < 8'd54);
        end
    end

    // ---------------- stage S3: sign, saturate, output ----------------
    always_ff @(posedge clk) begin
        valid_out <= vS2;
        for (int i = 0; i < NT; i++) begin
            if (zeroS2)                 s16[i] <= 32'sd0;
            else if (ovfS2[i])          s16[i] <= negS2[i] ? 32'sh8000_0000 : 32'sh7FFF_FFFF;
            else                        s16[i] <= negS2[i] ? -$signed({1'b0, qS2[i][30:0]}) : $signed({1'b0, qS2[i][30:0]});
        end
        for (int i = 0; i < NC; i++) begin
            logic [10:0] v;
            v = ({1'b0, tS2[i]} + 11'd1) >> 1;
            if (zeroS2 || negS2[NT + i])       c8[i] <= 8'd0;
            else if (tovfS2[i] || v > 11'd255) c8[i] <= 8'd255;
            else                               c8[i] <= v[7:0];
        end
    end
endmodule
