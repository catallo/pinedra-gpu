// vid_scale.sv - The HDMI picture: the mode's timing and the framebuffer scaled into it
// (doc/FRAMEWORK_INTERFACE.md sections 9.3 and 17)
//
// Runs on the HDMI pixel clock. It counts the mode's lines and pixels (vid_mode.sv's t_*),
// and inside the picture's rectangle (vid_geom.sv's g_*) it shows the framebuffer, whose
// lines vid_fetch.sv reads into four line memories: line L in memory L mod 4, a word five
// pixels (four and the next word's first), so that any pixel and its right neighbour are in
// one word.
//
// Each picture pixel is made from one place in the framebuffer: across, a pixel number and
// a weight for its right neighbour; down, a line number and a weight for the line below.
// Both come from the same stepping, by the mode vid_geom.sv chose for the direction:
//
//   0  nearest: place = step / 2 at the first pixel, + step a pixel; the number is its whole
//      part, the weight 0.
//   1  area (no smaller than the source; step = picture pixels a source pixel, at least 1):
//      `e` is the way from this pixel's left edge to the next source pixel's edge, step at
//      first. If it is 1 or more, the pixel lies within its source pixel (weight 0) and
//      e - 1 is the next pixel's; if less, the edge lies inside: the neighbour's weight is
//      1 - e, and the next pixel is of the next source pixel, e + step - 1.
//   2  between two (smaller than the source): place = step / 2 - 1/2, + step a pixel; the
//      number is its whole part, the weight its fraction.
//
// Steps have 20 bits behind the point; a weight is its top 8 bits (0 to 256, 256 = all of
// the neighbour). A colour is left + (right - left) * weight / 256, rounded, then the same
// between the two lines.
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
// A line later, at the same pixel, the frame's values are taken here (g_*, the two offsets:
// vid_geom.sv has had a line's time to work them out, and needs 1.6 us of it) and `fl`
// toggles for the reader; then, and at every line's sync end before a line of the picture,
// `want` names the framebuffer line that will be the top one of the line after next, and
// `wt` toggles. So the reader has the vertical sync and the back porch, less a line, for the
// picture's first lines. Two lines of sync and back porch together are needed for those to
// be asked for in their order; with one, the picture's first line may be wrong, and nothing
// else. (No mode has so few: the least of main's is about fourteen.)
//
// hs and vs are positive pulses; vs changes where hs begins. rgb, hs, vs and de leave
// together.
//
// `rst` (in this clock) holds everything while the mode is changed; afterwards the frame
// begins with its front porch, at whose end the first framebuffer is taken.

