`timescale 1ns/1ps
module tb_core_top;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic clk_2x = 1;                       // twice clk, edge on edge (used only with the cache's DP mode)
    always #2.5 clk_2x = ~clk_2x;
    logic        ddr_rd, ddr_we, ddr_busy = 0, ddr_dout_ready = 0;
    logic [28:0] ddr_addr;
    logic [7:0]  ddr_burstcnt, ddr_be;
    logic [63:0] ddr_din, ddr_dout = 0;
    logic [31:0] fb_base;
    logic [11:0] fb_w, fb_h;
    logic [13:0] fb_stride;
    logic        rendering;
    logic        alive, shown;
    logic        hdmi_vbl = 1'b0;      // no HDMI scaler: the core does not wait for its blank
    logic        hdmi_wait;            // (no output stage that waits for frames)
    logic        hdmi_waits = 1'b0;
    logic        vid_31k = 1'b1, vid_50hz = 1'b0;          // the scanout reads DDR as on the device
    logic        vsync_analog = 1'b0;
    logic [1:0]  vid_lines = 2'd0;
    logic [7:0]  vid_r, vid_g, vid_b;
    logic        vid_hs, vid_vs, vid_de, vid_f1, vid_15k, vid_pe, vid_retimed;
    logic [10:0] ps2_key = '0;
    logic [24:0] ps2_mouse = '0;
    logic [15:0] ps2_mouse_ext = '0;
    logic [31:0] joy = '0;
    logic [15:0] joy_l = '0, joy_r = '0;
    logic [36:0] pad_ev = '0;
    logic [63:0] status;
    // the OSD's lines hidden and the options the ARM holds (identity level 16): the framework
    // takes opt_new into the option word at opt_set; main writes its own copy now and then (main_w)
    logic [15:0] osd_hide;
    logic        str_we;                 // a program's OSD lines for the framework's string
    logic [9:0]  str_wa;
    logic [7:0]  str_wd;
    logic        pic_fill;                   // "Full screen" (option bit 7, core 1.5.0)
    logic        opt_set;
    logic [63:0] opt_new;
    logic [63:0] fw_opt = '0, main_v = '0;
    logic        main_w = 1'b0;
    int          opt_sets = 0;
    assign status = fw_opt;
    always_ff @(posedge clk) begin
        if (main_w) fw_opt <= main_v;
        else if (opt_set) fw_opt <= opt_new;
        if (opt_set && !rst) opt_sets++;
    end
    logic        tx_rd, tx_busy = 1, tx_dout_ready = 0; logic [28:0] tx_addr; logic [7:0] tx_burstcnt; logic [63:0] tx_dout = '0;  // not used: TEXPORT is 0
    core_top #(.POLL(64)) dut (.*);

    logic [63:0] mem [logic [28:0]];
    function automatic logic [63:0] rd64(input logic [28:0] a);
        return mem.exists(a) ? mem[a] : 64'd0;
    endfunction
    logic        wib = 0;
    logic [28:0] wa;
    logic [7:0]  wl;
    typedef struct { logic [28:0] a; logic [7:0] n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int starts = 0;
    always_ff @(posedge clk) begin cyc <= cyc + 1; ddr_busy <= (($urandom % 100) < 25); end
    always_ff @(posedge clk) if (dut.r_start && !rst) starts++;
    wire acc = (ddr_rd || ddr_we) && !ddr_busy && !rst;      // the memory model ignores the bus during reset
    always_ff @(posedge clk) begin
        if (acc && ddr_we) begin
            logic [28:0] a; logic [63:0] n;
            a = wib ? wa : ddr_addr; n = rd64(a);
            for (int b = 0; b < 8; b++) if (ddr_be[b]) n[8*b +: 8] = ddr_din[8*b +: 8];
            mem[a] = n;
            if (!wib) begin wa <= ddr_addr + 29'd1; wl <= ddr_burstcnt - 8'd1; wib <= (ddr_burstcnt != 8'd1); end
            else begin wa <= wa + 29'd1; wl <= wl - 8'd1; if (wl == 8'd1) wib <= 0; end
        end else if (acc && ddr_rd) rq.push_back('{ddr_addr, ddr_burstcnt, cyc});
    end
    initial forever begin
        @(posedge clk);
        if (rq.size() > 0) begin
            automatic rq_t r = rq.pop_front();
            while (cyc < r.t + 14) @(posedge clk);
            for (int i = 0; i < int'(r.n); i++) begin ddr_dout_ready <= 1; ddr_dout <= rd64(r.a + 29'(i)); @(posedge clk); end
            ddr_dout_ready <= 0;
        end
    end

    initial begin
        automatic int fd, rc, n, errors = 0;
        logic [28:0] a; logic [63:0] v;
        fd = $fopen("mem.txt", "r");
        while (!$feof(fd)) begin rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break; mem[a] = v; end
        $fclose(fd);
        // what another core or an earlier program left at +0x60 and +0x68: the core clears both
        // after reset (identity level 16), so nothing of it hides lines or holds options
        mem[29'(32'h31000060 >> 3)] = {32'h4544_4948, 16'd0, 16'hFFFF};
        mem[29'(32'h31000068 >> 3)] = {32'h444C_4F48, 16'h007E, 16'h007E};
        // ... and a position at +0x48 with its tag (identity level 19, core 1.5.0): cleared too, so the
        // OSD's position holds unless this core's program writes one
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5041, 14'd0, 2'd2, 3'd0, 5'd9, 3'd0, 5'd7};
        // ... and at +0x70 and +0x78 (the refresh, identity level 18): cleared too
        mem[29'(32'h31000070 >> 3)] = 64'h1111_2222_3333_4444;
        mem[29'(32'h31000078 >> 3)] = {32'h4E41_4353, 16'd0, 16'h5555};
        repeat (4) @(posedge clk); #1 rst <= 0;
        // the stale doorbell (frame 5) must not start a frame
        repeat (2000) @(posedge clk);
        if (starts != 0) $display("ERROR: stale doorbell started a frame");
        if (rd64(29'(32'h31000010 >> 3)) != {dut.VERSION, 32'h5244_4E50}) begin $display("ERROR: identity word %016x", rd64(29'(32'h31000010 >> 3))); errors++; end
        // the interface level beside it (identity level 22): the tag and the level repeated, the GL core's interface level its own
        if (rd64(29'(32'h310000C0 >> 3)) != {32'h5244_4E50, dut.VERSION[15:0], dut.VERSION[15:0]} || dut.VERSION < 32'd22) begin
            $display("ERROR: interface word %016x at level %0d", rd64(29'(32'h310000C0 >> 3)), dut.VERSION); errors++; end
        // the core's version beside it (identity level 15): core_top's VER_* parameters (the identity's level
        // and the version as core_top's parameters say, so that a new core needs no change here)
        if (rd64(29'(32'h31000058 >> 3)) != {16'd0, dut.VER_MAJOR, dut.VER_MINOR, dut.VER_PATCH}) begin $display("ERROR: version word %016x", rd64(29'(32'h31000058 >> 3))); errors++; end
        if (rd64(29'(32'h31000060 >> 3)) != 64'd0 || rd64(29'(32'h31000068 >> 3)) != 64'd0) begin
            $display("ERROR: +0x60 %016x, +0x68 %016x after reset, not 0", rd64(29'(32'h31000060 >> 3)), rd64(29'(32'h31000068 >> 3))); errors++;
        end
        if (osd_hide != 16'd0 || opt_sets != 0) begin $display("ERROR: lines hidden (%04x) or options asked for (%0d) from what was left", osd_hide, opt_sets); errors++; end
        if (rd64(29'(32'h31000048 >> 3)) != 64'd0 || dut.analog_set || dut.u_scan.cfg_hpos != 5'd0 || dut.u_scan.cfg_vpos != 5'd0
            || dut.u_scan.cfg_blend != 2'd0 || pic_fill) begin
            $display("ERROR: +0x48 %016x after reset, position %0d %0d, mix %0d, fill %0d", rd64(29'(32'h31000048 >> 3)),
                     dut.u_scan.cfg_hpos, dut.u_scan.cfg_vpos, dut.u_scan.cfg_blend, pic_fill); errors++;
        end
        if (rd64(29'(32'h31000070 >> 3)) != 64'd0 || rd64(29'(32'h31000078 >> 3)) != 64'd0 || dut.scan_cfg != 80'd0) begin
            $display("ERROR: +0x70 %016x, +0x78 %016x, table %020x after reset, not 0", rd64(29'(32'h31000070 >> 3)), rd64(29'(32'h31000078 >> 3)), dut.scan_cfg); errors++;
        end
        // the refresh's table: both words with "SCAN" in +0x78 [63:32] reach the scanout, none without
        mem[29'(32'h31000070 >> 3)] = 64'h0123_4567_89AB_CDEF;
        mem[29'(32'h31000078 >> 3)] = {32'h4E41_4353, 16'd0, 16'h1357};
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_scan != {16'h1357, 64'h0123_4567_89AB_CDEF}) begin $display("ERROR: refresh table %020x", dut.u_scan.cfg_scan); errors++; end
        mem[29'(32'h31000078 >> 3)] = {32'h4E41_4354, 16'd0, 16'h1357};
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_scan != 80'd0) begin $display("ERROR: refresh table %020x without its tag", dut.u_scan.cfg_scan); errors++; end
        // the lines hidden: taken with "HIDE" in [63:32], none without
        mem[29'(32'h31000060 >> 3)] = {32'h4544_4948, 16'd0, 16'h0001};
        repeat (2000) @(posedge clk);
        if (osd_hide != 16'h0001) begin $display("ERROR: hide mask %04x, not 0001", osd_hide); errors++; end
        mem[29'(32'h31000060 >> 3)] = {32'h4544_4949, 16'd0, 16'h0001};
        repeat (2000) @(posedge clk);
        if (osd_hide != 16'd0) begin $display("ERROR: hide mask %04x without its tag", osd_hide); errors++; end
        // options held: main loaded the game's own (15 kHz, bit 0 and the high bits as they are);
        // the ARM holds bits 6:1 at interlaced lines and 50 Hz (0x28): the core asks once, the
        // framework takes the word, every other bit stays
        main_v = 64'h1234_5678_9ABC_0005; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        if (opt_sets != 0) begin $display("ERROR: options asked for while none are held"); errors++; end
        mem[29'(32'h31000068 >> 3)] = {32'h444C_4F48, 16'h007E, 16'h0028};
        repeat (2000) @(posedge clk);
        if (status != 64'h1234_5678_9ABC_0029) begin $display("ERROR: option word %016x, not 1234567899abc0029", status); errors++; end
        if (opt_sets != 1) begin $display("ERROR: %0d requests for one change", opt_sets); errors++; end
        // main writes its old copy (it reads the core's word only when it polls): asked again
        main_v = 64'h1234_5678_9ABC_0005; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (10000) @(posedge clk);
        if (status != 64'h1234_5678_9ABC_0029) begin $display("ERROR: option word %016x after main's old copy", status); errors++; end
        if (opt_sets != 2) begin $display("ERROR: %0d requests after main's old copy, not 2", opt_sets); errors++; end
        // without the tag nothing is held: main's word stays
        mem[29'(32'h31000068 >> 3)] = {32'h444C_4F49, 16'h007E, 16'h0028};
        repeat (2000) @(posedge clk);
        main_v = 64'h0000_0000_0000_0004; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (10000) @(posedge clk);
        if (status != 64'h0000_0000_0000_0004 || opt_sets != 2) begin $display("ERROR: option word %016x (%0d requests) with nothing held", status, opt_sets); errors++; end
        // an OSD line that pulses its bit (main's R and T lines: set, then cleared at once) flips
        // that bit of the trigger word at +0x2018 (identity level 17); the status word shows 0 again
        if (rd64(29'(32'h31002018 >> 3)) & 64'h8000_0000_0000_0000) begin $display("ERROR: trigger bit 63 set before any pulse"); errors++; end
        main_v = 64'h8000_0000_0000_0004; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        @(posedge clk); #1 main_v = 64'h0000_0000_0000_0004; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        v = rd64(29'(32'h31002018 >> 3));
        if (!v[63]) begin $display("ERROR: trigger word %016x after one pulse of bit 63", v); errors++; end
        if (rd64(29'(32'h31002010 >> 3)) != 64'h0000_0000_0000_0004) begin $display("ERROR: status word %016x after the pulse", rd64(29'(32'h31002010 >> 3))); errors++; end
        main_v = 64'h8000_0000_0000_0004; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        @(posedge clk); #1 main_v = 64'h0000_0000_0000_0004; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        if (rd64(29'(32'h31002018 >> 3)) != {1'b0, v[62:0]}) begin $display("ERROR: trigger word %016x after a second pulse, not %016x", rd64(29'(32'h31002018 >> 3)), {1'b0, v[62:0]}); errors++; end
        // no program yet; then the daemon's hello (+0x30 [63:33] changed since the first poll)
        if (alive) begin $display("ERROR: a program seen before any"); errors++; end
        mem[29'(32'h31000030 >> 3)] = rd64(29'(32'h31000030 >> 3)) ^ {31'd1, 33'd0};
        repeat (2000) @(posedge clk);
        if (!alive) begin $display("ERROR: the hello at +0x30 [63:33] not seen"); errors++; end
        if (shown) begin $display("ERROR: shown before any frame"); errors++; end
        // the analog picture's position (+0x48): taken with "APOS" in [63:32], none without
        if (dut.analog_h != 5'd0 || dut.analog_v != 5'd0) begin $display("ERROR: a position before any"); errors++; end
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5041, 19'd0, 5'd29, 3'd0, 5'd5};
        repeat (2000) @(posedge clk);
        if (dut.analog_h != 5'd5 || dut.analog_v != 5'd29) begin $display("ERROR: position %0d, %0d not taken", 5, 29); errors++; end
        if (dut.analog_mix != 2'd0) begin $display("ERROR: lines mixed with a position alone"); errors++; end
        // ... and the interlaced modes' lines mixed, [17:16] of the same word under the same tag
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5040, 14'd0, 2'd2, 3'd0, 5'd29, 3'd0, 5'd5};
        repeat (2000) @(posedge clk);
        if (dut.analog_h != 5'd0 || dut.analog_v != 5'd0) begin $display("ERROR: a position without its tag"); errors++; end
        if (dut.analog_mix != 2'd0) begin $display("ERROR: lines mixed without the tag"); errors++; end
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5041, 14'd0, 2'd2, 3'd0, 5'd3, 3'd0, 5'd30};
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_hpos != 5'd30 || dut.u_scan.cfg_vpos != 5'd3) begin $display("ERROR: the scanout's position"); errors++; end
        if (dut.u_scan.cfg_blend != 2'd2) begin $display("ERROR: the scanout's mixing %0d, not 2", dut.u_scan.cfg_blend); errors++; end
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5041, 14'd0, 2'd1, 3'd0, 5'd3, 3'd0, 5'd30};
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_blend != 2'd1) begin $display("ERROR: the scanout's mixing %0d, not 1", dut.u_scan.cfg_blend); errors++; end
        // the OSD's Video page (core 1.5.0): a game's option word with Full screen (bit 7), the position
        // 0x1F (H, 2 pixels left) and 2 (V), the flicker filter 2; while +0x48 has its tag, its values
        if (pic_fill) begin $display("ERROR: Full screen before bit 7"); errors++; end
        main_v = 64'h4 | 64'h80 | (64'h1F << 8) | (64'h2 << 13) | (64'h2 << 18); main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        if (!pic_fill) begin $display("ERROR: no Full screen with bit 7"); errors++; end
        if (dut.u_scan.cfg_hpos != 5'd30 || dut.u_scan.cfg_vpos != 5'd3 || dut.u_scan.cfg_blend != 2'd1) begin
            $display("ERROR: the OSD's position over +0x48's: %0d %0d %0d", dut.u_scan.cfg_hpos, dut.u_scan.cfg_vpos, dut.u_scan.cfg_blend); errors++;
        end
        // +0x48 without its tag: the option word's three
        mem[29'(32'h31000048 >> 3)] = {32'h534F_5040, 14'd0, 2'd1, 3'd0, 5'd3, 3'd0, 5'd30};
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_hpos != 5'h1F || dut.u_scan.cfg_vpos != 5'd2 || dut.u_scan.cfg_blend != 2'd2) begin
            $display("ERROR: the OSD's position not taken: %0d %0d %0d", dut.u_scan.cfg_hpos, dut.u_scan.cfg_vpos, dut.u_scan.cfg_blend); errors++;
        end
        // the filter's value 3 is off; bit 7 cleared, no Full screen; back to the bench's word
        main_v = 64'h4 | (64'h3 << 18); main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        if (dut.u_scan.cfg_blend != 2'd0 || dut.u_scan.cfg_hpos != 5'd0 || pic_fill) begin
            $display("ERROR: mix %0d with 3, position %0d, fill %0d", dut.u_scan.cfg_blend, dut.u_scan.cfg_hpos, pic_fill); errors++;
        end
        main_v = 64'h4; main_w = 1'b1; @(posedge clk); #1 main_w = 1'b0;
        repeat (2000) @(posedge clk);
        // ring frame 6
        mem[29'(32'h31000000 >> 3)] = {32'd6, 32'h3100_0100};
        while (rd64(29'(32'h31000140 >> 3)) != 64'h0000_0000_600D_F00D) @(posedge clk);
        repeat (300) @(posedge clk);
        n = 0;
        // the display word (+0x2008) across a change of the screen it follows (core 1.4.0): one count,
        // which goes on by one at every blank or field of the screen followed, bit 16 naming it
        begin
            logic [63:0] d0, d1, d2;
            for (int i = 0; i < 3; i++) begin
                hdmi_vbl = 1'b1; repeat (200) @(posedge clk); hdmi_vbl = 1'b0; repeat (2000) @(posedge clk);
            end
            d0 = rd64(29'(32'h31002008 >> 3));
            if (!d0[16]) begin $display("ERROR: display word %016x while HDMI is followed", d0); errors++; end
            vsync_analog = 1'b1;
            repeat (2) @(posedge dut.scan_taken);
            repeat (2000) @(posedge clk);
            d1 = rd64(29'(32'h31002008 >> 3));
            if (d1[16] || d1[15:0] != d0[15:0] + 16'd2) begin
                $display("ERROR: display word %016x after two fields of the scanout, from %016x", d1, d0); errors++;
            end
            vsync_analog = 1'b0;
            repeat (2000) @(posedge clk);
            hdmi_vbl = 1'b1; repeat (200) @(posedge clk); hdmi_vbl = 1'b0; repeat (2000) @(posedge clk);
            d2 = rd64(29'(32'h31002008 >> 3));
            if (!d2[16] || d2[15:0] != d1[15:0] + 16'd1) begin
                $display("ERROR: display word %016x after a blank of HDMI again, from %016x", d2, d1); errors++;
            end
        end
        fd = $fopen("expect.txt", "r");
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h", a, v); if (rc != 2) break;
            if (rd64(a) !== v) errors++;
            n++;
        end
        $fclose(fd);
        v = rd64(29'(32'h31000008 >> 3));
        $display("starts %0d, status frames %0d cycles %0d, fb %0dx%0d at %h stride %0d", starts, v[31:0], v[63:32], fb_w, fb_h, fb_base, fb_stride);
        $display("%0d framebuffer words compared, %0d differ", n, errors);
        if (!shown) begin $display("ERROR: not shown after a frame"); errors++; end
        if (errors == 0 && starts == 1 && v[31:0] == 1 && fb_base == 32'h3000_0000) $display("PASS"); else $display("FAIL");
        $finish;
    end
    initial begin #200_000_000; $display("ERROR: timeout"); $finish; end
endmodule
