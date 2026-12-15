// The level of detail of a quad (SPEC §9.8.1 with the logarithm table of SPEC_ES2 §5).
// Bit-exact with lod_lambda() in model/pinedra/es2/texture.py.
//
// Inputs: the texel coordinates of pixels 0, 1 (right) and 2 (below), and the descriptor's bias.
//   rho    = the larger of max + min / 2 of the steps |du|, |dv| to pixel 1 and to pixel 2
//   lambda = log2(rho) - 16 as S8.8 + bias, saturated
// A quad on several faces of a cube map has its largest step in u1, and 0 in the other five coordinates.
// One quad a clock, 10 clocks from valid_in to valid_out. Not stallable.
module texel_lod (
    input  logic        clk,
    input  logic        valid_in,
    input  logic signed [42:0] u0, v0, u1, v1, u2, v2,
    input  logic signed [15:0] bias,
    output logic        valid_out,
    output logic signed [15:0] lambda
);
    // round(256 * (log2(1 + x) - x)) for x = (k + 0.5) / 64: LOG2_FIX of the model
    function automatic logic [4:0] fix(input logic [5:0] k);
        case (k)
            6'd0, 6'd63:                         return 5'd1;
            6'd62:                               return 5'd2;
            6'd1, 6'd61:                         return 5'd3;
            6'd2, 6'd60:                         return 5'd4;
            6'd59:                               return 5'd5;
            6'd3, 6'd58:                         return 5'd6;
            6'd4, 6'd57:                         return 5'd7;
            6'd5, 6'd56:                         return 5'd8;
            6'd55:                               return 5'd9;
            6'd6, 6'd53, 6'd54:                  return 5'd10;
            6'd7, 6'd52:                         return 5'd11;
            6'd8, 6'd51:                         return 5'd12;
            6'd9, 6'd50:                         return 5'd13;
            6'd10, 6'd48, 6'd49:                 return 5'd14;
            6'd11, 6'd47:                        return 5'd15;
            6'd12, 6'd45, 6'd46:                 return 5'd16;
            6'd13, 6'd14, 6'd44:                 return 5'd17;
            6'd15, 6'd42, 6'd43:                 return 5'd18;
            6'd16, 6'd17, 6'd40, 6'd41:          return 5'd19;
            6'd18, 6'd19, 6'd37, 6'd38, 6'd39:   return 5'd20;
            6'd20, 6'd21, 6'd22,
            6'd33, 6'd34, 6'd35, 6'd36:          return 5'd21;
            default:                             return 5'd22;
        endcase
    endfunction
    function automatic logic [43:0] mag(input logic signed [43:0] x);
        return x[43] ? -x : x;
    endfunction
    function automatic logic [5:0] msb(input logic [44:0] x);
        msb = 6'd0;
        for (int i = 0; i < 45; i++) if (x[i]) msb = 6'(i);
    endfunction

    logic [8:0] val;
    logic signed [15:0] b [8];
    logic signed [43:0] dux, dvx, duy, dvy;
    logic [43:0] ax, bx, ay, by, maxx, minx, maxy, miny;
    logic [44:0] rx, ry, rho, rho6;
    logic [5:0] n6, n7; logic zero6, zero7;
    logic [7:0] frac7;
    logic signed [15:0] lam8;
    logic signed [16:0] lam9;
    logic [52:0] top;
    assign top = {rho6, 8'd0} >> n6;            // the leading one at bit 8
    always_ff @(posedge clk) begin
        val <= {val[7:0], valid_in}; valid_out <= val[8];
        b[0] <= bias; for (int i = 1; i < 8; i++) b[i] <= b[i-1];
        // 1 to 5: steps, magnitudes, larger and smaller, rho of each direction, rho
        dux <= 44'(u1) - 44'(u0); dvx <= 44'(v1) - 44'(v0); duy <= 44'(u2) - 44'(u0); dvy <= 44'(v2) - 44'(v0);
        ax <= mag(dux); bx <= mag(dvx); ay <= mag(duy); by <= mag(dvy);
        {maxx, minx} <= (ax > bx) ? {ax, bx} : {bx, ax};
        {maxy, miny} <= (ay > by) ? {ay, by} : {by, ay};
        rx <= {1'b0, maxx} + {2'd0, minx[43:1]}; ry <= {1'b0, maxy} + {2'd0, miny[43:1]};
        rho <= (rx > ry) ? rx : ry;
        // 6, 7: leading one, and the 8 bits below it
        rho6 <= rho; n6 <= msb(rho); zero6 <= rho == 45'd0;
        frac7 <= top[7:0]; n7 <= n6; zero7 <= zero6;
        // 8: logarithm. 9, 10: bias, saturate
        lam8 <= zero7 ? -16'sd32768 : $signed({{2'b00, n7} - 8'd16, frac7}) + $signed({11'd0, fix(frac7[7:2])});
        lam9 <= 17'(lam8) + 17'(b[7]);
        lambda <= (lam9 < -17'sd32768) ? -16'sd32768 : (lam9 > 17'sd32512) ? 16'sd32512 : 16'(lam9);
    end
endmodule