(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *)
module vid_scale (
    input  logic         clk,
    input  logic         rst,

    input  logic [12:0]  t_hact, t_hfp, t_hs, t_hbp, // steady while rst is 0
    input  logic [11:0]  t_vact, t_vfp, t_vs, t_vbp,

    input  logic [1:0]   f_boff, f_soff,             // (address / 4) mod 4, (bytes a row / 4) mod 4
    input  logic [12:0]  g_x0, g_pw,                 // steady in the blank's second half
    input  logic [11:0]  g_y0, g_ph,
    input  logic [1:0]   g_hmode, g_vmode,
    input  logic [25:0]  g_hstep, g_vstep,
    input  logic         black,                      // any clock
    input  logic         fwait,                      // any clock: the front porch is not to end yet

    output logic         fl,
    output logic [10:0]  want,
    output logic         wt,

    input  logic         wclk,                       // the line memories' write side (vid_fetch.sv)
    input  logic [3:0]   lb_we,
    input  logic [8:0]   lb_wa,
    input  logic [119:0] lb_wd,

    output logic [23:0]  rgb,
    output logic         hs, vs, de,
    output logic         vbl
);
    localparam int F = 20;                           // bits behind the point
    localparam int D = 13;                           // clocks from the flags to the output

    // ---- the line memories: 0 and 2 hold even lines, 1 and 3 odd ones ----
    logic [8:0]   ra_a, ra_b;
    logic [119:0] q0, q1, q2, q3;
    dc_ram #(.AW(9), .DW(120)) u_lm0 (.wclk, .we(lb_we[0]), .wa(lb_wa), .wd(lb_wd), .rclk(clk), .rce(1'b1), .ra(ra_a), .q(q0));
    dc_ram #(.AW(9), .DW(120)) u_lm1 (.wclk, .we(lb_we[1]), .wa(lb_wa), .wd(lb_wd), .rclk(clk), .rce(1'b1), .ra(ra_b), .q(q1));
    dc_ram #(.AW(9), .DW(120)) u_lm2 (.wclk, .we(lb_we[2]), .wa(lb_wa), .wd(lb_wd), .rclk(clk), .rce(1'b1), .ra(ra_a), .q(q2));
    dc_ram #(.AW(9), .DW(120)) u_lm3 (.wclk, .we(lb_we[3]), .wa(lb_wa), .wd(lb_wd), .rclk(clk), .rce(1'b1), .ra(ra_b), .q(q3));

    // ---- the mode's lines and pixels ----
    logic [12:0] hc, h_ss, h_se, h_last;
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
    logic        ev_fl;                              // the frame's values are to be taken
    logic        ev_l;                               // a line's sync ends
    logic [11:0] v_ss1, v_se1;                       // the vertical sync's lines, counted from the line before
    logic [11:0] y0m1, y1m1, y1m2;                   // the picture's lines, seen from one and two lines before
    logic        y0_is0, y1_gt1;
    logic [D-1:0] d_de, d_hs, d_vs, d_pic;
    logic [1:0]  blk;

    // ---- waiting for a frame ----
    logic [2:0]  fwait_s;                            // fwait in this clock
    logic        stay;                               // another line of front porch follows this one
    logic        more;                               // this line is such a one
    logic [11:0] fp_n;                               // lines of front porch so far, this one counted

    // ---- the frame's values, as taken ----
    logic [1:0]  hmode, vmode, boff, soff;
    logic [F+5:0] h_first, h_add;                    // area: step, step - 1
    logic [F+10:0] hu_first, hu_add;                 // the others: the first place, the step
    logic [F+5:0] v_first, v_add;
    logic [F+10:0] vu_first, vu_add;

    // ---- down the frame: the line being shown and the next ----
    logic [1:0]  dj;                                 // the top framebuffer line of the line shown, mod 4
    logic [8:0]  dw;                                 // the weight of the one below
    logic [F+5:0] ve;                                // the next picture line's: area
    logic [10:0] vj;
    logic [F+10:0] vu;                               // the others
    logic [3:0]  seq;                                // steps after an event
    logic        first_w;                            // the frame's first `want` is due
    logic [5:0]  fw_n;
    logic        nx_pic, nx_more;                    // the line after this sync is of the picture; so is the one after it

    wire  [10:0] nj = (vmode == 2'd1) ? vj : vu[F+10:F];
    wire  [8:0]  nw = (vmode == 2'd1) ? ((ve[F+5:F] != 6'd0) ? 9'd0 : 9'd256 - {1'b0, ve[F-1:F-8]})
                    : (vmode == 2'd2) ? {1'b0, vu[F-1:F-8]} : 9'd0;

    // what the line shown needs of the memories: even lines are in 0 and 2, odd ones in 1 and 3
    logic        sel_a, sel_b;                       // the second of the two
    logic [1:0]  off_a, off_b;
    logic [8:0]  w_b;                                // the weight of the odd line
    function automatic logic [1:0] row_off(input logic [1:0] b, input logic [1:0] s, input logic [1:0] l);
        row_off = b + (l[0] ? s : 2'd0) + (l[1] ? {s[0], 1'b0} : 2'd0);
    endfunction
    wire  [1:0]  dj1 = dj + 2'd1;

    // ---- across a line ----
    logic [F+5:0] he;                                // area: the way to the next source pixel's edge
    logic [10:0] hi;
    logic [F+10:0] hu;                               // the others: the place
    logic [10:0] p_idx;
    logic [8:0]  p_w;
    logic [10:0] r_a, r_b;                           // the pixel's number in each memory's line
    logic [8:0]  w3, w4, w5, w6, w7;
    logic [1:0]  ph_a4, ph_b4, ph_a5, ph_b5, ph_a6, ph_b6;
    logic [2:0]  pr_a4, pr_b4, pr_a5, pr_b5, pr_a6, pr_b6;   // the right neighbour's place in the word
    logic [23:0] l0, r0, l1, r1, l2, r2, l3, r3;     // the two pixels of each memory's word

    // ---- the colours ----
    logic [23:0] la, rta, lb, rtb;                   // left and right, even and odd line
    logic [23:0] la9, lb9, la10, lb10;
    logic signed [8:0]  da [3], db [3];
    logic signed [9:0]  w8, w9;
    logic signed [18:0] pa [3], pb [3];
    logic [23:0] ha, hb, ha12, ha13;
    logic signed [8:0]  dv [3];
    logic signed [9:0]  wv10;
    logic signed [18:0] pv [3];
    logic [23:0] mix;

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [7:0] blend(input logic [7:0] base, input logic signed [18:0] p);
        // base + p / 256, rounded
        logic signed [11:0] s;
        s = $signed({4'd0, base}) + $signed(p[18:8]) + $signed({11'd0, p[7]});
        blend = s[7:0];
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    function automatic logic [23:0] pick(input logic [119:0] wd, input logic [2:0] n);
        pick = wd[n * 24 +: 24];
    endfunction

    always_ff @(posedge clk) begin
        // the mode's figures (steady inputs: a few clocks behind them)
        h_ss   <= t_hact + t_hfp;
        h_se   <= h_ss + t_hs;
        h_last <= h_se + t_hbp - 13'd1;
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
        if (ln_act && !ln_act_q) vbl <= 1'b0;
        ev_fl <= ln_fl && hc1 == h_ss && vbl;        // (not before a first front porch has ended)
        ev_l  <= hc1 == h_se;
        blk   <= {blk[0], black};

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
            hmode <= g_hmode; vmode <= g_vmode;
            boff <= f_boff; soff <= f_soff;
            h_first  <= g_hstep;
            h_add    <= g_hstep - (26'd1 << F);
            hu_first <= (g_hmode == 2'd2) ? {6'd0, g_hstep[F+5:1]} - (31'd1 << (F - 1)) : {6'd0, g_hstep[F+5:1]};
            hu_add   <= {5'd0, g_hstep};
            v_first  <= g_vstep;
            v_add    <= g_vstep - (26'd1 << F);
            vu_first <= (g_vmode == 2'd2) ? {6'd0, g_vstep[F+5:1]} - (31'd1 << (F - 1)) : {6'd0, g_vstep[F+5:1]};
            vu_add   <= {5'd0, g_vstep};
            fl       <= ~fl;
            first_w  <= 1'b1;
            fw_n     <= 6'd0;
        end
        // the picture's first line is the next one's: its top line is wanted first
        if (first_w) begin
            fw_n <= fw_n + 6'd1;
            if (fw_n == 6'd2) begin
                ve <= v_first;
                vj <= 11'd0;
                vu <= vu_first;
            end
            if (fw_n == 6'd40) begin
                want    <= nj;
                wt      <= ~wt;
                first_w <= 1'b0;
            end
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
            dj <= nj[1:0];
            dw <= nw;
            // the next picture line's place
            if (ve[F+5:F] != 6'd0)
                ve[F+5:F] <= ve[F+5:F] - 6'd1;
            else begin
                ve <= ve + v_add;
                vj <= vj + 11'd1;
            end
            vu <= vu + vu_add;
        end
        if (seq[1] && nx_pic) begin
            // the two lines' memories and offsets
            if (!dj[0]) begin
                sel_a <= dj[1];  off_a <= row_off(boff, soff, dj);
                sel_b <= dj[1];  off_b <= row_off(boff, soff, dj1);
                w_b   <= dw;
            end else begin
                sel_b <= dj[1];  off_b <= row_off(boff, soff, dj);
                sel_a <= dj1[1]; off_a <= row_off(boff, soff, dj1);
                w_b   <= 9'd256 - dw;
            end
        end
        if (seq[3] && nx_pic && nx_more) begin
            want <= nj;
            wt   <= ~wt;
        end

        // ---- across the line ----
        if (!a_pic) begin
            he <= h_first;
            hi <= 11'd0;
            hu <= hu_first;
        end else begin
            if (he[F+5:F] != 6'd0)
                he[F+5:F] <= he[F+5:F] - 6'd1;
            else begin
                he <= he + h_add;
                hi <= hi + 11'd1;
            end
            hu <= hu + hu_add;
        end
        p_idx <= (hmode == 2'd1) ? hi : hu[F+10:F];
        p_w   <= (hmode == 2'd1) ? ((he[F+5:F] != 6'd0) ? 9'd0 : 9'd256 - {1'b0, he[F-1:F-8]})
               : (hmode == 2'd2) ? {1'b0, hu[F-1:F-8]} : 9'd0;

        r_a <= p_idx + {9'd0, off_a};
        r_b <= p_idx + {9'd0, off_b};
        w3  <= p_w;

        ra_a  <= r_a[10:2];                          // (the memories' own two registers follow)
        ra_b  <= r_b[10:2];
        ph_a4 <= r_a[1:0]; ph_b4 <= r_b[1:0];
        pr_a4 <= {1'b0, r_a[1:0]} + 3'd1; pr_b4 <= {1'b0, r_b[1:0]} + 3'd1;
        w4    <= w3;
        ph_a5 <= ph_a4; ph_b5 <= ph_b4; pr_a5 <= pr_a4; pr_b5 <= pr_b4; w5 <= w4;
        ph_a6 <= ph_a5; ph_b6 <= ph_b5; pr_a6 <= pr_a5; pr_b6 <= pr_b5; w6 <= w5;

        // the two pixels of each word, then of the memory that holds the line
        l0 <= pick(q0, {1'b0, ph_a6}); r0 <= pick(q0, pr_a6);
        l2 <= pick(q2, {1'b0, ph_a6}); r2 <= pick(q2, pr_a6);
        l1 <= pick(q1, {1'b0, ph_b6}); r1 <= pick(q1, pr_b6);
        l3 <= pick(q3, {1'b0, ph_b6}); r3 <= pick(q3, pr_b6);
        w7 <= w6;
        la  <= sel_a ? l2 : l0;  rta <= sel_a ? r2 : r0;
        lb  <= sel_b ? l3 : l1;  rtb <= sel_b ? r3 : r1;
        w8  <= $signed({1'b0, w7});

        // across: left + (right - left) * weight
        for (int c = 0; c < 3; c++) begin
            da[c] <= $signed({1'b0, rta[c*8 +: 8]}) - $signed({1'b0, la[c*8 +: 8]});
            db[c] <= $signed({1'b0, rtb[c*8 +: 8]}) - $signed({1'b0, lb[c*8 +: 8]});
            pa[c] <= da[c] * w9;
            pb[c] <= db[c] * w9;
            ha[c*8 +: 8] <= blend(la10[c*8 +: 8], pa[c]);
            hb[c*8 +: 8] <= blend(lb10[c*8 +: 8], pb[c]);
            // down: even line + (odd line - even line) * the odd line's weight
            dv[c] <= $signed({1'b0, hb[c*8 +: 8]}) - $signed({1'b0, ha[c*8 +: 8]});
            pv[c] <= dv[c] * wv10;
            mix[c*8 +: 8] <= blend(ha13[c*8 +: 8], pv[c]);
        end
        w9   <= w8;
        la9  <= la;  lb9 <= lb;
        la10 <= la9; lb10 <= lb9;
        wv10 <= $signed({1'b0, w_b});
        ha12 <= ha;  ha13 <= ha12;

        // ---- out ----
        d_de  <= {d_de[D-2:0],  a_h & a_v};
        d_hs  <= {d_hs[D-2:0],  a_hs};
        d_vs  <= {d_vs[D-2:0],  a_vs};
        d_pic <= {d_pic[D-2:0], a_pic};
        rgb <= (d_pic[D-1] && !blk[1]) ? mix : 24'd0;
        de  <= d_de[D-1];
        hs  <= d_hs[D-1];
        vs  <= d_vs[D-1];

        if (rst) begin
            hc <= 13'd0;
            vc <= t_vact;
            a_h <= 1'b0; a_v <= 1'b0; a_hs <= 1'b0; a_vs <= 1'b0; a_pic <= 1'b0;
            ln_pic <= 1'b0; ln_act <= 1'b0; ln_vs <= 1'b0; ln_fl <= 1'b0;
            ln_end <= 1'b0; ln_act_q <= 1'b0;
            stay <= 1'b0; more <= 1'b0; fp_n <= t_vfp;
            vbl <= 1'b0;
            ev_fl <= 1'b0; ev_l <= 1'b0;
            seq <= 4'd0;
            first_w <= 1'b0;
            x0 <= 13'd0; x1 <= 13'd0; y0 <= 12'd0; y1 <= 12'd0;
            d_de <= '0; d_hs <= '0; d_vs <= '0; d_pic <= '0;
            de <= 1'b0; hs <= 1'b0; vs <= 1'b0;
        end
    end
endmodule
