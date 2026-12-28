// tb_own_top.sv - The framework as a whole, with stand-ins for Intel's blocks and for the core
//
// Not a test of the blocks (each has its own bench) but of their wiring in pinedra_top.sv:
// main finds the identity word, reads the configuration string, sets a mode with its PLL
// writes and the configuration word; the start reaches the PLL's block, HDMI then runs with
// that mode's timing and shows the framebuffer read through memory port 0; the menu sent to
// both overlays appears on HDMI and on the analog pins; with direct video the HDMI pins
// follow the core's own video on its clock. The core's wait for a frame (section 17) reaches
// the output: HDMI's frame grows by whole lines, the frame after it shows the picture and the
// menu as any other, the blank level rises once a frame; in direct video the wait is not
// obeyed. The core stays in reset until main has started;
// what this framework answers for itself; the I/O board's LED and sync-on-green pins without
// and with an expander.
// Colour for composite and S-Video screens (section 19): main's command 0x41 reaches the
// encoder in the analog path. With 19.2's numbers every line has its burst in its place, of
// the carrier the numbers name and of the height and swing the colour system has; green carries
// the luma (or, composite, the blank level of the mean, with red still); YPbPr gives way; the
// analog pins with the scaler's picture stay the scaler's; direct video carries what the
// analog pins carry. Off, both outputs are what the path was before the encoder (its modules
// from the repository's history beside the framework's), clock for clock, and so are the HDMI
// pins in direct video. The measurements' W19 and W20 answer 0.
// The colour carrier on the vertical sync pin (section 32): with P6 and composite sync as many
// edges in a field as the increment names (NTSC, PAL, PAL-M), and every other analog output as
// before the encoder. With separate syncs, YPbPr, the scan doubler, the scaler's picture or P6
// clear the vertical sync pin is as before too, clock for clock.
// The core's say in the menu (section 23): 0x2E answers the mask the core gives, word for word,
// and 0 after the core's reset; a request of the core's makes the option word's bits 63:0 its
// bits, bits 127:64 stay main's, 0x29's count goes up by one and main reads the word back, the
// core's inputs follow; main's write afterwards replaces the word as before.
// The core's retimed pulse (section 25) and a change of its "Full screen" level `pic_fill`, on
// and off (section 26), each make W1's counter of the measurements go up once, 15 fields on;
// without either it stands. With the level on main reads no ratio for the picture (0x40).

