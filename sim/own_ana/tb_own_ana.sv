// tb_own_ana.sv - Bench of fpga/own/vid_meter.sv, sync_comp.sv, dv_out.sv and analog_out.sv
//
// A video signal as the core's scanout makes it (registers of the 100 MHz clock that change
// every 4th clock, every 8th at 15 kHz; fields with and without interlace), and a second one
// on another clock in the HDMI path's place. Checked against doc/FRAMEWORK_INTERFACE.md:
//   3.1   every word of the video measurements, the counter that tells main of a new mode
//         (also of the core's retimed pulse, section 25, and of a change of its "Full screen"
//         level, section 26), and that the words stay while main reads;
//   11.2  composite sync: its leading edges keep the line's distance through the vertical
//         sync; interlaced as the scanout makes it since core 1.6.5 (fields of 263 and 262
//         lines, 313 and 312; the vertical sync with a line sync's beginning in the longer
//         field, half a line before one in the shorter), the one edge more is the shorter
//         field's vertical sync, exactly half a line after a line's; the pins' polarity; the
//         YPbPr matrix; which picture goes out;
//   9.4   direct video's made-up data enable; interlaced as above, the same lines in both
//         fields and every pixel of the picture among them.
// With CLK125 defined (make run125) the core's clock is 125 MHz, as in the 125 MHz core (PND_CLK125):
// the video clock a fifth of it, the scanout's registers changing every 5th clock (10th at 15 kHz), and
// the meter's words of time still in cycles of 10 ns, so every expected value stays as it is.

