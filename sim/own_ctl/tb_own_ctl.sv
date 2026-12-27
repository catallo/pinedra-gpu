// tb_own_ctl: fpga/own's word bus and both command parts (main_link.sv, ctl_system.sv,
// ctl_core.sv, conf_rom.sv) against doc/FRAMEWORK_INTERFACE.md sections 1 to 3, 7, 13.4,
// 13.5, 19.1 (command 0x41, and the measurements' W19 and W20) and 23 (the menu lines the core
// hides, the option bits it sets). The bench plays MiSTer's main program: it writes OUT and reads IN at times that have
// nothing to do with the FPGA's clock, each bit of both over a wire of its own length (0 to
// 3 ns, drawn anew now and then), and takes the answer from the very read that shows the
// acknowledge. What it expects is written from the description, not from the RTL.
//
// Run with +verilator+seed+N +verilator+rand+reset+2: registers the design does not reset
// start with anything.
`timescale 1ns/1ps
module tb_own_ctl;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    int errors = 0, checks = 0;
    task automatic chk(input logic ok, input string what);
        checks++;
        if (ok !== 1'b1) begin
            errors++;
            if (errors <= 40) $display("FAIL at %0t: %s", $time, what);
        end
    endtask

    // ---- the design ----
    logic [31:0] gp_out = 32'd0, gp_in;
    logic        stb;
    logic [15:0] word;
    logic        sel_file, sel_ctl, sel_osd_hdmi, sel_osd_analog;
    logic        ctl_stb, ctl_end;
    logic [15:0] ctl_cmd;
    logic [10:0] ctl_idx;
    logic [15:0] ans_sys, ans_core;
    logic        hold;
    logic        btn_osd = 0, btn_user = 0, sw_dio = 0;
    logic        rst_req, led_req;
    logic        hps_rst = 0;
    main_link u_link (.*);

    logic [15:0] cfg;
    logic        cfg_set;
    logic [11:0] vm_w, vm_hfp, vm_hs, vm_hbp, vm_h, vm_vfp, vm_vs, vm_vbp;
    logic        vm_rep, vm_vrr, vm_hpol, vm_vpol, vm_lowlat, vm_start, vm_done;
    logic        pll_wr;
    logic [5:0]  pll_addr;
    logic [31:0] pll_data;
    logic [7:0]  led_take, led_state;
    logic [4:0]  volume;
    logic [11:0] set_w, set_h;
    logic        free_scale;
    logic [2:0]  filter;
    logic        lfb_en, lfb_flt, lfb_busy;
    logic [5:0]  lfb_fmt;
    logic [31:0] lfb_base;
    logic [11:0] lfb_w, lfb_h, lfb_l, lfb_r, lfb_t, lfb_b;
    logic [13:0] lfb_stride;
    logic        fb_en = 1;
    logic [5:0]  fb_fmt = 6'h16;
    logic [11:0] fb_w = 12'd640, fb_h = 12'd480, ar_x = 12'd640, ar_y = 12'd480;
    logic [31:0] fb_base = 32'h3000_0000;
    logic [13:0] fb_stride = 14'd2560;
    logic        ar_px = 0;
    logic        core_vs = 0, hdmi_vs = 0;
    logic [2:0]  yc_p0;
    logic [39:0] yc_inc;
    logic [16:0] yc_bst;
    logic        yc_sub;
    logic        t_we, m_we, mk_on, mk_turn, mk_dbl;   // section 24: the filter tables, the shadow mask
    logic [8:0]  t_wa;
    logic [9:0]  t_wd;
    logic [7:0]  m_wa;
    logic [10:0] m_wd;
    logic [3:0]  mk_rows, mk_cols;
    ctl_system #(.VS_WAIT_MAX(3000)) u_sys (.ctl_word(word), .ans(ans_sys), .*);

    logic [10:0]  key;
    logic [24:0]  mouse;
    logic [15:0]  mouse_ext;
    logic [31:0]  pad;
    logic [15:0]  stick_l, stick_r;
    logic [36:0]  pad_ev;
    logic [127:0] opt;
    logic [63:0]  opt_new = 64'd0;                   // the core's request: bits 63:0 (section 23.2)
    logic         opt_set = 0;
    logic [15:0]  osd_hide = 16'd0;                  // the menu lines the core hides (23.1)
    logic [287:0] vmeas = 288'd0;
    logic         str_we = 0;                        // a program's OSD lines: a character for the string
    logic [9:0]   str_wa = 10'd0;
    logic [7:0]   str_wd = 8'd0;
    ctl_core u_core (.ctl_word(word), .ans(ans_core), .*);

    // ---- what the design did ----
    int n_stb = 0, n_ctl = 0, n_end = 0, n_cfg = 0, n_start = 0, n_done = 0;
    logic [19:0] seen [$];                           // every stb: the four selects and the word
    logic [37:0] pllq [$];
    logic [9:0]  kq [$];                             // key events, as the input bridge takes them
    logic [39:0] mq [$];                             // mouse packets
    logic [18:0] tq [$];                             // writes of the filter tables: {address, weight}
    logic [18:0] cq [$];                             // writes of the mask's cell: {entry's number, entry}
    logic        k_t = 0, m_t = 0;
    always @(posedge clk) begin
        if (!rst) begin                              // (what the registers hold before rst acts is nothing)
            if (stb) begin
                n_stb++;
                seen.push_back({sel_file, sel_ctl, sel_osd_hdmi, sel_osd_analog, word});
            end
            if (ctl_stb) n_ctl++;
            if (ctl_end) n_end++;
            if (cfg_set) n_cfg++;
            if (vm_start) n_start++;
            if (vm_done) n_done++;
            if (pll_wr) pllq.push_back({pll_addr, pll_data});
            if (t_we) tq.push_back({t_wa, t_wd});
            if (m_we) cq.push_back({m_wa, m_wd});
            if (key[10] != k_t) kq.push_back(key[9:0]);
            if (mouse[24] != m_t) mq.push_back({mouse_ext, mouse[23:0]});
        end
        k_t <= key[10];
        m_t <= mouse[24];
    end

    // ---- the wires between the HPS and the FPGA ----
    logic [31:0] hps_out = 32'd0;                    // what main wrote last
    logic [31:0] hps_in  = 32'd0;                    // what a read gives now
    real dly_o [32], dly_i [32];
    task automatic wires();
        for (int i = 0; i < 32; i++) begin
            dly_o[i] = $urandom_range(3000) / 1000.0;
            dly_i[i] = $urandom_range(3000) / 1000.0;
        end
    endtask
    for (genvar i = 0; i < 32; i++) begin : g_wire
        always @(hps_out[i]) begin
            #(dly_o[i]);
            gp_out[i] = hps_out[i];
        end
        always @(gp_in[i]) begin
            #(dly_i[i]);
            hps_in[i] = gp_in[i];
        end
    end

    // HDMI's vertical sync, on a clock of its own
    logic    vs_run = 1;
    realtime vs_rise = 0;
    always begin
        #7919.3;
        if (vs_run) begin
            hdmi_vs = 1;
            vs_rise = $realtime;
            #777.7;
            hdmi_vs = 0;
        end
    end

    // ---- MiSTer's main program ----
    int      x_words = 0, x_ctl = 0, x_end = 0;      // what it sent
    logic    open_ctl = 0;
    realtime t_ack;
    logic [15:0] pw [0:1100], aw [0:1100], a0;       // parameters, their answers, the command's answer

    task automatic pause(input int lo, input int hi);    // picoseconds
        real d;
        d = $urandom_range(hi, lo) / 1000.0;
        #(d);
    endtask

    function automatic logic [3:0] sel4(input logic [2:0] s);    // {S2, S1, S0} to file, control, the two OSDs
        return {~s[1] & s[0], ~s[1] & s[2], s[1] & ~s[0], s[1] & ~s[2]};
    endfunction

    // one word: OUT written, IN read until the acknowledge shows, the clock bit lowered, IN read
    // until it is gone
    task automatic xfer(input logic [2:0] s, input logic [15:0] w, output logic [15:0] r);
        logic [31:0] v, smp;
        int n;
        seen.delete();
        v = hps_out;
        v[20:18] = s;
        v[15:0]  = w;
        if ($urandom_range(3) == 0) begin            // data and selects first, or all in one write
            hps_out = v;
            pause(30_000, 80_000);
        end
        v[17] = 1'b1;
        hps_out = v;
        n = 0;
        do begin
            pause(15_000, 120_000);
            smp = hps_in;
            n++;
        end while (!smp[17] && n < 2_000_000);
        t_ack = $realtime;
        chk(smp[17], "acknowledge");
        r = smp[15:0];
        chk(smp[31] == 1'b0 && smp[27:18] == 10'b00_0000_0001 && smp[16] == 1'b0, "IN's fixed bits");
        if ($urandom_range(15) == 0) pause(300_000, 3_000_000);  // main is busy elsewhere
        hps_out[17] = 1'b0;
        n = 0;
        do begin
            pause(15_000, 120_000);
            smp = hps_in;
            n++;
        end while (smp[17] && n < 1000);
        chk(!smp[17], "the acknowledge falls");
        chk(seen.size() == 1 && seen[0] == {sel4(s), w},
            $sformatf("one strobe for word %04x with selects %b (%0d seen)", w, s, seen.size()));
        x_words++;
        if (sel4(s)[2]) begin
            x_ctl++;
            open_ctl = 1;
        end
    endtask

    task automatic desel();
        hps_out[20:18] = 3'b000;
        if (open_ctl) x_end++;
        open_ctl = 0;
        pause(80_000, 140_000);                      // the transaction's end has acted by then
    endtask

    // a control transaction: the command, n parameters from pw, the answers in a0 and aw
    task automatic ctl(input logic [15:0] cmd, input int n);
        if ($urandom_range(1) == 1) begin            // the select before the first word, or with it
            hps_out[20:18] = 3'b100;
            pause(30_000, 80_000);
        end
        xfer(3'b100, cmd, a0);
        for (int i = 0; i < n; i++) xfer(3'b100, pw[i], aw[i]);
        desel();
    endtask

    task automatic zeros(input int n, input string what);    // the parameters' answers are all 0
        for (int i = 0; i < n; i++) chk(aw[i] == 16'd0, $sformatf("%s: answer %0d is 0", what, i));
    endtask

    task automatic code(input logic [1:0] c, input int lo, input int hi);
        hps_out[31:30] = c;
        pause(lo, hi);
    endtask

    typedef logic [511:0] snap_t;
    function automatic snap_t sys_state();
        return 512'({cfg, vm_w, vm_hfp, vm_hs, vm_hbp, vm_h, vm_vfp, vm_vs, vm_vbp, vm_rep, vm_vrr, vm_hpol,
                     vm_vpol, vm_lowlat, led_take, led_state, volume, set_w, set_h, free_scale, filter,
                     lfb_en, lfb_flt, lfb_fmt, lfb_base, lfb_w, lfb_h, lfb_l, lfb_r, lfb_t, lfb_b,
                     lfb_stride, lfb_busy, yc_p0, yc_inc, yc_bst, yc_sub, mk_on, mk_turn, mk_dbl, mk_rows, mk_cols});
    endfunction
    function automatic snap_t core_state();
        return 512'({key, mouse[24], pad, stick_l, stick_r, pad_ev, opt});
    endfunction

    // ---- section 1 ----
    // a word main begins while the clock is not good yet is answered once it is
    task automatic t_early();
        logic [31:0] smp;
        int n;
        #1.5;
        chk(hps_in === 32'h5CA6_23A4, "the identity word before the first clock");
        hps_out = 32'h8000_0000;
        #22.2;
        seen.delete();
        hps_out[20:17] = 4'b1001;
        hps_out[15:0]  = 16'h0042;
        #150;
        chk(hps_in[17] == 1'b0 && seen.size() == 0, "nothing happens before the clock is good");
        @(negedge clk) rst = 0;
        n = 0;
        do begin
            pause(15_000, 120_000);
            smp = hps_in;
            n++;
        end while (!smp[17] && n < 1000);
        chk(smp[17] && smp[15:8] == 8'h01, "the early word is answered");
        hps_out[17] = 1'b0;
        pause(150_000, 200_000);
        chk(!hps_in[17] && seen.size() == 1, "one strobe for the early word");
        chk(rst_req, "the reset request stands from the start: a code 2 left on OUT does not count");
        x_words++; x_ctl++; open_ctl = 1;
        desel();
    endtask

    task automatic t_codes();
        code(2'd0, 90_000, 150_000);
        chk(hps_in === 32'h5CA6_23A4, "the identity word with code 0");
        chk(rst_req, "the reset request stands until main has started");
        code(2'd2, 90_000, 150_000);
        chk(!rst_req, "main's start, code 0 and then 2, releases the core");
        code(2'd0, 90_000, 150_000);
        code(2'd2, 90_000, 150_000);
        chk(!rst_req, "a later identity read (0, then 2) leaves it clear");
        code(2'd1, 90_000, 150_000);
        code(2'd3, 90_000, 150_000);
        code(2'd1, 90_000, 150_000);
        chk(rst_req, "an identity read under main's request (1, 3, 1) leaves it set");
        code(2'd0, 90_000, 150_000);
        code(2'd2, 90_000, 150_000);
        chk(!rst_req, "and released again");
        // the HPS in reset: the request stands again, whatever OUT shows, until 0 and then 2
        for (int i = 0; i < 4; i++) begin
            code(2'(i), 90_000, 150_000);
            if (i == 2) chk(!rst_req, "clear before the HPS's reset");
            @(negedge clk) hps_rst = 1;
            repeat ($urandom_range(1, 6)) @(negedge clk);
            chk(rst_req, "the HPS in reset sets the request");
            hps_rst = 0;
            pause(90_000, 150_000);
            chk(rst_req, "and it stands when that reset is over");
            code(2'd2, 90_000, 150_000);
            if (i == 0) chk(!rst_req, "OUT showed code 0 after the HPS's reset: the code 2 releases");
            else begin
                chk(rst_req, "a code 2 without a code 0 after the HPS's reset changes nothing");
                code(2'd0, 90_000, 150_000);
                chk(rst_req, "code 0 alone changes nothing");
                code(2'd2, 90_000, 150_000);
                chk(!rst_req, "0 and then 2 release it");
            end
        end
        code(2'd0, 90_000, 150_000);
        code(2'd1, 90_000, 150_000);
        chk(hps_in === 32'h5CA6_23A4, "the identity word with code 1");
        chk(rst_req, "code 1 sets the reset request");
        code(2'd0, 90_000, 150_000);
        chk(rst_req, "code 0 changes nothing");
        code(2'd2, 90_000, 150_000);
        chk(!rst_req, "code 2 after code 0 clears it");
        chk(hps_in[31] == 1'b0 && hps_in[27:16] == 12'h004, "the status with code 2");
        for (int i = 0; i < 60; i++) begin
            wires();
            code(2'd1, 90_000, 150_000);
            chk(rst_req, "code 1 sets");
            code(2'd2, 90_000, 150_000);
            chk(rst_req, "code 2 straight after code 1 changes nothing");
            code(2'd3, 90_000, 150_000);
            chk(rst_req, "code 3 changes nothing");
            code(2'd0, 90_000, 150_000);
            code(2'd3, 90_000, 150_000);
            code(2'd2, 90_000, 150_000);
            chk(rst_req, "code 2 after code 3 changes nothing");
            code(2'd0, 26_000, 40_000);              // a short one is enough
            code(2'd2, 90_000, 150_000);
            chk(!rst_req, "code 2 after a code 0 of 26 to 40 ns clears");
            code(2'd3, 90_000, 150_000);
            code(2'd2, 90_000, 150_000);
            code(2'd0, 90_000, 150_000);
            chk(!rst_req, "codes 3, 2, 0 leave it clear");
            code(2'd2, 90_000, 150_000);
        end
        for (int i = 0; i < 8; i++) begin
            {btn_user, btn_osd, sw_dio} = 3'(i);
            hps_out[29] = i[0];
            pause(60_000, 90_000);
            chk(hps_in[30:28] === 3'(i) && hps_in[31] == 1'b0, "the buttons and the switch on IN");
            chk(led_req == i[0], "main's LED request");
        end
        {btn_user, btn_osd, sw_dio} = 3'd0;
    endtask

    // ---- section 2 ----
    task automatic t_config();
        chk(volume == 5'd31 && cfg == 16'd0 && !lfb_en, "the settings before main says anything");
        n_cfg = 0;
        pw[0] = 16'h0D3A;
        ctl(16'h0001, 1);
        chk(cfg == 16'h0D3A && n_cfg == 1 && a0 == 16'd0 && aw[0] == 16'd0, "0x01: the configuration word");
        pw[0] = 16'h9C7F;
        ctl(16'h0025, 1);
        chk(led_take == 8'h9C && led_state == 8'h7F, "0x25: the LEDs");
        pw[0] = 16'hFFE9;
        ctl(16'h0026, 1);
        chk(volume == 5'h09, "0x26: the volume");
        pw[0] = 16'hF2D0;
        ctl(16'h0027, 1);
        chk(set_h == 12'h2D0, "0x27: the height");
        pw[0] = 16'h8500;
        ctl(16'h0037, 1);
        chk(set_w == 12'h500 && free_scale, "0x37: the width and free scale");
        pw[0] = 16'h0400;
        ctl(16'h0037, 1);
        chk(set_w == 12'h400 && !free_scale, "0x37 again");
        pw[0] = 16'hFFFD;
        ctl(16'h002B, 1);
        chk(filter == 3'd5 && a0 == 16'h0042, "0x2B: the filter, and the core part's answer");
    endtask

    task automatic t_mode();
        int k, extra, n;
        for (int t = 0; t < 8; t++) begin
            k = (t == 6) ? 0 : $urandom_range(9, 1);         // PLL groups (one run with the timing alone)
            extra = (t == 6) ? 0 : $urandom_range(2);        // and words of an unfinished one
            n = (t == 7) ? 1 : 8 + 3 * k + extra;            // (and one with the first word alone)
            for (int i = 0; i < n; i++) pw[i] = 16'($urandom);
            pw[0][14] = t[0];                                // main's variable refresh bit, off and on in turn
            n_start = 0;
            n_done = 0;
            pllq.delete();
            ctl(16'h0020, n);
            // section 18.1: pixel repetition (bit 0), not main's own variable refresh (bit 1),
            // whatever the mode before had in P0's bit 14
            chk(a0 == 16'd1, $sformatf("0x20: 1 to the command word (%04x)", a0));
            zeros(n, "0x20");
            chk(vm_w == pw[0][11:0] && vm_rep == pw[0][15] && vm_vrr == pw[0][14], "0x20 P0");
            if (t == 7) begin
                chk(n_start == 0 && n_done == 0 && pllq.size() == 0, "0x20 with P0 alone starts nothing");
                continue;
            end
            chk(vm_hfp == pw[1][11:0], "0x20 P1");
            chk(vm_hs == pw[2][11:0] && vm_hpol == pw[2][15], "0x20 P2");
            chk(vm_hbp == pw[3][11:0], "0x20 P3");
            chk(vm_h == pw[4][11:0], "0x20 P4");
            chk(vm_vfp == pw[5][11:0], "0x20 P5");
            chk(vm_vs == pw[6][11:0] && vm_vpol == pw[6][15], "0x20 P6");
            chk(vm_vbp == pw[7][11:0], "0x20 P7");
            chk(n_start == 1, "0x20: P1 arrived, once");
            if (t == 6) begin
                chk(n_done == 0 && pllq.size() == 0, "0x20 with the timing alone is not complete");
                continue;
            end
            chk(n_done == 1 && vm_lowlat == pw[8][15], "0x20: complete at P8, low latency");
            chk(pllq.size() == k, $sformatf("0x20: %0d PLL writes (%0d seen)", k, pllq.size()));
            for (int g = 0; g < k && g < pllq.size(); g++)
                chk(pllq[g] == {pw[8 + 3 * g][5:0], pw[10 + 3 * g], pw[9 + 3 * g]}, "0x20: a PLL write");
        end
        ctl(16'h5520, 0);
        chk(a0 == 16'd1, $sformatf("the system part takes the command's low byte (%04x)", a0));
    endtask

    task automatic t_lfb();
        logic [15:0] r;
        for (int t = 0; t < 3; t++) begin
            for (int i = 0; i < 10; i++) pw[i] = 16'($urandom);
            hps_out[20:18] = 3'b100;
            pause(30_000, 80_000);
            xfer(3'b100, 16'h002F, r);
            chk(r == 16'd1 && !lfb_busy, "0x2F: the core part's answer; not busy yet");
            for (int i = 0; i < 10; i++) begin
                xfer(3'b100, pw[i], r);
                chk(r == 16'd0 && lfb_busy, "0x2F: busy from the first parameter");
            end
            desel();
            chk(!lfb_busy, "0x2F: not busy after the transaction");
            chk(lfb_en == pw[0][15] && lfb_flt == pw[0][14] && lfb_fmt == pw[0][5:0], "0x2F P0");
            chk(lfb_base == {pw[2], pw[1]}, "0x2F: the address");
            chk(lfb_w == pw[3][11:0] && lfb_h == pw[4][11:0], "0x2F: the size");
            chk(lfb_l == pw[5][11:0] && lfb_r == pw[6][11:0] && lfb_t == pw[7][11:0]
                && lfb_b == pw[8][11:0], "0x2F: the borders");
            chk(lfb_stride == pw[9][13:0], "0x2F: bytes a row");
        end
    endtask

    function automatic logic [7:0] fbsum();          // 2.5's checksum
        logic [7:0] s;
        s = {lfb_en, fb_en, fb_fmt};
        s ^= fb_w[7:0]; s ^= 8'(fb_w[11:8]);
        s ^= fb_h[7:0]; s ^= 8'(fb_h[11:8]);
        s ^= ar_x[7:0]; s ^= 8'(ar_x[11:8]);
        s ^= ar_y[7:0]; s ^= 8'(ar_y[11:8]);
        s ^= 8'(ar_px);
        return s;
    endfunction

    task automatic t_fbinfo();
        for (int t = 0; t < 12; t++) begin
            if (t > 0) begin
                fb_en = 1'($urandom); fb_fmt = 6'($urandom);
                fb_w = 12'($urandom); fb_h = 12'($urandom);
                ar_x = 12'($urandom); ar_y = 12'($urandom); ar_px = 1'($urandom);
                fb_base = $urandom; fb_stride = 14'($urandom);
            end
            pw[0] = {15'd0, 1'($urandom)} << 15;     // main's own framebuffer on or off
            ctl(16'h002F, 1);
            for (int i = 0; i < 9; i++) pw[i] = 16'($urandom);
            ctl(16'h0040, 9);
            chk(a0 == {8'd0, fbsum()}, "0x40: the checksum");
            chk(aw[0] == {3'd0, ar_px, ar_x} && aw[1] == {3'd0, ar_px, ar_y}, "0x40: the aspect");
            chk(aw[2] == {8'd0, lfb_en, fb_en, fb_fmt}, "0x40 P2");
            chk(aw[3] == {4'd0, fb_w} && aw[4] == {4'd0, fb_h}, "0x40: the size");
            chk({aw[6], aw[5]} == fb_base && aw[7] == {2'd0, fb_stride}, "0x40: address and bytes a row");
            chk(aw[8] == 16'd0, "0x40: nothing after P7");
        end
        pw[0] = 16'd0;
        ctl(16'h002F, 1);
    endtask

    task automatic vsyncs(input int n);
        repeat (n) begin
            @(posedge clk) core_vs <= 1'b1;
            repeat (3) @(posedge clk);
            core_vs <= 1'b0;
            repeat (3) @(posedge clk);
        end
        repeat (4) @(posedge clk);
    endtask

    task automatic t_frames();
        logic [7:0] c0;
        ctl(16'h0042, 0);
        chk(a0[15:8] == 8'h01, "0x42: 0x100 +");
        c0 = a0[7:0];
        vsyncs(5);
        ctl(16'h0042, 2);
        chk(a0 == {8'h01, 8'(c0 + 8'd5)}, "0x42: five vertical syncs later");
        zeros(2, "0x42");
        vsyncs(259);
        ctl(16'h0042, 0);
        chk(a0 == {8'h01, 8'(c0 + 8'd8)}, "0x42: the counter has 8 bits");
    endtask

    task automatic t_vswait();
        realtime t0;
        for (int i = 0; i < 12; i++) begin
            pause(100_000, 9_000_000);
            t0 = $realtime;
            ctl(16'h0030, 0);
            chk(a0 == 16'd0, "0x30 answers 0");
            chk(vs_rise > t0 && vs_rise < t_ack, "0x30: the acknowledge waits for the vertical sync's rise");
            chk(t_ack - vs_rise < 400.0, "0x30: and comes soon after it");
        end
        vs_run = 0;
        #2000;
        t0 = $realtime;
        ctl(16'h0030, 0);
        chk(t_ack - t0 > 30_000.0 && t_ack - t0 < 30_500.0,
            $sformatf("0x30 without a vertical sync: let go after 3000 clocks (%0.0f ns)", t_ack - t0));
        vs_run = 1;
        ctl(16'h0042, 0);
        chk(a0[15:8] == 8'h01, "and the next word is answered at once");
    endtask

    task automatic t_ignored();
        snap_t s0, c0;
        logic [15:0] cmds [6] = '{16'h0038, 16'h0039, 16'h003A, 16'h0099, 16'h0000, 16'h00FF};
        s0 = sys_state();
        c0 = core_state();
        kq.delete();
        mq.delete();
        foreach (cmds[j]) begin
            for (int i = 0; i < 16; i++) pw[i] = 16'($urandom) & 16'h7FFF;
            ctl(cmds[j], 16);
            chk(a0 == ((cmds[j] == 16'h0039 || cmds[j] == 16'h003E) ? 16'd1 : 16'd0),
                $sformatf("command %04x: the command word's answer", cmds[j]));
            zeros(16, $sformatf("command %04x", cmds[j]));
        end
        chk(sys_state() == s0 && core_state() == c0 && kq.size() == 0 && mq.size() == 0 && tq.size() == 0 && cq.size() == 0,
            "commands without a meaning here change nothing");
    endtask

    // ---- section 24: the filter tables (0x2A) and the shadow mask (0x3E) ----
    // At power-up both tables get nearest-pixel weights, 512 writes in order before main says
    // anything; then main's pairs of address and value, each a write, an address of 512 or more
    // none, a last address without its value none.
    function automatic logic [9:0] near_w(input int a);
        return ((a % 4 == 1 && (a / 4) % 64 < 32) || (a % 4 == 2 && (a / 4) % 64 >= 32)) ? 10'd128 : 10'd0;
    endfunction
    task automatic t_tables();
        logic [18:0] want [$];
        int bad = 0;
        for (int i = 0; i < 512 && i < tq.size(); i++) if (tq[i] !== {9'(i), near_w(i)}) bad++;
        chk(tq.size() >= 512 && bad == 0, $sformatf("the tables' power-up content: %0d writes, %0d of the first 512 not nearest pixels' in order", tq.size(), bad));
        chk(tq.size() == 512, "and nothing else written by then");
        repeat (6) begin
            int n = $urandom_range(1, 300);
            tq.delete();
            want.delete();
            for (int i = 0; i < n; i++) begin
                logic [15:0] a, v;
                a = ($urandom_range(5) == 0) ? 16'($urandom_range(512, 65535)) : 16'($urandom_range(0, 511));
                v = 16'($urandom);
                pw[2 * i] = a; pw[2 * i + 1] = v;
                if (a < 16'd512) want.push_back({a[8:0], v[9:0]});
            end
            if ($urandom_range(1) == 1) begin        // a last address without its value
                pw[2 * n] = 16'($urandom_range(0, 511));
                ctl(16'h002A, 2 * n + 1);
                zeros(2 * n + 1, "0x2A");
            end else begin
                ctl(16'h002A, 2 * n);
                zeros(2 * n, "0x2A");
            end
            chk(a0 == 16'd0, "0x2A: the command word answers 0");
            chk(tq == want, $sformatf("0x2A: %0d pairs, %0d writes, %0d expected, in order", n, tq.size(), want.size()));
        end
        tq.delete();
    endtask
    // The mask: each word by bits 15:13; entries counted from 0 in each transaction, 256 at most
    task automatic t_mask();
        repeat (12) begin
            int n = 0, k = $urandom_range(1, 320);
            logic [18:0] want [$];
            logic        on = mk_on, tn = mk_turn, db = mk_dbl;
            logic [3:0]  rw = mk_rows, cl = mk_cols;
            want.delete();
            n = 0; on = mk_on; tn = mk_turn; db = mk_dbl; rw = mk_rows; cl = mk_cols;
            cq.delete();
            for (int i = 0; i < k; i++) begin
                logic [15:0] w = 16'($urandom);
                if ($urandom_range(3) != 0) w[15:13] = 3'd3;   // most of them entries
                pw[i] = w;
                case (w[15:13])
                3'd0: begin on = w[3]; tn = w[2]; db = w[1]; end
                3'd1: rw = w[3:0];
                3'd2: cl = w[3:0];
                3'd3: begin if (n < 256) want.push_back({8'(n), w[10:0]}); n++; end
                default: ;
                endcase
            end
            ctl(16'h003E, k);
            zeros(k, "0x3E");
            chk(a0 == 16'd1, "0x3E: the command word answers 1");
            chk(cq == want, $sformatf("0x3E: %0d entry words, %0d writes, %0d expected, numbered from 0", n, cq.size(), want.size()));
            chk({mk_on, mk_turn, mk_dbl, mk_rows, mk_cols} == {on, tn, db, rw, cl}, "0x3E: the last settings and sizes stand");
        end
        // as main sends it: the settings first, the entries, then the sizes; then a settings word
        // of 0 alone (it could not use the file): off
        pw[0] = 16'h000E;
        for (int i = 1; i <= 32; i++) pw[i] = {5'b01100, 11'(i * 37)};
        pw[33] = 16'h2001; pw[34] = 16'h400F;
        cq.delete();
        ctl(16'h003E, 35);
        chk(mk_on && mk_turn && mk_dbl && mk_rows == 4'd1 && mk_cols == 4'd15 && cq.size() == 32 && cq[31] == {8'd31, 11'(32 * 37)},
            "0x3E as main sends it: on, turned, doubled, 2 rows of 16, 32 entries");
        pw[0] = 16'h0000;
        ctl(16'h003E, 1);
        chk(!mk_on && !mk_turn && !mk_dbl && mk_rows == 4'd1 && mk_cols == 4'd15, "0x3E: a settings word of 0, the mask off");
        cq.delete();
    endtask

    // ---- section 19: command 0x41, colour for composite and S-Video screens ----
    // the seven words as main sends them, and what has to stand afterwards
    task automatic yc_send(input logic [15:0] p0, input logic [39:0] i, input logic [6:0] first, input logic [9:0] last,
                           input logic [15:0] p6, input string what);
        pw[0] = p0;
        pw[1] = i[15:0]; pw[2] = i[31:16]; pw[3] = {8'd0, i[39:32]};
        pw[4] = {first[5:0], last}; pw[5] = {15'd0, first[6]};
        pw[6] = p6;
        ctl(16'h0041, 7);
        chk(a0 == 16'd0, {what, ": nothing to the command word"});
        zeros(7, what);
        chk(yc_p0 == p0[2:0], $sformatf("%s: P0's three bits (%b)", what, yc_p0));
        chk(yc_inc == i, $sformatf("%s: the phase increment arrives whole (%010x)", what, yc_inc));
        chk(yc_bst == {first, last}, $sformatf("%s: the burst's place (%0d, %0d)", what, yc_bst[16:10], yc_bst[9:0]));
        chk(yc_sub == p6[0], $sformatf("%s: P6's bit 0, the carrier on a pin (%b)", what, yc_sub));
    endtask

    task automatic t_colour();
        logic [39:0] i;
        logic [16:0] b;
        snap_t s0;
        chk(yc_p0 == 3'd0, "0x41: the encoder is off before main says anything");
        chk(yc_sub == 1'b0, "0x41: no carrier on a pin before main says anything");
        // 19.2's three rows, as S-Video and as composite
        yc_send(16'h0001, 40'h24A7900000, 7'd25, 10'd87, 16'd0, "0x41, NTSC as S-Video");
        yc_send(16'h0003, 40'h24A7900000, 7'd25, 10'd87, 16'd0, "0x41, NTSC as composite");
        yc_send(16'h0005, 40'h2D66770A3D, 7'd20, 10'd70, 16'd0, "0x41, PAL as S-Video");
        yc_send(16'h0007, 40'h2D66770A3D, 7'd20, 10'd70, 16'd0, "0x41, PAL as composite");
        yc_send(16'h0005, 40'h249D400000, 7'd25, 10'd87, 16'd0, "0x41, PAL-M as S-Video");
        // section 32: vga_mode=subcarrier, the encoder off and P6 set
        yc_send(16'h0000, 40'h24A7900000, 7'd25, 10'd87, 16'd1, "0x41, the carrier alone, NTSC");
        yc_send(16'h0004, 40'h2D66770A3D, 7'd20, 10'd70, 16'd1, "0x41, the carrier alone, PAL");
        yc_send(16'h0007, 40'h249D400000, 7'd25, 10'd87, 16'd1, "0x41, PAL-M as composite, P6 set");
        // the one-word form: P0 = 0 alone switches off and keeps the rest
        pw[0] = 16'h0000;
        ctl(16'h0041, 1);
        chk(yc_p0 == 3'd0, "0x41 with P0 = 0 alone: off");
        chk(yc_inc == 40'h249D400000 && yc_bst == {7'd25, 10'd87} && yc_sub == 1'b1, "0x41 with P0 = 0 alone: the increment, the burst's place and P6's bit stay");
        // any words: only P0's three bits, P3's low byte, P5's bit 0 and P6's bit 0 count
        for (int t = 0; t < 24; t++) begin
            for (int k = 0; k < 9; k++) pw[k] = 16'($urandom);
            if (t < 4) begin pw[3][15:8] = 8'hFF; pw[5][15:1] = 15'h7FFF; pw[0][15:3] = 13'h1FFF; pw[6] = 16'hFFFF; end
            ctl(16'h0041, 7 + (t % 3));
            chk(a0 == 16'd0, "0x41: nothing to the command word");
            zeros(7 + (t % 3), "0x41");
            chk(yc_p0 == pw[0][2:0], "0x41: P0's bits 2:0, the others ignored");
            chk(yc_inc == {pw[3][7:0], pw[2], pw[1]}, "0x41: the increment from P1, P2 and P3's low byte, low word first");
            chk(yc_bst == {pw[5][0], pw[4]}, "0x41: the burst's place from P4 and P5's bit 0");
            chk(yc_sub == pw[6][0], "0x41: P6's bit 0, the others ignored");
        end
        // P0 alone again, with any bits, and the command with a high byte
        i = yc_inc; b = yc_bst;
        pw[0] = 16'hFFF8;
        ctl(16'h0041, 1);
        chk(yc_p0 == 3'd0 && yc_inc == i && yc_bst == b, "0x41 with P0 alone: bits above bit 2 are nothing, the rest stays");
        pw[0] = 16'h0006;
        ctl(16'h0041, 1);
        chk(yc_p0 == 3'd6 && yc_inc == i && yc_bst == b, "0x41 with P0 alone: the rest stays");
        yc_send(16'h0001, 40'h24A7900000, 7'd25, 10'd87, 16'd0, "0x41 again");
        s0 = sys_state();
        ctl(16'h0041, 0);
        chk(sys_state() == s0, "0x41 without a word changes nothing");
        pw[0] = 16'h0003;
        ctl(16'h7741, 1);
        chk(yc_p0 == 3'd3, "the system part takes 0x41 by the command's low byte");
        // other commands' words are not this one's
        s0 = sys_state();
        for (int k = 0; k < 8; k++) pw[k] = 16'($urandom);
        ctl(16'h0042, 8);
        ctl(16'h0040, 8);
        ctl(16'h0014, 8);
        chk(sys_state() == s0, "0x40, 0x42 and 0x14 leave the colour settings alone");
        yc_send(16'h0000, 40'h0, 7'd0, 10'd0, 16'd0, "0x41, all zero");
    endtask

    // ---- section 3 ----
    logic [7:0] str_ref [0:1023];
    initial $readmemh("cfgstr.hex", str_ref);

    task automatic t_string();
        chk(str_ref[0] == "P" && str_ref[7] == ";" && str_ref[1023] == 8'd0, "the string's file is the string");
        for (int i = 0; i < 1030; i++) pw[i] = 16'($urandom);
        ctl(16'h0014, 1030);
        chk(a0 == 16'd0, "0x14: nothing to the command word");
        for (int i = 0; i < 1024; i++)
            chk(aw[i] == {8'd0, str_ref[i]}, $sformatf("0x14: character %0d", i));
        for (int i = 1024; i < 1030; i++) chk(aw[i] == 16'd0, "0x14: 0 beyond the ROM");
        ctl(16'h0014, 9);                            // and from the start again
        for (int i = 0; i < 9; i++) chk(aw[i] == {8'd0, str_ref[i]}, "0x14 again");
        ctl(16'h0114, 3);
        zeros(3, "0x0114 is not the string's command");
        // a program's lines: characters written from 96 on are the string's, those before stay the core's
        chk(str_ref[95] == ";" && str_ref[94] == ".", "the core's part ends at character 95, its separator line filled up");
        for (int k = 0; k < 300; k++) begin
            logic [9:0] a;
            logic [7:0] d;
            a = (k < 40) ? 10'(k * 2) : (k < 60) ? 10'(76 + k - 40) : 10'(96 + $urandom_range(927));
            if (k == 60) a = 10'd96;
            if (k == 61) a = 10'd1023;
            d = 8'(32 + $urandom_range(94));
            @(posedge clk);
            str_we <= 1'b1; str_wa <= a; str_wd <= d;
            @(posedge clk);
            str_we <= 1'b0;
            if (a >= 10'd96) str_ref[a] = d;
        end
        repeat (4) @(posedge clk);
        ctl(16'h0014, 1030);
        for (int i = 0; i < 1024; i++)
            chk(aw[i] == {8'd0, str_ref[i]}, $sformatf("0x14 after a program's lines: character %0d", i));
        for (int i = 1024; i < 1030; i++) chk(aw[i] == 16'd0, "0x14: 0 beyond the string");
    endtask

    task automatic t_options();
        logic [127:0] v;
        logic [63:0]  n;
        int           k;
        chk(opt == 128'd0, "the option word is 0 before main writes it");
        for (int i = 0; i < 8; i++) pw[i] = 16'($urandom);
        for (int i = 0; i < 8; i++) v[16 * i +: 16] = pw[i];
        ctl(16'h001E, 8);
        chk(opt == v, "0x1E: the option word, low word first");
        ctl(16'h0029, 9);
        chk(a0 == 16'h00A0, "0x29: no change by the core yet");
        chk({aw[7], aw[6], aw[5], aw[4], aw[3], aw[2], aw[1], aw[0]} == v && aw[8] == 16'd0, "0x29: the word read back");
        for (int i = 0; i < 3; i++) begin
            pw[i] = 16'($urandom);
            v[16 * i +: 16] = pw[i];
        end
        ctl(16'h001E, 3);
        chk(opt == v, "0x1E with three words: the others stay");
        for (int i = 0; i < 11; i++) pw[i] = 16'($urandom);
        for (int i = 0; i < 8; i++) v[16 * i +: 16] = pw[i];
        ctl(16'h001E, 11);
        chk(opt == v, "0x1E: words after the eighth are nothing");
        // section 23.2: the core's requests. Bits 63:0 become the request's, bits 127:64 stay;
        // each request counts once in 0x29's answer (4 bits, round and round), and main reads the
        // new word back
        for (int j = 1; j <= 18; j++) begin
            n = {$urandom, $urandom};
            opt_new = n;
            core_ask();
            v[63:0] = n;
            chk(opt == v, $sformatf("request %0d: bits 63:0 the core's, bits 127:64 kept", j));
            ctl(16'h0029, 8);
            chk(a0 == {12'h00A, 4'(j)}, $sformatf("0x29: the core's changes counted, 4 bits (%04x after %0d)", a0, j));
            chk({aw[7], aw[6], aw[5], aw[4], aw[3], aw[2], aw[1], aw[0]} == v, "0x29: the word with the core's bits read back");
        end
        // main's write after a request replaces the word as before, and is no change of the core's
        for (int i = 0; i < 8; i++) pw[i] = 16'($urandom);
        for (int i = 0; i < 8; i++) v[16 * i +: 16] = pw[i];
        ctl(16'h001E, 8);
        chk(opt == v, "0x1E after the core's requests: main's word");
        ctl(16'h0029, 8);
        chk(a0 == {12'h00A, 4'(18)}, "0x29: main's write is not counted");
        chk({aw[7], aw[6], aw[5], aw[4], aw[3], aw[2], aw[1], aw[0]} == v, "0x29: main's word read back");
        // a request between main's words of one transaction: whoever writes last wins, word by word
        for (int t = 0; t < 4; t++) begin
            k = 2 * t + 1;                                // the request comes after main's word k (of 8)
            for (int i = 0; i < 8; i++) pw[i] = 16'($urandom);
            n = {$urandom, $urandom};
            opt_new = n;
            xfer(3'b100, 16'h001E, a0);
            for (int i = 0; i < 8; i++) begin
                xfer(3'b100, pw[i], aw[i]);
                if (i == k - 1) core_ask();
            end
            desel();
            v[63:0] = n;
            for (int i = k; i < 8; i++) v[16 * i +: 16] = pw[i];
            for (int i = 4; i < k; i++) v[16 * i +: 16] = pw[i];       // bits 127:64 written before it stay
            chk(opt == v, $sformatf("a request after main's word %0d of 8: %032x, not %032x", k, opt, v));
            ctl(16'h0029, 8);
            chk(a0 == {12'h00A, 4'(19 + t)}, "0x29: a request between main's words counted");
            chk({aw[7], aw[6], aw[5], aw[4], aw[3], aw[2], aw[1], aw[0]} == v, "0x29: that word read back");
        end
    endtask

    // the core's request for its option bits: opt_set one clock high, opt_new steady
    task automatic core_ask();
        @(posedge clk) opt_set <= 1'b1;
        @(posedge clk) opt_set <= 1'b0;
        @(posedge clk);
    endtask

    // section 23.1: 0x2E answers each parameter word with the core's mask as it is then
    task automatic t_hide();
        logic [15:0] h, h2;
        snap_t c0;
        int n;
        c0 = core_state();
        for (int t = 0; t < 10; t++) begin
            h = (t == 0) ? 16'h0000 : (t == 1) ? 16'h0001 : (t == 2) ? 16'hFFFF : 16'($urandom);
            osd_hide = h;
            n = 1 + t % 3;
            for (int i = 0; i < n; i++) pw[i] = 16'($urandom) & 16'h7FFF;
            ctl(16'h002E, n);
            chk(a0 == 16'd0, "0x2E: nothing to the command word");
            for (int i = 0; i < n; i++) chk(aw[i] == h, $sformatf("0x2E: W%0d answers the mask %04x (%04x)", i + 1, h, aw[i]));
        end
        // the mask changes between two words of one transaction
        for (int t = 0; t < 4; t++) begin
            h = 16'($urandom); h2 = ~h;
            osd_hide = h;
            xfer(3'b100, 16'h002E, a0);
            xfer(3'b100, 16'h0000, aw[0]);
            osd_hide = h2;
            xfer(3'b100, 16'h0000, aw[1]);
            desel();
            chk(aw[0] == h && aw[1] == h2, $sformatf("0x2E: the mask before and after it changed (%04x %04x, not %04x %04x)", aw[0], aw[1], h, h2));
        end
        osd_hide = 16'h5AA5;
        ctl(16'h012E, 2);
        zeros(2, "0x012E is not the core part's 0x2E");
        ctl(16'h002D, 2);
        zeros(2, "another command does not answer the mask");
        chk(core_state() == c0, "0x2E changes nothing");
        osd_hide = 16'd0;
        ctl(16'h002E, 1);
        chk(aw[0] == 16'd0, "0x2E: nothing hidden again");
    endtask

    task automatic t_pad();
        logic [31:0] p;
        logic [15:0] l, r;
        logic [36:0] e;
        logic [15:0] cmds [5] = '{16'h0003, 16'h0010, 16'h0011, 16'h0012, 16'h0013};
        chk(pad == 32'd0 && stick_l == 16'd0 && stick_r == 16'd0, "no buttons, sticks in the middle to begin with");
        chk(pad_ev == 37'd0, "pads 1 to 5: no event to begin with");
        pw[0] = 16'hA5C3; pw[1] = 16'h17E8;
        ctl(16'h0002, 2);
        chk(pad == 32'h17E8_A5C3, "0x02: pad 0's buttons");
        chk(pad_ev == 37'd0, "0x02: no event");
        pw[0] = 16'h0011;
        ctl(16'h0002, 1);
        chk(pad == 32'h17E8_0011, "0x02 with the low word alone");
        p = pad;
        // pads 1 to 5's buttons: an event each at the transaction's end, type 3 + 2 p, pad 0 untouched
        foreach (cmds[j]) begin
            logic [3:0] t;
            t = 4'(5 + 2 * j);
            e = pad_ev;
            pw[0] = 16'($urandom); pw[1] = 16'($urandom);
            ctl(cmds[j], 2);
            chk(pad_ev == {~e[36], t, pw[1], pw[0]} && pad == p,
                $sformatf("0x%02x: pad %0d's buttons as an event of type %0d, pad 0's untouched", cmds[j], j + 1, t));
            e = pad_ev;
            pw[0] = 16'($urandom);
            ctl(cmds[j], 1);
            chk(pad_ev == {~e[36], t, 16'd0, pw[0]}, $sformatf("0x%02x with the low word alone: the high word 0", cmds[j]));
        end
        e = pad_ev;
        pw[0] = 16'h00FF; pw[1] = 16'hFF00;
        ctl(16'h0011, 2);
        chk(pad_ev == {~e[36], 4'd9, 16'hFF00, 16'h00FF}, "a pad's word with the high byte 0xFF still makes its event");
        pw[0] = 16'h0000; pw[1] = 16'h8112;
        ctl(16'h001A, 2);
        chk(stick_l == 16'h8112 && stick_r == 16'd0, "0x1A: pad 0's left stick");
        pw[0] = 16'h0010; pw[1] = 16'h7F80;
        ctl(16'h003D, 2);
        chk(stick_r == 16'h7F80 && stick_l == 16'h8112, "0x3D: pad 0's right stick");
        l = stick_l; r = stick_r;
        // pads 1 to 5's sticks: an event each, type 4 + 2 p, {side, y, x}; y -1 (0xFF) included
        for (int n = 1; n <= 5; n++) begin
            e = pad_ev;
            pw[0] = 16'(n); pw[1] = {8'hFF, 8'($urandom)};
            ctl(16'h001A, 2);
            chk(pad_ev == {~e[36], 4'(4 + 2 * n), 15'd0, 1'b0, pw[1]},
                $sformatf("0x1A with pad %0d: its left stick as an event of type %0d", n, 4 + 2 * n));
            e = pad_ev;
            pw[1] = 16'($urandom);
            ctl(16'h003D, 2);
            chk(pad_ev == {~e[36], 4'(4 + 2 * n), 15'd0, 1'b1, pw[1]}, $sformatf("0x3D with pad %0d: its right stick", n));
        end
        chk(stick_l == l && stick_r == r, "pads 1 to 5's sticks are not pad 0's");
        e = pad_ev;
        for (int n = 6; n < 16; n++) begin           // no such pads, and 15: a paddle or spinner
            pw[0] = 16'(n); pw[1] = 16'($urandom);
            ctl(16'h001A, 2);
            pw[1] = 16'($urandom);
            ctl(16'h003D, 2);
        end
        pw[0] = 16'h1F; pw[1] = 16'($urandom);       // a paddle of player 2 (main: (num - 1) << 4 | 0xF)
        ctl(16'h001A, 2);
        chk(pad_ev == e && stick_l == l && stick_r == r, "other numbers' sticks and paddles: no event, pad 0's untouched");
        pw[0] = 16'h0000; pw[1] = 16'h0102;
        ctl(16'h001A, 2);
        chk(stick_l == 16'h0102, "0x1A again");
    endtask

    task automatic t_mouse();
        logic [7:0] b1, b2, b3;
        logic [6:0] wh;
        logic [3:0] e1, e2;
        for (int t = 0; t < 12; t++) begin
            b1 = 8'($urandom); b2 = 8'($urandom); b3 = 8'($urandom);
            wh = 7'($urandom); e1 = 4'($urandom); e2 = 4'($urandom);
            pw[0] = {1'b0, wh, b1}; pw[1] = {4'd0, e1, b2}; pw[2] = {4'd0, e2, b3}; pw[3] = 16'd0;
            mq.delete();
            case (t % 4)
            0, 1: begin
                ctl(16'h0004, 3 + (t % 4));
                chk(mq.size() == 1 && mq[0] == {e2, e1, wh[6], wh, b3, b2, b1}, "0x04: a mouse packet");
            end
            2: begin
                pw[$urandom_range(2)][15:8] = 8'hFF;
                ctl(16'h0004, 3);
                chk(mq.size() == 0, "0x04: a word says ignore: no packet");
            end
            default: begin
                ctl(16'h0004, $urandom_range(2));
                chk(mq.size() == 0, "0x04: fewer than three words: no packet");
            end
            endcase
        end
    endtask

    task automatic t_key(input int n, input logic ev, input logic [9:0] want, input string what);
        kq.delete();
        ctl(16'h0005, n);
        if (ev) chk(kq.size() == 1 && kq[0] == want, what);
        else    chk(kq.size() == 0, what);
    endtask

    task automatic t_keys();
        pw[0] = 16'h001C;
        t_key(1, 1, {1'b1, 1'b0, 8'h1C}, "0x05: a key pressed");
        pw[0] = 16'h00F0; pw[1] = 16'h001C;
        t_key(2, 1, {1'b0, 1'b0, 8'h1C}, "0x05: released");
        pw[0] = 16'h00E0; pw[1] = 16'h0075;
        t_key(2, 1, {1'b1, 1'b1, 8'h75}, "0x05: an extended key pressed");
        pw[0] = 16'h00E0; pw[1] = 16'h00F0; pw[2] = 16'h0075;
        t_key(3, 1, {1'b0, 1'b1, 8'h75}, "0x05: an extended key released");
        pw[0] = 16'h0075;
        t_key(1, 1, {1'b1, 1'b0, 8'h75}, "0x05: the transaction before does not count");
        pw[0] = 16'h00E0; pw[1] = 16'h0012; pw[2] = 16'h00E0; pw[3] = 16'h007C;
        t_key(4, 1, {1'b1, 1'b1, 8'h7C}, "0x05: Print Screen pressed");
        pw[0] = 16'h00E0; pw[1] = 16'h00F0; pw[2] = 16'h007C; pw[3] = 16'h00E0; pw[4] = 16'h00F0; pw[5] = 16'h0012;
        t_key(6, 1, {1'b0, 1'b1, 8'h7C}, "0x05: Print Screen released");
        pw[0] = 16'h00E1; pw[1] = 16'h0014; pw[2] = 16'h0077; pw[3] = 16'h00E1;
        pw[4] = 16'h00F0; pw[5] = 16'h0014; pw[6] = 16'h00F0; pw[7] = 16'h0077;
        t_key(8, 1, {1'b1, 1'b1, 8'h77}, "0x05: Pause, pressed and extended");
        // what looks like them and is not
        pw[0] = 16'h00E0; pw[1] = 16'h00F0; pw[2] = 16'h0012;
        t_key(3, 1, {1'b0, 1'b1, 8'h12}, "0x05: E0 F0 12 alone is the code 0x12");
        pw[0] = 16'h007D; pw[1] = 16'h00E0; pw[2] = 16'h00F0; pw[3] = 16'h0012;
        t_key(4, 1, {1'b0, 1'b1, 8'h12}, "0x05: 7D E0 F0 12 is the code 0x12");
        pw[0] = 16'h00F0; pw[1] = 16'h0077;
        t_key(2, 1, {1'b0, 1'b0, 8'h77}, "0x05: F0 77 alone is Num Lock released");
        pw[0] = 16'h00E0; pw[1] = 16'h0014; pw[2] = 16'h00F0; pw[3] = 16'h0077;
        t_key(4, 1, {1'b0, 1'b0, 8'h77}, "0x05: E0 14 F0 77 is Num Lock released");
        pw[0] = 16'h00F0; pw[1] = 16'h0014; pw[2] = 16'h00F0; pw[3] = 16'h0076;
        t_key(4, 1, {1'b0, 1'b0, 8'h76}, "0x05: F0 14 F0 76 is Escape released");
        pw[0] = 16'h007C; pw[1] = 16'h00E0; pw[2] = 16'h00F0; pw[3] = 16'h0012; pw[4] = 16'h001C;
        t_key(5, 1, {1'b1, 1'b0, 8'h1C}, "0x05: a key behind Print Screen's bytes is that key");
        pw[0] = 16'h00E0; pw[1] = 16'hFF75;
        t_key(2, 0, 10'd0, "0x05: a word says ignore: no event");
        pw[0] = 16'hFF1C;
        t_key(1, 0, 10'd0, "0x05: ignore, one word");
        t_key(0, 0, 10'd0, "0x05 without a byte: no event");
        pw[0] = 16'h005A;
        t_key(1, 1, {1'b1, 1'b0, 8'h5A}, "0x05: and a key again");
    endtask

    task automatic t_answers();
        for (int i = 0; i < 18; i++) vmeas[16 * i +: 16] = 16'($urandom);
        for (int i = 0; i < 21; i++) pw[i] = 16'($urandom) & 16'h7FFF;
        ctl(16'h0023, 21);
        chk(a0 == 16'd0, "0x23: nothing to the command word");
        for (int i = 0; i < 18; i++) chk(aw[i] == vmeas[16 * i +: 16], $sformatf("0x23: W%0d", i + 1));
        // section 19.2: W19 and W20 have to answer 0 (main then takes the video clock from W14
        // and W10), and so does what follows
        for (int i = 18; i < 21; i++) chk(aw[i] == 16'd0, $sformatf("0x23: W%0d answers 0", i + 1));
        ctl(16'h001F, 3);
        chk(a0 == 16'd0 && aw[0] == 16'h0040 && aw[1] == 16'h0040 && aw[2] == 16'h0040, "0x1F: the keyboard's LEDs left alone");
        ctl(16'h002E, 2);
        chk(a0 == 16'd0 && aw[0] == 16'd0 && aw[1] == 16'd0, "0x2E: no menu line hidden");
        ctl(16'h002F, 0); chk(a0 == 16'd1, "0x2F answers 1");
        ctl(16'h0032, 0); chk(a0 == 16'd0, "0x32 answers 0");
        ctl(16'h0036, 0); chk(a0 == 16'd0, "0x36 answers 0");
        ctl(16'h0039, 0); chk(a0 == 16'd1, "0x39 answers 1");
        ctl(16'h003E, 0); chk(a0 == 16'd1, "0x3E answers 1");
        ctl(16'h0043, 0); chk(a0 == 16'd0, "0x43 answers 0");
        ctl(16'h033F, 0); chk(a0 == 16'd0, "0x3F: no rumble");
        ctl(16'h0016, 1); chk(a0 == 16'd0 && aw[0] == 16'd0, "0x16 answers 0");
        ctl(16'h0129, 1); chk(a0 == 16'd0 && aw[0] == 16'd0, "0x0129 is not the core part's 0x29");
        ctl(16'h012B, 0); chk(a0 == 16'd0, "0x012B is not the core part's 0x2B");
    endtask

    // the other targets: no control word, and no answer, even with one left over
    task automatic t_targets();
        logic [15:0] r;
        logic [2:0]  sels [6] = '{3'b010, 3'b110, 3'b011, 3'b001, 3'b000, 3'b111};
        int c0, e0;
        ctl(16'h002B, 0);
        chk(a0 == 16'h0042, "0x2B answers 0x42");
        c0 = n_ctl;
        e0 = n_end;
        foreach (sels[j]) begin
            for (int i = 0; i < 4; i++) begin
                xfer(sels[j], 16'($urandom), r);
                chk(r == 16'd0, $sformatf("selects %b: no answer", sels[j]));
            end
            desel();
        end
        chk(n_ctl == c0 && n_end == e0, "no control word or transaction among them");
        ctl(16'h002B, 0);
        chk(a0 == 16'h0042, "and control works after them");
    endtask

    task automatic t_random();
        logic [15:0] r;
        logic [2:0]  s;
        logic [2:0]  sels [7] = '{3'b100, 3'b100, 3'b100, 3'b010, 3'b110, 3'b011, 3'b001};
        for (int t = 0; t < 400; t++) begin
            if (t % 50 == 0) wires();
            s = sels[$urandom_range(6)];
            repeat ($urandom_range(7, 1)) begin
                xfer(s, 16'($urandom), r);
                if (s != 3'b100) chk(r == 16'd0, "no answer to another target's word");
            end
            desel();
        end
    endtask

    task automatic t_reset();
        pw[0] = 16'h0007;
        ctl(16'h0041, 1);
        chk(yc_p0 == 3'd7, "0x41 before rst");
        @(negedge clk) rst = 1;
        repeat (5) @(negedge clk);
        rst = 0;
        pause(100_000, 150_000);
        chk(volume == 5'd31 && cfg == 16'd0 && !lfb_en && !lfb_busy && !hold && set_w == 12'd0
            && set_h == 12'd0 && led_take == 8'd0 && filter == 3'd0 && yc_p0 == 3'd0 && !mk_on, "the system part after rst");
        chk(opt == 128'd0 && pad == 32'd0 && stick_l == 16'd0 && stick_r == 16'd0, "the core part after rst");
        chk(rst_req, "the reset request stands after rst with code 2");
        ctl(16'h0042, 0);
        chk(a0[15:8] == 8'h01, "words are answered after rst");
    endtask

    initial begin
        wires();
        #1;
        hps_in = gp_in;
        t_early();
        t_codes();
        t_config();
        t_mode();
        t_lfb();
        t_fbinfo();
        t_frames();
        t_vswait();
        t_string();
        t_options();
        t_hide();
        t_pad();
        t_mouse();
        t_keys();
        t_answers();
        t_tables();
        t_mask();
        t_ignored();
        t_colour();
        t_targets();
        t_random();
        pause(200_000, 300_000);
        chk(n_stb == x_words, $sformatf("%0d words sent, %0d strobes", x_words, n_stb));
        chk(n_ctl == x_ctl, $sformatf("%0d control words sent, %0d seen", x_ctl, n_ctl));
        chk(n_end == x_end, $sformatf("%0d control transactions, %0d ends", x_end, n_end));
        t_reset();
        $display("tb_own_ctl: %0d words, %0d checks, %0d errors", x_words, checks, errors);
        if (errors != 0) $fatal(1, "FAILED");
        $display("PASS");
        $finish;
    end

    initial begin
        #400ms;
        $fatal(1, "tb_own_ctl: still running after 400 ms");
    end
endmodule
