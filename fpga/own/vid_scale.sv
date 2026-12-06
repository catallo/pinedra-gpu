// vid_scale.sv - The HDMI picture: the mode's timing and the framebuffer scaled into it
// (doc/FRAMEWORK_INTERFACE.md sections 9.3, 17 and 24)
//
// Runs on the HDMI pixel clock. It counts the mode's lines and pixels (vid_mode.sv's t_*),
// and inside the picture's rectangle (vid_geom.sv's g_*) it shows the framebuffer, whose
// lines vid_fetch.sv reads into five line memories, written a beat of four pixels at a time
// and read a pixel at a time: pixel x of a line at x + the row's offset in its first beat.
//
// How a picture pixel is made: down the frame first, at a framebuffer column, from four lines
// (one memory each; the fifth is the one being read), then across from up to four such columns
// (section 24.4, "vertical first"). Both are sums of products, weights in 256ths, rounded to
// the nearest (128 added, shifted right by 8 keeping the sign) and kept within 0 to 255. The
// weights come from the stepping vid_geom.sv chose for the direction (g_*mode):
//
//   0  nearest: place = step / 2 at the first pixel, + step a pixel (20 bits behind the
//      point, as before section 24); the pixel or line at its whole part, weight 256.
//   2  between two, down the frame only (the picture is smaller, down to half): place =
//      step / 2 - 1/2, + step a line; the line at its whole part and the next, the fraction's
//      top 8 bits the second's weight (places and weights as before section 24).
//   3  the table (main's filter, section 24.4; the picture is no smaller): the place
//      u = (i + 1/2) S / D - 1/2 for picture pixel i, k its whole part, the phase
//      floor(64 (u - k)); the four pixels or lines k - 1 to k + 2 (those beyond the
//      framebuffer's edge are the edge's), weighed with the table's phase, each weight twice
//      main's (which are in 128ths). The places are exact: with 64 S = a D + ra (vid_geom.sv),
//      64 times u's fraction is kept as `ph` and a remainder `r` in 2D-ths, and a pixel adds
//      a to ph and 2 ra to r.
//
// Across, a picture smaller than the framebuffer gets nearest pixels (0) with a filter too:
// the table there would need four columns a clock that may lie anywhere, and the old "between
// two" two columns, which the line memories give only in a form that cost more than the room
// left (fpga/own/README.md, "Filter tables and shadow masks").
//
// Down the frame every stepping takes four lines: n counts lines from two above the
// framebuffer's first (vid_fetch.sv holds the edge's line where the taps reach beyond it),
// line n is in memory n mod 5, and each memory gets the weight of the tap whose line it holds
// (the fifth, the one being read, 0). With 0 and 2 the taps are the place's line and the three
// after it, weighed 256 - w, w, 0, 0: the reader, which reads a line's taps in order, reads
// the ones with a weight first (a picture reduced to a third needs one new line a line).
//
// Across: with 0 the picture pixel takes the column at its place; with 3 one column is added a
// clock to a window of four, `win`, where the place has moved on to the next framebuffer
// pixel. A line of the picture is begun two clocks early for that: the first fills the window
// with column 0, the second adds column k0 + 1, the picture's first pixel k0 + 2 (k0 the first
// pixel's k: -1, or 0 where S = D). Columns beyond the right edge are the last.
//
// The tables (64 phases x 4 taps of 10 bits each, two of them: across and down) are in logic
// memory, written on main's clock (`t_*`, ctl_system.sv) and read here without a clock.
//
// The pixel that leaves is sixteen clocks behind the one counted, as before:
//
//    E    the counted pixel's flags (a_pic, and two clocks ahead of it `a_pre`)
//    E+1  its place: p_idx (0), or x_t and the window's step (3)
//    E+2  the column, kept within the framebuffer
//    E+3  the memories' addresses; E+5 their pixels
//    E+6  the pixels for the five products down the frame (`M`)
//    E+7  the products' sums (DSP blocks); E+8 the column's; E+9 rounded, kept within 0 to 255
//    E+10 the window, and the weights across
//    E+11 the products across; E+12 their sum; E+13 rounded, kept within 0 to 255 (`mix`)
//    E+14 the pixel leaves, black outside the picture (and once more, for the mask)
//
// Around the picture, and while `black` is asked, the screen is black.
//
// Waiting for a frame (section 17): the core may ask that the next frame does not begin yet
// (`fwait`, its hdmi_wait), and the front porch then grows by whole lines. Where the vertical
// sync would begin, at the horizontal sync's first pixel of the front porch's last line,
// `fwait` is looked at. While it is 1 there, one more line of front porch follows, a blank line
// like the others, and it is looked at again at the same pixel of that line; with 4,095 lines
// of front porch behind it the frame goes on whatever `fwait` says. The line's own timing
// never changes, and the vertical sync, the back porch and the picture are the mode's: with
// `fwait` at 0 the frame is the mode's, clock for clock. (The pixel that leaves is sixteen
// clocks behind the one counted, and `fwait` comes through three flip-flops: the level
// counts as it stood eighteen clocks before the horizontal sync's first pixel leaves.)
//
// To the core and to vid_geom.sv: `vbl`. It rises where the front porch ends, at that pixel,
// when the frame goes on (fifteen clocks before the vertical sync's first pixel leaves): that
// is when the next frame's framebuffer is taken (vid_geom.sv; a frame the core finished while
// the front porch was held is the one shown). It falls with the first active line (fourteen
// clocks before its first pixel leaves). It is low through the picture and the whole front
// porch, however long, and rises once a frame.
//
// A line later, at the same pixel, the frame's values are taken here (g_*, f_w: vid_geom.sv
// has had a line's time to work them out, and needs 1.6 us of it) and `fl` toggles for the
// reader; then, and at every line's sync end before a line of the picture, `want` names the
// line that will be the top one of the line after next (with 3 down the frame: the first of
// its four, counted from two above the framebuffer), and `wt` toggles. So the reader has the
// vertical sync and the back porch, less a line, for the picture's first lines. Two lines of
// sync and back porch together are needed for those to be asked for in their order; with one,
// the picture's first line may be wrong, and nothing else. (No mode has so few: the least of
// main's is about fourteen.) A line of the picture is begun two clocks before its first pixel,
// in the line before when the picture begins at the screen's left edge: four clocks of back
// porch are the least for that.
//
// hs and vs are positive pulses; vs changes where hs begins. rgb, hs, vs and de leave
// together.
//
// `rst` (in this clock) holds everything while the mode is changed; afterwards the frame
// begins with its front porch, at whose end the first framebuffer is taken.

