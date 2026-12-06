// vid_mask.sv - The shadow mask on the HDMI picture (doc/FRAMEWORK_INTERFACE.md section 24.5)
//
// Main sends a cell of up to 16 x 16 entries by 0x3E (ctl_system.sv decodes it: the settings,
// the cell's last row and column, the entries); the cell is repeated over the whole active
// screen, the black around the picture included. An entry says which colours pass (bit 10 red,
// 9 green, 8 blue), how bright the passing ones are (A, bits 7:4: c becomes c * (16 + A) / 16)
// and the blocked ones (B, bits 3:0: c * B / 16), rounded down and kept within 0 to 255.
//
// The screen pixel (x, y) counts from the first active pixel of its line and the first active
// line of the frame (by de, and the frame's start by vs). Doubled, x and y are halved first.
// The entry is the cell's column x mod width and row y mod height; turned, column y mod width
// and row x mod height. So two counters: one across the line, modulo the width (turned: the
// height), and one down the frame, modulo the height (turned: the width).
//
// Main's side (clk): the cell in logic memory (256 entries of 11 bits, written at m_wa), and the
// settings in ctl_system.sv's registers. The video's side (vclk) takes the settings through two
// flip-flops each and uses them from a frame's start (vs rising) on: a frame is masked by one
// set of them. The mask off, every factor is 16 and the picture leaves as it came.
//
// The masked picture leaves four clocks after the one that comes in (i_rgb). The counters
// run on de and vs a clock early (vid_scale.sv's de_e, vs_e); the cell's address is taken from
// them in the clock after (a choice of two, nothing else in front of the cell: the counters'
// next values ahead of the cell's address register, which Quartus takes into the cell itself,
// missed 148.5 MHz by up to 0.27 ns in core 1.6.0's sweep) and the entry read in the next, while
// the pixel waits a clock (c0). The entry is made into a factor a colour (16 + A or B), the three
// products are a DSP block's in the next clock, and the last divides by 16 and keeps the result
// within 255. That is where the HDMI overlay (osd_layer.sv) has the same pixel in its fourth
// register: it lays the menu over this picture too, so the menu itself is never masked (o_rgbx
// there).

(* multstyle = "dsp" *)
module vid_mask (
    input  logic        clk,                         // main's side
    input  logic        m_we,
    input  logic [7:0]  m_wa,                        // row * 16 + column
    input  logic [10:0] m_wd,
    input  logic        mk_on, mk_turn, mk_dbl,      // any clock (steady but for main's changes)
    input  logic [3:0]  mk_rows, mk_cols,            // the cell's last row and last column

    input  logic        vclk,                        // the video's side
    input  logic [23:0] i_rgb,
    input  logic        i_de_e, i_vs_e,              // de and vs of i_rgb, a clock early
    output logic [23:0] o_rgb                        // four clocks after i_rgb
);
    // ---- the cell ----
    logic [7:0]  ma;                                 // the entry of the pixel that comes in next
    logic [10:0] eq, e;                              // it, read; and in a register with the pixel
    lut_ram #(.AW(8), .DW(11)) u_cell (.wclk(clk), .we(m_we), .wa(m_wa), .wd(m_wd), .ra(ma), .q(eq));
    always_ff @(posedge vclk) e <= eq;

    // ---- the settings, brought in, taken at a frame's start ----
    logic [10:0] s1, s2;
    logic        on, turn, dbl;
    logic [3:0]  lx, ly;                             // the last value across and down
    initial begin on = 1'b0; turn = 1'b0; dbl = 1'b0; lx = 4'd0; ly = 4'd0; end
    logic        vs_q, de_q;
    always_ff @(posedge vclk) begin
        s1 <= {mk_on, mk_turn, mk_dbl, mk_rows, mk_cols};
        s2 <= s1;
        vs_q <= i_vs_e;
        de_q <= i_de_e;
        if (i_vs_e && !vs_q) begin
            on   <= s2[10];
            turn <= s2[9];
            dbl  <= s2[8];
            lx   <= s2[9] ? s2[7:4] : s2[3:0];       // turned: across counts the rows
            ly   <= s2[9] ? s2[3:0] : s2[7:4];
        end
    end

    // ---- where the pixel is in the cell ----
    // ux, uy: the entry across and down of the pixel after the one that comes in (de and vs are a
    // clock early here); hx, hy: its first or second half where doubled. The next pixel's are
    // worked out with this one, its address from them a clock later.
    logic [3:0]  ux, uy;
    logic        hx, hy;
    always_ff @(posedge vclk) begin : count
        logic [3:0] nx, ny;
        logic       nhx, nhy;
        nx = ux; nhx = hx; ny = uy; nhy = hy;
        if (!i_de_e) begin
            nx = 4'd0; nhx = 1'b0;
        end else begin
            if (!dbl || hx) nx = (ux == lx) ? 4'd0 : ux + 4'd1;
            nhx = dbl & ~hx;
        end
        if (i_vs_e) begin
            ny = 4'd0; nhy = 1'b0;
        end else if (de_q && !i_de_e) begin          // a line's end
            if (!dbl || hy) ny = (uy == ly) ? 4'd0 : uy + 4'd1;
            nhy = dbl & ~hy;
        end
        ux <= nx; hx <= nhx; uy <= ny; hy <= nhy;
        ma <= turn ? {ux, uy} : {uy, ux};            // {row, column}: the pixel of the clock before
    end

    // ---- the factors, the products, the result ----
    logic [4:0]  f [3];
    logic [7:0]  c0 [3], c1 [3];
    logic [12:0] p [3];
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [7:0] div16(input logic [12:0] x);
        div16 = (x[12] != 1'b0) ? 8'd255 : x[11:4];
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    always_ff @(posedge vclk) begin
        for (int c = 0; c < 3; c++) begin
            // c = 0 blue (entry bit 8), 1 green (9), 2 red (10)
            f[c]  <= !on ? 5'd16 : e[8 + c] ? {1'b1, e[7:4]} : {1'b0, e[3:0]};
            c0[c] <= i_rgb[c*8 +: 8];
            c1[c] <= c0[c];
            p[c]  <= c1[c] * f[c];
            o_rgb[c*8 +: 8] <= div16(p[c]);
        end
    end
endmodule
