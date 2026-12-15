// One shader component on 24-bit floats (1.7.16, bias 63). One result per clock, 10 clocks latency.
// Bit-exact with model/pinedra/es2/f24.py. op: 0 a*b+c, 1 min, 2 max, 3 a<0?b:c, 4 a<b, 5 a>=b, 6 floor(a),
// 7 a*b: a product that leaves c, and so the instruction's uniform, free.
module f24_lane (
    input  logic        clk,
    input  logic [2:0]  op,
    input  logic        sat,
    input  logic [23:0] a, b, c,
    output logic [23:0] r
);
    function automatic logic [23:0] fl(input logic [23:0] v);
        return (v[22:16] == 0) ? 24'd0 : v;
    endfunction

    // 1: operands
    logic [23:0] a1, b1, c1;
    always_ff @(posedge clk) begin a1 <= fl(a); b1 <= fl(b); c1 <= op == 3'd7 ? 24'd0 : fl(c); end

    // ---- multiply-add ----
    // 2: product alone, in one DSP block
    logic [33:0] p2; logic [7:0] pe2; logic ps2, pz2; logic [23:0] c2;
    // 3: product normalized to 20 bits. Exponents carry 64 extra so that they stay positive
    logic [19:0] pm3, cm3; logic [8:0] pe3, ce3; logic ps3, pz3, cs3, cz3;
    // 4: which is larger, and by how much
    logic [19:0] pm4, cm4; logic [8:0] pe4, ce4, d4p, d4c; logic ps4, cs4, pbig4, z4, one4;
    // 5: ordered
    logic [19:0] bm5, sm5; logic [8:0] be5; logic [4:0] sh5; logic bs5, sub5, kill5, z5;
    // 6: aligned
    logic [23:0] bm6, sm6; logic [8:0] be6; logic bs6, sub6, z6;
    // 7: sum
    logic [24:0] t7; logic [8:0] be7; logic bs7, z7;
    // 8: leading zeros
    logic [24:0] n8; logic [9:0] e8; logic bs8, z8;
    // 9: rounded
    logic [17:0] m9; logic [9:0] e9; logic bs9, z9;

    function automatic logic [4:0] clz25(input logic [24:0] v);
        clz25 = 5'd25;
        for (int i = 0; i < 25; i++) if (v[i]) clz25 = 5'(24 - i);
    endfunction
    logic [4:0] lz7;
    assign lz7 = clz25(t7);
    logic [4:0] lz7r; logic [24:0] t7r; logic [8:0] be7r; logic bs7r, z7r;

    always_ff @(posedge clk) begin
        p2  <= {1'b1, a1[15:0]} * {1'b1, b1[15:0]};
        pe2 <= {1'b0, a1[22:16]} + {1'b0, b1[22:16]};
        ps2 <= a1[23] ^ b1[23];
        pz2 <= a1[22:16] == 0 || b1[22:16] == 0;
        c2  <= c1;

        pm3 <= p2[33] ? p2[33:14] : p2[32:13];
        pe3 <= {1'b0, pe2} + 9'd1 + {8'd0, p2[33]};
        ps3 <= ps2; pz3 <= pz2;
        cm3 <= {1'b1, c2[15:0], 3'd0}; ce3 <= {2'd0, c2[22:16]} + 9'd64;
        cs3 <= c2[23]; cz3 <= c2[22:16] == 0;

        pbig4 <= !pz3 && (cz3 || {pe3, pm3} >= {ce3, cm3});
        d4p <= pe3 - ce3; d4c <= ce3 - pe3;
        {pm4, pe4, ps4, cm4, ce4, cs4} <= {pm3, pe3, ps3, cm3, ce3, cs3};
        z4 <= pz3 && cz3; one4 <= pz3 || cz3;

        bm5 <= pbig4 ? pm4 : cm4; sm5 <= pbig4 ? cm4 : pm4;
        be5 <= pbig4 ? pe4 : ce4; bs5 <= pbig4 ? ps4 : cs4;
        sub5 <= ps4 ^ cs4;
        sh5 <= pbig4 ? d4p[4:0] : d4c[4:0];
        kill5 <= one4 || (pbig4 ? d4p > 9'd23 : d4c > 9'd23);
        z5 <= z4;

        bm6 <= {bm5, 4'd0}; sm6 <= kill5 ? 24'd0 : {sm5, 4'd0} >> sh5;
        be6 <= be5; bs6 <= bs5; sub6 <= sub5; z6 <= z5;

        t7 <= sub6 ? {1'b0, bm6} - {1'b0, sm6} : {1'b0, bm6} + {1'b0, sm6};
        be7 <= be6; bs7 <= bs6; z7 <= z6;

        lz7r <= lz7; t7r <= t7; be7r <= be7; bs7r <= bs7; z7r <= z7 || t7 == 0;

        n8 <= t7r << lz7r;
        e8 <= {1'b0, be7r} - 10'd63 - {5'd0, lz7r};     // +1 - 64
        bs8 <= bs7r; z8 <= z7r;
    end
    // rounding and range checks share the last-but-one register
    assign m9 = {1'b0, n8[24:8]} + {17'd0, n8[7]};
    assign e9 = e8 + {9'd0, m9[17]};
    assign bs9 = bs8;
    assign z9 = z8 || $signed(e9) <= 0;
    logic [23:0] mad9;
    assign mad9 = z9 ? 24'd0 : e9 > 10'd127 ? {bs9, 23'h7FFFFF} : {bs9, e9[6:0], m9[15:0]};

    // ---- everything else ----
    logic lt2; logic [23:0] a2, b2, cc2, fr2, o3;
    logic [15:0] mask; logic [4:0] k;
    logic [2:0] ops [1:9]; logic sats [1:9];
    always_comb begin
        k = 5'(7'd79 - a1[22:16]);
        mask = 16'((17'd1 << k) - 17'd1);
    end
    logic frac2, small2, whole2; logic [15:0] mask2;
    logic [23:0] f3;
    always_ff @(posedge clk) begin
        lt2 <= (a1[23] != b1[23]) ? a1[23] : a1[23] ? a1[22:0] > b1[22:0] : a1[22:0] < b1[22:0];
        a2 <= a1; b2 <= b1; cc2 <= c1;
        mask2 <= mask; frac2 <= |(a1[15:0] & mask);
        small2 <= a1[22:16] < 7'd63; whole2 <= a1[22:16] >= 7'd79;
        f3 <= whole2 ? a2
            : small2 ? (a2[23] ? 24'hBF0000 : 24'd0)
            : {a2[23], {a2[22:16], a2[15:0] & ~mask2} + ((a2[23] && frac2) ? {7'd0, mask2} + 23'd1 : 23'd0)};
        case (ops[2])
            3'd1: o3 <= lt2 ? a2 : b2;
            3'd2: o3 <= lt2 ? b2 : a2;
            3'd3: o3 <= a2[23] ? b2 : cc2;
            3'd4: o3 <= lt2 ? 24'h3F0000 : 24'd0;
            default: o3 <= lt2 ? 24'd0 : 24'h3F0000;
        endcase
    end
    logic [23:0] mis [4:9];
    always_ff @(posedge clk) begin
        ops[1] <= op; sats[1] <= sat;
        for (int i = 2; i < 10; i++) begin ops[i] <= ops[i-1]; sats[i] <= sats[i-1]; end
        mis[4] <= ops[3] == 3'd6 ? f3 : o3;
        for (int i = 5; i < 10; i++) mis[i] <= mis[i-1];
    end

    // 10: choose, clamp to 0..1
    logic [23:0] x9;
    assign x9 = ops[9] == 3'd0 || ops[9] == 3'd7 ? mad9 : mis[9];
    always_ff @(posedge clk)
        r <= !sats[9] ? x9 : x9[23] ? 24'd0 : x9[22:16] >= 7'd63 ? 24'h3F0000 : x9;
endmodule
