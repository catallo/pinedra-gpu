// Conversions between 24-bit floats and the fixed formats around the shader unit.
// Bit-exact with model/pinedra/es2/conv.py.

// 8 bits, 0..255 for 0..1, to float. Combinational
module u8_to_f24 (input logic [7:0] u, output logic [23:0] f);
    logic [2:0] lz; logic [31:0] n; logic [17:0] m;
    always_comb begin
        lz = 3'd0;
        for (int i = 0; i < 8; i++) if (u[i]) lz = 3'(7 - i);
        n = 32'({u, u, u, u} << lz);            // u / 255 is 0.uuuu... with u repeated; 25 bits are enough
        m = {1'b0, n[31:15]} + {17'd0, n[14]};
        f = u == 8'd0 ? 24'd0 : m[17] ? {1'b0, 7'd63 - {4'd0, lz}, 16'd0} : {1'b0, 7'd62 - {4'd0, lz}, m[15:0]};
    end
endmodule

// float to 8 bits, clamped to 0..1, rounded. 2 clocks
module f24_to_u8 (input logic clk, input logic [23:0] f, output logic [7:0] u);
    logic [16:0] x; logic [24:0] p;
    always_ff @(posedge clk) begin
        x <= f[23] || f[22:16] < 7'd47 ? 17'd0 : f[22:16] >= 7'd63 ? 17'h10000 : {1'b1, f[15:0]} >> (7'd63 - f[22:16]);
        u <= p[23:16];
    end
    assign p = {x, 8'd0} - {8'd0, x} + 25'h8000;
endmodule

// float to signed fixed point with 18 fraction bits, cut towards zero, clamped. 2 clocks.
// 16 would be 1/16 of a texel in a texture of 4,096
module f24_to_s18 (input logic clk, input logic [23:0] f, output logic [31:0] s);
    logic [30:0] m; logic neg;
    always_ff @(posedge clk) begin
        neg <= f[23];
        m <= f[22:16] >= 7'd76 ? 31'h7FFFFFFF : f[22:16] < 7'd45 ? 31'd0 :
             31'({f[22:16] == 7'd0 ? 17'd0 : {1'b1, f[15:0]}, 14'd0} >> (7'd75 - f[22:16]));
        s <= neg ? -{1'b0, m} : {1'b0, m};
    end
endmodule

// signed fixed point with 16 fraction bits to float, rounded half up. 3 clocks
module s16_to_f24 (input logic clk, input logic [31:0] s, output logic [23:0] f);
    logic [31:0] m, n; logic n1, n2, z2; logic [4:0] lz, lz2; logic [17:0] r;
    always_comb begin
        lz = 5'd31;
        for (int i = 0; i < 32; i++) if (m[i]) lz = 5'(31 - i);
        r = {1'b0, n[31:15]} + {17'd0, n[14]};
    end
    always_ff @(posedge clk) begin
        m <= s[31] ? -s : s; n1 <= s[31];
        n <= m << lz; lz2 <= lz; n2 <= n1; z2 <= m == 32'd0;
        f <= z2 ? 24'd0 : {n2, 7'd78 - {2'd0, lz2} + {6'd0, r[17]}, r[15:0]};
    end
endmodule
