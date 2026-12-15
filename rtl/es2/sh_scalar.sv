// Scalar functions on 24-bit floats: 0 1/x, 1 1/sqrt|x|, 2 2^x, 3 log2|x|. One per clock, 10 clocks latency.
// Table of line segments (sh_scalar.hex, made by model/pinedra/es2/scalar.py), one multiplier.
// Bit-exact with that file.
module sh_scalar (
    input  logic        clk,
    input  logic [1:0]  op,
    input  logic        sat,
    input  logic [23:0] x,
    output logic [23:0] r
);
    localparam logic [1:0] RCP = 0, RSQ = 1, EXP2 = 2, LOG2 = 3;
    logic [1:0] o [1:9]; logic [9:1] st;
    always_ff @(posedge clk) begin
        o[1] <= op; for (int i = 2; i < 10; i++) o[i] <= o[i-1];
        st <= {st[8:1], sat};
    end
    // 1 operand, 2 fixed point for 2^x, 3 table address and scale
    logic [23:0] x1, x2; logic [22:0] mag2;
    logic [4:0] sh1; assign sh1 = (7'd69 - x1[22:16]) > 7'd23 ? 5'd23 : 5'(7'd69 - x1[22:16]);
    logic [23:0] fix2; assign fix2 = x2[23] ? -{1'b0, mag2} : {1'b0, mag2};
    logic signed [7:0] E2; assign E2 = $signed({1'b0, x2[22:16]}) - 8'sd63;
    logic signed [7:0] h2; assign h2 = (E2 - $signed({7'd0, E2[0]})) >>> 1;
    logic [9:0] ad3; logic [8:0] rem3; logic signed [7:0] sc3, sc4, sc5, sc6, sc7, sc8, E3, E4, E5, E6;
    logic [9:3] sg, sp, pz;             // sign; special result; that result is zero
    // 4, 5 table; 6 product; 7 value; 8 magnitude; 9 normalized; 10 rounded
    (* ramstyle = "M10K" *) logic [37:0] rom [0:1023];
    initial $readmemh("sh_scalar.hex", rom);
    logic [37:0] q4, q5; logic [8:0] rem4, rem5; logic [24:0] p6; logic [21:0] b6;
    logic signed [28:0] y7; logic [27:0] m8, n9; logic signed [8:0] e9;
    function automatic logic [4:0] clz28(input logic [27:0] v);
        clz28 = 5'd28; for (int i = 0; i < 28; i++) if (v[i]) clz28 = 5'(27 - i);
    endfunction
    logic [4:0] lz8; assign lz8 = clz28(m8);
    logic neg7; assign neg7 = o[7] == LOG2 && y7[28];
    always_ff @(posedge clk) begin
        x1 <= x;
        x2 <= x1; mag2 <= {1'b1, x1[15:0], 6'd0} >> sh1;
        case (o[2])
            RCP:     begin ad3 <= {RCP, x2[15:8]};          rem3 <= {1'b0, x2[7:0]};   sc3 <= -E2 - 8'sd1; end
            RSQ:     begin ad3 <= {RSQ, E2[0], x2[15:9]};   rem3 <= x2[8:0];           sc3 <= -h2 - 8'sd1; end
            EXP2:    begin ad3 <= {EXP2, fix2[15:8]};       rem3 <= {1'b0, fix2[7:0]}; sc3 <= fix2[23:16]; end
            default: begin ad3 <= {LOG2, x2[15:8]};         rem3 <= {1'b0, x2[7:0]};   sc3 <= 8'sd0; end
        endcase
        E3 <= E2; E4 <= E3; E5 <= E4; E6 <= E5;
        sg[3] <= (o[2] == RCP && x2[22:16] != 0 && x2[23]) || (o[2] == LOG2 && x2[22:16] == 0);
        sp[3] <= x2[22:16] == 0 ? o[2] != EXP2 : o[2] == EXP2 && x2[22:16] >= 7'd70;
        pz[3] <= o[2] == EXP2 && x2[23];
        if (x2[22:16] == 0) begin ad3 <= {o[2], 8'd0}; rem3 <= 9'd0; sc3 <= 8'sd0; end
        sc4 <= sc3; sc5 <= sc4; sc6 <= sc5; sc7 <= sc6; sc8 <= sc7; rem4 <= rem3; rem5 <= rem4;
        sg[9:4] <= sg[8:3]; sp[9:4] <= sp[8:3]; pz[9:4] <= pz[8:3];
        q4 <= rom[ad3]; q5 <= q4;
        p6 <= q5[15:0] * rem5; b6 <= q5[37:16];
        y7 <= $signed({7'd0, b6}) + (o[6] == LOG2 ? $signed({E6[7], E6, 20'd0}) : 29'sd0)
              + (o[6][1] ? $signed({14'd0, p6[24:10]}) : -$signed({14'd0, p6[24:10]}));
        m8 <= neg7 ? 28'(-y7) : y7[27:0];
        if (neg7 && !sp[7]) sg[8] <= 1'b1;
        n9 <= m8 << lz8;
        e9 <= 9'sd70 - $signed({4'd0, lz8}) + $signed({sc8[7], sc8});
    end
    logic [17:0] m; logic signed [8:0] e; logic [23:0] v;
    always_comb begin
        m = {1'b0, n9[27:11]} + {17'd0, n9[10]};
        e = e9 + $signed({8'd0, m[17]});
        if (sp[9]) v = pz[9] ? 24'd0 : {sg[9], 23'h7FFFFF};
        else if (!n9[27] || e <= 0) v = 24'd0;
        else if (e > 9'sd127) v = {sg[9], 23'h7FFFFF};
        else v = {sg[9], e[6:0], m[15:0]};
    end
    always_ff @(posedge clk) r <= !st[9] ? v : v[23] ? 24'd0 : v[22:16] >= 7'd63 ? 24'h3F0000 : v;
endmodule
