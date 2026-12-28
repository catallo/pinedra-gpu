// probe_own.sv - Fmax probes of the framework's blocks (doc/TIMING.md section 5;
// rtl/probe/fmax/duts.txt lists them, fpga/probe/run_one.sh builds one)

// The word bus with both command parts, connected as the top level connects them
module dut_own_ctl (input logic clk, input logic [559:0] d, output logic [723:0] q);
    logic        rst;
    logic [31:0] gp_in;
    logic        stb, sel_file, sel_ctl, sel_osd_hdmi, sel_osd_analog, ctl_stb, ctl_end;
    logic [15:0] word, ctl_cmd, ans_sys, ans_core;
    logic [10:0] ctl_idx;
    logic        hold, rst_req, led_req;
    always_ff @(posedge clk) rst <= &d[559:556];
    main_link u_link (.clk, .rst, .gp_out(d[31:0]), .gp_in, .stb, .word, .sel_file, .sel_ctl,
        .sel_osd_hdmi, .sel_osd_analog, .ctl_stb, .ctl_cmd, .ctl_idx, .ctl_end, .ans_sys, .ans_core, .hold,
        .btn_osd(d[32]), .btn_user(d[33]), .sw_dio(d[34]), .hps_rst(d[555]), .rst_req, .led_req);

    logic [15:0] cfg;
    logic        cfg_set;
    logic [11:0] vm_w, vm_hfp, vm_hs, vm_hbp, vm_h, vm_vfp, vm_vs, vm_vbp;
    logic        vm_rep, vm_vrr, vm_hpol, vm_vpol, vm_lowlat, vm_start, vm_done, pll_wr;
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
    logic [2:0]  yc_p0;
    logic [39:0] yc_inc;
    logic [16:0] yc_bst;
    logic        yc_sub;
    logic        t_we, mk_on, mk_turn, mk_dbl, m_we;
    logic [8:0]  t_wa;
    logic [9:0]  t_wd;
    logic [3:0]  mk_rows, mk_cols;
    logic [7:0]  m_wa;
    logic [10:0] m_wd;
    // the framebuffer's size and the picture's ratio for main, through the top level's registers
    // (d[135:112], the ratio as an input of its own until section 20, are not used)
    logic [11:0] q_w, q_h, i_w, i_h, i_ay, c_ay;
    vid_ratio u_ratio (.w(q_w), .h(q_h), .ay(c_ay));
    always_ff @(posedge clk) begin
        q_w  <= d[53:42];
        q_h  <= d[65:54];
        i_w  <= q_w;
        i_h  <= q_h;
        i_ay <= c_ay;
    end
    ctl_system u_sys (.clk, .rst, .ctl_stb, .ctl_cmd, .ctl_idx, .ctl_word(word), .ctl_end, .ans(ans_sys), .hold,
        .cfg, .cfg_set, .vm_w, .vm_hfp, .vm_hs, .vm_hbp, .vm_h, .vm_vfp, .vm_vs, .vm_vbp, .vm_rep, .vm_vrr,
        .vm_hpol, .vm_vpol, .vm_lowlat, .vm_start, .vm_done, .pll_wr, .pll_addr, .pll_data,
        .led_take, .led_state, .volume, .set_w, .set_h, .free_scale, .filter,
        .t_we, .t_wa, .t_wd, .mk_on, .mk_turn, .mk_dbl, .mk_rows, .mk_cols, .m_we, .m_wa, .m_wd,
        .lfb_en, .lfb_flt, .lfb_fmt, .lfb_base, .lfb_w, .lfb_h, .lfb_l, .lfb_r, .lfb_t, .lfb_b, .lfb_stride,
        .lfb_busy, .yc_p0, .yc_inc, .yc_bst, .yc_sub, .fb_en(d[35]), .fb_fmt(d[41:36]), .fb_w(i_w), .fb_h(i_h), .fb_base(d[97:66]),
        .fb_stride(d[111:98]), .ar_x(i_w), .ar_y(i_ay), .ar_px(d[136]),
        .core_vs(d[137]), .hdmi_vs(d[138]));

    logic [10:0]  key;
    logic [24:0]  mouse;
    logic [15:0]  mouse_ext, stick_l, stick_r;
    logic [31:0]  pad;
    logic [36:0]  pad_ev;
    logic [127:0] opt;
    // the core's hidden lines and option requests through the top level's registers (section 23;
    // d[267:220], the rest of a 128-bit word until then, are not used)
    logic [15:0]  k_hide;
    logic         k_oset;
    logic [63:0]  k_onew;
    always_ff @(posedge clk) begin
        k_hide <= d[219:204];
        k_oset <= d[139];
        k_onew <= d[203:140];
    end
    ctl_core u_core (.clk, .rst, .ctl_stb, .ctl_cmd, .ctl_idx, .ctl_word(word), .ctl_end, .ans(ans_core),
        .key, .mouse, .mouse_ext, .pad, .stick_l, .stick_r, .pad_ev, .opt, .opt_set(k_oset),
        .opt_new(k_onew),
        .osd_hide(k_hide), .vmeas(d[555:268]), .str_we(1'b0), .str_wa(10'd0), .str_wd(8'd0));

    assign q = {gp_in, stb, word, sel_file, sel_ctl, sel_osd_hdmi, sel_osd_analog, ctl_stb, ctl_cmd, ctl_idx,
                ctl_end, rst_req, led_req,                                                        // 84
                cfg, cfg_set, vm_w, vm_hfp, vm_hs, vm_hbp, vm_h, vm_vfp, vm_vs, vm_vbp, vm_rep, vm_vrr,
                vm_hpol, vm_vpol, vm_lowlat, vm_start, vm_done, pll_wr, pll_addr, pll_data, led_take,
                led_state, volume, set_w, set_h, free_scale, filter, lfb_en, lfb_flt, lfb_fmt,
                // (main's linear framebuffer, which the top level leaves unused: the filter tables'
                // and the shadow mask's outputs folded in, section 24, and the carrier's bit, section 32)
                lfb_base ^ {yc_sub, t_we, t_wa, t_wd, mk_on, mk_turn, mk_dbl, mk_rows, mk_cols},
                lfb_w ^ {3'd0, m_wa, m_we}, lfb_h ^ {1'b0, m_wd}, lfb_l, lfb_r, lfb_t, lfb_b, lfb_stride, lfb_busy, hold,  // 336
                key, mouse, mouse_ext, pad ^ pad_ev[31:0], stick_l ^ pad_ev[15:0], stick_r ^ {11'd0, pad_ev[36:32]}, opt,    // 244 (pads 1 to 5's events folded in)
                yc_p0, yc_inc, yc_bst};                                                           // 60
endmodule

// The OSD overlay, main's side and the video's on one clock
module dut_own_osd (input logic clk, input logic [46:0] d, output logic [27:0] q);
    logic        rst, menu_open, o_hs, o_vs, o_de;
    logic [23:0] o_rgb, o_rgbx, x_rgb;
    always_ff @(posedge clk) rst <= &d[46:43];
    always_ff @(posedge clk) x_rgb <= ~d[42:19];     // (the second picture: the HDMI path's masked one)
    osd_layer u_osd (.clk, .rst, .stb(d[0]), .word(d[16:1]), .sel(d[17]), .menu_open,
        .vclk(clk), .ce(d[18]), .i_rgb(d[42:19]), .i_hs(d[43]), .i_vs(d[44]), .i_de(d[45]),
        .i_rgbx(x_rgb), .o_rgbx, .o_rgb, .o_hs, .o_vs, .o_de);
    assign q = {menu_open, o_rgb ^ o_rgbx, o_hs, o_vs, o_de};
endmodule

// The memory ports' stage, as it sits before the core's port
module dut_own_guard (input logic clk, input logic [178:0] d, output logic [177:0] q);
    logic        rst, u_rst, u_busy, u_dout_ready, p_rd, p_we;
    logic [63:0] u_dout, p_din;
    logic [28:0] p_addr;
    logic [7:0]  p_bcnt, p_be;
    always_ff @(posedge clk) rst <= &d[178:175];
    mem_guard #(.AW(29), .DW(64)) u_guard (.clk, .rst, .stop(d[0]), .u_rst,
        .u_rd(d[1]), .u_we(d[2]), .u_addr(d[31:3]), .u_bcnt(d[39:32]), .u_din(d[103:40]), .u_be(d[111:104]),
        .u_busy, .u_dout, .u_dout_ready,
        .p_rd, .p_we, .p_addr, .p_bcnt, .p_din, .p_be,
        .p_busy(d[112]), .p_dout(d[176:113]), .p_dout_ready(d[177]));
    assign q = {u_rst, u_busy, u_dout, u_dout_ready, p_rd, p_we, p_addr, p_bcnt, p_din, p_be};
endmodule

// Linux's sound: the ring's reader with the SPI on the same clock, and the outputs
module dut_own_snd (input logic clk, input logic [79:0] d, output logic [68:0] q);
    logic        rst, spi_miso, m_rd, tick, i2s_bclk, i2s_lrclk, i2s_data, spdif, dac_l, dac_r;
    logic [28:0] m_addr;
    logic [15:0] out_l, out_r;
    always_ff @(posedge clk) rst <= &d[79:76];
    snd_ring u_ring (.clk, .rst, .spi_clk(clk), .spi_ss_n(d[0]), .spi_mosi(d[1]), .spi_miso,
        .m_rd, .m_addr, .m_busy(d[2]), .m_dout(d[66:3]), .m_dout_ready(d[67]), .volume(d[72:68]),
        .tick, .out_l, .out_r);
    snd_out u_out (.clk, .rate96(d[73]), .in_l(out_l), .in_r(out_r), .tick, .i2s_bclk, .i2s_lrclk,
        .i2s_data, .spdif, .dac_l, .dac_r);
    assign q = {spi_miso, m_rd, m_addr, out_l, out_r, i2s_bclk, i2s_lrclk, i2s_data, spdif, dac_l, dac_r};
endmodule

// The HDMI picture's place and stepping
module dut_own_geom (input logic clk, input logic [137:0] d, output logic [176:0] q);
    logic        rst, ok;
    logic [31:0] f_base;
    logic [13:0] f_stride;
    logic [11:0] f_w, f_h, g_y0, g_ph;
    logic [12:0] g_x0, g_pw;
    logic [1:0]  g_hmode, g_vmode;
    logic [25:0] g_hstep, g_vstep;
    always_ff @(posedge clk) rst <= &d[137:134];
    vid_geom u_geom (.clk, .rst, .vbl(d[0]), .fb_base(d[32:1]), .fb_w(d[44:33]), .fb_h(d[56:45]),
        .fb_stride(d[70:57]), .m_w(d[82:71]), .m_h(d[94:83]), .m_rep(d[95]), .set_w(d[107:96]),
        .set_h(d[119:108]), .free_scale(d[120]), .fill(d[122]), .flt(d[121]),
        .f_base, .f_stride, .f_w, .f_h, .g_x0, .g_pw, .g_y0, .g_ph, .g_hmode, .g_vmode, .g_hstep, .g_vstep, .ok);
    assign q = {f_base, f_stride, f_w, f_h, g_x0, g_pw, g_y0, g_ph, g_hmode, g_vmode, g_hstep, g_vstep, ok};
endmodule

// The framebuffer's reader
module dut_own_fetch (input logic clk, input logic [219:0] d, output logic [170:0] q);
    logic         rst, m_rd;
    logic [27:0]  m_addr;
    logic [7:0]   m_bcnt;
    logic [4:0]   lb_we;
    logic [8:0]   lb_wa;
    logic [95:0]  lb_wd;
    logic [9:0]   lb_off;
    always_ff @(posedge clk) rst <= &d[219:216];
    vid_fetch u_fetch (.clk, .rst, .f_base(d[31:0]), .f_stride(d[45:32]), .f_w(d[57:46]), .f_h(d[69:58]),
        .fl(d[70]), .want(d[81:71]), .wt(d[82]), .m_rd, .m_addr, .m_bcnt, .m_busy(d[83]),
        .m_dout(d[211:84]), .m_dout_ready(d[212]), .lb_we, .lb_wa, .lb_wd, .lb_off);
    assign q = {m_rd, m_addr, m_bcnt, lb_we, lb_wa, lb_wd, 14'd0, lb_off};
endmodule

// The HDMI picture, the line memories written on the same clock: this one has to make the
// fastest pixel clock (148.5 MHz at 1920 x 1080, 165 MHz the transmitter's most)
module dut_own_scale (input logic clk, input logic [372:0] d, output logic [40:0] q);
    logic        rst, fl, wt, hs, vs, de, vbl, de_e, vs_e;
    logic [10:0] want;
    logic [23:0] rgb, rgb_m;
    always_ff @(posedge clk) rst <= &d[372:369];
    vid_scale u_scale (.clk, .rst, .t_hact(d[12:0]), .t_hfp(d[25:13]), .t_hs(d[38:26]), .t_hbp(d[51:39]),
        .t_vact(d[63:52]), .t_vfp(d[75:64]), .t_vs(d[87:76]), .t_vbp(d[99:88]),
        .f_w(d[111:100]), .g_x0(d[124:112]), .g_pw(d[137:125]), .g_y0(d[149:138]),
        .g_ph(d[161:150]), .g_hmode(d[163:162]), .g_vmode(d[165:164]), .g_hstep(d[191:166]),
        .g_vstep(d[217:192]), .black(d[218]), .fwait(d[219]), .fl, .want, .wt,
        .wclk(clk), .lb_we(d[224:220]), .lb_wa(d[233:225]), .lb_wd(d[329:234]), .lb_off(d[359:350]),
        .tclk(clk), .t_we(d[330]), .t_wa(d[339:331]), .t_wd(d[349:340]),
        .rgb, .rgb_m, .hs, .vs, .de, .de_e, .vs_e, .vbl);
    assign q = {fl, want, wt, rgb ^ rgb_m, hs, vs ^ vs_e, de ^ de_e, vbl};
endmodule

// The HDMI mode's change, both of its clocks as one
module dut_own_mode (input logic clk, input logic [149:0] d, output logic [155:0] q);
    logic        rst, run, t_hpol, t_vpol, t_rep, m_write, m_reset;
    logic [12:0] t_hact, t_hfp, t_hs, t_hbp;
    logic [11:0] t_vact, t_vfp, t_vs, t_vbp, m_w;
    logic [5:0]  m_addr;
    logic [31:0] m_data;
    always_ff @(posedge clk) rst <= &d[149:146];
    vid_mode u_mode (.clk, .rst, .vm_start(d[0]), .vm_done(d[1]), .cfg_set(d[2]), .pll_wr(d[3]),
        .pll_addr(d[9:4]), .pll_data(d[41:10]), .vm_w(d[53:42]), .vm_hfp(d[65:54]), .vm_hs(d[77:66]),
        .vm_hbp(d[89:78]), .vm_h(d[101:90]), .vm_vfp(d[113:102]), .vm_vs(d[125:114]), .vm_vbp(d[137:126]),
        .vm_rep(d[138]), .vm_hpol(d[139]), .vm_vpol(d[140]), .hdmi_vs(d[141]), .pll_locked(d[142]),
        .run, .t_hact, .t_hfp, .t_hs, .t_hbp, .t_vact, .t_vfp, .t_vs, .t_vbp, .t_hpol, .t_vpol, .t_rep, .m_w,
        .mclk(clk), .mrst(rst), .m_write, .m_addr, .m_data, .m_wait(d[143]), .m_reset);
    assign q = {run, t_hact, t_hfp, t_hs, t_hbp, t_vact, t_vfp, t_vs, t_vbp, t_hpol, t_vpol, t_rep, m_w,
                m_write, m_addr, m_data, m_reset};
endmodule

// The analog pins' stage: it runs on the HDMI pixel clock when the pins show that path's picture
module dut_own_ana (input logic clk, input logic [59:0] d, output logic [27:0] q);
    logic [23:0] vga_rgb;
    logic        vga_hs, vga_vs, vga_de, vga_cs;
    analog_out u_ana (.clk, .sel_h(d[0]), .a_rgb(d[24:1]), .a_hs(d[25]), .a_vs(d[26]), .a_de(d[27]),
        .h_rgb(d[51:28]), .h_hs(d[52]), .h_vs(d[53]), .h_de(d[54]),
        .csync(d[55]), .ypbpr(d[56]), .pol_h(d[57]), .pol_v(d[58]),
        .vga_rgb, .vga_hs, .vga_vs, .vga_de, .vga_cs);
    assign q = {vga_rgb, vga_hs, vga_vs, vga_de, vga_cs};
endmodule

// The measurements, direct video and the board's block (slow clocks all; here for their size)
module dut_own_misc (input logic clk, input logic [79:0] d, output logic [329:0] q);
    logic         rst;
    logic [287:0] vmeas;
    logic [23:0]  o_rgb;
    logic         o_hs, o_vs, o_de, scl_low, sda_low, btn_osd, btn_user, mcp, io_dig, sd_none, core_rst, hps_cold_n;
    always_ff @(posedge clk) rst <= &d[79:76];
    vid_meter u_meter (.clk, .rst, .hs(d[0]), .vs(d[1]), .de(d[2]), .f1(d[3]), .v15k(d[4]), .hdmi_vs(d[5]),
        .fb_w(d[17:6]), .fb_h(d[29:18]), .retimed(d[71]), .fill(d[72]), .hold(d[30]), .vmeas);
    dv_out u_dv (.clk, .ce(d[31]), .rgb(d[55:32]), .hs(d[0]), .vs(d[1]), .de(d[2]), .csync(d[56]),
        .enc(d[70]), .o_rgb, .o_hs, .o_vs, .o_de);
    board_io u_board (.clk, .key_n(d[58:57]), .sw(d[60:59]), .pin_user_n(d[61]), .pin_osd_n(d[62]),
        .pin_reset_n(d[63]), .io_en_n(d[64]), .sd_cd(d[65]), .scl_low, .sda_low, .sda_in(d[66]),
        .led_power(d[67]), .led_disk(d[68]), .led_user(d[69]),
        .btn_osd, .btn_user, .mcp, .io_dig, .sd_none, .core_rst, .hps_cold_n);
    assign q = {vmeas, o_rgb, o_hs, o_vs, o_de, scl_low, sda_low, btn_osd, btn_user, mcp, io_dig, sd_none,
                core_rst, hps_cold_n, 6'd0};
endmodule

// The colour encoder for composite and S-Video screens (the 25 MHz video clock's: here for its
// size, its DSP and memory blocks, and how far from that clock's 40 ns its steps are)
module dut_own_yc (input logic clk, input logic [86:0] d, output logic [28:0] q);
    logic [23:0] o_rgb;
    logic        o_hs, o_vs, o_de, o_enc, o_ph;
    yc_enc u_yc (.clk, .on(d[0]), .cvbs(d[1]), .pal(d[2]), .inc(d[42:3]), .burst(d[59:43]),
        .i_rgb(d[83:60]), .i_hs(d[84]), .i_vs(d[85]), .i_de(d[86]),
        .o_rgb, .o_hs, .o_vs, .o_de, .o_enc, .o_ph);
    assign q = {o_rgb, o_hs, o_vs, o_de, o_enc, o_ph};
endmodule
