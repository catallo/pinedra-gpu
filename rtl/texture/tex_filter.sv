// Fixed-function texture filtering (SPEC §9.8.3). One sample a clock, six clocks,
// including when adjacent passes use different modes. The ES2 path keeps bilinear.sv.
//
// As in lerp8x2, pack two magnitudes 16 bits apart and share one unsigned product.
// Keep the fractional bits for the triangle sum. The first term includes the
// origin and rounding bias. In three-point mode the second term is a signed
// difference modulo 2^16, with no origin or bias.
module tex_filter_pair (
    input  logic        clk, delta,
    input  logic [15:0] a, b,
    input  logic [7:0]  weight,
    output logic [31:0] terms
);
    logic [15:0] mag, origin1, origin2;
    logic [7:0] scale;
    logic [1:0] neg1, neg2;
    logic bias1, bias2;
    (* multstyle = "dsp" *) logic [31:0] product;

    always_ff @(posedge clk) begin
        scale <= weight;
        product <= {mag[15:8], 8'b0, mag[7:0]} * scale;
        neg2 <= neg1;
        origin1 <= delta ? 16'd0 : a;
        origin2 <= origin1;
        bias1 <= !delta;
        bias2 <= bias1;
    end
    genvar c;
    generate for (c = 0; c < 2; c++) begin : g_channel
        wire [7:0] src = a[8*c+:8], dst = b[8*c+:8];
        wire [15:0] p = product[16*c+:16];
        wire [15:0] base = {origin2[8*c+:8], bias2, 7'd0};
        always_ff @(posedge clk) begin
            neg1[c] <= src > dst;
            mag[8*c+:8] <= src > dst ? src - dst : dst - src;
            terms[16*c+:16] <= neg2[c] ? base - p : base + p;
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
        lerp8x2 #(.MULTSTYLE("dsp")) u_v (.clk, .a0(p[15:8]), .b0(q[15:8]), .a1(p[31:24]), .b1(q[31:24]),
            .f(fv3), .r0(linear[K+:8]), .r1(linear[K+8+:8]));
        for (j = 0; j < 2; j++) begin : g_sum
            wire [15:0] total = p[16*j+:16] + q[16*j+:16];
            always_ff @(posedge clk) sum4[K+8*j+:8] <= total[15:8];
        end
    end endgenerate
    assign result = mode[5] ? sum6 : linear;
endmodule
