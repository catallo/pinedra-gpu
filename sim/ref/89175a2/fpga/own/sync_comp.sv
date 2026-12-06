// sync_comp.sv - Composite sync from the two syncs (doc/FRAMEWORK_INTERFACE.md section 11.2)
//
// Outside the vertical sync it is the horizontal sync. Inside, a line oscillator still needs
// its edge once a line, at the place where the horizontal sync would begin: there the
// composite sync is on throughout, except for a gap as long as a horizontal sync that ends
// where the next one begins. So the sync's leading edges keep their distance through the
// whole field, which a plain exclusive-or of the two does not do (its edges inside the
// vertical sync come a sync's width late).
//
// The gap needs the line's length and the sync's width before they happen: both are counted
// on the lines before.
//
// All positive (1 = sync). A pixel wherever ce is 1. cs follows hs and vs by one pixel.

module sync_comp (
    input  logic clk,
    input  logic ce,
    input  logic hs, vs,
    output logic cs
);
    logic        hs_q;
    logic [12:0] n, period, width;                   // pixels since the sync began; of the line before
    logic [12:0] gap;                                // where the gap begins
    always_ff @(posedge clk) if (ce) begin
        hs_q <= hs;
        if (hs && !hs_q) begin
            period <= n;
            n      <= 13'd1;
        end else if (n != 13'h1FFF)
            n <= n + 13'd1;
        if (!hs && hs_q) width <= n;
        gap <= period - width;
        cs  <= vs ? !(n >= gap && !(hs && !hs_q)) : hs;
    end
endmodule
