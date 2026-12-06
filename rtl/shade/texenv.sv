// texenv.sv - Texture environment of one stage for one pixel per clock
// (SPEC §9.9.1, §9.9.2; model/pinedra/texenv.py)
//
// All fixed modes are COMBINE configurations (texenv_cfg below translates
// mode and base class once per state), so one datapath serves everything:
//   per channel  a0, a1, a2 = operand(op, source(src))       sources: texel,
//                constant, primary color, previous color
//   function     REPLACE a0 | MODULATE RND(a0 a1 / 255) | ADD a0 + a1 |
//                ADD_SIGNED a0 + a1 - 128 | INTERPOLATE a1 + RND((a0 - a1) a2 / 255) |
//                SUBTRACT a0 - a1 | DOT3 RND(4 sum (a0c - 128)(a1c - 128) / 255)
//   then         SATU_8(result << scale)
// RND rounds to nearest (no ties: 255 is odd); on a magnitude m <= 255^2 it is
// ((m + 128) + ((m + 128) >> 8)) >> 8, for the DOT3 sum (m <= 196,608)
// ((m + 127) * 0x40405) >> 26 (both checked exhaustively against
// div255_round). One DSP product per channel, one for the DOT3 divide.
//
// Pipeline: 1 operands, 2 product operands, 3 products, 4 magnitudes and the
// DOT3 partial sum, 5 rounding, 6 DOT3 divide and result, 7 scale and saturate.
//

