// analog_out.sv - The analog video output (doc/FRAMEWORK_INTERFACE.md section 11)
//
// What goes to the I/O board's video pins: the core's own video with its overlay, or, when
// main's configuration asks for it, the HDMI path's picture with its overlay. The top level
// has one of these for each of the two, on the picture's own clock (sel_h fixed), and chooses
// between their outputs: the chip has no second clock multiplexer that both PLLs reach.
//
//   colours: as they are, or as Pr, Y, Pb (on the red, green and blue pins) from
//            Y = 0.299 R + 0.587 G + 0.114 B, Pb = 128 - 0.169 R - 0.331 G + 0.5 B,
//            Pr = 128 + 0.5 R - 0.419 G - 0.081 B, each kept within 0 to 255;
//   syncs:   the pins are low during a pulse; for the HDMI path's picture the mode's two
//            polarity bits turn that round (set = high during a pulse);
//            with composite sync the horizontal pin carries it (low during sync) and the
//            vertical pin stays high.
//
// vga_cs is the composite sync as a positive signal, for the boards that build sync on green
// from it; vga_de says where the picture is.
//
// Everything leaves seven clocks after it came, together.

(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *)
module analog_out (
    input  logic        clk,
    input  logic        sel_h,                       // steady: the HDMI path's picture

    input  logic [23:0] a_rgb,                       // the core's video (R, G, B), positive syncs
    input  logic        a_hs, a_vs, a_de,
    input  logic [23:0] h_rgb,                       // the HDMI path's
    input  logic        h_hs, h_vs, h_de,

    input  logic        csync, ypbpr, pol_h, pol_v,  // steady

    output logic [23:0] vga_rgb,
    output logic        vga_hs, vga_vs,
    output logic        vga_de,
    output logic        vga_cs
);
    logic [23:0] c0, c1, c2, c3, c4, c5;
    logic [5:0]  hs_d, vs_d, de_d;
    logic        cs;

    // 256 times Y, Pb and Pr: each colour part's share as two sums of shifts (a clock), the
    // shares (a clock), two of the three terms (a clock), all of them, with a half for the
    // rounding (a clock)
    logic [15:0] p [14];
    logic [15:0] yr, yg, yb, br, bg, rg, rb, bg3, rb3;
    logic [7:0]  r1, r2, b1, b2;
    logic [16:0] ya, yc, ba, ra;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [16:0] ys, bs, rs;
    /* verilator lint_on UNUSEDSIGNAL */
    function automatic logic [7:0] lim(input logic [8:0] s);         // the sum's whole part
        lim = s[8] ? 8'd255 : s[7:0];
    endfunction
    wire [15:0] r = {8'd0, c0[23:16]}, g = {8'd0, c0[15:8]}, b = {8'd0, c0[7:0]};

    sync_comp u_cs (.clk, .ce(1'b1), .hs(hs_d[4]), .vs(vs_d[4]), .cs);

    always_ff @(posedge clk) begin
        c0   <= sel_h ? h_rgb : a_rgb;
        hs_d <= {hs_d[4:0], sel_h ? h_hs : a_hs};
        vs_d <= {vs_d[4:0], sel_h ? h_vs : a_vs};
        de_d <= {de_d[4:0], sel_h ? h_de : a_de};

        p[0]  <= (r << 6) + (r << 3);   p[1]  <= (r << 2) + r;           //  77 R
        p[2]  <= (g << 7) + (g << 4);   p[3]  <= (g << 2) + (g << 1);    // 150 G
        p[4]  <= (b << 5) - (b << 1);   p[5]  <= b;                      //  29 B: p4 - p5
        p[6]  <= (r << 5) + (r << 3);   p[7]  <= (r << 1) + r;           //  43 R
        p[8]  <= (g << 6) + (g << 4);   p[9]  <= (g << 2) + g;           //  85 G
        p[10] <= (g << 7) - (g << 4);   p[11] <= (g << 2) + g;           // 107 G: p10 - p11
        p[12] <= (b << 4) + (b << 2);   p[13] <= b;                      //  21 B
        r1 <= c0[23:16]; b1 <= c0[7:0];
        c1 <= c0;

        yr <= p[0] + p[1];   yg <= p[2] + p[3];    yb <= p[4] - p[5];
        br <= p[6] + p[7];   bg <= p[8] + p[9];
        rg <= p[10] - p[11]; rb <= p[12] + p[13];
        r2 <= r1; b2 <= b1;
        c2 <= c1;

        ya  <= {1'b0, yr} + {1'b0, yg};
        yc  <= {1'b0, yb} + 17'd128;
        ba  <= 17'd32896 + {2'd0, b2, 7'd0} - {1'b0, br};
        ra  <= 17'd32896 + {2'd0, r2, 7'd0} - {1'b0, rg};
        bg3 <= bg; rb3 <= rb;
        c3  <= c2;

        ys <= ya + yc;
        bs <= ba - {1'b0, bg3};
        rs <= ra - {1'b0, rb3};
        c4 <= c3;

        c5 <= ypbpr ? {lim(rs[16:8]), lim(ys[16:8]), lim(bs[16:8])} : c4;

        vga_rgb <= c5;
        vga_de  <= de_d[5];
        vga_cs  <= cs;
        if (csync) begin
            vga_hs <= ~cs;
            vga_vs <= 1'b1;
        end else begin
            vga_hs <= hs_d[5] ~^ (sel_h & pol_h);
            vga_vs <= vs_d[5] ~^ (sel_h & pol_v);
        end
    end
endmodule
