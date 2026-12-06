// fog_alpha.sv - Fog and alpha test of one pixel (SPEC §9.9; model/pinedra/
// texenv.py apply_fog and alpha_test).
//
//   fog (FOG[0]):  c' = lerp8(fog_color, c, f) for r, g, b; alpha unchanged
//                  lerp8(x, z, y) = x + sign(t) * ((|t| + 127) div 255),  t = (z - x) * y
//                  with (u div 255) = (u + (u >> 8) + 1) >> 8 for u <= 65152 (exact)
//   alpha test (ALPHA_TEST[0]): keep iff compare(func, alpha, ref)
// Three stages: difference and sign, 8x8 products (ALMs), rounding and add.
// The state (FOG, FOG_COLOR, ALPHA_TEST) is read from a four-entry slot table
// by the pixel's slot number.

module fog_alpha (
    input  logic        clk,
    // slot table
    input  logic        st_wr,
    input  logic [1:0]  st_slot,
    input  logic [31:0] st_fog,              // FOG: [0] enable
    input  logic [31:0] st_fog_color,        // r in the low byte
    input  logic [31:0] st_alpha_test,       // [0] enable, [3:1] func, [15:8] ref
    // pixel
    input  logic        in_valid,
    input  logic [31:0] in_color,            // RGBA8, r in the low byte
    input  logic [7:0]  in_fog,              // fog factor f (255 = no fog)
    input  logic [1:0]  in_slot,
    output logic        out_valid,           // pixel survives the alpha test
    output logic [31:0] out_color
);
    typedef struct packed {
        logic       fog_en;
        logic [23:0] fog_color;
        logic       t2;                     // a second fog table (FOG[1]), unused here
        logic       at_en;
        logic [2:0] at_func;
        logic [7:0] at_ref;
    } st_t;
    st_t slots [4];
    always_ff @(posedge clk) begin
        if (st_wr) begin
            slots[st_slot].fog_en    <= st_fog[0];
            slots[st_slot].fog_color <= st_fog_color[23:0];
            slots[st_slot].t2        <= 1'b0;
            slots[st_slot].at_en     <= st_alpha_test[0];
            slots[st_slot].at_func   <= st_alpha_test[3:1];
            slots[st_slot].at_ref    <= st_alpha_test[15:8];
        end
    end

    function automatic logic test_fn(input logic [2:0] fn, input logic [7:0] a, input logic [7:0] b);
        case (fn)
            3'd0: return 1'b0;
            3'd1: return a < b;
            3'd2: return a == b;
            3'd3: return a <= b;
            3'd4: return a > b;
            3'd5: return a != b;
            3'd6: return a >= b;
            default: return 1'b1;
        endcase
    endfunction

    logic        v1, v2, keep1, keep2, fog1, fog2;
    logic [7:0]  x1 [3], x2 [3], mag1 [3], f1, a1, a2;
    logic        neg1 [3], neg2 [3];
    logic [31:0] c1, c2;
    (* multstyle = "logic" *) logic [15:0] prod2 [3];

    always_ff @(posedge clk) begin
        // ---- 1: state, difference, alpha test ----
        begin
            st_t st;
            st = slots[in_slot];
            v1 <= in_valid;
            keep1 <= !st.at_en || test_fn(st.at_func, in_color[31:24], st.at_ref);
            fog1 <= st.fog_en;
            f1 <= in_fog;
            c1 <= st.t2 ? {~in_fog, st.fog_color} : in_color;
            a1 <= in_color[31:24];
            for (int ch = 0; ch < 3; ch++) begin
                logic [7:0] x, z;
                x = st.fog_color[8*ch +: 8];
                z = in_color[8*ch +: 8];
                x1[ch]   <= x;
                neg1[ch] <= z < x;
                mag1[ch] <= (z < x) ? (x - z) : (z - x);
            end
        end
        // ---- 2: products ----
        v2 <= v1; keep2 <= keep1; fog2 <= fog1; c2 <= c1; a2 <= a1;
        for (int ch = 0; ch < 3; ch++) begin
            x2[ch] <= x1[ch]; neg2[ch] <= neg1[ch];
            prod2[ch] <= mag1[ch] * f1;
        end
        // ---- 3: (|t| + 127) div 255, add or subtract ----
        out_valid <= v2 && keep2;
        for (int ch = 0; ch < 3; ch++) begin
            logic [16:0] u;
            logic [16:0] q;
            u = {1'b0, prod2[ch]} + 17'd127;
            q = (u + {8'd0, u[16:8]} + 17'd1) >> 8;
            out_color[8*ch +: 8] <= !fog2 ? c2[8*ch +: 8]
                                  : (neg2[ch] ? x2[ch] - q[7:0] : x2[ch] + q[7:0]);
        end
        out_color[31:24] <= a2;
    end
endmodule
