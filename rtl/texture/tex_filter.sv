// Fixed-function texture filtering (SPEC §9.8.3). One sample a clock, six clocks,
// including when adjacent passes use different modes. The ES2 path keeps bilinear.sv.
//
// Store each signed difference as 256 + b - a (1..511). A 9 x 8
// product fits in 17 bits, so a single 26 x 8 multiply handles both
// channels. Subtract the extra 256 * weight from the origin in parallel.
// Keep the low 16 bits of each term until the triangle sum. In delta mode
// the second term has neither an origin nor a rounding bias.
module tex_filter_pair (
    input  logic        clk, delta,
    input  logic [15:0] a, b,
    input  logic [7:0]  weight,
    output logic [31:0] terms
);
    logic [8:0] diff [2];
    logic [7:0] scale;
    logic [7:0] base1 [2], base2 [2];
    logic bias1, bias2;
    (* multstyle = "dsp" *) logic [33:0] product;

    always_ff @(posedge clk) begin
        scale <= weight;
        product <= {diff[1], 8'b0, diff[0]} * scale;
        bias1 <= !delta;
        bias2 <= bias1;
    end
    genvar c;
    generate for (c = 0; c < 2; c++) begin : g_channel
        wire [7:0] src = a[8*c+:8], dst = b[8*c+:8];
        wire [15:0] p = product[17*c+:16];
        always_ff @(posedge clk) begin
            diff[c] <= {1'b1, dst} - {1'b0, src};
            base1[c] <= (delta ? 8'd0 : src) - weight;
            base2[c] <= base1[c];
            terms[16*c+:16] <= {base2[c], bias2, 7'd0} + p;
        end
    end endgenerate
endmodule

module tex_filter (
    input  logic        clk, three_point,
    input  logic [31:0] t00, t10, t01, t11,
    input  logic [7:0]  fu, fv,
    output wire  [31:0] result
);
    // At the upper triangle x and y are both nonzero. Interpolate along
    // the bottom edge at x, then add (t10 - t11) * (1 - y).
    wire [5:0] diagonal = {1'b0, fu[7:3]} + {1'b0, fv[7:3]};
    wire upper = three_point && diagonal[5];
    wire [7:0] wx = three_point ? {fu[7:3], 3'b0} : fu;
    wire [7:0] wy = three_point ? {upper ? -fv[7:3] : fv[7:3], 3'b0} : fu;
    wire [31:0] xa = upper ? t01 : t00;
    wire [31:0] xb = upper ? t11 : t10;
    wire [31:0] ya = three_point ? (upper ? t11 : t00) : t01;
    wire [31:0] yb = three_point ? (upper ? t10 : t01) : t11;
    logic [7:0] fv1, fv2, fv3;
    logic [5:0] mode;
    logic [31:0] sum4, sum5, sum6;
    wire [31:0] linear;
    always_ff @(posedge clk) begin
        fv1 <= fv; fv2 <= fv1; fv3 <= fv2;
        mode <= {mode[4:0], three_point};
        sum5 <= sum4; sum6 <= sum5;
    end
    genvar pair, j;
    generate for (pair = 0; pair < 2; pair++) begin : g_pair
        localparam int K = 16 * pair;
        wire [31:0] p, q;
        tex_filter_pair u_x (.clk, .delta(1'b0), .a(xa[K+:16]), .b(xb[K+:16]), .weight(wx), .terms(p));
        tex_filter_pair u_y (.clk, .delta(three_point), .a(ya[K+:16]), .b(yb[K+:16]), .weight(wy), .terms(q));
        // For bilinear the high bytes are the two independently rounded rows.
        wire [31:0] v;
        tex_filter_pair u_v (.clk, .delta(1'b0), .a({p[31:24], p[15:8]}), .b({q[31:24], q[15:8]}),
            .weight(fv3), .terms(v));
        assign linear[K+:16] = {v[31:24], v[15:8]};
        for (j = 0; j < 2; j++) begin : g_sum
            wire [15:0] total = p[16*j+:16] + q[16*j+:16];
            always_ff @(posedge clk) sum4[K+8*j+:8] <= total[15:8];
        end
    end endgenerate
    assign result = mode[5] ? sum6 : linear;
endmodule