module texenv (
    input  logic        clk,
    input  logic        valid_in,
    input  logic [31:0] ct, cc, cf, cp,      // texel, constant, primary, previous (r in [7:0])
    input  logic [21:0] cfg_rgb,             // combine fields as in TEXENVn_COMBINE_RGB [21:0]
    input  logic [21:0] cfg_a,               // ... and _A
    output logic        valid_out,
    output logic [31:0] result
);
    // ------------------------------------------------------------------ fields
    wire [2:0] fa0 = cfg_a[2:0];
    wire [2:0] fr = cfg_rgb[2:0];
    wire [2:0] fa = (fa0 >= 3'd6) ? 3'd0 : fa0;   // DOT3 on alpha: REPLACE (model)
    wire [1:0] scr = cfg_rgb[5:4], sca = cfg_a[5:4];

    function automatic logic [31:0] src(input logic [1:0] s, input logic [31:0] t, c, f, p);
        case (s) 2'd0: return t; 2'd1: return c; 2'd2: return f; default: return p; endcase
    endfunction
    function automatic logic [7:0] opnd(input logic [1:0] op, input logic [31:0] v, input int ch);
        logic [7:0] x;
        x = op[1] ? v[31:24] : v[8*ch +: 8];
        return op[0] ? 8'(255 - x) : x;
    endfunction

    // ------------------------------------------------------------------ 1: operands
    logic        v1;
    logic [7:0]  a0 [4], a1 [4], a2 [4];
    logic [2:0]  f1 [4];
    logic [1:0]  s1 [4];
    logic        dot1, dota1;
    always_ff @(posedge clk) begin
        v1 <= valid_in;
        for (int ch = 0; ch < 4; ch++) begin
            logic [21:0] g;
            g = (ch == 3) ? cfg_a : cfg_rgb;
            if (ch == 3) begin
                // alpha operands take the alpha channel whatever the operand code
                a0[ch] <= opnd({1'b1, g[16]}, src(g[9:8],  ct, cc, cf, cp), 3);
                a1[ch] <= opnd({1'b1, g[18]}, src(g[11:10], ct, cc, cf, cp), 3);
                a2[ch] <= opnd({1'b1, g[20]}, src(g[13:12], ct, cc, cf, cp), 3);
            end else begin
                a0[ch] <= opnd(g[17:16], src(g[9:8],  ct, cc, cf, cp), ch);
                a1[ch] <= opnd(g[19:18], src(g[11:10], ct, cc, cf, cp), ch);
                a2[ch] <= opnd(g[21:20], src(g[13:12], ct, cc, cf, cp), ch);
            end
            f1[ch] <= (ch == 3) ? fa : fr;
            s1[ch] <= (ch == 3 && fr != 3'd7) ? sca : scr;     // DOT3_RGBA: alpha is the scaled RGB dot
        end
        dot1  <= fr >= 3'd6;
        dota1 <= fr == 3'd7;
    end

    // ------------------------------------------------------------------ 2: product operands
    logic        v2, dot2, dota2;
    logic signed [9:0] x2 [4], y2 [4];
    logic signed [10:0] lin2 [4];            // result of the functions without a product
    logic [7:0]  base2 [4];                  // INTERPOLATE adds a1
    logic [1:0]  kind2 [4];                  // 0: lin, 1: product rounded, 2: base + product rounded
    logic [1:0]  s2 [4];
    always_ff @(posedge clk) begin
        v2 <= v1; dot2 <= dot1; dota2 <= dota1;
        for (int ch = 0; ch < 4; ch++) begin
            logic signed [10:0] e0, e1;
            e0 = {3'b000, a0[ch]}; e1 = {3'b000, a1[ch]};
            s2[ch] <= s1[ch];
            base2[ch] <= a1[ch];
            x2[ch] <= 10'(e0); y2[ch] <= 10'(e1);
            kind2[ch] <= 2'd0;
            case (f1[ch])
                3'd0: lin2[ch] <= e0;
                3'd1: kind2[ch] <= 2'd1;
                3'd2: lin2[ch] <= e0 + e1;
                3'd3: lin2[ch] <= e0 + e1 - 11'sd128;
                3'd4: begin x2[ch] <= 10'(e0 - e1); y2[ch] <= {2'b00, a2[ch]}; kind2[ch] <= 2'd2; end
                3'd5: lin2[ch] <= e0 - e1;
                default: begin x2[ch] <= 10'(e0 - 11'sd128); y2[ch] <= 10'(e1 - 11'sd128); end   // DOT3
            endcase
        end
    end

    // ------------------------------------------------------------------ 3: products (DSP, registered alone)
    logic        v3, dot3, dota3;
    logic signed [19:0] p3 [4];
    logic signed [10:0] lin3 [4];
    logic [7:0]  base3 [4];
    logic [1:0]  kind3 [4], s3 [4];
    always_ff @(posedge clk) begin
        v3 <= v2; dot3 <= dot2; dota3 <= dota2;
        for (int ch = 0; ch < 4; ch++) begin
            p3[ch] <= x2[ch] * y2[ch];
            lin3[ch] <= lin2[ch]; base3[ch] <= base2[ch]; kind3[ch] <= kind2[ch]; s3[ch] <= s2[ch];
        end
    end

    // ------------------------------------------------------------------ 4: magnitudes, DOT3 partial sum
    logic        v4, dot4, dota4;
    logic [16:0] t4 [4];                     // |P| + 128
    logic        n4 [4];
    logic signed [20:0] d01, d2;
    logic signed [10:0] lin4 [4];
    logic [7:0]  base4 [4];
    logic [1:0]  kind4 [4], s4 [4];
    always_ff @(posedge clk) begin
        v4 <= v3; dot4 <= dot3; dota4 <= dota3;
        for (int ch = 0; ch < 4; ch++) begin
            logic [19:0] m;
            m = p3[ch][19] ? 20'(-p3[ch]) : 20'(p3[ch]);
            t4[ch] <= 17'(m[16:0] + 17'd128);
            n4[ch] <= p3[ch][19];
            lin4[ch] <= lin3[ch]; base4[ch] <= base3[ch]; kind4[ch] <= kind3[ch]; s4[ch] <= s3[ch];
        end
        d01 <= 21'(p3[0]) + 21'(p3[1]);
        d2  <= 21'(p3[2]);
    end

    // ------------------------------------------------------------------ 5: rounding; DOT3 sum
    logic        v5, dot5, dota5;
    logic [8:0]  q5 [4];
    logic        n5 [4];
    logic [18:0] dm5;                        // 4 |d| + 127
    logic        dn5;
    logic signed [10:0] lin5 [4];
    logic [7:0]  base5 [4];
    logic [1:0]  kind5 [4], s5 [4];
    always_ff @(posedge clk) begin
        logic signed [20:0] d;
        v5 <= v4; dot5 <= dot4; dota5 <= dota4;
        for (int ch = 0; ch < 4; ch++) begin
            q5[ch] <= 9'((t4[ch] + (t4[ch] >> 8)) >> 8);
            n5[ch] <= n4[ch];
            lin5[ch] <= lin4[ch]; base5[ch] <= base4[ch]; kind5[ch] <= kind4[ch]; s5[ch] <= s4[ch];
        end
        d = d01 + d2;
        dn5 <= d[20];
        dm5 <= 19'({(d[20] ? 21'(-d) : d), 2'b00} + 23'd127);
    end

    // ------------------------------------------------------------------ 6: DOT3 divide (DSP), results
    logic        v6, dot6, dota6;
    logic [37:0] dq6;
    logic        dn6;
    logic signed [10:0] r6 [4];
    logic [1:0]  s6 [4];
    always_ff @(posedge clk) begin
        v6 <= v5; dot6 <= dot5; dota6 <= dota5;
        dq6 <= dm5 * 19'h40405;
        dn6 <= dn5;
        for (int ch = 0; ch < 4; ch++) begin
            logic signed [10:0] q;
            q = n5[ch] ? -(11'(q5[ch])) : 11'(q5[ch]);
            case (kind5[ch])
                2'd0: r6[ch] <= lin5[ch];
                2'd1: r6[ch] <= q;
                default: r6[ch] <= 11'({3'b000, base5[ch]}) + q;
            endcase
            s6[ch] <= s5[ch];
        end
    end

    // ------------------------------------------------------------------ 7: scale, saturate
    function automatic logic [7:0] sat(input logic signed [13:0] v);
        return (v < 0) ? 8'd0 : (v > 14'sd255) ? 8'd255 : v[7:0];
    endfunction
    always_ff @(posedge clk) begin
        logic signed [13:0] dres;
        logic [7:0] o [4];
        valid_out <= v6;
        dres = dn6 ? -(14'(dq6[37:26])) : 14'(dq6[37:26]);
        for (int ch = 0; ch < 4; ch++) begin
            logic signed [13:0] v;
            v = (dot6 && ch < 3) || (dota6 && ch == 3) ? dres : 14'(r6[ch]);
            o[ch] = sat(v <<< s6[ch]);
        end
        result <= {o[3], o[2], o[1], o[0]};
    end
endmodule


// texenv_cfg - The fixed modes of SPEC §9.9.1 as COMBINE configurations,
// per texture base class; COMBINE (mode 5) passes the registers through.
module texenv_cfg (
    input  logic        clk,
    input  logic [2:0]  mode,                // TEXENVn [2:0]
    input  logic [2:0]  cls,                 // base class: 0 RGBA, 1 RGB, 2 L, 3 LA, 4 A
    input  logic [21:0] comb_rgb, comb_a,
    output logic [21:0] cfg_rgb, cfg_a
);
    // field packers: {op2, op1, op0, 2'b0, src2, src1, src0, 2'b0, scale, 1'b0, func}
    function automatic logic [21:0] pk(input logic [2:0] f, input logic [1:0] s0, s1, s2,
                                       input logic [1:0] o0, o1, o2);
        return {o2, o1, o0, 2'b00, s2, s1, s0, 2'b00, 2'b00, 1'b0, f};
    endfunction
    localparam logic [1:0] T = 2'd0, C = 2'd1, P = 2'd3;          // sources
    localparam logic [1:0] COL = 2'd0, ONEMC = 2'd1, ALP = 2'd2;   // operands
    localparam logic [2:0] REP = 3'd0, MOD = 3'd1, ADD = 3'd2, INTERP = 3'd4;

    always_ff @(posedge clk) begin
        logic has_color, has_alpha;
        has_color = (cls != 3'd4);
        has_alpha = (cls == 3'd0) || (cls == 3'd3) || (cls == 3'd4);
        case (mode)
            3'd0: begin    // REPLACE
                cfg_rgb <= has_color ? pk(REP, T, T, T, COL, COL, COL) : pk(REP, P, P, P, COL, COL, COL);
                cfg_a   <= has_alpha ? pk(REP, T, T, T, ALP, ALP, ALP) : pk(REP, P, P, P, ALP, ALP, ALP);
            end
            3'd1: begin    // MODULATE
                cfg_rgb <= has_color ? pk(MOD, P, T, T, COL, COL, COL) : pk(REP, P, P, P, COL, COL, COL);
                cfg_a   <= has_alpha ? pk(MOD, P, T, T, ALP, ALP, ALP) : pk(REP, P, P, P, ALP, ALP, ALP);
            end
            3'd2: begin    // DECAL: RGBA interpolates by the texel alpha, RGB replaces, others pass
                cfg_rgb <= (cls == 3'd0) ? pk(INTERP, T, P, T, COL, COL, ALP) :
                           (cls == 3'd1) ? pk(REP, T, T, T, COL, COL, COL) : pk(REP, P, P, P, COL, COL, COL);
                cfg_a   <= pk(REP, P, P, P, ALP, ALP, ALP);
            end
            3'd3: begin    // BLEND: Cp (1 - Ct) + Cc Ct
                cfg_rgb <= has_color ? pk(INTERP, C, P, T, COL, COL, COL) : pk(REP, P, P, P, COL, COL, COL);
                cfg_a   <= has_alpha ? pk(MOD, P, T, T, ALP, ALP, ALP) : pk(REP, P, P, P, ALP, ALP, ALP);
            end
            3'd4: begin    // ADD
                cfg_rgb <= has_color ? pk(ADD, P, T, T, COL, COL, COL) : pk(REP, P, P, P, COL, COL, COL);
                cfg_a   <= has_alpha ? pk(MOD, P, T, T, ALP, ALP, ALP) : pk(REP, P, P, P, ALP, ALP, ALP);
            end
            default: begin // COMBINE
                cfg_rgb <= comb_rgb;
                cfg_a   <= comb_a;
            end
        endcase
    end
endmodule
