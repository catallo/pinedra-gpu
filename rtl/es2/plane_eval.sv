// A plane at the four pixels of a quad, two pixels a clock (SPEC §9.6). Exact, 65 bits.
//
// With (i, j) the quad's place in the record's box in quads, and p00 the value at its first pixel:
//   row 0:  P = p00 + 32 i C1 + 32 j C2     row 1:  + 16 C2     the second pixel of a row:  + 16 C1
// It takes two clocks, `ph` 0 and 1, one for each product; one array of adders so serves both. GL's stepper instead
// holds the value of the last quad for each plane, and adds to it at every quad, also at those without a pixel. Here a
// quad without one costs nothing.
//   clock 0: ph, d (ph 0: i, 1: j), c (ph 0: C1, 1: C2)    clock 2, with ph 0: p00    clocks 6, 7 -> out: row 0, row 1
module plane_eval (
    input  logic        clk,
    input  logic        ph,
    input  logic [3:0]  d,
    input  logic signed [47:0] c,
    input  logic signed [64:0] p00,
    output logic signed [64:0] p [2]
);
    (* dont_merge *) logic [5:0] phs;           // phs[n]: ph of n + 1 clocks ago; a copy in each instance
    logic signed [49:0] lo, hi;
    logic signed [51:0] m;
    logic signed [64:0] acc, r;
    logic signed [47:0] a0, a1, a2, b0, b1;     // C1 and C2 on their way to the last two sums
    always_ff @(posedge clk) begin
        phs <= {phs[4:0], ph};
        lo <= (d[0] ? 50'(c) : 50'sd0) + (d[1] ? 50'(c) <<< 1 : 50'sd0);
        hi <= (d[2] ? 50'(c) : 50'sd0) + (d[3] ? 50'(c) <<< 1 : 50'sd0);
        m <= 52'(lo) + (52'(hi) <<< 2);
        acc <= (phs[1] ? acc : p00) + (65'(m) <<< 5);
        if (!ph) a0 <= c;                       // each holds for two clocks
        if (ph) b0 <= c;
        if (!phs[1]) a1 <= a0;
        if (phs[1]) b1 <= b0;
        if (!phs[3]) a2 <= a1;
        r <= phs[3] ? r + (65'(b1) <<< 4) : acc;
        p[0] <= r;
        p[1] <= r + (65'(a2) <<< 4);
    end
endmodule