`timescale 1ns/1ps
module tb_own_top;
    logic clk1 = 0, clk2 = 0, clk3 = 0;
    always #10 clk1 = ~clk1;
    always #10.1 clk2 = ~clk2;
    always #9.9 clk3 = ~clk3;

    wire        hdmi_clk, hdmi_de, hdmi_hs, hdmi_vs, hdmi_i2s, hdmi_lrclk, hdmi_bclk, hdmi_mclk;
    wire [23:0] hdmi_d;
    wire        hdmi_scl, hdmi_sda;
    wire [5:0]  vga_r, vga_g, vga_b;
    wire        vga_hs, vga_vs, aud_l, aud_r, aud_spdif, led_user, led_disk, led_power;
    wire [3:0]  sd2_dat;
    wire        sd2_cmd, sd2_clk, alt_cs, alt_clk, alt_mosi, alt_cd_spdif, io_scl, io_sda;
    wire [6:0]  user_io;
    wire        adc_convst, adc_sck, adc_sdi;
    wire [7:0]  led;
    wire [12:0] sdram_a;
    wire [1:0]  sdram_ba;
    wire [15:0] sdram_dq;
    wire        sdram_dqml, sdram_dqmh, sdram_clk, sdram_cke, sdram_we_n, sdram_cas_n, sdram_cs_n, sdram_ras_n;
    pullup (hdmi_scl); pullup (hdmi_sda); pullup (io_scl); pullup (io_sda); pullup (alt_cd_spdif);

    pinedra_top #(.START(3000)) dut (
        .clk1_50(clk1), .clk2_50(clk2), .clk3_50(clk3),
        .hdmi_clk, .hdmi_de, .hdmi_hs, .hdmi_vs, .hdmi_d, .hdmi_int(1'b1), .hdmi_scl, .hdmi_sda,
        .hdmi_i2s, .hdmi_lrclk, .hdmi_bclk, .hdmi_mclk,
        .vga_r, .vga_g, .vga_b, .vga_hs, .vga_vs, .io_en_n(1'b0),
        .aud_l, .aud_r, .aud_spdif, .led_user, .led_disk, .led_power,
        .btn_user_n(1'b1), .btn_osd_n(1'b1), .btn_reset_n(1'b1),
        .sd2_dat, .sd2_cmd, .sd2_clk, .alt_cs, .alt_clk, .alt_mosi, .alt_miso(1'b1), .alt_cd_spdif, .io_scl, .io_sda,
        .user_io, .adc_convst, .adc_sck, .adc_sdi, .adc_sdo(1'b0), .sw_lo(2'b00),
        .key_n(2'b11), .sw(2'b00), .led,
        .sdram_a, .sdram_ba, .sdram_dq, .sdram_dqml, .sdram_dqmh, .sdram_clk, .sdram_cke, .sdram_we_n,
        .sdram_cas_n, .sdram_cs_n, .sdram_ras_n);

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 25) $display("ERROR %0t: %s", $time, s);
    endtask
    // "on" or "off", as a string (a choice of two literals printed with %s is padded)
    function automatic string on_off(input logic b);
        if (b) return "on";
        return "off";
    endfunction

    // ---- main ----
    logic [15:0] m_ans;
    logic [2:0]  m_sel = 3'b000;                     // S2, S1, S0
    task automatic out(input logic [31:0] v);  #37; dut.u_hps.fpga_interfaces.gp = v; endtask
    task automatic xfer(input logic [15:0] w);
        int n = 0;
        out({2'b10, 9'd0, m_sel, 1'b0, 1'b0, w});
        out({2'b10, 9'd0, m_sel, 1'b1, 1'b0, w});
        while (!dut.gp_in[17] && n < 5000000) begin #20; n++; end
        if (n >= 5000000) err("no acknowledge");
        m_ans = dut.gp_in[15:0];
        out({2'b10, 9'd0, m_sel, 1'b0, 1'b0, w});
        n = 0;
        while (dut.gp_in[17] && n < 10000) begin #20; n++; end
        if (n >= 10000) err("the acknowledge stays");
    endtask
    task automatic sel(input logic [2:0] s);  m_sel = s; out({2'b10, 9'd0, s, 1'b0, 1'b0, 16'd0}); #100; endtask
    task automatic done();  sel(3'b000); endtask

    // ---- HDMI, measured ----
    int   h_w = 0, h_lines = 0, h_x = 0, h_y = 0, n_frames = 0, n_colour = 0, n_lit_h = 0, n_lit_a = 0;
    // from one vertical sync to the next: the clocks, the coloured pixels, the menu's lit ones;
    // the sync's own length, and the clocks from its start to the picture's first pixel; how
    // long before it the blank level for the core rose
    int   f_ck = 0, f_per = 0, f_col = 0, f_lit = 0, c_col = 0, c_lit = 0;
    int   vs_len = 0, vs_to_de = 0, c_vs = 0, c_bp = 0, since_vbl = 1000000, vbl_lead = 0;
    bit   bp_run = 0;
    logic vbl_q = 0;
    always @(posedge dut.clk_hdmi) begin
        vbl_q <= dut.vbl;
        since_vbl <= (dut.vbl && !vbl_q) ? 0 : since_vbl + 1;
    end
    logic de_q = 0, vs_q = 0;
    always @(negedge hdmi_clk) begin                 // the pin's clock is turned round: its falling edge is the data's
        de_q <= hdmi_de; vs_q <= hdmi_vs;
        f_ck++;
        if (hdmi_de) begin
            h_x <= h_x + 1;
            if (hdmi_d != 0) begin n_colour++; c_col++; end
            if (hdmi_d == 24'hFEF100) begin n_lit_h++; c_lit++; end
        end
        if (de_q && !hdmi_de) begin h_w <= h_x; h_x <= 0; h_y <= h_y + 1; end
        if (hdmi_vs && !vs_q) begin f_per = f_ck; f_ck = 0; f_col = c_col; c_col = 0; f_lit = c_lit; c_lit = 0; end
        if (hdmi_vs) c_vs++;
        if (!hdmi_vs && vs_q) begin vs_len = c_vs; c_vs = 0; end
        if (hdmi_vs && !vs_q) begin c_bp = 0; bp_run = 1; vbl_lead = since_vbl; end
        else if (bp_run) begin
            c_bp++;
            if (hdmi_de) begin vs_to_de = c_bp; bp_run = 0; end
        end
        if (hdmi_vs && !vs_q) begin h_lines <= h_y; h_y <= 0; n_frames <= n_frames + 1; if ($test$plusargs("dbg")) $display("%0t vs rise: lines %0d w %0d run %b prst %b dv %b", $time, h_y, h_w, dut.run, dut.prst, dut.dv); end
    end
    always @(posedge dut.clk_vid) if ({vga_r, vga_g, vga_b} == {6'h3F, 6'h3C, 6'h00}) n_lit_a++;
    // the scaler's own frame, whatever the pins show
    int   s_ck = 0, s_per = 0;
    logic svs_q = 0;
    always @(posedge dut.clk_hdmi) begin
        s_ck++;
        svs_q <= dut.s_vs;
        if (dut.s_vs && !svs_q) begin s_per = s_ck; s_ck = 0; end
    end
    realtime t_hck = 0, hck_per = 0;
    always @(posedge hdmi_clk) begin hck_per = $realtime - t_hck; t_hck = $realtime; end

    // ---- the I/O board's pins with two uses ----
    bit   pins_chk = 0, pins_x = 0;                  // check them; an expander is there
    int   n_cs_hi = 0, n_cs_z = 0, n_dk_hi = 0, n_dk_lo = 0, n_uclk = 0;
    logic lu_q = 0;
    always @(posedge dut.clk_vid) begin
        if (alt_cs !== 1'bz && alt_cs !== 1'b1) err("the SD chip select's pin is driven low");
        if (pins_chk && !pins_x) begin
            if (dut.cfg[9] && dut.vga_cs)  begin if (alt_cs !== 1'bz) err("sync on green, older boards: not released during the sync"); n_cs_z++; end
            if (dut.cfg[9] && !dut.vga_cs) begin if (alt_cs !== 1'b1) err("sync on green, older boards: not high between the syncs"); n_cs_hi++; end
            if (!dut.cfg[9] && alt_cs !== 1'bz) err("the SD chip select's pin is not released without sync on green");
            if (dut.u_core.rend) begin
                // (a released pin reads 0 here: ask for "not released" as well)
                if (led_user === 1'bz || led_user !== 1'b0) err("the user LED is not lit while the core renders");
                if (led_disk === 1'bz || led_disk !== 1'b0) err("the disk LED is not lit while the core renders");
            end else begin
                if (led_user !== 1'bz) err("the user LED's pin is not released without an expander");
                if (led_disk !== 1'bz) err("the disk LED's pin is not released without an expander");
            end
            if (led_power === 1'bz || led_power !== 1'b0) err("the power LED is not lit");
        end
        if (pins_chk && pins_x) begin
            if (alt_cs !== 1'bz) err("the SD chip select's pin is not released with an expander");
            if (led_disk !== (dut.cfg[9] & ~dut.vga_cs)) err("sync on green with an expander: not low during the sync and high between, or not low without it");
            if (led_disk === 1'b1) n_dk_hi++; else n_dk_lo++;
            if (led_power !== dut.vga_de) err("the power LED's pin is not the analog data enable with an expander");
        end
    end
    always @(led_user) if (pins_chk && pins_x) n_uclk++;         // the analog pixel clock: its edges

    // ---- colour for composite and S-Video screens (section 19) ----
    // The path as it was before the encoder, fed with the analog overlay's video on its clock
    logic [23:0] ra_rgb, rd_rgb;
    logic        ra_hs, ra_vs, ra_de, ra_cs, rd_hs, rd_vs, rd_de;
    analog_out_before u_ref_a (.clk(dut.clk_vid), .sel_h(1'b0),
        .a_rgb(dut.a_rgb), .a_hs(dut.a_hs), .a_vs(dut.a_vs), .a_de(dut.a_de),
        .h_rgb(24'd0), .h_hs(1'b0), .h_vs(1'b0), .h_de(1'b0),
        .csync(dut.cfg[3]), .ypbpr(dut.cfg[5]), .pol_h(1'b0), .pol_v(1'b0),
        .vga_rgb(ra_rgb), .vga_hs(ra_hs), .vga_vs(ra_vs), .vga_de(ra_de), .vga_cs(ra_cs));
    dv_out_before u_ref_d (.clk(dut.clk_vid), .ce(dut.ce_vid),
        .rgb(dut.a_rgb), .hs(dut.a_hs), .vs(dut.a_vs), .de(dut.a_de), .csync(dut.cfg[3]),
        .o_rgb(rd_rgb), .o_hs(rd_hs), .o_vs(rd_vs), .o_de(rd_de));
    // and the analog pins' stage for the scaler's picture as it was, on the pixel clock
    logic [23:0] rh_rgb;
    logic        rh_hs, rh_vs, rh_de, rh_cs;
    analog_out_before u_ref_h (.clk(dut.clk_hdmi), .sel_h(1'b1),
        .a_rgb(24'd0), .a_hs(1'b0), .a_vs(1'b0), .a_de(1'b0),
        .h_rgb(dut.h_rgb), .h_hs(dut.h_hs), .h_vs(dut.h_vs), .h_de(dut.h_de),
        .csync(dut.cfg[3]), .ypbpr(dut.cfg[5]), .pol_h(dut.t_hpol), .pol_v(dut.t_vpol),
        .vga_rgb(rh_rgb), .vga_hs(rh_hs), .vga_vs(rh_vs), .vga_de(rh_de), .vga_cs(rh_cs));

    localparam real PI = 3.14159265358979323846;
    bit     yc_off = 0;                              // the encoder is off: both outputs as before it
    bit     yc_pins = 0;                             // the analog pins are the core's video stage's
    bit     yc_vh = 0;                               // or the scaler's picture's
    bit     yc_tv = 0;                               // the encoder is on: the pins as a TV takes them
    bit     yc_dv = 0;                               // direct video with the encoder on
    bit     yc_dv_off = 0;                           // and with it off
    longint n_off = 0, n_dvon = 0, n_dvoff = 0, n_vh = 0, t_lines = 0;
    logic [26:0] hq [8], rq [10];                    // the HDMI pins and the old direct video, the clocks before
    logic [24:0] sq [16];                            // the overlay's video the clocks before: colours, data enable
    logic [39:0] t_inc = 0, t_acc = 0;               // the bench's carrier: increment * video clocks
    int     t_first = 25, t_last = 87, t_cnt = 0, t_skip = 0, t_lo = 9999, t_hi = -1;
    bit     t_cvbs = 0, t_pal = 0, t_have = 0;
    logic   t_hsq = 1;
    logic [7:0]  t_v [2048];                         // the pin with the colour: red, or composite's green
    logic [39:0] t_p [2048];
    logic        t_d [2048], t_s [2048];             // the picture; the sync
    real    t_psi = 0, t_amp_lo = 999, t_amp_hi = 0;

    function automatic real absr(input real x);
        return x < 0.0 ? -x : x;
    endfunction
    // a line of the pins, from the first clock after the sync: its burst as a sine and a cosine
    // part of the bench's carrier (least squares, with the level it swings about)
    task automatic tv_line();
        real n, s1, c1, ss, sc, cc, t0, ts, tc, v, det, a, b, c, amp, psi, d, bl, sn, cn;
        int  i0, i1, de0, e0, e1;
        if (t_cnt < 300) return;
        bl  = t_cvbs ? 64.0 : 128.0;
        de0 = -1;
        for (int i = t_cnt - 1; i >= 0; i--) if (t_d[i]) de0 = i;
        i0 = t_first + 1;
        i1 = t_last - 1;
        if (de0 >= 0 && i1 >= de0) i1 = de0 - 1;
        if (i1 - i0 < 14) begin err("a line without room for a burst"); return; end
        n = 0; s1 = 0; c1 = 0; ss = 0; sc = 0; cc = 0; t0 = 0; ts = 0; tc = 0;
        for (int i = i0; i <= i1; i++) begin
            v  = real'(t_v[i]);
            sn = $sin(2.0 * PI * real'(t_p[i]) / 1099511627776.0);
            cn = $cos(2.0 * PI * real'(t_p[i]) / 1099511627776.0);
            n += 1.0; s1 += sn; c1 += cn; ss += sn * sn; sc += sn * cn; cc += cn * cn;
            t0 += v; ts += v * sn; tc += v * cn;
        end
        det = n * (ss * cc - sc * sc) - s1 * (s1 * cc - sc * c1) + c1 * (s1 * sc - ss * c1);
        a = (t0 * (ss * cc - sc * sc) - s1 * (ts * cc - sc * tc) + c1 * (ts * sc - ss * tc)) / det;
        b = (n * (ts * cc - sc * tc) - t0 * (s1 * cc - sc * c1) + c1 * (s1 * tc - ts * c1)) / det;
        c = (n * (ss * tc - ts * sc) - s1 * (s1 * tc - ts * c1) + t0 * (s1 * sc - ss * c1)) / det;
        amp = $hypot(b, c);
        psi = $atan2(c, b);
        if (t_skip > 0) begin t_skip--; t_psi = psi; t_have = 1; return; end
        t_lines++;
        if (amp < t_amp_lo) t_amp_lo = amp;
        if (amp > t_amp_hi) t_amp_hi = amp;
        if (a < bl - 0.3 || a > bl + 0.3) err($sformatf("the burst swings about %0.2f, not %0.0f", a, bl));
        // where it is seen, and nothing but the blank level around it
        e0 = -1; e1 = -1;
        for (int i = 0; i < t_cnt; i++) if (!t_d[i] && !t_s[i]) begin
            if (i >= t_first && i <= t_last && (de0 < 0 || i < de0)) begin
                if (absr(real'(t_v[i]) - bl) > 1.5) begin
                    if (e0 < 0) e0 = i;
                    e1 = i;
                end
            end else if (real'(t_v[i]) != bl)
                err($sformatf("%0d clocks after the sync's end the pin carries %0d, the blank level is %0.0f", i, t_v[i], bl));
        end
        if (e0 >= 0 && e0 < t_lo) t_lo = e0;
        if (e1 > t_hi) t_hi = e1;
        // against the line before: the same carrier (PAL: a quarter cycle to one side)
        d = psi - t_psi;
        d = (d - 2.0 * PI * $floor((d + PI) / (2.0 * PI))) * 180.0 / PI;
        if (t_have) begin
            if (!t_pal && absr(d) > 2.0) err($sformatf("two lines' bursts %0.2f degrees apart by the bench's carrier", d));
            if (t_pal && (absr(d) < 87.0 || absr(d) > 93.0)) err($sformatf("PAL: two lines' bursts %0.2f degrees apart, not 90", d));
        end
        t_psi = psi; t_have = 1;
    endtask

    // all of it in the middle of a video clock, where every register stands
    always @(negedge dut.clk_vid) begin
        real y;
        int  lag;
        hq[0] <= {hdmi_de, hdmi_hs, hdmi_vs, hdmi_d};
        rq[0] <= {rd_de, rd_hs, rd_vs, rd_rgb};
        sq[0] <= {dut.a_rgb, dut.a_de};
        for (int i = 1; i < 8; i++) hq[i] <= hq[i - 1];
        for (int i = 1; i < 10; i++) rq[i] <= rq[i - 1];
        for (int i = 1; i < 16; i++) sq[i] <= sq[i - 1];
        t_acc <= t_acc + t_inc;
        if (yc_off) begin
            n_off++;
            if ({dut.va_rgb, dut.va_hs, dut.va_vs, dut.va_de, dut.va_cs} !== {ra_rgb, ra_hs, ra_vs, ra_de, ra_cs})
                err($sformatf("the encoder off: the analog stage gives %06x %b%b%b%b, before the encoder %06x %b%b%b%b",
                    dut.va_rgb, dut.va_hs, dut.va_vs, dut.va_de, dut.va_cs, ra_rgb, ra_hs, ra_vs, ra_de, ra_cs));
            if ({dut.d_rgb, dut.d_hs, dut.d_vs, dut.d_de} !== {rd_rgb, rd_hs, rd_vs, rd_de})
                err("the encoder off: direct video's stage is not what it was before the encoder");
        end
        if (yc_pins) begin
            if ({vga_r, vga_g, vga_b} !== {dut.va_rgb[23:18], dut.va_rgb[15:10], dut.va_rgb[7:2]} ||
                vga_hs !== dut.va_hs || vga_vs !== dut.va_vs) err("the analog pins are not the core's video stage's");
        end
        // direct video, the HDMI pins two registers behind its stage: off, the stage as it was;
        // on, the analog pins' values (which take seven clocks where direct video takes a pixel)
        // and the syncs of 9.4, the encoder's six clocks later
        if (yc_dv_off) begin
            n_dvoff++;
            if ({hdmi_de, hdmi_hs, hdmi_vs, hdmi_d} !== rq[1]) err("direct video, the encoder off: the HDMI pins are not what they were before the encoder");
        end
        if (yc_dv) begin
            n_dvon++;
            lag = dut.u_core.v15 ? 3 : 4;
            if (hq[lag - 1][23:0] !== dut.va_rgb)
                err($sformatf("direct video: the HDMI pins carried %06x where the analog pins carry %06x", hq[lag - 1][23:0], dut.va_rgb));
            if (dut.va_hs !== ~hq[lag - 1][25] || dut.va_vs !== ~hq[lag - 1][24]) err("direct video: the values are not as far behind the sync as on the analog pins");
            if ({hdmi_de, hdmi_hs, hdmi_vs} !== rq[7][26:24]) err("direct video with the encoder on: hs, vs, de are not 9.4's");
        end
        if (yc_tv) begin
            if (dut.va_rgb[7:0] !== 8'd0) err($sformatf("the encoder on: blue carries %0d", dut.va_rgb[7:0]));
            if (dut.va_de !== sq[12][0]) err("the encoder on: the data enable is not thirteen clocks behind the overlay's");
            if (t_cvbs) begin
                if (dut.va_rgb[23:16] !== 8'd0) err($sformatf("composite: red carries %0d", dut.va_rgb[23:16]));
            end else begin
                y = sq[12][0] ? 0.299 * real'(sq[12][24:17]) + 0.587 * real'(sq[12][16:9]) + 0.114 * real'(sq[12][8:1]) : 0.0;
                if (absr(real'(dut.va_rgb[15:8]) - y) > 0.56)
                    err($sformatf("S-Video: green carries %0d, Y of the pixel thirteen clocks before (%06x) is %0.2f", dut.va_rgb[15:8], sq[12][24:1], y));
            end
            if (!t_hsq && vga_hs) begin              // the sync pin has just risen: the sync's end
                tv_line();
                t_cnt = 0;
            end
            if (t_cnt < 2048) begin
                t_v[t_cnt] = t_cvbs ? dut.va_rgb[15:8] : dut.va_rgb[23:16];
                t_p[t_cnt] = t_acc;
                t_d[t_cnt] = dut.va_de;
                t_s[t_cnt] = ~vga_hs;
                t_cnt++;
            end
            t_hsq = vga_hs;
        end else begin
            t_cnt = 0; t_have = 0; t_hsq = 1;
        end
    end
    always @(negedge dut.clk_hdmi) if (yc_vh) begin
        n_vh++;
        if ({vga_r, vga_g, vga_b} !== {rh_rgb[23:18], rh_rgb[15:10], rh_rgb[7:2]} || vga_hs !== rh_hs || vga_vs !== rh_vs)
            err("the analog pins with the scaler's picture are not what they were before the encoder");
        if ({dut.vga_rgb, dut.vga_de, dut.vga_cs} !== {rh_rgb, rh_de, rh_cs})
            err("the scaler's picture on the analog output (all eight bits, data enable, composite sync) is not what it was before the encoder");
    end

    // ---- section 24 ----
    // The overlay's two lanes, a clock apart from what made them: the HDMI pins' (over the masked
    // picture) and the analog pins' (over the picture). Mask on with a cell of one entry that lets
    // no colour pass at 8/16: every colour of the picture halved, rounded down; the menu's lit
    // pixels Pinedra's yellow in both; the rest of the menu's area the picture dimmed, halved first
    // on HDMI. Off: the two lanes alike.
    bit     mk_on_chk = 0, mk_off = 0;
    longint n_mk = 0, n_mk_lit = 0, n_mk_off = 0;
    logic   p_w2 = 0, p_lit = 0, p_v = 0;
    logic [23:0] p_k, p_r;
    function automatic logic [23:0] dimx(input logic [23:0] c);
        return {8'(c[23:19]) + 8'h10, 8'(c[15:11]) + 8'h10, 8'(c[7:3]) + 8'h10};
    endfunction
    always @(negedge dut.clk_hdmi) begin
        if (mk_on_chk && p_v) begin
            n_mk++;
            if (p_k !== {1'b0, p_r[23:17], 1'b0, p_r[15:9], 1'b0, p_r[7:1]})
                err($sformatf("the mask: %06x where the picture is %06x (halved %06x)", p_k, p_r, {1'b0, p_r[23:17], 1'b0, p_r[15:9], 1'b0, p_r[7:1]}));
            if (dut.hk_rgb !== (!p_w2 ? p_k : p_lit ? 24'hFEF100 : dimx(p_k)) || dut.h_rgb !== (!p_w2 ? p_r : p_lit ? 24'hFEF100 : dimx(p_r)))
                err("the menu over the masked picture is not the menu over the picture's");
            if (p_w2 && p_lit && dut.hk_rgb === 24'hFEF100) n_mk_lit++;
        end
        if (mk_off) begin
            n_mk_off++;
            if (dut.hk_rgb !== dut.h_rgb) err("the mask off: the HDMI pins' picture is not the analog pins'");
        end
        p_v <= mk_on_chk;
        p_w2 <= dut.u_osd_h.w3; p_lit <= dut.u_osd_h.lit;      // the overlay's last stage (w3, lit, rgb3)
        p_k <= dut.k_rgb; p_r <= dut.u_osd_h.rgb3;
    end
    task automatic t_flt24();
        int bad = 0;
        // the tables' power-up content: nearest pixels in both
        for (int ph = 0; ph < 64; ph++) begin
            if (dut.u_scale.g_tab[0].u_h.mem[ph] !== 10'd0 || dut.u_scale.g_tab[3].u_v.mem[ph] !== 10'd0) bad++;
            if (dut.u_scale.g_tab[1].u_h.mem[ph] !== ((ph < 32) ? 10'd128 : 10'd0) || dut.u_scale.g_tab[1].u_v.mem[ph] !== ((ph < 32) ? 10'd128 : 10'd0)) bad++;
            if (dut.u_scale.g_tab[2].u_h.mem[ph] !== ((ph >= 32) ? 10'd128 : 10'd0) || dut.u_scale.g_tab[2].u_v.mem[ph] !== ((ph >= 32) ? 10'd128 : 10'd0)) bad++;
        end
        if (bad != 0) err($sformatf("the tables' power-up content: %0d phases not nearest pixels'", bad));
        // main's pairs (0x2A): across phase 5 tap 0, down phase 63 tap 3, and an address of 512 or more
        sel(3'b100); xfer(16'h002A);
        xfer(16'd20);  xfer(16'h03F0);
        xfer(16'd511); xfer(16'h0155);
        xfer(16'd600); xfer(16'h0077);
        done();
        #2000;
        if (dut.u_scale.g_tab[0].u_h.mem[5] !== 10'h3F0 || dut.u_scale.g_tab[3].u_v.mem[63] !== 10'h155)
            err("0x2A: main's weights are not in the scaler's tables");
        if (dut.u_scale.g_tab[0].u_h.mem[6] !== 10'd0 || dut.u_scale.g_tab[0].u_v.mem[22] !== 10'd0)
            err("0x2A: an address of 512 or more was written somewhere");
        // the number, and the mask: on, a cell of one entry (no colour passes, B = 8), as main sends it
        sel(3'b100); xfer(16'h002B); xfer(16'h0001); done();
        if (dut.filter !== 3'd1) err("0x2B: the filter's number not taken");
        sel(3'b100); xfer(16'h003E); xfer(16'h0008); xfer(16'h6008); xfer(16'h2000); xfer(16'h4000); done();
        repeat (2) @(posedge hdmi_vs);
        mk_on_chk = 1;
        repeat (2) @(posedge hdmi_vs);
        mk_on_chk = 0;
        if (n_mk < 500000 || n_mk_lit < 1000) err($sformatf("the mask: %0d clocks compared, %0d of the menu's lit pixels", n_mk, n_mk_lit));
    endtask

    // command 0x41 as main sends it
    task automatic yc_cmd(input logic [15:0] p0, input logic [39:0] i, input logic [6:0] first, input logic [9:0] last);
        sel(3'b100);
        xfer(16'h0041); xfer(p0);
        xfer(i[15:0]); xfer(i[31:16]); xfer({8'd0, i[39:32]});
        xfer({first[5:0], last}); xfer({15'd0, first[6]});
        xfer(16'd0);
        done();
    endtask
    // the pins read for `frames` of the core's frames: a burst on every line, from `first` to
    // `last` clocks after the sync's end, of height `amp`, of the carrier `i` names
    task automatic yc_watch(input string what, input logic [39:0] i, input int first, input int last,
                            input bit c, input bit p, input real amp, input int frames);
        t_inc = i; t_first = first; t_last = last; t_cvbs = c; t_pal = p;
        #300000;
        t_skip = 2; t_lines = 0; t_lo = 9999; t_hi = -1; t_amp_lo = 999; t_amp_hi = 0;
        yc_tv = 1;
        repeat (frames) @(posedge dut.vid_vs);
        #100000;
        yc_tv = 0;
        $display("  %s: %0d lines, the burst from %0d to %0d clocks after the sync, its height %0.2f to %0.2f",
                 what, t_lines, t_lo, t_hi, t_amp_lo, t_amp_hi);
        if (t_lines < 200 * frames) err({what, ": too few lines with a burst"});
        if (t_lo != first || t_hi != last) err($sformatf("%s: the burst is seen from %0d to %0d clocks after the sync's end, not %0d to %0d", what, t_lo, t_hi, first, last));
        if (t_amp_lo < amp - 0.6 || t_amp_hi > amp + 0.6) err($sformatf("%s: the burst's height is %0.2f to %0.2f, not %0.2f", what, t_amp_lo, t_amp_hi, amp));
    endtask
    task automatic cfg_word(input logic [15:0] w);
        sel(3'b100); xfer(16'h0001); xfer(w); done();
    endtask

    // ---- the colour carrier on the vertical sync pin (section 32) ----
    bit     sc_chk = 0, sc_on = 0, sc_vsq = 1;       // on: the carrier is on the pin
    longint sc_clks = 0, sc_edges = 0, sc_low = 0;
    always @(negedge dut.clk_vid) begin
        sc_vsq <= vga_vs;
        if (sc_chk) begin
            sc_clks++;
            if (vga_vs && !sc_vsq) sc_edges++;
            if (!vga_vs) sc_low++;
            if ({vga_r, vga_g, vga_b, vga_hs, dut.vga_de, dut.vga_cs} !==
                {ra_rgb[23:18], ra_rgb[15:10], ra_rgb[7:2], ra_hs, ra_de, ra_cs})
                err("P6: the colours, the horizontal sync, data enable or composite sync are not what they were before");
            if (!sc_on && vga_vs !== ra_vs) err("P6 without its conditions: the vertical sync pin is not what it was before");
        end
    end
    // command 0x41 as main sends it for vga_mode=subcarrier: the encoder off, P6 set
    task automatic sc_cmd(input logic [15:0] p0, input logic [39:0] i, input logic [15:0] p6);
        sel(3'b100);
        xfer(16'h0041); xfer(p0);
        xfer(i[15:0]); xfer(i[31:16]); xfer({8'd0, i[39:32]});
        xfer({6'd25, 10'd87}); xfer(16'd0);
        xfer(p6);
        done();
    endtask
    // a field of the core's video with configuration word c. The carrier: its rising edges are
    // increment * video clocks / 2^40, one more or less, and the pin is low half of the time
    task automatic sc_field(input string what, input logic [15:0] c, input bit on, input logic [39:0] i);
        real want;
        cfg_word(c);
        #100000;
        @(posedge dut.vid_vs);
        sc_clks = 0; sc_edges = 0; sc_low = 0;
        sc_on = on; sc_chk = 1;
        @(posedge dut.vid_vs);
        sc_chk = 0;
        want = on ? real'(i) * real'(sc_clks) / 1099511627776.0 : 0.0;
        if (on) $display("  %s: %0d edges in %0d clocks, %0.2f by the increment", what, sc_edges, sc_clks, want);
        else    $display("  %s: %0d clocks as before", what, sc_clks);
        if (sc_clks < 300000) err({what, ": too few clocks"});
        if (on && absr(real'(sc_edges) - want) > 1.0) err($sformatf("%s: %0d edges, the increment names %0.2f", what, sc_edges, want));
        if (on && absr(real'(sc_low) / real'(sc_clks) - 0.5) > 0.01) err({what, ": the pin is not low half of the time"});
    endtask
    task automatic t_carrier();
        $display("the colour carrier on the vertical sync pin:");
        sc_cmd(16'h0000, 40'h24A7900000, 16'h0001);
        sc_field("NTSC", 16'h0008, 1, 40'h24A7900000);
        sc_field("P6, separate syncs", 16'h0000, 0, 40'd0);
        sc_field("P6, composite sync, YPbPr", 16'h0028, 0, 40'd0);
        sc_field("P6, composite sync, forced scan doubler", 16'h0018, 0, 40'd0);
        sc_cmd(16'h0004, 40'h2D66770A3D, 16'h0001);
        sc_field("PAL", 16'h0008, 1, 40'h2D66770A3D);
        sc_cmd(16'h0004, 40'h249D400000, 16'h0001);
        sc_field("PAL-M", 16'h0008, 1, 40'h249D400000);
        // the scaler's picture: the pins are that stage's as it was
        cfg_word(16'h000C);
        #100000;
        n_vh = 0; yc_vh = 1;
        repeat (2) @(posedge hdmi_vs);
        yc_vh = 0;
        $display("  P6, composite sync, the scaler's picture: %0d clocks as before", n_vh);
        if (n_vh < 500000) err("P6, the scaler's picture: too few clocks");
        // P6's other bits are nothing
        sc_cmd(16'h0000, 40'h24A7900000, 16'hFFFE);
        sc_field("P6 clear, composite sync", 16'h0008, 0, 40'd0);
        sc_field("P6 clear, separate syncs", 16'h0000, 0, 40'd0);
    endtask

    // ---- the core's say in the menu (section 23) ----
    logic [15:0] r29 [0:8];                          // 0x29 read whole: the command word's answer, W1 to W8
    task automatic opt_read();
        sel(3'b100);
        xfer(16'h0029);
        r29[0] = m_ans;
        for (int i = 1; i <= 8; i++) begin xfer(16'h0000); r29[i] = m_ans; end
        done();
    endtask
    function automatic logic [127:0] opt_got();
        return {r29[8], r29[7], r29[6], r29[5], r29[4], r29[3], r29[2], r29[1]};
    endfunction
    task automatic opt_write(input logic [127:0] v);  // main's 0x1E, all eight words
        sel(3'b100);
        xfer(16'h001E);
        for (int i = 0; i < 8; i++) xfer(v[16 * i +: 16]);
        done();
    endtask
    task automatic hide_read(output logic [15:0] c, output logic [15:0] w1, output logic [15:0] w2);
        sel(3'b100);
        xfer(16'h002E); c = m_ans;
        xfer(16'h0000); w1 = m_ans;
        xfer(16'h0000); w2 = m_ans;
        done();
    endtask
    // the core's mask changes, or it asks for its option bits (between two of its clocks)
    task automatic core_hide(input logic [15:0] v);
        @(negedge dut.clk);
        dut.u_core.hide = v;
        dut.u_core.hide_t = ~dut.u_core.hide_t;
        repeat (6) @(negedge dut.clk);
    endtask
    task automatic core_ask(input logic [63:0] v);
        @(negedge dut.clk);
        dut.u_core.ask = v;
        dut.u_core.ask_t = ~dut.u_core.ask_t;
        repeat (6) @(negedge dut.clk);
    endtask
    // what the core gets from the option word: bits 63:0, and the analog video's four settings
    function automatic bit core_sees(input logic [63:0] o);
        return dut.u_core.status === o &&
               dut.u_core.vid_31k === (o[2:1] == 2'd1 || (o[2:1] != 2'd2 && dut.cfg[4])) &&
               dut.u_core.vid_50hz === o[5] && dut.u_core.vid_lines === o[4:3] && dut.u_core.vsync_analog === o[6];
    endfunction
    task automatic t_menu();
        logic [15:0]  c, w1, w2;
        logic [127:0] v, m;
        logic [63:0]  n;
        logic [5:0]   a [3] = '{6'b1_0_10_01, 6'b0_1_01_10, 6'b1_1_11_00};    // bits 6:1 of the requests
        logic [3:0]   k0;
        // 0x2E: the mask the core gives, word for word; nothing hidden yet
        hide_read(c, w1, w2);
        if (c !== 16'd0 || w1 !== 16'd0 || w2 !== 16'd0) err($sformatf("0x2E before the core hides a line: %04x, W1 %04x, W2 %04x", c, w1, w2));
        core_hide(16'h0001);
        hide_read(c, w1, w2);
        if (c !== 16'd0 || w1 !== 16'h0001 || w2 !== 16'h0001) err($sformatf("0x2E with the core's mask 0001: %04x, W1 %04x, W2 %04x", c, w1, w2));
        core_hide(16'hA55A);
        hide_read(c, w1, w2);
        if (c !== 16'd0 || w1 !== 16'hA55A || w2 !== 16'hA55A) err($sformatf("0x2E with the core's mask A55A: %04x, W1 %04x, W2 %04x", c, w1, w2));
        // the mask changing within one transaction: each word answers it as it is then
        sel(3'b100); xfer(16'h002E); xfer(16'h0000); w1 = m_ans;
        core_hide(16'h0003);
        xfer(16'h0000); w2 = m_ans; done();
        if (w1 !== 16'hA55A || w2 !== 16'h0003) err($sformatf("0x2E, the mask changed between W1 and W2: %04x, %04x", w1, w2));
        // the core's reset clears its mask, and 0x2E answers 0 again
        out(32'h4000_0000);                          // main's reset request
        wait (dut.core_rst);
        out(32'd0);
        #300;
        out(32'h8000_0000);
        wait (!dut.core_rst);
        #2000;
        hide_read(c, w1, w2);
        if (c !== 16'd0 || w1 !== 16'd0 || w2 !== 16'd0) err($sformatf("0x2E after the core's reset: %04x, W1 %04x, W2 %04x", c, w1, w2));
        // main's word, then the core's requests: its bits 63:0 become the request's, bits 127:64
        // stay main's, the count in 0x29's answer goes up by one each, main reads the new word
        // back, and the core's inputs follow it
        v = {$urandom, $urandom, $urandom, $urandom};
        opt_write(v);
        opt_read();
        if (opt_got() !== v) err("0x29 does not read back main's option word");
        if (r29[0][15:4] !== 12'h00A) err($sformatf("0x29 answered %04x to the command word", r29[0]));
        if (!core_sees(v[63:0])) err("the core's inputs do not follow main's option word");
        k0 = r29[0][3:0];
        m = v;
        for (int j = 0; j < 3; j++) begin
            n = {$urandom, $urandom};
            n[6:1] = a[j];
            core_ask(n);
            m = {v[127:64], n};
            if (dut.u_ctl.opt !== m) err($sformatf("request %0d: the option word is %032x, not %032x", j + 1, dut.u_ctl.opt, m));
            if (!core_sees(n)) err($sformatf("request %0d: the core's inputs do not follow its own option bits", j + 1));
            opt_read();
            if (r29[0] !== {12'h00A, 4'(k0 + j + 1)}) err($sformatf("request %0d: 0x29 answered %04x, not %04x", j + 1, r29[0], {12'h00A, 4'(k0 + j + 1)}));
            if (opt_got() !== m) err($sformatf("request %0d: main reads back %032x, not %032x", j + 1, opt_got(), m));
        end
        // main's write after the requests replaces the word as before, and is not counted
        v = {$urandom, $urandom, $urandom, $urandom};
        opt_write(v);
        opt_read();
        if (opt_got() !== v) err("main's write after the core's requests: not the word read back");
        if (r29[0] !== {12'h00A, 4'(k0 + 3)}) err($sformatf("main's write after the core's requests counted: 0x29 answered %04x", r29[0]));
        if (!core_sees(v[63:0])) err("main's write after the core's requests: not what the core gets");
        // as before for what follows: nothing hidden, the option word 0
        core_hide(16'd0);
        opt_write(128'd0);
        $display("the core's say in the menu: 0x2E answered its mask, three requests were counted and read back");
    endtask

    string name;
    int    frame0, plain_col, plain_lit, plain_to_de, refr0;
    // the vertical sync of the frame that has just begun and what followed the one before: two
    // lines of sync, the picture as far behind it as in a plain frame; and the blank level rose
    // where the front porch ended (it is ahead of the pins by the scaler's stages, the overlay's
    // and the pins' registers: 22 clocks)
    task automatic sync_as_plain(input string which);
        if (vs_len != 2 * 800) err($sformatf("%s: a vertical sync of %0d clocks at the HDMI pins, the mode has %0d", which, vs_len, 2 * 800));
        if (vs_to_de != plain_to_de) err($sformatf("%s: the picture begins %0d clocks after the vertical sync, in a plain frame %0d", which, vs_to_de, plain_to_de));
        if (vbl_lead < 20 || vbl_lead > 25) err($sformatf("%s: the blank level rose %0d clocks before the vertical sync was on the pins, not where the front porch ends", which, vbl_lead));
    endtask
    initial begin
        // the FPGA has just been loaded; OUT is as main left it (code 1). The identity word is there
        dut.u_hps.fpga_interfaces.gp = 32'h4000_0000;
        #1000;
        if (dut.gp_in !== 32'h5CA623A4) err($sformatf("identity word %08x", dut.gp_in));
        // the core waits for main, however long that takes
        #100000;
        if (!dut.core_rst) err("the core left reset before main had started");
        if (dut.u_hps.fpga_interfaces.uart1_rxd !== 1'b1) err("the UART's receive line is not idle");
        // main starts: OUT all zeros, the identity word read, then bit 31
        out(32'd0);
        #300;
        if (dut.gp_in !== 32'h5CA623A4) err($sformatf("identity word %08x at main's start", dut.gp_in));
        if (!dut.core_rst) err("the core left reset at code 0");
        out(32'h8000_0000);
        wait (!dut.core_rst);
        #2000;
        // what this framework says of itself: a scaler that takes main's tables as pairs, 64 phases
        // in 128ths, and a framebuffer; no linear framebuffer of main's, no gamma, no audio filter;
        // a shadow mask (section 24.2)
        sel(3'b100); xfer(16'h002B); done();
        if (m_ans !== 16'h0042) err($sformatf("0x2B answered %04x", m_ans));
        sel(3'b100); xfer(16'h002F); done();
        if (m_ans !== 16'd0) err($sformatf("0x2F answered %04x", m_ans));
        sel(3'b100); xfer(16'h0032); done();
        if (m_ans !== 16'd0) err($sformatf("0x32 answered %04x", m_ans));
        sel(3'b100); xfer(16'h0039); done();
        if (m_ans !== 16'd0) err($sformatf("0x39 answered %04x", m_ans));
        sel(3'b100); xfer(16'h003E); done();
        if (m_ans !== 16'd1) err($sformatf("0x3E answered %04x", m_ans));
        // the menu lines the core hides and the option bits it sets (section 23)
        t_menu();
        // the configuration string
        sel(3'b100);
        xfer(16'h0014);
        name = "";
        repeat (12) begin xfer(16'h0000); if (m_ans[7:0] >= 8'h20 && m_ans[7:0] < 8'h7F) name = {name, string'(m_ans[7:0])}; end
        done();
        if (name.len() < 4) err({"configuration string: ", name});
        // a mode: 640 x 480, and four writes for the PLL; then the configuration word
        sel(3'b100);
        xfer(16'h0020);
        // 1: pixel repetition, not main's own variable refresh (section 18.1)
        if (m_ans !== 16'd1) err($sformatf("command 0x20 answered %04x, not 1", m_ans));
        xfer(16'd640); xfer(16'd16); xfer(16'd96); xfer(16'd48); xfer(16'd480); xfer(16'd10); xfer(16'd2); xfer(16'd33);
        xfer(16'h0004); xfer(16'h0404); xfer(16'h0000);
        xfer(16'h0003); xfer(16'h0000); xfer(16'h0001);
        xfer(16'h0005); xfer(16'h0504); xfer(16'h0002);
        xfer(16'h0007); xfer(16'h5678); xfer(16'h1234);
        done();
        sel(3'b100); xfer(16'h0001); xfer(16'h0000); done();
        wait (dut.u_pcfg.n_starts == 1);
        // (the block's way of working, main's four, the start)
        if (dut.u_pcfg.n_writes != 6) err($sformatf("%0d writes at the PLL's block, expected 6", dut.u_pcfg.n_writes));
        if (dut.u_pcfg.first_addr !== 6'd0 || dut.u_pcfg.first_data !== 32'd0) err("the PLL block's first write is not its way of working");
        wait (dut.run);
        // the menu's first row lit, shown on both overlays
        sel(3'b010);
        xfer(16'h0020);
        repeat (256) xfer(16'h00FF);
        done();
        sel(3'b010); xfer(16'h0041); done();
        // frames (counted from here: what the pins showed before the mode ran is anything)
        frame0 = n_frames;
        wait (n_frames == frame0 + 4);
        if (h_w != 640 || h_lines != 480) err($sformatf("HDMI shows %0d x %0d", h_w, h_lines));
        if (n_colour < 100000) err("HDMI shows no picture");
        if (n_lit_h < 1000) err("the menu is not on HDMI");
        if (dut.u_hps.fpga_interfaces.n_rd0 < 100) err("the framebuffer is not read");
        if (!led[4] || !led[6]) err("power or HDMI lock LED not lit");
        if (hck_per < 6.5 || hck_per > 7.0) err($sformatf("the HDMI pins' clock has a period of %f ns", hck_per));
        // Waiting for a frame (section 17). The core is told that this output waits; while it
        // asks, HDMI's front porch grows by whole lines (a frame is 2.83 ms here; the wait lasts
        // 4 ms from a frame's start), the next frame is the mode's again and shows the picture and
        // the menu as the frames before; the blank level, the core's count of refreshes, rises
        // once a frame through it all.
        if (dut.u_core.hdmi_waits !== 1'b1) err("the core is not told that the output waits for a frame");
        repeat (2) @(posedge hdmi_vs);
        #1000;
        if (f_per != 800 * 525) err($sformatf("a frame of %0d clocks at the HDMI pins, the mode has %0d", f_per, 800 * 525));
        plain_col = f_col; plain_lit = f_lit; plain_to_de = vs_to_de;
        if (plain_lit < 1000 || plain_col < 100000) err("no menu or no picture in a frame");
        if (plain_to_de < 34 * 800 || plain_to_de > 36 * 800) err($sformatf("the picture begins %0d clocks after the vertical sync", plain_to_de));
        sync_as_plain("a plain frame");
        frame0 = n_frames; refr0 = int'(dut.u_core.refr);
        dut.u_core.wt = 1;
        #4000000;
        dut.u_core.wt = 0;
        @(posedge hdmi_vs);
        #1000;
        if (f_per <= 800 * 525 + 800 * 150 || f_per >= 800 * 525 + 800 * 280 || (f_per - 800 * 525) % 800 != 0)
            err($sformatf("the core waited for a frame for 4 ms: a frame of %0d clocks at the HDMI pins (%0d and %0d lines of 800, %0d clocks over)",
                f_per, 800 * 525, (f_per - 800 * 525) / 800, (f_per - 800 * 525) % 800));
        if (f_col != plain_col || f_lit != plain_lit) err("the frame the wait lengthened does not show the picture and the menu as the frames before");
        sync_as_plain("the frame the wait lengthened");
        @(posedge hdmi_vs);
        #1000;
        if (f_per != 800 * 525) err($sformatf("the frame after a wait has %0d clocks, the mode has %0d", f_per, 800 * 525));
        if (f_col != plain_col || f_lit != plain_lit)
            err($sformatf("the frame after a wait shows %0d coloured pixels and %0d of the menu's, the frames before %0d and %0d", f_col, f_lit, plain_col, plain_lit));
        sync_as_plain("the frame after a wait");
        @(posedge hdmi_vs);
        #1000;
        if (f_per != 800 * 525) err("the second frame after a wait is not the mode's");
        if (int'(dut.u_core.refr) - refr0 != n_frames - frame0)
            err($sformatf("the blank level rose %0d times in %0d frames", int'(dut.u_core.refr) - refr0, n_frames - frame0));
        // the core's own video takes its time: three of its frames
        repeat (3) @(posedge dut.vid_vs);
        #1000000;
        if (n_lit_a < 1000) err("the menu is not on the analog pins");
        // the frame counter of the core's video, and the measurements' first word
        sel(3'b100); xfer(16'h0042); done();
        if (m_ans[15:8] !== 8'h01) err("command 0x42 not answered");
        sel(3'b100); xfer(16'h0023); xfer(16'h0000); xfer(16'h0000);
        if (m_ans !== 16'd640) err($sformatf("the core's video measured %0d pixels wide", m_ans));
        done();
        // the core's word that its video's timing changed (section 25, the stub's pulse at a
        // field's end of active lines): the counter in W1 goes up once, 15 fields after it, as for
        // a new size of the framebuffer; without a pulse it stays (first until it stands for 17
        // fields: what went before may still be on its way to it)
        begin
            int c0, c1, n;
            sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
            n = 0;
            do begin
                c0 = c1;
                repeat (17) @(posedge dut.vid_vs);
                #1000;
                sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
                n++;
            end while (c1 != c0 && n < 4);
            if (c1 != c0) err($sformatf("W1's counter does not stand without a pulse (%0d, then %0d)", c0, c1));
            dut.u_core.ret_t = ~dut.u_core.ret_t;
            @(posedge dut.vid_retimed);
            repeat (14) @(posedge dut.vid_vs);
            #1000;
            sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
            if (c1 != c0) err($sformatf("W1's counter went up before 15 fields after the retimed pulse (%0d, was %0d)", c1, c0));
            repeat (3) @(posedge dut.vid_vs);
            #1000;
            sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
            if (c1 != ((c0 + 1) & 255)) err($sformatf("W1's counter did not tell of the retimed pulse (%0d, was %0d)", c1, c0));
            repeat (20) @(posedge dut.vid_vs);
            #1000;
            sel(3'b100); xfer(16'h0023); xfer(16'h0000); c0 = int'(m_ans[7:0]); done();
            if (c0 != c1) err($sformatf("W1's counter told of the retimed pulse twice (%0d, then %0d)", c1, c0));
            $display("the core's retimed pulse: W1's counter %0d, then %0d once, 15 fields after it; no change without it", (c1 + 255) & 255, c1);
            // "Full screen" (section 26): the core's level pic_fill, on and then off, in a field's
            // middle; each change is a new mode for main as the size's is, and with it on main
            // reads the ratio 0 : 0 in the framebuffer's description
            c0 = c1;
            for (int k = 0; k < 2; k++) begin
                logic [15:0] p0, p1;
                @(posedge dut.vid_vs);
                #2000000;
                dut.u_core.fill = ~dut.u_core.fill;
                #1000;
                sel(3'b100); xfer(16'h0040); xfer(16'h0000); p0 = m_ans; xfer(16'h0000); p1 = m_ans; done();
                if (dut.u_core.fill ? (p0 !== 16'd0 || p1 !== 16'd0) : (p0 !== 16'd640 || p1 !== 16'd480))
                    err($sformatf("\"Full screen\" %s: main reads the ratio %04x : %04x", on_off(dut.u_core.fill), p0, p1));
                repeat (14) @(posedge dut.vid_vs);
                #1000;
                sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
                if (c1 != c0) err($sformatf("W1's counter went up before 15 fields after \"Full screen\" changed (%0d, was %0d)", c1, c0));
                repeat (3) @(posedge dut.vid_vs);
                #1000;
                sel(3'b100); xfer(16'h0023); xfer(16'h0000); c1 = int'(m_ans[7:0]); done();
                if (c1 != ((c0 + 1) & 255)) err($sformatf("W1's counter did not tell of \"Full screen\" %s (%0d, was %0d)", on_off(dut.u_core.fill), c1, c0));
                repeat (20) @(posedge dut.vid_vs);
                #1000;
                sel(3'b100); xfer(16'h0023); xfer(16'h0000); c0 = int'(m_ans[7:0]); done();
                if (c0 != c1) err($sformatf("W1's counter told of \"Full screen\" twice (%0d, then %0d)", c1, c0));
                $display("\"Full screen\" %s: main reads the ratio %0d : %0d; W1's counter %0d, then %0d once, 15 fields after it; no change without it",
                         on_off(dut.u_core.fill), p0, p1, (c1 + 255) & 255, c1);
            end
        end
        // the I/O board's pins without an expander: LEDs; sync on green off, then on
        pins_chk = 1;
        #200000;
        dut.u_core.rend = 1;
        #200000;
        dut.u_core.rend = 0;
        sel(3'b100); xfer(16'h0001); xfer(16'h0200); done();
        repeat (2) @(posedge dut.vid_vs);
        if (n_cs_hi < 1000 || n_cs_z < 1000) err($sformatf("sync on green, older boards: high for %0d clocks, released for %0d", n_cs_hi, n_cs_z));
        // and with one (the expander itself is the board's bench's): sync on green on, then off
        pins_chk = 0;
        force dut.mcp = 1'b1;
        #1000;
        pins_x = 1; pins_chk = 1;
        repeat (2) @(posedge dut.vid_vs);
        if (n_dk_hi < 1000 || n_dk_lo < 1000) err($sformatf("sync on green with an expander: high for %0d clocks, low for %0d", n_dk_hi, n_dk_lo));
        if (n_uclk < 100000) err($sformatf("the user LED's pin carries no pixel clock with an expander (%0d edges)", n_uclk));
        sel(3'b100); xfer(16'h0001); xfer(16'h0000); done();
        n_dk_hi = 0;
        repeat (1) @(posedge dut.vid_vs);
        if (n_dk_hi != 0) err("the disk LED's pin is not low throughout with an expander and no sync on green");
        pins_chk = 0;
        release dut.mcp;
        #1000;
        // ---- the filter tables and the shadow mask (section 24) ----
        t_flt24();
        // direct video: the HDMI pins on the core's video clock (the mask, on now, is HDMI's
        // picture's only: direct video below shows the analog pins' values all the same)
        sel(3'b100); xfer(16'h0001); xfer(16'h0400); done();
        #400000;
        if (hck_per < 39.0 || hck_per > 41.0) err($sformatf("direct video: the HDMI pins' clock has a period of %f ns", hck_per));
        // there the core's wait is not obeyed: the scaler's frames, which the pins do not show,
        // stay the mode's (the blank level and the frame interrupt go on at its rate)
        dut.u_core.wt = 1;
        repeat (3) @(posedge dut.s_vs);
        #1000;
        if (s_per != 800 * 525) err($sformatf("direct video: the core's wait made the scaler's frame %0d clocks, the mode has %0d", s_per, 800 * 525));
        dut.u_core.wt = 0;

        // ---- colour for composite and S-Video screens (section 19) ----
        // back from direct video, and the core's video as a TV takes it: 240 lines at 15 kHz
        cfg_word(16'h0000);
        dut.u_core.v15 = 1;
        // the measurements' W19 and W20 answer 0 (19.2)
        sel(3'b100); xfer(16'h0023);
        for (int i = 1; i <= 20; i++) begin
            xfer(16'h0000);
            if (i >= 19 && m_ans !== 16'd0) err($sformatf("the video measurements' W%0d answers %04x, not 0", i, m_ans));
        end
        done();
        // main has said nothing of colour: both outputs as before the encoder, clock for clock,
        // and they stay so with its short form (P0 = 0 alone)
        repeat (2) @(posedge dut.vid_vs);
        yc_off = 1; yc_pins = 1;
        @(posedge dut.vid_vs);
        sel(3'b100); xfer(16'h0041); xfer(16'h0000); done();
        @(posedge dut.vid_vs);
        if (n_off < 700000) err($sformatf("the encoder off: only %0d clocks compared", n_off));
        yc_off = 0;
        $display("colour for composite and S-Video screens:");
        // 19.2's numbers. NTSC as S-Video, as composite; PAL (at 60 Hz, as the core's video is)
        yc_cmd(16'h0001, 40'h24A7900000, 7'd25, 10'd87);
        yc_watch("NTSC as S-Video", 40'h24A7900000, 25, 87, 0, 0, 0.75 * 51.0, 1);
        yc_cmd(16'h0003, 40'h24A7900000, 7'd25, 10'd87);
        yc_watch("NTSC as composite", 40'h24A7900000, 25, 87, 1, 0, 0.75 * 51.0 / 2.0, 1);
        yc_cmd(16'h0005, 40'h2D66770A3D, 7'd20, 10'd70);
        yc_watch("PAL as S-Video", 40'h2D66770A3D, 20, 70, 0, 1, 0.75 * 55.0, 1);
        // YPbPr asked for as well: the encoder wins
        cfg_word(16'h0020);
        yc_watch("PAL as S-Video, YPbPr set", 40'h2D66770A3D, 20, 70, 0, 1, 0.75 * 55.0, 1);
        cfg_word(16'h0000);
        // the scaler's picture on the analog pins: it stays the scaler's whatever P0 says, and the
        // core's video stage behind it is as before the encoder
        yc_pins = 0;
        cfg_word(16'h0004);
        #100000;
        yc_vh = 1;
        repeat (2) @(posedge dut.vid_vs);
        frame0 = int'(n_off);
        yc_off = 1;
        @(posedge dut.vid_vs);
        yc_off = 0; yc_vh = 0;
        // (and as YPbPr with composite sync, the encoder still asked for)
        cfg_word(16'h002C);
        #100000;
        yc_vh = 1;
        repeat (4) @(posedge hdmi_vs);
        yc_vh = 0;
        if (n_off - frame0 < 300000 || n_vh < 1000000) err("the scaler's picture on the analog pins: too few clocks compared");
        cfg_word(16'h0000);
        #100000;
        yc_pins = 1;
        // direct video carries what the analog pins carry
        cfg_word(16'h0400);
        repeat (2) @(posedge dut.vid_vs);
        yc_dv = 1;
        @(posedge dut.vid_vs);
        yc_dv = 0;
        if (n_dvon < 300000) err("direct video with the encoder on: too few clocks compared");
        // and off again (the short form), still in direct video: everything as before the encoder
        sel(3'b100); xfer(16'h0041); xfer(16'h0000); done();
        repeat (2) @(posedge dut.vid_vs);
        frame0 = int'(n_off);
        yc_off = 1; yc_dv_off = 1;
        @(posedge dut.vid_vs);
        yc_off = 0; yc_dv_off = 0; yc_pins = 0;
        if (n_off - frame0 < 300000 || n_dvoff < 300000) err("off again: too few clocks compared");
        $display("  off: %0d clocks of both outputs as before the encoder; direct video: %0d clocks with the analog pins' values, %0d as before the encoder; the scaler's picture on the pins: %0d clocks",
                 n_off, n_dvon, n_dvoff, n_vh);
        cfg_word(16'h0000);
        t_carrier();
        // the mask off again (main's settings word of 0): the pins' picture is the other lane's
        sel(3'b100); xfer(16'h003E); xfer(16'h0000); done();
        repeat (2) @(posedge hdmi_vs);
        mk_off = 1;
        repeat (2) @(posedge hdmi_vs);
        mk_off = 0;
        if (n_mk_off < 500000) err("the mask off: too few clocks compared");
        $display("  section 24: the tables' power-up content and main's pairs in the scaler's memories; the mask on HDMI for %0d clocks (%0d of the menu's lit pixels among them), off for %0d",
                 n_mk, n_mk_lit, n_mk_off);
        $display("tb_own_top: core \"%s\", %0d frames of %0d x %0d, %0d reads of the framebuffer, %0d errors",
                 name, n_frames, h_w, h_lines, dut.u_hps.fpga_interfaces.n_rd0, errors);
        if (errors == 0) $display("PASS"); else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #4000ms;
        $display("FAIL: timeout (frames %0d, run %b, starts %0d)", n_frames, dut.run, dut.u_pcfg.n_starts);
        $fatal(1);
    end
endmodule
