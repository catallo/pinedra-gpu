// tex_lod.sv - Level of detail and level selection for one quad
// (SPEC §9.8.1; model/pinedra/texture.py lod_lambda + select_levels)
//
// Input: the S32.16 texel coordinates (48-bit signed) of the quad's pixels
// 0 (top-left), 1 (right) and 2 (bottom), and the descriptor's filters,
// level count and LOD bias. Output, 9 clocks later: lambda (S8.8) and the
// selection (l0, l1, f, linear). One quad per clock.
//
//   dudx = u1 - u0, dvdx = v1 - v0, dudy = u2 - u0, dvdy = v2 - v0
//   rho_x = max(|dudx|, |dvdx|) + (min(|dudx|, |dvdx|) >> 1)      rho_y likewise
//   rho = max(rho_x, rho_y)
//   lambda = (n - 16) << 8 | the 8 bits below the leading one of rho   (rho == 0: -32768)
//   lambda += bias, saturated to [-32768, 32512]
// Stages: 1 differences, 2 magnitudes, 3 max/min, 4 rho_x/rho_y,
// 5 rho, 6 leading one, 7 fraction, 8 bias and saturate, 9 level select.

module tex_lod (
    input  logic        clk,
    input  logic        valid_in,
    input  logic signed [47:0] u0, v0, u1, v1, u2, v2,
    input  logic signed [15:0] lod_bias,
    input  logic [2:0]  min_filter,
    input  logic        mag_filter,
    input  logic [3:0]  max_level,
    output logic        valid_out,
    output logic signed [15:0] lambda,
    output logic [3:0]  l0, l1,
    output logic [7:0]  f,
    output logic        linear
);
    // configuration travels with the quad (it is per record)
    typedef struct packed {
        logic signed [15:0] bias;
        logic [2:0] minf;
        logic       magf;
        logic [3:0] maxl;
    } cfg_t;
    cfg_t c1, c2, c3, c4, c5, c6, c7, c8;
    logic v1_, v2_, v3_, v4_, v5_, v6_, v7_, v8_;

    logic signed [48:0] dudx, dvdx, dudy, dvdy;
    logic [47:0] ax, bx, ay, by;
    logic [47:0] maxx, minx, maxy, miny;
    logic [48:0] rhox, rhoy;
    logic [48:0] rho;
    logic [48:0] rho6;
    logic [5:0]  n6;
    logic        zero6;
    logic signed [15:0] lam7;
    logic signed [15:0] lam8;

    function automatic logic [5:0] msb49(input logic [48:0] v);
        for (int i = 48; i >= 0; i--)
            if (v[i]) return 6'(i);
        return 6'd0;
    endfunction

    always_ff @(posedge clk) begin
        // 1
        dudx <= 49'(u1) - 49'(u0); dvdx <= 49'(v1) - 49'(v0);
        dudy <= 49'(u2) - 49'(u0); dvdy <= 49'(v2) - 49'(v0);
        c1.bias <= lod_bias; c1.minf <= min_filter; c1.magf <= mag_filter; c1.maxl <= max_level;
        v1_ <= valid_in;
        // 2 (|d| < 2^48 since the coordinates are saturated to 48 bits)
        ax <= dudx[48] ? 48'(-dudx) : 48'(dudx); bx <= dvdx[48] ? 48'(-dvdx) : 48'(dvdx);
        ay <= dudy[48] ? 48'(-dudy) : 48'(dudy); by <= dvdy[48] ? 48'(-dvdy) : 48'(dvdy);
        c2 <= c1; v2_ <= v1_;
        // 3
        maxx <= (ax > bx) ? ax : bx; minx <= (ax > bx) ? bx : ax;
        maxy <= (ay > by) ? ay : by; miny <= (ay > by) ? by : ay;
        c3 <= c2; v3_ <= v2_;
        // 4
        rhox <= {1'b0, maxx} + {2'b00, minx[47:1]};
        rhoy <= {1'b0, maxy} + {2'b00, miny[47:1]};
        c4 <= c3; v4_ <= v3_;
        // 5
        rho <= (rhox > rhoy) ? rhox : rhoy;
        c5 <= c4; v5_ <= v4_;
        // 6
        n6 <= msb49(rho); zero6 <= (rho == 49'd0); rho6 <= rho;
        c6 <= c5; v6_ <= v5_;
        // 7: lambda before bias
        begin
            logic [7:0] frac;
            logic [48:0] sh;
            if (n6 >= 6'd8) begin
                sh = rho6 >> (n6 - 6'd8);
                frac = sh[7:0];
            end else begin
                sh = rho6 << (6'd8 - n6);
                frac = sh[7:0];
            end
            lam7 <= zero6 ? -16'sd32768 : {8'(signed'({2'b00, n6}) - 8'sd16), frac};
        end
        c7 <= c6; v7_ <= v6_;
        // 8: bias, saturate
        begin
            logic signed [17:0] t;
            t = 18'(lam7) + 18'(c7.bias);
            lam8 <= (t < -18'sd32768) ? -16'sd32768 : (t > 18'sd32512) ? 16'sd32512 : 16'(t);
        end
        c8 <= c7; v8_ <= v7_;
        // 9: level select
        begin
            logic signed [15:0] lam;
            logic signed [8:0] lr, lf;
            logic [3:0] a, b;
            lam = lam8;
            lr = 9'(lam[15:8]) + 9'(lam[7]);     // (lam + 128) >> 8 for the nearest-mipmap modes
            lf = 9'(lam[15:8]);                  // lam >> 8
            valid_out <= v8_;
            lambda <= lam;
            if (lam <= 16'sd0) begin
                l0 <= 4'd0; l1 <= 4'd0; f <= 8'd0; linear <= c8.magf;
            end else if (c8.minf == 3'd0 || c8.minf == 3'd1) begin
                l0 <= 4'd0; l1 <= 4'd0; f <= 8'd0; linear <= (c8.minf == 3'd1);
            end else if (c8.minf == 3'd2 || c8.minf == 3'd3) begin
                a = (lr < 9'sd0) ? 4'd0 : (lr > 9'(c8.maxl)) ? c8.maxl : 4'(lr);
                l0 <= a; l1 <= a; f <= 8'd0; linear <= (c8.minf == 3'd3);
            end else begin
                a = (lf < 9'sd0) ? 4'd0 : (lf > 9'(c8.maxl)) ? c8.maxl : 4'(lf);
                b = (a == c8.maxl) ? a : a + 4'd1;
                l0 <= a; l1 <= b; f <= (a == c8.maxl) ? 8'd0 : lam[7:0]; linear <= (c8.minf == 3'd5);
            end
        end
    end
endmodule
