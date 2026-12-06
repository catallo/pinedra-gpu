// dv_out.sv - Direct video: the core's own video for a DAC on the HDMI socket
// (doc/FRAMEWORK_INTERFACE.md section 9.4)
//
// The analog path's video (the core's, with its overlay) goes to the HDMI transmitter as it
// is, on the core's video clock. Two things are made for it:
//
//   the horizontal sync carries composite sync when main's configuration asks for it;
//   the data enable: the core's blanking need not suit a transmitter, so this one is low
//   during the horizontal sync and for four pixels after it, and down the field high from
//   the first line that begins after the vertical sync's end until three lines before the
//   next vertical sync begins (the lines between two syncs are counted on the fields before).
//
// A pixel wherever ce is 1; all leaves one pixel after it came.
//
// With `enc` the colours are the colour encoder's (yc_enc.sv, section 19): samples of a
// carrier, a new one every clock whatever a pixel lasts, and the burst among them where data
// enable is low. They go through as they are, every clock, and as long after they came as the
// syncs: a pixel, which is one clock or two.

module dv_out (
    input  logic        clk,
    input  logic        ce,
    input  logic [23:0] rgb,
    input  logic        hs, vs, de,                  // positive syncs
    input  logic        csync,                       // steady
    input  logic        enc,                         // the colours are the colour encoder's

    output logic [23:0] o_rgb,
    output logic        o_hs, o_vs, o_de
);
    logic        cs;
    logic        hs_q, vs_q;
    logic [2:0]  hn;                                 // pixels since the horizontal sync's end, to 4
    logic [11:0] vn, vlen;                           // lines begun since the vertical sync's end; between two syncs
    logic [23:0] rgb_q;                              // the colours a clock ago
    logic        ce_q;

    sync_comp u_cs (.clk, .ce, .hs, .vs, .cs);

    wire h_ok = !hs && hn == 3'd4;
    wire v_ok = !vs && vn != 12'd0 && vn + 12'd3 < vlen;

    always_ff @(posedge clk) if (ce) begin
        hs_q <= hs;
        vs_q <= vs;
        if (hs) hn <= 3'd0;
        else if (hn != 3'd4) hn <= hn + 3'd1;

        if (vs) begin
            if (!vs_q) vlen <= vn;
            vn <= 12'd0;
        end else if (hs && !hs_q && vn != 12'hFFF && !vs_q)
            vn <= vn + 12'd1;

        o_vs  <= vs;
        o_de  <= h_ok && v_ok;
    end
    // the colours: a pixel's, black outside the picture; or the encoder's, a clock after they
    // came where a pixel is a clock (ce at 1 throughout), two clocks where it is two
    always_ff @(posedge clk) begin
        ce_q  <= ce;
        rgb_q <= rgb;
        if (enc)     o_rgb <= (ce && ce_q) ? rgb : rgb_q;
        else if (ce) o_rgb <= de ? rgb : 24'd0;
    end
    // (the composite sync is a pixel behind the syncs already)
    assign o_hs = csync ? cs : hs_q;
endmodule