(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF; -name AUTO_ROM_RECOGNITION OFF", multstyle = "dsp" *)
module vid_scale (
    input  logic         clk,
    input  logic         rst,

    input  logic [12:0]  t_hact, t_hfp, t_hs, t_hbp, // steady while rst is 0
    input  logic [11:0]  t_vact, t_vfp, t_vs, t_vbp,

    input  logic [11:0]  f_w,                        // the framebuffer's width; steady in the blank's second half
    input  logic [12:0]  g_x0, g_pw,                 // (so are these)
    input  logic [11:0]  g_y0, g_ph,
    input  logic [1:0]   g_hmode, g_vmode,
    input  logic [25:0]  g_hstep, g_vstep,
    input  logic         black,                      // any clock
    input  logic         fwait,                      // any clock: the front porch is not to end yet

    output logic         fl,
    output logic [10:0]  want,
    output logic         wt,

    input  logic         wclk,                       // the line memories' write side (vid_fetch.sv)
    input  logic [4:0]   lb_we,
    input  logic [8:0]   lb_wa,
    input  logic [95:0]  lb_wd,
    input  logic [9:0]   lb_off,                     // each memory's row offset (standing while it is shown)

    input  logic         tclk,                       // the tables' write side (main's 0x2A, ctl_system.sv)
    input  logic         t_we,
    input  logic [8:0]   t_wa,                       // [8] down the frame, [7:2] the phase, [1:0] the tap
    input  logic [9:0]   t_wd,                       // the weight, in 128ths

    output logic [23:0]  rgb,
    output logic [23:0]  rgb_m,                      // rgb again, for the mask (a register of its own)
    output logic         hs, vs, de,
    output logic         de_e, vs_e,                 // de and vs a clock early (vid_mask.sv's counters)
    output logic         vbl
);
    localparam int F = 20;                           // bits behind the point (steppings 0 and 2)
    localparam int D = 13;                           // clocks from the flags to the output

    // ---- the line memories: written a beat of four pixels at a time, read a pixel at a time,
    // each at the column plus its row's offset ----
    logic [10:0] ra [5];
    logic [23:0] q [5];
    genvar gs, gt;
    generate for (gs = 0; gs < 5; gs++) begin : g_lm
        dc_ram_nw #(.AW(9), .WW(96), .RL(2)) u_lm (.wclk, .we(lb_we[gs]), .wa(lb_wa), .wd(lb_wd),
            .rclk(clk), .rce(1'b1), .ra(ra[gs]), .q(q[gs]));
    end endgenerate

    // ---- the tables: a memory a tap, across (h) and down (v) ----
    logic [5:0]  hph8, vph;                          // the phases they are read at
    logic [9:0]  htab [4], vtab [4];
    logic [9:0]  htr [4];                            // E+9: the taps across, read
    logic [9:0]  vtr;                                // the tap down being made, read
    generate for (gt = 0; gt < 4; gt++) begin : g_tab
        lut_ram #(.AW(6), .DW(10)) u_h (.wclk(tclk), .we(t_we && !t_wa[8] && t_wa[1:0] == gt), .wa(t_wa[7:2]),
            .wd(t_wd), .ra(hph8), .q(htab[gt]));
        lut_ram #(.AW(6), .DW(10)) u_v (.wclk(tclk), .we(t_we && t_wa[8] && t_wa[1:0] == gt), .wa(t_wa[7:2]),
            .wd(t_wd), .ra(vph), .q(vtab[gt]));
    end endgenerate

    // ---- the mode's lines and pixels ----
    logic [12:0] hc, h_ss, h_se, h_last, h_lm1;
    logic [11:0] vc, v_ss, v_se, v_last;
    logic [12:0] x0, x1;
    logic [11:0] y0, y1;
    wire         h_end = hc == h_last;

    // the pixel at hc a clock later, with what its line is; its flags another clock later
    logic [12:0] hc1;
    logic [11:0] vc1, vc2;
    logic        ln_pic, ln_act, ln_vs, ln_fl;
    logic        ln_end, ln_act_q;                   // the front porch's last line; ln_act a clock ago
    logic        a_h, a_v, a_hs, a_vs, a_pic;
    logic        a_pre;                              // a_pic two clocks ahead
    logic [12:0] x0m2, x1m2, tam2;                   // for it: x0, x1, t_hact less 2 (x0 at least 0)
    logic        pre0, pre1;                         // the next line's first two pixels are of the picture
    logic        ev_fl;                              // the frame's values are to be taken
    logic        ev_l;                               // a line's sync ends
    logic [11:0] v_ss1, v_se1;                       // the vertical sync's lines, counted from the line before
    logic [11:0] y0m1, y1m1, y1m2;                   // the picture's lines, seen from one and two lines before
    logic        y0_is0, y1_gt1;
    logic [D-1:0] d_de, d_hs, d_vs, d_pic;
    logic        blk;                                // black, a clock later

    // ---- waiting for a frame ----
    logic [2:0]  fwait_s;                            // fwait in this clock
    logic        stay;                               // another line of front porch follows this one
    logic        more;                               // this line is such a one
    logic [11:0] fp_n;                               // lines of front porch so far, this one counted

    // ---- the frame's values, as taken ----
    logic        h3, v3, v2;                         // the table across; the table down; between two down
    logic [11:0] sw1;                                // the framebuffer's last column
    logic [F+10:0] hu_first, hu_add;                 // stepping 0 across: the first place, the step
    logic [F+10:0] vu_first, vu_add;                 // steppings 0 and 2 down
    // stepping 3: 64 S = a D + ra; from them b = 2 ra, b - 2D, and the first pixel's place
    logic [6:0]  h_a, v_a;
    logic [12:0] h_ra, v_ra, h_d, v_d;
    logic [13:0] h_b, v_b;
    logic [14:0] h_bm, v_bm;
    logic [6:0]  h_p0, v_p0;                         // 64 times (u + 1) at the first pixel, whole part (32 to 64)
    logic [13:0] h_r0, v_r0;

    // ---- down the frame: the next picture line ----
    logic [F+10:0] vu;                               // steppings 0 and 2: its place
    logic [5:0]  v_ph;                               // stepping 3: the next picture line's phase,
    logic [13:0] v_r;                                //   remainder
    logic [10:0] v_n;                                //   and first line (counted from two above)
    logic [2:0]  v_n5;                               //   mod 5
    logic        v_adv;                              // the step just made moved the line on
    logic [3:0]  seq;                                // steps after an event
    logic        first_w;                            // the frame's first `want` is due
    logic        want_go;                            // `want` is set in this clock
    logic [5:0]  fw_n;
    logic        nx_pic, nx_more;                    // the line after this sync is of the picture; so is the one after it

    // its first line (counted from two above the framebuffer) and that mod 5: stepping 3's, or
    // the line at the place (0, 2), so that the reader reads the lines with a weight first
    /* verilator lint_off UNUSEDSIGNAL */
    wire  [10:0] uj = vu[F+10:F] + 11'd2;
    /* verilator lint_on UNUSEDSIGNAL */
    wire  [10:0] nj = v3 ? v_n : uj;
    // uj mod 5 in two clocks: 16 is 1 mod 5, so the sum of the place's three nibbles and 2 is
    // uj mod 5 (0 to 39: `uj5s`), whose remainder is a function of six bits (written out as
    // one: Quartus made a divider of `%`)
    function automatic logic [2:0] rem5(input logic [5:0] x);
        logic [2:0] t [64];
        for (int i = 0; i < 64; i++) t[i] = 3'(i % 5);
        rem5 = t[x];
    endfunction
    /* verilator lint_off UNUSEDSIGNAL */
    wire  [10:0] uw = vu[F+10:F];
    /* verilator lint_on UNUSEDSIGNAL */
    logic [5:0]  uj5s;

    // the weights down the frame, a memory each, for the line shown (wv) and the next (ws)
    // wv a copy for each colour, beside that colour's DSP blocks, and before it a stage of its own
    // (ws2): ws1 had to reach the copies the fitter made of a single wv, the far ones over 1 ns
    // late at 148.5 MHz (core 1.6.0's sweep, seeds 14 and 23). ws stands still for a line before
    // wv takes it, so the stage changes no weight
    (* dont_merge *) logic signed [10:0] wv [3][5];
    (* dont_merge *) logic signed [10:0] ws2 [3][5];
    logic signed [10:0] ws1 [5];                     // ws a clock later, ws2 two
    logic        wv_ld;                              // wv takes ws2 in this clock (seq[1] of a picture line)
    logic signed [10:0] ws [5];
    logic [2:0]  wk;                                 // ws being made: the tap; 5 = done
    logic [2:0]  wi;                                 // and its memory
    logic [2:0]  wka, wia;                           // wk and wi a clock later (the table read)
    logic signed [10:0] vt;                          // the tap's weight (256ths), another clock later
    logic [2:0]  vti;                                // its memory
    logic        vtw;                                // it is written
    logic [7:0]  vw;                                 // stepping 2: the weight of the line below the place
    logic [2:0]  nj5;                                // the next line's first line mod 5

    // ---- across a line ----
    logic [F+10:0] hu;                               // stepping 0: the place
    logic [10:0] p_idx;
    // stepping 3: the place of the pixel counted (ph, r), whether it moved on (adv), the
    // window's last column (xk); the two early clocks (ls)
    logic [5:0]  t_ph, x_ph;
    logic [13:0] t_r;
    logic        t_adv;
    logic [12:0] t_xk, x_t;
    logic [1:0]  ls;
    logic        x_add, x_fill;                      // E+1: a column is added to the window; it fills it
    /* verilator lint_off UNUSEDSIGNAL */
    logic [11:0] xs;                                 // E+2: the column (below 2,048)
    /* verilator lint_on UNUSEDSIGNAL */
    logic [5:0]  hsel [2:7];                         // E+2..E+7: the phase across
    logic [8:2]  d_add, d_fill;                      // E+2..E+8 (the window takes them at E+10, from E+9)
    logic        add9, fill9;

    // ---- the colours ----
    logic [7:0]  M [5][3];                           // E+6: the five pixels down the frame, a colour each
    logic signed [20:0] pA [3], pB [3], pC [3];      // E+7
    logic signed [22:0] sA [3];                      // E+8
    logic [7:0]  va [3];                             // E+9: the column's value
    logic [7:0]  win [4][3];                         // E+10
    logic signed [10:0] wh [4];                      // E+10: the weights across
    logic signed [20:0] hA [3], hB [3];              // E+11
    logic signed [22:0] sH [3];                      // E+12
    logic [23:0] mix;                                // E+13
    (* dont_merge *) logic [23:0] rgb_r;             // E+14: rgb's copy for the mask, placed by its own load
    (* dont_merge *) logic show, show_m;             // E+13: the pixel is shown (for rgb, for rgb_r)
    assign rgb_m = rgb_r;

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [7:0] lim(input logic signed [22:0] s);
        // (s + 128) / 256 rounded down, within 0 to 255: s / 256 rounded to the nearest. s / 256
        // rounded down is kept within 0 and 255 first; below 0 or at 255 and more the half added
        // changes nothing of the result, elsewhere it is added to 8 bits
        lim = s[22] ? 8'd0 : (s[21:16] != 6'd0 || s[15:8] == 8'd255) ? 8'd255 : s[15:8] + {7'd0, s[7]};
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    function automatic logic signed [10:0] dbl(input logic [9:0] w);
        dbl = {w, 1'b0};                             // 128ths to 256ths
    endfunction

    always_ff @(posedge clk) begin
        // the mode's figures (steady inputs: a few clocks behind them)
        h_ss   <= t_hact + t_hfp;
        h_se   <= h_ss + t_hs;
        h_last <= h_se + t_hbp - 13'd1;
        h_lm1  <= h_last - 13'd1;
        v_ss   <= t_vact + t_vfp;
        v_se   <= v_ss + t_vs;
        v_last <= v_se + t_vbp - 12'd1;

        // a line that is followed by one more of front porch keeps its number
        hc <= h_end ? 13'd0 : hc + 13'd1;
        if (h_end) begin
            if (!stay) vc <= (vc == v_last) ? 12'd0 : vc + 12'd1;
            more <= stay;
        end

        v_ss1  <= v_ss - 12'd1;
        v_se1  <= v_se - 12'd1;

        hc1    <= hc;
        vc1    <= vc;
        vc2    <= vc1;
        // (with no front porch in the mode the line that keeps its number is the last active
        // one: the lines added behind it are blank all the same)
        ln_pic <= vc >= y0 && vc < y1 && vc < t_vact && !more;
        ln_act <= vc < t_vact && !more;
        ln_act_q <= ln_act;
        // lines are counted from the picture's first pixel, the vertical sync and its porches from
        // where the horizontal sync begins: the sync's first line begins in the line before
        ln_vs  <= vc >= v_ss1 && vc < v_se1;
        ln_end <= vc == v_ss1;
        ln_fl  <= vc == v_ss;

        a_h   <= hc1 < t_hact;
        a_v   <= ln_act;
        a_hs  <= hc1 >= h_ss && hc1 < h_se;
        if (hc1 == h_ss) a_vs <= ln_vs && !stay;
        a_pic <= ln_pic && hc1 >= x0 && hc1 < x1 && hc1 < t_hact;
        // the same two clocks ahead: in the line's last two clocks, of the next line's first two
        // (whose being of the picture nx_pic says from its sync's end on)
        x0m2 <= (x0 >= 13'd2) ? x0 - 13'd2 : 13'd0;
        x1m2 <= (x1 >= 13'd2) ? x1 - 13'd2 : 13'd0;
        tam2 <= t_hact - 13'd2;
        pre0 <= x0 == 13'd0 && x1 != 13'd0;
        pre1 <= x0 <= 13'd1 && x1 > 13'd1 && t_hact > 13'd1;
        if (hc1 == h_lm1)
            a_pre <= nx_pic && pre0;
        else if (hc1 == h_last)
            a_pre <= nx_pic && pre1;
        else
            a_pre <= ln_pic && hc1 >= x0m2 && hc1 < x1m2 && hc1 < tam2;
        if (ln_act && !ln_act_q) vbl <= 1'b0;
        ev_fl <= ln_fl && hc1 == h_ss && vbl;        // (not before a first front porch has ended)
        ev_l  <= hc1 == h_se;
        blk   <= black;

        // ---- the front porch's end: where the vertical sync would begin ----
        // (a clock before a_vs takes ln_vs, and before the line's end: a sync and a back porch
        // are two pixels or more)
        fwait_s <= {fwait_s[1:0], fwait};
        if (hc == h_ss && ln_end) begin
            if (fwait_s[2] && fp_n != 12'd4095) begin
                stay <= 1'b1;
                fp_n <= fp_n + 12'd1;
            end else begin
                stay <= 1'b0;
                fp_n <= t_vfp;
                vbl  <= 1'b1;                        // the next frame's framebuffer is taken
            end
        end

        // ---- the frame's values ----
        if (ev_fl) begin
            x0 <= g_x0; x1 <= g_x0 + g_pw;
            y0 <= g_y0; y1 <= g_y0 + g_ph;
            h3    <= g_hmode == 2'd3;
            v3    <= g_vmode == 2'd3;
            v2    <= g_vmode == 2'd2;
            sw1   <= f_w - 12'd1;
            hu_first <= {6'd0, g_hstep[F+5:1]};
            hu_add   <= {5'd0, g_hstep};
            vu_first <= (g_vmode == 2'd2) ? {6'd0, g_vstep[F+5:1]} - (31'd1 << (F - 1)) : {6'd0, g_vstep[F+5:1]};
            vu_add   <= {5'd0, g_vstep};
            h_a <= g_hstep[19:13]; h_ra <= g_hstep[12:0]; h_d <= g_pw;
            v_a <= g_vstep[19:13]; v_ra <= g_vstep[12:0]; v_d <= {1'b0, g_ph};
            fl       <= ~fl;
            first_w  <= 1'b1;
            fw_n     <= 6'd0;
        end
        // stepping 3's figures, from those (in the clocks after; first used at fw_n 2)
        h_b  <= {h_ra, 1'b0};
        h_bm <= {1'b0, h_ra, 1'b0} - {1'b0, h_d, 1'b0};
        h_p0 <= {1'b0, h_a[6:1]} + 7'd32;
        h_r0 <= (h_a[0] ? {1'b0, h_d} : 14'd0) + {1'b0, h_ra};
        v_b  <= {v_ra, 1'b0};
        v_bm <= {1'b0, v_ra, 1'b0} - {1'b0, v_d, 1'b0};
        v_p0 <= {1'b0, v_a[6:1]} + 7'd32;
        v_r0 <= (v_a[0] ? {1'b0, v_d} : 14'd0) + {1'b0, v_ra};

        // the picture's first line is the next one's: its top line is wanted first
        if (first_w) begin
            fw_n <= fw_n + 6'd1;
            if (fw_n == 6'd2) begin
                vu   <= vu_first;
                v_ph <= v_p0[5:0];
                v_r  <= v_r0;
                v_n  <= {10'd0, v_p0[6]};            // k0 + 1: 0, or 1 where S = D
                v_n5 <= {2'd0, v_p0[6]};
            end
            if (fw_n == 6'd5) wk <= 3'd0;            // its weights, a memory each (from fw_n 6 on)
            if (fw_n == 6'd40) first_w <= 1'b0;
        end

        // ---- a line's sync ends: what the next line shows, and what the one after needs ----
        // (not earlier: the line's last pixels are still on their way through the stages below)
        seq <= {seq[2:0], ev_l};
        if (ev_l) begin
            // the line after this sync is the next one, or line 0 behind the last; and the one after it
            nx_pic  <= (vc2 == v_last) ? y0_is0 : ((y0_is0 || vc2 >= y0m1) && vc2 < y1m1);
            nx_more <= (vc2 == v_last) ? y1_gt1 : (vc2 < y1m2);
        end
        y0_is0 <= y0 == 12'd0;
        y1_gt1 <= y1 > 12'd1;
        y0m1   <= y0 - 12'd1;
        y1m1   <= y1 - 12'd1;
        y1m2   <= (y1 > 12'd1) ? y1 - 12'd2 : 12'd0;
        if (seq[0] && nx_pic) begin
            // the next picture line's place
            vu <= vu + vu_add;
            begin : v_step
                logic [13:0] rb;
                logic [14:0] rbm;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [7:0]  phs;                    // (below 128: bit 7 is never set)
                /* verilator lint_on UNUSEDSIGNAL */
                rb    = v_r + v_b;
                rbm   = {1'b0, v_r} + v_bm;
                phs   = {2'd0, v_ph} + {1'b0, v_a} + {7'd0, !rbm[14]};
                v_r   <= rbm[14] ? rb : rbm[13:0];
                v_ph  <= phs[5:0];
                v_adv <= phs[6];
            end
        end
        for (int s = 0; s < 5; s++) ws1[s] <= ws[s];
        for (int c = 0; c < 3; c++)
            for (int s = 0; s < 5; s++) ws2[c][s] <= ws1[s];
        wv_ld <= seq[0] && nx_pic;
        if (wv_ld)
            for (int c = 0; c < 3; c++)
                for (int s = 0; s < 5; s++) wv[c][s] <= ws2[c][s];
        if (seq[1] && nx_pic) begin
            // the next line's first line (the line's weights: wv_ld, a register of its own)
            v_n  <= v_n + {10'd0, v_adv};
            v_n5 <= (v_n5 == 3'd4 && v_adv) ? 3'd0 : v_n5 + {2'd0, v_adv};
        end
        if (seq[3] && nx_pic) wk <= 3'd0;            // the next line's weights (from seq[3]'s next clock on)
        // the reader is told the line wanted next: the frame's first at fw_n 40, then at seq[3]
        // (decided a clock ahead)
        want_go <= (first_w && fw_n == 6'd39) || (seq[2] && nx_pic && nx_more);
        if (want_go) begin
            want <= nj;
            wt   <= ~wt;
        end
        // the weights of a line to come, a tap a clock: tap t to memory (its first line + t)
        // mod 5, the fifth memory 0. Stepping 3: the table's at the line's phase, doubled;
        // 0 and 2: 256 less the weight of the line below, that weight, 0, 0 (nearest: 256, 0, 0, 0)
        // (read in one clock, made in the next, written in the one after)
        vph <= v_ph;
        vw  <= v2 ? vu[F-1:F-8] : 8'd0;
        uj5s <= {2'd0, uw[3:0]} + {2'd0, uw[7:4]} + {3'd0, uw[10:8]} + 6'd2;
        nj5  <= v3 ? v_n5 : rem5(uj5s);
        wka <= wk;
        wia <= wi;
        vtr <= vtab[wk[1:0]];
        vtw <= wka != 3'd5;
        vti <= wia;
        vt  <= (wka == 3'd4) ? 11'sd0 : v3 ? dbl(vtr)
             : (wka == 3'd0) ? $signed({2'd0, 9'd256 - {1'b0, vw}}) : (wka == 3'd1) ? $signed({3'd0, vw}) : 11'sd0;
        if (vtw) ws[vti] <= vt;
        if (wk != 3'd5) begin
            wi <= (wi == 3'd4) ? 3'd0 : wi + 3'd1;
            wk <= wk + 3'd1;
        end else
            wi <= nj5;

        // ---- across the line ----
        // stepping 0
        if (!a_pic)
            hu <= hu_first;
        else
            hu <= hu + hu_add;
        p_idx <= hu[F+10:F];
        // stepping 3: from two clocks before the picture's first pixel
        if (!(a_pre || a_pic)) begin
            t_ph  <= h_p0[5:0];
            t_r   <= h_r0;
            t_adv <= 1'b1;
            t_xk  <= h_p0[6] ? 13'd0 : 13'h1FFF;     // k0
            ls    <= 2'd0;
            x_add <= 1'b0; x_fill <= 1'b0;
        end else begin
            if (ls != 2'd2) ls <= ls + 2'd1;
            if (ls == 2'd0) begin                    // the window filled with column 0
                x_t <= 13'd0; x_add <= 1'b1; x_fill <= 1'b1;
            end else begin                           // k + 2, added where the place moved on
                x_t  <= t_xk + {12'd0, t_adv};
                t_xk <= t_xk + {12'd0, t_adv};
                x_add <= t_adv; x_fill <= 1'b0;
            end
            if (ls == 2'd2) begin                    // a pixel of the picture: its place, the next one's
                logic [13:0] rb;
                logic [14:0] rbm;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [7:0]  phs;
                /* verilator lint_on UNUSEDSIGNAL */
                rb    = t_r + h_b;
                rbm   = {1'b0, t_r} + h_bm;
                phs   = {2'd0, t_ph} + {1'b0, h_a} + {7'd0, !rbm[14]};
                t_r   <= rbm[14] ? rb : rbm[13:0];
                t_ph  <= phs[5:0];
                t_adv <= phs[6];
            end
        end
        x_ph <= t_ph;

        // E+2: the column
        xs <= !h3 ? {1'b0, p_idx} : (x_t > {1'b0, sw1}) ? sw1 : x_t[11:0];
        hsel[2] <= x_ph;
        d_add[2] <= x_add; d_fill[2] <= x_fill;
        // E+3: the memories' addresses
        for (int s = 0; s < 5; s++) ra[s] <= xs[10:0] + {9'd0, lb_off[s * 2 +: 2]};
        for (int i = 3; i <= 7; i++) hsel[i] <= hsel[i - 1];
        for (int i = 3; i <= 8; i++) begin d_add[i] <= d_add[i - 1]; d_fill[i] <= d_fill[i - 1]; end
        add9 <= d_add[8]; fill9 <= d_fill[8];

        // E+6: the pixels down the frame, each memory's at the column
        for (int s = 0; s < 5; s++)
            for (int c = 0; c < 3; c++) M[s][c] <= q[s][c*8 +: 8];

        for (int c = 0; c < 3; c++) begin
            // E+7: down the frame, the products' sums (a DSP block each pair, and one for M4)
            pA[c] <= $signed({1'b0, M[0][c]}) * wv[c][0] + $signed({1'b0, M[1][c]}) * wv[c][1];
            pB[c] <= $signed({1'b0, M[2][c]}) * wv[c][2] + $signed({1'b0, M[3][c]}) * wv[c][3];
            pC[c] <= $signed({1'b0, M[4][c]}) * wv[c][4];
            // E+8: the column's sum
            sA[c] <= 23'(pA[c]) + 23'(pB[c]) + 23'(pC[c]);
            // E+9
            va[c] <= lim(sA[c]);
            // E+10: the window (without the table across, the column itself in its first place)
            if (!h3)
                win[0][c] <= va[c];
            else if (fill9) begin
                for (int t = 0; t < 4; t++) win[t][c] <= va[c];
            end else if (add9) begin
                win[0][c] <= win[1][c]; win[1][c] <= win[2][c]; win[2][c] <= win[3][c]; win[3][c] <= va[c];
            end
            // E+11: across, the products' sums (a DSP block each pair)
            hA[c] <= $signed({1'b0, win[0][c]}) * wh[0] + $signed({1'b0, win[1][c]}) * wh[1];
            hB[c] <= $signed({1'b0, win[2][c]}) * wh[2] + $signed({1'b0, win[3][c]}) * wh[3];
            // E+12, E+13
            sH[c] <= 23'(hA[c]) + 23'(hB[c]);
            mix[c*8 +: 8] <= lim(sH[c]);
        end
        // E+10: the weights across, the table's at the pixel's phase, or the column alone
        hph8 <= hsel[7];                             // E+8; the taps read into a register at E+9
        for (int t = 0; t < 4; t++) htr[t] <= htab[t];
        for (int t = 0; t < 4; t++) wh[t] <= h3 ? dbl(htr[t]) : (t == 0) ? 11'sd256 : 11'sd0;

        // ---- out ----
        d_de  <= {d_de[D-2:0],  a_h & a_v};
        d_hs  <= {d_hs[D-2:0],  a_hs};
        d_vs  <= {d_vs[D-2:0],  a_vs};
        d_pic <= {d_pic[D-2:0], a_pic};
        // (whether the pixel is shown, a clock ahead: a copy for each output)
        show  <= d_pic[D-2] && !blk;
        show_m <= d_pic[D-2] && !blk;
        rgb   <= show ? mix : 24'd0;
        rgb_r <= show_m ? mix : 24'd0;
        de  <= d_de[D-1];
        hs  <= d_hs[D-1];
        vs  <= d_vs[D-1];
        de_e <= d_de[D-2];
        vs_e <= d_vs[D-2];

        if (rst) begin
            hc <= 13'd0;
            vc <= t_vact;
            a_h <= 1'b0; a_v <= 1'b0; a_hs <= 1'b0; a_vs <= 1'b0; a_pic <= 1'b0; a_pre <= 1'b0;
            ln_pic <= 1'b0; ln_act <= 1'b0; ln_vs <= 1'b0; ln_fl <= 1'b0;
            ln_end <= 1'b0; ln_act_q <= 1'b0;
            stay <= 1'b0; more <= 1'b0; fp_n <= t_vfp;
            vbl <= 1'b0;
            ev_fl <= 1'b0; ev_l <= 1'b0;
            seq <= 4'd0;
            first_w <= 1'b0;
            wk <= 3'd5; wka <= 3'd5;
            want_go <= 1'b0; wv_ld <= 1'b0;
            nx_pic <= 1'b0;
            x0 <= 13'd0; x1 <= 13'd0; y0 <= 12'd0; y1 <= 12'd0;
            d_de <= '0; d_hs <= '0; d_vs <= '0; d_pic <= '0;
            show <= 1'b0; show_m <= 1'b0;
            de <= 1'b0; hs <= 1'b0; vs <= 1'b0; de_e <= 1'b0; vs_e <= 1'b0;
        end
    end
endmodule