`timescale 1ns/1ps
module tb_own_ana;
    logic clk = 0, hclk = 0, rst = 1;
    always #3.4 hclk = ~hclk;
`ifdef CLK125
    localparam int CMHZ = 125, CLAST = 4;
    always #4 clk = ~clk;
    logic [2:0] cnt = 0;
    always @(posedge clk) cnt <= (cnt == 3'(CLAST)) ? 3'd0 : cnt + 3'd1;
    wire clk_vid = cnt >= 3'd3;                      // a fifth of clk
`else
    localparam int CMHZ = 100, CLAST = 3;
    always #5 clk = ~clk;
    logic [1:0] cnt = 0;
    always @(posedge clk) cnt <= cnt + 2'd1;
    wire clk_vid = cnt[1];                           // a quarter of clk
`endif

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 30) $display("ERROR %0t: %s", $time, s);
    endtask
    // "on" or "off", as a string (a choice of two literals printed with %s is padded)
    function automatic string on_off(input logic b);
        if (b) return "on";
        return "off";
    endfunction

    // ---- the core's video ----
    int PL = 4, HT = 794, HA = 640, HS0 = 653, HS1 = 749, VT = 525, VA = 480, VS0 = 490, VS1 = 492, V0 = 0;
    bit IL = 0, TI = 0;                              // TI: true interlace, as the scanout's (above)
    logic [23:0] rgb = 0;
    logic        hs = 0, vs = 0, de = 0, f1 = 0, v15k = 0;
    int          px = 0, ln = 0, sub = 0;
    wire  int    vt_f = (TI && f1) ? VT - 1 : VT;    // lines in this field
    logic        ce = 1;
    function automatic logic [23:0] col(input int x, input int y);
        int unsigned h = 32'(x) * 32'h9E3779B1 + 32'(y) * 32'h85EBCA6B;
        h ^= h >> 15; h *= 32'h2C1B3C6D; h ^= h >> 13;
        return h[23:0];
    endfunction
    // changes where the video clock falls: the video clock's registers take it in mid-pixel. PL is a
    // pixel's time in 10 ns (4, 8 at 15 kHz), `sub` steps by a video clock's (40 ns)
    always @(posedge clk) if (int'(cnt) == CLAST) begin
        sub <= sub + 4;
        if (sub + 4 >= PL) begin
            sub <= 0;
            px <= (px == HT - 1) ? 0 : px + 1;
            if (px == HT - 1) begin
                ln <= (ln == vt_f - 1) ? 0 : ln + 1;
                if (ln == vt_f - 1 && IL) f1 <= ~f1;
            end
            de  <= px < HA && ln >= V0 && ln < V0 + VA;
            hs  <= px >= HS0 && px < HS1;
            // (TI, the shorter field: half a line before the line sync's place)
            if (px == ((TI && f1) ? HS0 - HT / 2 : HS0)) vs <= ln >= VS0 && ln < VS1;
            rgb <= (px < HA && ln >= V0 && ln < V0 + VA) ? col(px, ln) : 24'd0;
        end
        v15k <= PL == 8;
    end
    // a pixel every second video clock at 15 kHz
    always @(posedge clk_vid) ce <= (PL == 8) ? ~ce : 1'b1;

    // ---- the HDMI path's picture, on its own clock ----
    logic [23:0] h_rgb = 0;
    logic        h_hs = 0, h_vs = 0, h_de = 0;
    int          hx = 0, hy = 0;
    always @(posedge hclk) begin
        hx <= (hx == 399) ? 0 : hx + 1;
        if (hx == 399) hy <= (hy == 99) ? 0 : hy + 1;
        h_de  <= hx < 320 && hy < 80;
        h_hs  <= hx >= 330 && hx < 360;
        if (hx == 330) h_vs <= hy >= 85 && hy < 88;
        h_rgb <= col(hx + 5000, hy);
    end
    logic hdmi_vs = 0;
    int   hd_period = 1666667;                       // in 10 ns
`ifdef CLK125
    initial forever begin
        #(real'(hd_period) * 10.0 - 1000.0) hdmi_vs = 1;
        #1000 hdmi_vs = 0;
    end
`else
    initial forever begin
        repeat (hd_period - 100) @(posedge clk); #3; hdmi_vs = 1;
        repeat (100) @(posedge clk); #2; hdmi_vs = 0;
    end
`endif

    // ---- the blocks ----
    logic [11:0]  fb_w = 640, fb_h = 480;
    logic         retimed = 0;                       // the core's word that its video's timing changed (section 25)
    int           n_retimed = 0;                     // pulses given
    logic         fill = 0;                          // the core reports no ratio for the picture (section 26)
    int           n_fill = 0;                        // changes of it
    logic         hold = 0;
    logic [287:0] vmeas;
    vid_meter #(.CLK_MHZ(CMHZ)) u_meter (.clk, .rst, .hs, .vs, .de, .f1, .v15k, .hdmi_vs, .fb_w, .fb_h, .retimed,
        .fill, .hold, .vmeas);

    logic        csync = 0, ypbpr = 0, pol_h = 0, pol_v = 0, sel_h = 0;
    logic [23:0] d_rgb, vga_rgb;
    logic        d_hs, d_vs, d_de, vga_hs, vga_vs, vga_de, vga_cs;
    dv_out u_dv (.clk(clk_vid), .ce, .rgb, .hs, .vs, .de, .csync, .enc(1'b0),      // (the colour encoder: sim/own_yc)
        .o_rgb(d_rgb), .o_hs(d_hs), .o_vs(d_vs), .o_de(d_de));
    wire aclk = sel_h ? hclk : clk_vid;
    analog_out u_ana (.clk(aclk), .sel_h, .a_rgb(rgb), .a_hs(hs), .a_vs(vs), .a_de(de),
        .h_rgb, .h_hs, .h_vs, .h_de, .csync, .ypbpr, .pol_h, .pol_v,
        .vga_rgb, .vga_hs, .vga_vs, .vga_de, .vga_cs);

    function automatic int w32(input int n);         // words n and n + 1, n from 1
        return int'(vmeas[(n - 1) * 16 +: 32]);
    endfunction
    function automatic int w16(input int n);
        return int'(vmeas[(n - 1) * 16 +: 16]);
    endfunction

    task automatic fields(input int n);
        repeat (n) @(posedge vs);
        repeat (40) @(posedge clk);
    endtask
    // a pulse of `retimed` (a clock long) in the next field
    task automatic retime();
        @(posedge vs);
        @(posedge de);
        repeat (2000) @(posedge clk);
        retimed <= 1'b1;
        @(posedge clk) retimed <= 1'b0;
        n_retimed++;
    endtask
    task automatic check_meter(input string what);
        // W18: the horizontal syncs that end between the vertical sync's end (with line VS1's
        // sync start) and the first active pixel (line V0's first)
        int bp = (HT - HS1) * PL / 4, top = (VT - VS1 + V0) % VT;
        if (w32(2) != HA) err($sformatf("%s: %0d pixels a line, expected %0d", what, w32(2), HA));
        if (w32(4) != (IL ? 2 * VA : VA)) err($sformatf("%s: %0d active lines, expected %0d", what, w32(4), IL ? 2 * VA : VA));
        if (w32(6) != HT * PL) err($sformatf("%s: a line of %0d clocks, expected %0d", what, w32(6), HT * PL));
        if (w32(8) != VT * HT * PL) err($sformatf("%s: a field of %0d clocks, expected %0d", what, w32(8), VT * HT * PL));
        if (w32(10) != HA * PL) err($sformatf("%s: active for %0d clocks, expected %0d", what, w32(10), HA * PL));
        if (w32(12) < hd_period - 1 || w32(12) > hd_period + 1) err($sformatf("%s: an HDMI frame of %0d clocks, expected %0d", what, w32(12), hd_period));
        if (w32(14) != HA * PL / 4) err($sformatf("%s: active for %0d video clocks, expected %0d", what, w32(14), HA * PL / 4));
        if (w16(16) != PL / 4) err($sformatf("%s: %0d video clocks a pixel, expected %0d", what, w16(16), PL / 4));
        if (w16(17) != bp) err($sformatf("%s: %0d video clocks from the sync's end to the picture, expected %0d", what, w16(17), bp));
        if (w16(18) != top) err($sformatf("%s: %0d lines from the vertical sync's end to the picture, expected %0d", what, w16(18), top));
        if (vmeas[8] !== IL) err($sformatf("%s: interlaced %b", what, vmeas[8]));
        if (vmeas[15:9] != 0) err({what, ": bits that are to be 0"});
    endtask
    // W18 after each of n fields: one number, whichever field has just ended
    task automatic w18_fields(input string what, input int n, input int want);
        repeat (n) begin
            fields(1);
            if (w16(18) != want) err($sformatf("%s: W18 is %0d after a field, %0d expected after every field", what, w16(18), want));
        end
    endtask
    task automatic video(input int pl, input int ht, input int ha, input int hs0, input int hs1,
                         input int vt, input int va, input int vs0, input int vs1, input int v0, input bit il,
                         input bit ti = 0);
        @(negedge clk);
        PL = pl; HT = ht; HA = ha; HS0 = hs0; HS1 = hs1; VT = vt; VA = va; VS0 = vs0; VS1 = vs1; V0 = v0; IL = il; TI = ti;
        px = 0; ln = 0; sub = 0;
        if (!il) f1 = 0;
    endtask

    // ---- composite sync: every leading edge where a line's sync begins ----
    logic cs_q = 0, hsd_q = 0, dhs_q = 0;
    int   cs_low = 0, vs_long = 0;                   // pixels the composite sync has been off; the vertical sync on
    int   since_hs = 0, n_cs_edges = 0, n_cs_in_vs = 0;
    int   n_cs_half = 0;                             // TI: edges half a line after a line's (the shorter field's vertical sync)
    bit   cs_chk = 0;
    always @(posedge clk_vid) if (ce) begin
        cs_q <= d_hs; hsd_q <= hs;
        since_hs <= (hs && !hsd_q) ? 1 : since_hs + 1;
        vs_long  <= vs ? vs_long + 1 : 0;
        cs_low <= d_hs ? 0 : cs_low + 1;
        if (cs_chk && d_hs && !cs_q) begin
            n_cs_edges++;
            // inside the vertical sync the gap before the edge is as long as a horizontal sync
            if (csync && vs && vs_long > 2 * HT && cs_low != HS1 - HS0)
                err($sformatf("composite sync: a gap of %0d pixels inside the vertical sync, a sync is %0d", cs_low, HS1 - HS0));
            if (vs && csync) n_cs_in_vs++;
            // the composite sync is a pixel behind the syncs; true interlace: the shorter field's
            // vertical sync begins half a line after a line's sync, and the composite sync with it
            if (TI && csync && f1 && vs && since_hs - 1 == HT - HT / 2) n_cs_half++;
            else if (since_hs != 1) err($sformatf("composite sync begins %0d pixels after the line's sync began", since_hs - 1));
        end
    end

    // ---- direct video's data enable ----
    int  dv_since_hs = 99, dv_lines = 0, dv_on = 0, dv_len = 0;
    bit  dv_chk = 0;
    logic vs_qq = 0, hs_qq = 0;
    int  first_on = -1, last_on = -1;
    always @(posedge clk_vid) if (ce) begin
        vs_qq <= vs; hs_qq <= hs;
        dv_since_hs <= hs ? 0 : dv_since_hs + 1;
        if (!vs && vs_qq) begin dv_lines <= 0; first_on <= -1; last_on <= -1; end
        else if (hs && !hs_qq && !vs) dv_lines <= dv_lines + 1;
        if (vs && !vs_qq && dv_chk) begin
            // lines begun between the two syncs: on from the first of them to the fourth from the end
            if (first_on != 1) err($sformatf("direct video: the data enable begins in line %0d after the vertical sync", first_on));
            if (last_on != dv_lines - 4) err($sformatf("direct video: the data enable ends in line %0d of %0d", last_on, dv_lines));
        end
        // (d_de is a pixel behind)
        if (d_de) begin
            if (first_on < 0) first_on <= dv_lines;
            last_on <= dv_lines;
        end
    end
    logic [4:0] hs_hist = 0;
    logic       de_q1 = 0;
    bit         de_all = 0;                          // the mode's whole picture lies inside the data enable (60 Hz)
    int         n_ti_de = 0;                         // TI: fields whose data enable was checked
    always @(posedge clk_vid) if (ce) begin
        hs_hist <= {hs_hist[3:0], hs};
        // true interlace: every pixel of the picture goes out with the data enable, in both fields
        // (480i. The 50 Hz modes have two blank lines before the field sync and the data enable ends
        // three before it: their last line goes without it, at 576i as at 288p)
        de_q1 <= de;
        if (dv_chk && TI && de_all && de_q1 && !d_de) err($sformatf("direct video: a pixel of the picture without data enable, field %0d", f1));
        if (dv_chk && TI && vs && !vs_qq) n_ti_de++;
        // the pixel that leaves now came one pixel ago: sync then, or within the four before it
        if (dv_chk && d_de && hs_hist != 0) err("direct video: data enable within four pixels of the horizontal sync");
        if (dv_chk && !d_de && hs_hist == 0 && first_on > 0 && dv_lines > 1 && dv_lines < last_on && !vs && !vs_qq)
            err("direct video: data enable missing inside a line");
    end

    // ---- the analog pins ----
    typedef struct packed { logic [23:0] c; logic hs, vs, de; } v_t;
    v_t   ad [7];
    bit   ana_chk = 0;
    int   n_ana = 0, n_ycc = 0;
    always @(posedge aclk) begin
        v_t n;
        n.c = sel_h ? h_rgb : rgb; n.hs = sel_h ? h_hs : hs; n.vs = sel_h ? h_vs : vs; n.de = sel_h ? h_de : de;
        ad[6] <= ad[5]; ad[5] <= ad[4]; ad[4] <= ad[3]; ad[3] <= ad[2]; ad[2] <= ad[1]; ad[1] <= ad[0]; ad[0] <= n;
        if (ana_chk) begin
            v_t e = ad[6];
            n_ana++;
            if (vga_de !== e.de) err("analog: data enable");
            if (!csync) begin
                if (vga_hs !== (e.hs ~^ (sel_h & pol_h)) || vga_vs !== (e.vs ~^ (sel_h & pol_v)))
                    err($sformatf("analog: sync pins %b %b for syncs %b %b", vga_hs, vga_vs, e.hs, e.vs));
            end else begin
                if (vga_vs !== 1'b1) err("analog: the vertical pin is not high with composite sync");
                if (vga_hs !== ~vga_cs) err("analog: the horizontal pin is not the composite sync");
                if (!e.vs && vga_cs !== e.hs && past_ok) err("analog: composite sync outside the vertical sync is not the horizontal sync");
            end
            if (!ypbpr) begin
                if (vga_rgb !== e.c) err($sformatf("analog: %06x, expected %06x", vga_rgb, e.c));
            end else begin
                real r = real'(e.c[23:16]), g = real'(e.c[15:8]), b = real'(e.c[7:0]);
                real y = 0.299 * r + 0.587 * g + 0.114 * b;
                real pb = 128.0 - 0.169 * r - 0.331 * g + 0.5 * b;
                real pr = 128.0 + 0.5 * r - 0.419 * g - 0.081 * b;
                real dy = real'(vga_rgb[15:8]) - y, dpb = real'(vga_rgb[7:0]) - pb, dpr = real'(vga_rgb[23:16]) - pr;
                n_ycc++;
                if (dy > 1.2 || dy < -1.2 || dpb > 1.2 || dpb < -1.2 || dpr > 1.2 || dpr < -1.2)
                    err($sformatf("YPbPr of %06x: %0d %0d %0d, by the matrix %f %f %f", e.c, vga_rgb[15:8], vga_rgb[7:0], vga_rgb[23:16], y, pb, pr));
            end
        end
    end
    bit past_ok = 0;
    always @(posedge aclk) past_ok <= ana_chk;

    initial begin
        repeat (10) @(posedge clk);
        rst = 0;
        // 480p as the scanout makes it
        video(4, 794, 640, 653, 749, 525, 480, 490, 492, 0, 0);
        fields(3);
        check_meter("480p");
        begin
            // the counter: a new mode, once it has stayed for 15 fields
            int c0 = int'(vmeas[7:0]);
            // 240p at 15 kHz: half the lines, a pixel every second video clock
            video(8, 796, 640, 664, 722, 262, 240, 243, 246, 0, 0);
            fields(4);
            check_meter("240p");
            cs_chk = 1; dv_chk = 1;
            csync = 1;
            fields(8);
            if (int'(vmeas[7:0]) != c0) err("the counter went up before the new mode had stayed for 15 fields");
            fields(10);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("the counter did not tell of the new mode (%0d, was %0d)", vmeas[7:0], c0));
            c0 = int'(vmeas[7:0]);
            fields(6);
            if (int'(vmeas[7:0]) != c0) err("the counter goes up without a new mode");
            // the framebuffer's size: a new mode too
            fb_w = 800; fb_h = 600;
            fields(20);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("the counter did not tell of the framebuffer's new size (%0d, was %0d)", vmeas[7:0], c0));
            // the core's word that its video's timing changed (section 25): a pulse alone is a
            // new mode, told once after 15 fields as the size's change is; no pulse, no change
            c0 = int'(vmeas[7:0]);
            fields(20);
            if (int'(vmeas[7:0]) != c0) err("the counter goes up without a pulse or a change");
            retime();
            fields(14);
            if (int'(vmeas[7:0]) != c0) err("the core's retimed pulse: the counter went up before 15 fields");
            fields(3);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("the counter did not tell of the core's retimed pulse (%0d, was %0d)", vmeas[7:0], c0));
            c0 = int'(vmeas[7:0]);
            fields(20);
            if (int'(vmeas[7:0]) != c0) err("the counter told of the retimed pulse more than once");
            // a pulse and a change of the framebuffer's size in the same field: one new mode
            // (two toggles would cancel), and so are pulses in two fields in a row
            fork
                retime();
                begin @(posedge vs); @(posedge de); repeat (5000) @(posedge clk); fb_w = 640; fb_h = 480; end
            join
            fields(20);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("a pulse and a size's change in one field: the counter %0d, was %0d", vmeas[7:0], c0));
            c0 = int'(vmeas[7:0]);
            retime(); retime();
            fields(20);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("pulses in two fields in a row: the counter %0d, was %0d", vmeas[7:0], c0));
            $display("the core's retimed pulse (section 25): %0d pulses, each a new mode told once after 15 fields, none without", n_retimed);
            // "Full screen" (section 26): a change of the core's level `fill`, on or off, is a new
            // mode told once after 15 fields, as a change of the framebuffer's size is; no change,
            // no count. With a size's change or a retimed pulse in the same field: one new mode.
            c0 = int'(vmeas[7:0]);
            fields(20);
            if (int'(vmeas[7:0]) != c0) err("the counter goes up without a change (before \"Full screen\")");
            for (int k = 0; k < 2; k++) begin
                @(posedge vs); @(posedge de); repeat (3000) @(posedge clk);
                fill = ~fill; n_fill++;
                fields(14);
                if (int'(vmeas[7:0]) != c0) err($sformatf("\"Full screen\" %s: the counter went up before 15 fields", on_off(fill)));
                fields(3);
                if (int'(vmeas[7:0]) != ((c0 + 1) & 255))
                    err($sformatf("\"Full screen\" %s: the counter did not tell of it (%0d, was %0d)", on_off(fill), vmeas[7:0], c0));
                c0 = int'(vmeas[7:0]);
                fields(20);
                if (int'(vmeas[7:0]) != c0) err($sformatf("\"Full screen\" %s: the counter told of it more than once", on_off(fill)));
            end
            fork
                begin @(posedge vs); @(posedge de); repeat (3000) @(posedge clk); fill = 1; n_fill++; end
                begin @(posedge vs); @(posedge de); repeat (5000) @(posedge clk); fb_w = 800; fb_h = 600; end
            join
            fields(20);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("\"Full screen\" and a size's change in one field: the counter %0d, was %0d", vmeas[7:0], c0));
            c0 = int'(vmeas[7:0]);
            fork
                retime();
                begin @(posedge vs); @(posedge de); repeat (5000) @(posedge clk); fill = 0; n_fill++; end
            join
            fields(20);
            if (int'(vmeas[7:0]) != ((c0 + 1) & 255)) err($sformatf("\"Full screen\" off and a retimed pulse in one field: the counter %0d, was %0d", vmeas[7:0], c0));
            c0 = int'(vmeas[7:0]);
            fields(20);
            if (int'(vmeas[7:0]) != c0) err("the counter goes up without a change (after \"Full screen\")");
            $display("\"Full screen\" (section 26): %0d changes of the level, each a new mode told once after 15 fields, none without", n_fill);
        end
        if (n_cs_in_vs < 60) err($sformatf("composite sync: %0d edges inside the vertical syncs, a line each expected", n_cs_in_vs));
        // the pins: as they come, YPbPr, composite sync
        csync = 0; repeat (20) @(posedge aclk); ana_chk = 1;
        fields(1);
        ypbpr = 1; ana_chk = 0; repeat (20) @(posedge aclk); ana_chk = 1;
        fields(1);
        ypbpr = 0; csync = 1; ana_chk = 0; repeat (20) @(posedge aclk); ana_chk = 1;
        fields(2);
        csync = 0; ana_chk = 0; cs_chk = 0; dv_chk = 0;
        // interlaced: 480i
        video(8, 794, 640, 664, 722, 263, 240, 243, 246, 0, 1);
        fields(4);
        check_meter("480i");
        dv_chk = 1; fields(3); dv_chk = 0;
        // true interlace, as the scanout makes it since core 1.6.5: 480i and 576i, the composite
        // sync's edges and direct video's data enable (the first fields set the counts up)
        begin
            int h0;
            video(8, 794, 640, 664, 722, 263, 240, 243, 246, 0, 1, 1);
            csync = 1;
            fields(4);
            h0 = n_cs_half;
            cs_chk = 1; dv_chk = 1; de_all = 1;
            w18_fields("480i", 6, 16);               // 17 after the longer field's sync, 16 after the shorter one's: 16
            cs_chk = 0; dv_chk = 0; de_all = 0;
            if (n_cs_half - h0 != 3) err($sformatf("480i: %0d composite sync edges at the half line in 6 fields, 3 expected", n_cs_half - h0));
            video(8, 800, 640, 666, 725, 313, 288, 290, 293, 0, 1, 1);
            fields(4);
            h0 = n_cs_half;
            cs_chk = 1; dv_chk = 1;
            w18_fields("576i", 6, 19);               // 20 and 19: 19
            cs_chk = 0; dv_chk = 0;
            if (n_cs_half - h0 != 3) err($sformatf("576i: %0d composite sync edges at the half line in 6 fields, 3 expected", n_cs_half - h0));
            if (n_ti_de < 10) err($sformatf("true interlace: the data enable checked in %0d fields", n_ti_de));
            $display("true interlace: %0d half-line edges of the composite sync, the data enable checked in %0d fields", n_cs_half, n_ti_de);
            csync = 0;
        end
        // main reads: the words stay
        begin
            logic [287:0] v0;
            hold = 1;
            v0 = vmeas;
            video(4, 794, 640, 653, 749, 525, 480, 490, 492, 0, 0);
            fields(3);
            if (vmeas !== v0) err("the words changed while main was reading");
            hold = 0;
            fields(2);
            if (vmeas === v0) err("the words did not follow once main had read");
            check_meter("480p again");
        end
        // the HDMI path's picture on the pins, with the mode's polarities
        ana_chk = 0;
        sel_h = 1;
        repeat (50) @(posedge hclk);
        for (int p = 0; p < 4; p++) begin
            pol_h = p[0]; pol_v = p[1];
            repeat (20) @(posedge hclk);
            ana_chk = 1;
            repeat (100000) @(posedge hclk);
            ana_chk = 0;
        end
        ypbpr = 1;
        repeat (20) @(posedge hclk);
        ana_chk = 1;
        repeat (100000) @(posedge hclk);
        ana_chk = 0;

        $display("tb_own_ana: %0d composite sync edges (%0d inside a vertical sync), %0d pixels at the pins (%0d as YPbPr), %0d errors",
                 n_cs_edges, n_cs_in_vs, n_ana, n_ycc, errors);
        if (errors == 0 && n_ana > 500000 && n_ycc > 100000 && n_fill == 4) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #8s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
