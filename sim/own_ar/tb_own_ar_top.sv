// tb_own_ar_top.sv - A framebuffer of half the lines in the framework as a whole
// (doc/FRAMEWORK_INTERFACE.md section 20): pinedra_top.sv with sim/own_top's stand-ins for
// Intel's blocks and a core whose framebuffer the bench sets (core_stub.sv)
//
// The picture's ratio is taken in two places, and this is what each makes of it, wired as
// they are:
//
//   - main's question about the picture (command 0x40, section 2.5), asked as main asks it.
//     For the framebuffers of section 20.1's table and the two beside its limit: P0 and P1
//     are the ratio by the rule, P3 and P4 the framebuffer's real width and height, the rest
//     as ever, the checksum 2.5's. 640 x 480, then 640 x 240, then 640 x 480 again: the
//     answers change with the framebuffer. The measurements' "new mode" toggle (13.3) still
//     goes with every change of the size.
//   - the picture on the HDMI pins, in the mode main set (640 x 480): its place and size,
//     measured (every pixel that is not black), against section 9.3's fit of the ratio main
//     has just been told and against the figures written here.
//
// And: no read through the video memory port goes beyond the framebuffer's own lines; the
// analog pins with the HDMI path's picture on them (configuration bit 2) carry that picture
// in the same place, the HDMI pins' values four pixel clocks later.
//
// "Full screen" (section 26), the core's `pic_fill`: while it is 1 main reads no ratio, P0 and
// P1 0 with their "size in pixels" bit clear, P2 to P7 as without it, the checksum over the
// values answered; each change of the level, on or off, is a new mode for the measurements
// (their copy of it, as the toggle for a size). On the pins the picture fills the mode, as
// section 9.3 fits a picture with no ratio (640 x 320, which the ratio leaves 640 x 320, and
// 640 x 288 on the analog pins too); the ratio again when the level falls.

`timescale 1ns/1ps
module tb_own_ar_top;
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
    task automatic cfg_word(input logic [15:0] w);
        sel(3'b100); xfer(16'h0001); xfer(w); done();
    endtask

    // ---- the HDMI pins, a frame at a time: from one vertical sync's start to the next ----
    int   h_x = 0, h_y = 0, n_frames = 0;
    int   c_lit = 0, c_x0 = 99999, c_x1 = -1, c_y0 = 99999, c_y1 = -1;         // pixels that are not black; their bounds
    int   f_lit, f_x0, f_x1, f_y0, f_y1, f_w, f_lines;
    logic de_q = 0, vs_q = 0;
    always @(negedge hdmi_clk) begin                 // the pin's clock is turned round: its falling edge is the data's
        if (hdmi_de) begin
            if (hdmi_d !== 24'd0) begin
                c_lit++;
                if (h_x < c_x0) c_x0 = h_x;
                if (h_x > c_x1) c_x1 = h_x;
                if (h_y < c_y0) c_y0 = h_y;
                if (h_y > c_y1) c_y1 = h_y;
            end
            h_x++;
        end
        if (de_q && !hdmi_de) begin f_w = h_x; h_x = 0; h_y++; end
        if (hdmi_vs && !vs_q) begin
            f_lit = c_lit; f_x0 = c_x0; f_x1 = c_x1; f_y0 = c_y0; f_y1 = c_y1; f_lines = h_y;
            c_lit = 0; c_x0 = 99999; c_x1 = -1; c_y0 = 99999; c_y1 = -1; h_y = 0;
            n_frames++;
        end
        de_q <= hdmi_de; vs_q <= hdmi_vs;
    end

    // ---- the analog pins with the HDMI path's picture: measured the same way (the pins' data
    // enable is the stage's own; their syncs are low during a pulse), and against the HDMI pins
    int   a_x = 0, a_y = 0, an_frames = 0;
    int   d_lit = 0, d_x0 = 99999, d_x1 = -1, d_y0 = 99999, d_y1 = -1;
    int   af_lit, af_x0, af_x1, af_y0, af_y1;
    logic ade_q = 0, avs_q = 1;
    logic [26:0] hq [4];                             // the HDMI pins, the pixel clocks before
    bit     ana_chk = 0;
    longint n_ana = 0;
    always @(negedge dut.clk_hdmi) begin
        if (dut.vga_de) begin
            if ({vga_r, vga_g, vga_b} !== 18'd0) begin
                d_lit++;
                if (a_x < d_x0) d_x0 = a_x;
                if (a_x > d_x1) d_x1 = a_x;
                if (a_y < d_y0) d_y0 = a_y;
                if (a_y > d_y1) d_y1 = a_y;
            end
            a_x++;
        end
        if (ade_q && !dut.vga_de) begin a_x = 0; a_y++; end
        if (!vga_vs && avs_q) begin
            af_lit = d_lit; af_x0 = d_x0; af_x1 = d_x1; af_y0 = d_y0; af_y1 = d_y1;
            d_lit = 0; d_x0 = 99999; d_x1 = -1; d_y0 = 99999; d_y1 = -1; a_y = 0;
            an_frames++;
        end
        if (ana_chk) begin
            n_ana++;
            if ({vga_r, vga_g, vga_b} !== {hq[3][23:18], hq[3][15:10], hq[3][7:2]} ||
                dut.vga_de !== hq[3][26] || vga_hs !== ~hq[3][25] || vga_vs !== ~hq[3][24])
                err($sformatf("the analog pins carry %02x %02x %02x, de %b, hs %b, vs %b; the HDMI pins four clocks before %06x, %b %b %b",
                    vga_r, vga_g, vga_b, dut.vga_de, vga_hs, vga_vs, hq[3][23:0], hq[3][26], hq[3][25], hq[3][24]));
        end
        hq[0] <= {hdmi_de, hdmi_hs, hdmi_vs, hdmi_d};
        for (int i = 1; i < 4; i++) hq[i] <= hq[i - 1];
        ade_q <= dut.vga_de; avs_q <= vga_vs;
    end

    // ---- the framebuffer, and the reads through memory port 0 ----
    // (rows of 4 * w bytes from 0x30000000; the beat the last line's last pixel is in ends it)
    int     cur_w = 640, cur_h = 480;
    longint unsigned fb_end = 64'h3000_0000 + 480 * 2560;
    bit     rd_chk = 0;
    longint n_rd = 0;
    always @(posedge dut.clk_user) if (rd_chk && dut.v_rd && !dut.v_busy) begin
        longint unsigned a0, a1;
        a0 = longint'(dut.v_addr) * 16; a1 = a0 + longint'(dut.v_bcnt) * 16;
        n_rd++;
        if (a0 < 64'h3000_0000 || a1 > ((fb_end + 64'd15) & ~64'd15))
            err($sformatf("a read of %0d beats at %08x: the framebuffer of %0d x %0d ends at %08x", dut.v_bcnt, a0, cur_w, cur_h, fb_end));
    end
    // a framebuffer, changed where the core changes it: while the blank level is low; and the
    // core's "Full screen" with it
    bit     cur_fill = 0;
    task automatic fbuf(input int w, input int h, input bit fi = 0);
        rd_chk = 0;
        wait (!dut.vbl);
        @(negedge dut.clk);
        dut.u_core.w = 12'(w); dut.u_core.h = 12'(h); dut.u_core.fill = fi;
        cur_w = w; cur_h = h; cur_fill = fi;
        fb_end = 64'h3000_0000 + longint'(h) * longint'(4 * w);
    endtask

    // ---- main's question about the picture (section 2.5) ----
    logic [15:0] a_sum, a_p [8];
    int     n_answers = 0;
    task automatic ask();                            // the command word's answer, then eight words'
        sel(3'b100);
        xfer(16'h0040); a_sum = m_ans;
        for (int i = 0; i < 8; i++) begin xfer(16'h0000); a_p[i] = m_ans; end
        done();
    endtask
    function automatic logic [7:0] sum25(input logic [11:0] w, input logic [11:0] h, input logic [11:0] ax, input logic [11:0] ay);
        // P2's byte, each value's low byte and its bits 11:8, the "size in pixels" bit (0)
        return 8'h56 ^ w[7:0] ^ {4'd0, w[11:8]} ^ h[7:0] ^ {4'd0, h[11:8]}
                     ^ ax[7:0] ^ {4'd0, ax[11:8]} ^ ay[7:0] ^ {4'd0, ay[11:8]};
    endfunction
    // the framebuffer becomes w x h, with "Full screen" or without (fi); main asks; the ratio
    // it reads has to be ax : ay by the rule, or none (0 : 0) with "Full screen"
    logic [15:0] last_p [8];                         // the answer before, for P2 to P7 both ways
    int     n_fills = 0;                             // answers with "Full screen" on
    task automatic answer(input int w, input int h, input int ax, input int ay, input bit fi = 0);
        logic nm0, pf0;
        bit   changed = w != cur_w || h != cur_h, fchanged = fi != cur_fill;
        string what = $sformatf("%0d x %0d", w, h);
        int   rx = fi ? 0 : ax, ry = fi ? 0 : ay;    // the ratio main is to read
        if (fi) what = {what, ", full screen"};
        nm0 = dut.u_meter.nm; pf0 = dut.u_meter.pf;
        fbuf(w, h, fi);
        #300;
        ask();
        n_answers++;
        if (fi) n_fills++;
        $display("  %s: main reads the ratio %0d : %0d, the size %0d x %0d, the checksum %02x",
                 what, a_p[0][11:0], a_p[1][11:0], a_p[3], a_p[4], a_sum[7:0]);
        // (the figure written in the scene against the rule as the section words it)
        if (ax != w || ay != ((w > 2 * h) ? 2 * h : h)) err($sformatf("%s: the bench expects %0d : %0d, the rule gives %0d : %0d", what, ax, ay, w, (w > 2 * h) ? 2 * h : h));
        if (a_p[0] !== 16'(rx) || a_p[1] !== 16'(ry))
            err($sformatf("%s: main reads the ratio %0d : %0d (the \"size in pixels\" bits %b%b), expected %0d : %0d as a ratio",
                what, a_p[0][11:0], a_p[1][11:0], a_p[0][12], a_p[1][12], rx, ry));
        // the size unchanged and the level changed: P2 to P7 are the answer's before, word for word
        if (!changed && fchanged)
            for (int i = 2; i < 8; i++)
                if (a_p[i] !== last_p[i]) err($sformatf("%s: P%0d is %04x, without the change of \"Full screen\" it was %04x", what, i, a_p[i], last_p[i]));
        last_p = a_p;
        if (a_p[3] !== 16'(w) || a_p[4] !== 16'(h)) err($sformatf("%s: main reads the size %0d x %0d", what, a_p[3], a_p[4]));
        if (a_p[2] !== 16'h0056) err($sformatf("%s: P2 is %04x, not a framebuffer of the core's with format 0x16", what, a_p[2]));
        if (a_p[5] !== 16'h0000 || a_p[6] !== 16'h3000 || a_p[7] !== 16'(4 * w))
            err($sformatf("%s: main reads the address %04x%04x and %0d bytes a row", what, a_p[6], a_p[5], a_p[7]));
        if (a_sum !== {8'd0, sum25(12'(w), 12'(h), 12'(rx), 12'(ry))})
            err($sformatf("%s: the checksum is %04x, section 2.5's is %02x", what, a_sum, sum25(12'(w), 12'(h), 12'(rx), 12'(ry))));
        if (changed && dut.u_meter.nm === nm0) err($sformatf("%s: the \"new mode\" toggle did not go with the size's change", what));
        if (!changed && dut.u_meter.nm !== nm0) err($sformatf("%s: the \"new mode\" toggle went without a change of the size", what));
        // "Full screen" (section 26): its change is a new mode too, its own bit of the measurements
        if (fchanged && dut.u_meter.pf === pf0) err($sformatf("%s: the measurements did not see \"Full screen\" change", what));
        if (!fchanged && dut.u_meter.pf !== pf0) err($sformatf("%s: the measurements saw \"Full screen\" change, and it did not", what));
        if (dut.u_meter.pf !== fi) err($sformatf("%s: the measurements hold \"Full screen\" as %b", what, dut.u_meter.pf));
    endtask

    // ---- the picture on the pins ----
    int     n_pins = 0, n_apins = 0;
    // The framebuffer becomes w x h, main asks, and the second frame from then on is of it from
    // its first line: the picture has to be epw x eph at (ex0, ey0), which is also section
    // 9.3's fit of the ratio main has just read into the mode's 640 x 480. From that frame's
    // vertical sync on every read is the new framebuffer's. `analog`: the analog pins too. `fi`:
    // with "Full screen" (section 26): main reads no ratio, and 9.3 fills the area with the picture.
    task automatic pins(input int w, input int h, input int ax, input int ay,
                        input int ex0, input int ey0, input int epw, input int eph, input bit analog = 0, input bit fi = 0);
        int t, pw, ph, x0, y0;
        string what = $sformatf("%0d x %0d", w, h);
        if (fi) what = {what, ", full screen"};
        answer(w, h, ax, ay, fi);
        if (a_p[0][11:0] == 12'd0 || a_p[1][11:0] == 12'd0) begin pw = 640; ph = 480; end
        else begin
            t = 480 * int'(a_p[0][11:0]) / int'(a_p[1][11:0]);
            if (t <= 640) begin pw = t; ph = 480; end
            else begin pw = 640; ph = 640 * int'(a_p[1][11:0]) / int'(a_p[0][11:0]); end
        end
        x0 = (640 - pw) / 2; y0 = (480 - ph) / 2;
        if (pw != epw || ph != eph || x0 != ex0 || y0 != ey0)
            err($sformatf("%s: the ratio main read fits as %0d x %0d at (%0d, %0d), the bench expects %0d x %0d at (%0d, %0d)", what, pw, ph, x0, y0, epw, eph, ex0, ey0));
        @(posedge hdmi_vs);
        rd_chk = 1;
        @(posedge hdmi_vs);
        #1000;
        n_pins++;
        $display("    on the HDMI pins %0d x %0d at (%0d, %0d)", f_x1 - f_x0 + 1, f_y1 - f_y0 + 1, f_x0, f_y0);
        if (f_w != 640 || f_lines != 480) err($sformatf("HDMI shows %0d x %0d", f_w, f_lines));
        // (the memory's picture is anything: a pixel in sixteen million is black)
        if (f_x0 != ex0 || f_x1 != ex0 + epw - 1 || f_y0 != ey0 || f_y1 != ey0 + eph - 1 || f_lit < epw * eph - 4 || f_lit > epw * eph)
            err($sformatf("%s: the picture on the HDMI pins is %0d x %0d at (%0d, %0d), %0d pixels of it not black; expected %0d x %0d at (%0d, %0d)",
                what, f_x1 - f_x0 + 1, f_y1 - f_y0 + 1, f_x0, f_y0, f_lit, epw, eph, ex0, ey0));
        if (analog) begin
            // two more frames: the HDMI pins' values four clocks on, and the picture's place by
            // the analog data enable (six bits a colour: a pixel in 260,000 reads black)
            @(negedge vga_vs);
            ana_chk = 1;
            @(negedge vga_vs);
            #1000;
            ana_chk = 0;
            n_apins++;
            $display("    on the analog pins %0d x %0d at (%0d, %0d)", af_x1 - af_x0 + 1, af_y1 - af_y0 + 1, af_x0, af_y0);
            if (af_x0 != ex0 || af_x1 != ex0 + epw - 1 || af_y0 != ey0 || af_y1 != ey0 + eph - 1 || af_lit < epw * eph - 24 || af_lit > epw * eph)
                err($sformatf("%s: the picture on the analog pins is %0d x %0d at (%0d, %0d), %0d pixels of it not black; expected %0d x %0d at (%0d, %0d)",
                    what, af_x1 - af_x0 + 1, af_y1 - af_y0 + 1, af_x0, af_y0, af_lit, epw, eph, ex0, ey0));
        end
    endtask

    logic [15:0] s0, s1;
    initial begin
        // the FPGA has just been loaded; main starts (sim/own_top's bench has this part's checks)
        dut.u_hps.fpga_interfaces.gp = 32'h4000_0000;
        #101000;
        out(32'd0);
        #300;
        out(32'h8000_0000);
        wait (!dut.core_rst);
        #2000;
        // a mode: 640 x 480, and four writes for the PLL; then the configuration word
        sel(3'b100);
        xfer(16'h0020);
        xfer(16'd640); xfer(16'd16); xfer(16'd96); xfer(16'd48); xfer(16'd480); xfer(16'd10); xfer(16'd2); xfer(16'd33);
        xfer(16'h0004); xfer(16'h0404); xfer(16'h0000);
        xfer(16'h0003); xfer(16'h0000); xfer(16'h0001);
        xfer(16'h0005); xfer(16'h0504); xfer(16'h0002);
        xfer(16'h0007); xfer(16'h5678); xfer(16'h1234);
        done();
        cfg_word(16'h0000);
        wait (dut.u_pcfg.n_starts == 1);
        wait (dut.run);
        repeat (2) @(posedge hdmi_vs);

        // ---- what main is told ----
        $display("main's question about the picture (command 0x40):");
        // 640 x 480, then 640 x 240, then 640 x 480 again
        answer(640, 480, 640, 480); s0 = a_sum;
        answer(640, 240, 640, 480); s1 = a_sum;
        if (s1 === s0) err("the checksum did not change from 640 x 480 to 640 x 240");
        answer(640, 480, 640, 480);
        if (a_sum !== s0) err("the checksum of 640 x 480 is another the second time");
        // the section's table, and the two beside its limit: twice as wide as tall, and a pixel more
        answer(640, 288, 640, 576);
        answer(640, 319, 640, 638);
        answer(640, 320, 640, 320);
        answer(641, 320, 641, 640);
        answer(2048, 1024, 2048, 1024);
        answer(1280, 720, 1280, 720);
        answer(1920, 1080, 1920, 1080);
        answer(640, 240, 640, 480);
        answer(640, 240, 640, 480);                  // (asked again, nothing changed)
        // "Full screen" (section 26): no ratio while it is on, the rest as without it; on and
        // off for the same framebuffer, on with a framebuffer's change, asked again unchanged
        answer(640, 240, 640, 480, 1);
        answer(640, 240, 640, 480, 0);
        answer(640, 480, 640, 480, 0);
        if (a_sum !== s0) err("the checksum of 640 x 480 is another after \"Full screen\"");
        answer(640, 480, 640, 480, 1);
        if (a_sum === s0) err("the checksum of 640 x 480 did not change with \"Full screen\"");
        answer(640, 480, 640, 480, 1);               // (asked again, nothing changed)
        answer(1920, 1080, 1920, 1080, 1);
        answer(640, 288, 640, 576, 1);
        answer(640, 288, 640, 576, 0);

        // ---- the picture, in main's mode of 640 x 480 ----
        $display("the picture in the mode 640 x 480:");
        pins(640, 480, 640, 480, 0, 0, 640, 480);
        pins(640, 240, 640, 480, 0, 0, 640, 480);    // as 640 x 480 gets
        pins(640, 480, 640, 480, 0, 0, 640, 480);
        pins(640, 288, 640, 576, 53, 0, 533, 480);
        pins(640, 319, 640, 638, 79, 0, 481, 480);
        pins(640, 320, 640, 320, 0, 80, 640, 320);
        pins(641, 320, 641, 640, 80, 0, 480, 480);
        // "Full screen" (section 26): the mode filled, then the ratio again
        pins(640, 320, 640, 320, 0, 0, 640, 480, 0, 1);
        pins(640, 320, 640, 320, 0, 80, 640, 320);
        // ---- and with the HDMI path's picture on the analog pins ----
        cfg_word(16'h0004);
        #100000;
        $display("the HDMI path's picture on the analog pins:");
        pins(640, 240, 640, 480, 0, 0, 640, 480, 1);
        pins(640, 288, 640, 576, 53, 0, 533, 480, 1);
        pins(640, 288, 640, 576, 0, 0, 640, 480, 1, 1);
        cfg_word(16'h0000);

        $display("tb_own_ar_top: main asked %0d times (%0d with \"Full screen\"); %0d frames measured on the HDMI pins, %0d on the analog pins (%0d clocks against the HDMI pins); %0d reads of the framebuffer looked at; %0d errors",
                 n_answers, n_fills, n_pins, n_apins, n_ana, n_rd, errors);
        if (errors == 0 && n_answers == 32 && n_fills == 7 && n_pins == 12 && n_apins == 3 && n_ana > 800000 && n_rd > 5000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #400ms;
        $display("FAIL: timeout (frames %0d, run %b, starts %0d)", n_frames, dut.run, dut.u_pcfg.n_starts);
        $fatal(1);
    end
endmodule
