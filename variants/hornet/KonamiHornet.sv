// SPDX-License-Identifier: GPL-3.0-or-later
//
// Konami Hornet (Gradius IV) for MiSTer, the CG board alone: rtl/board/hornet_board.sv (SHARC,
// Voodoo, K037122, picture) on the DE10-nano. The PPC403 side runs on the ARM and reaches the board
// through DDR3: rtl/mister/arm_host.sv reads its command ring and drives the board's host port
// (docs/HOST_PORT.md).
//
// Clocks (rtl/pll): clk_sys 64 MHz (the board, the picture at clk_sys/4, SDRAM, DDR3); SDRAM_CLK
// 64 MHz at 180 degrees; clk_dsp 51.2 MHz, the SHARC's (asynchronous to clk_sys in the SDC; the
// board crosses it, hornet_cdc).
// Memory: the board's ports A, B and C on SDRAM (rtl/mister/hornet_sdram.sv), the Voodoo's six
// masters, arm_host and the picture's port S on DDR3 (rtl/mister/hornet_ddr3.sv).
//
// No .mra: the ARM copies the CG ROM to SDRAM through the ring (target 5, hornet_cgload), and builds the
// game's input bytes from the input ring and the DIP switches from the option word (0x2010).

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Default values for ports not used in this core /////////

assign ADC_BUS  = 'Z;
assign USER_OUT = '1;
assign {UART_RTS, UART_TXD, UART_DTR} = 0;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

assign AUDIO_S = 0;
assign AUDIO_L = 0;
assign AUDIO_R = 0;
assign AUDIO_MIX = 0;

assign LED_DISK = 0;
assign LED_POWER = 0;
assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

wire [1:0] ar = status[122:121];

// HDMI rotation (hornet_rotate): Auto is Off, gradius4 being horizontal; 3:4 when rotated
wire [1:0] rot_sel    = status[67:66];
`ifdef MISTER_FB
wire       rotate_en  = rot_sel[1];
`else
wire       rotate_en  = 1'b0;                  // hornet_rotate not built (MISTER_FB off)
`endif
wire       rotate_ccw = rot_sel == 2'd3;
assign VIDEO_ARX = (!ar) ? (rotate_en ? 12'd3 : 12'd4) : (ar - 1'd1);
assign VIDEO_ARY = (!ar) ? (rotate_en ? 12'd4 : 12'd3) : 12'd0;

`include "build_id.v"
localparam CONF_STR = {
	"KonamiHornet;;",
	"-;",
	"H5O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
`ifdef MISTER_FB
	"H5O[67:66],Orientation,Auto,Off,CW,CCW;",
`endif
	"-;",
	// the game's DIP switches, bit i of its byte at status[25 + i], 0 for the port's default
	// (hornet.cpp: 0x7B), so the ARM reads 0x7B ^ status[32:25]. Bit 27 is the harness, always JAMMA
	"O[25],Monitor Type,24KHz,15KHz;",
	"O[30],Screen Flip (V),Off,On;",
	"O[31],Screen Flip (H),Off,On;",
	"O[32],Skip Post,On,Off;",
	"-;",
	// Pinedra's daemon shows it (0x60, bits 0 and 1) and watches it (0x2018 bit 63)
	"h0H1R[63],Quit to Pinedra Collection;",
	"R[0],Reset and close OSD;",
	// Pinedra's bit order: joystick bits 4-11 are A, B, X, Y, L, R, Select, Start. J, not J1, which has
	// Main turn the keyboard into a joystick: the keys go to the ARM as the input ring's key events
	"J,Power Up,Shot,Missile,Pause,Test,Service,Coin,Start;",
	"jn,A,B,X,Y,L,R,Select,Start;",
	"V,v",`BUILD_DATE
};

wire forced_scandoubler;
wire direct_video;
wire   [1:0] buttons;
wire [127:0] status;
wire  [31:0] joystick_0, joystick_1;
wire  [15:0] joystick_l_analog_0, joystick_r_analog_0;
wire  [10:0] ps2_key;
wire  [24:0] ps2_mouse;
wire  [15:0] ps2_mouse_ext;
wire  [15:0] osd_hide, opt_new;
wire         opt_set;

hps_io #(.CONF_STR(CONF_STR)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(),
	.gamma_bus(),

	.forced_scandoubler(forced_scandoubler),

	.buttons(buttons),
	.status(status),
	.status_in({status[127:16], opt_new}),
	.status_set(opt_set),
	.status_menumask(osd_hide | {10'd0, direct_video, 5'd0}),
	.direct_video(direct_video),

	.joystick_0(joystick_0),
	.joystick_1(joystick_1),
	.joystick_l_analog_0(joystick_l_analog_0),
	.joystick_r_analog_0(joystick_r_analog_0),
	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),
	.ps2_mouse_ext(ps2_mouse_ext),

	.ioctl_wait(1'b0)
);

///////////////////////   CLOCKS   ///////////////////////////////

wire clk_sys, clk_dsp, pll_locked;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(SDRAM_CLK),
	.outclk_2(clk_dsp),
	.locked(pll_locked)
);

// pll_locked and RESET are asynchronous to clk_sys. As a synchronous reset, an edge can reach one
// register's data and its enable on different clocks: probe K read hornet_ddr3 waiting on a read it never
// issued, the board held in reset for good, in some placements and not others. Both come through these:
// sys_reset set while the PLL is unlocked and released on a clk_sys edge, RESET two flops in
reg [2:0] lock_q = 3'b000;
always @(posedge clk_sys or negedge pll_locked)
	if (!pll_locked) lock_q <= 3'b000;
	else lock_q <= {lock_q[1:0], 1'b1};
wire sys_reset = !lock_q[2];
reg [1:0] hps_rst_q = 2'b11;
always @(posedge clk_sys) hps_rst_q <= {hps_rst_q[0], RESET};

wire reset = hps_rst_q[1] | status[0] | buttons[1];

// the board stays in reset until the DDR3 port has finished what the board started (a transaction cut
// short there hangs the HPS port: hornet_ddr3 drain); arm_host sees to it
wire        ddr_idle, host_brd_rst;
reg         board_reset = 1'b1;
always @(posedge clk_sys) board_reset <= host_brd_rst || sys_reset;

///////////////////////   BOARD   ////////////////////////////////

wire        a_req, a_ack;
wire [18:0] a_addr;
wire [3:0]  a_be;
wire [31:0] a_wdata;
wire        b_req, b_we, b_ack;
wire [22:0] b_addr;
wire [31:0] b_wdata, b_rdata;
wire  [2:0] b_left;
wire        c_req, c_ack;
wire [18:0] c_addr;
wire [127:0] c_rdata;
wire        s_read, s_waitn, s_rvalid;
wire [25:0] s_addr;
wire [10:0] s_burst;
wire [31:0] s_rdata, s_rdata_hi;

wire        vid_ce, vid_de, vid_hb, vid_vb, vid_hs, vid_vs;
wire        vblank, dsp_exec, dsp_idle, dsp_unsup;
wire        vid_overrun, ev_swapcmd, ev_v_write, ev_v_wait;
wire [1:0]  v_displayed;
wire [25:0] v_base0, v_shown;
wire [15:0] v_dbg;
wire        v_ring_off, v_ring_bad;
`ifndef DEBUG_ISSP
assign v_ring_off = 1'b0;
`endif
wire [23:0] dsp_pc;
wire [7:0]  vid_r, vid_g, vid_b;
// hornet_ddr3's masters: the Voodoo's fbw, fbcw, fbaw, fbcr, fbar, tex and its memory FIFO's
// ring, arm_host, then port S (the last is served first)
wire [8:0]       m_read, m_write, m_waitn, m_rvalid, m_rready;
assign m_rready[2:0] = '1; assign m_rready[8:6] = '1;   // all but vraster's frame-buffer reads always take
wire [8:0][31:0] m_addr, m_wdata;
wire [8:0][10:0] m_burst;
wire [8:0][3:0]  m_be;
wire [31:0]      m_rdata;
// every master is wide (a 64-bit beat a handshake)
wire [8:0][3:0]  m_be_hi;
wire [8:0][31:0] m_wdata_hi;
assign m_be_hi[4:3] = '0; assign m_be_hi[8] = '0;
assign m_wdata_hi[4:3] = '0; assign m_wdata_hi[8] = '0;
wire [31:0]      m_rdata_hi;

wire        hw_valid, hw_ready, brd_hw_ready, hr_valid, hr_ready, hr_rvalid, cg_ready;
wire  [2:0] hw_sel;
wire [21:0] hw_addr;
wire  [3:0] hw_be;
wire [31:0] hw_wdata, hr_rdata, st_comm;
wire [13:0] hr_addr;
wire [15:0] st_dsp_wr, st_swaps;
wire        hw_cg = hw_sel == 3'd5;     // the CG ROM, to SDRAM
assign hw_ready = hw_cg ? cg_ready : brd_hw_ready;

arm_host host (
	.clk(clk_sys), .rst(sys_reset), .restart(reset), .brd_rst(host_brd_rst), .brd_idle(ddr_idle),
	.m_read(m_read[7]), .m_write(m_write[7]), .m_addr(m_addr[7]), .m_burst(m_burst[7]), .m_be(m_be[7]),
	.m_be_hi(m_be_hi[7]), .m_wdata(m_wdata[7]), .m_wdata_hi(m_wdata_hi[7]), .m_waitn(m_waitn[7]),
	.m_rvalid(m_rvalid[7]), .m_rdata, .m_rdata_hi,
	.hw_valid, .hw_ready, .hw_sel, .hw_addr, .hw_be, .hw_wdata,
	.hr_valid, .hr_ready, .hr_addr, .hr_rvalid, .hr_rdata,
	.st_comm, .st_dsp_wr, .st_swaps, .vblank,
	.fb_shown(32'h3F40_0000 + {6'h0, v_shown}),
	.ps2_key, .ps2_mouse, .ps2_mouse_ext, .joy0(joystick_0), .joy1(joystick_1),
	.joy0_l(joystick_l_analog_0), .joy0_r(joystick_r_analog_0), .status(status[63:0]),
	.osd_hide, .opt_set, .opt_new
);

wire        d_we, d_ready;
wire [25:0] d_addr;
wire [15:0] d_din;
hornet_cgload cgload (
	.clk(clk_sys), .reset(sys_reset), .valid(hw_valid && hw_cg), .ready(cg_ready), .addr(hw_addr), .data(hw_wdata),
	.d_we, .d_addr, .d_din, .d_ready
);

hornet_board board (
	.clk(clk_sys), .clk_dsp, .reset(board_reset),
	.hw_valid(hw_valid && !hw_cg), .hw_ready(brd_hw_ready), .hw_sel, .hw_addr(hw_addr[15:0]), .hw_be, .hw_wdata,
	.hr_valid, .hr_ready, .hr_addr, .hr_rvalid, .hr_rdata,
	.st_comm, .st_dsp_wr, .st_vblanks(), .st_swaps,
	.a_req, .a_addr, .a_be, .a_wdata, .a_ack,
	.b_req, .b_we, .b_addr, .b_wdata, .b_left, .b_ack, .b_rdata,
	.c_req, .c_addr, .c_ack, .c_rdata,
	.s_read, .s_addr, .s_burst, .s_waitn, .s_rvalid, .s_rdata, .s_rdata_hi,
	.vid_ce, .vid_de, .vid_x(), .vid_y(), .vid_r, .vid_g, .vid_b,
	.vid_hb, .vid_vb, .vid_hs, .vid_vs, .vid_overrun(vid_overrun),
	.v_fbw_read(m_read[0]),  .v_fbw_write(m_write[0]),  .v_fbw_waitn(m_waitn[0]),
	.v_fbcw_read(m_read[1]), .v_fbcw_write(m_write[1]), .v_fbcw_waitn(m_waitn[1]),
	.v_fbaw_read(m_read[2]), .v_fbaw_write(m_write[2]), .v_fbaw_waitn(m_waitn[2]),
	.v_fbcr_read(m_read[3]), .v_fbcr_write(m_write[3]), .v_fbcr_waitn(m_waitn[3]),
	.v_fbar_read(m_read[4]), .v_fbar_write(m_write[4]), .v_fbar_waitn(m_waitn[4]),
	.v_tex_read(m_read[5]),  .v_tex_write(m_write[5]),  .v_tex_waitn(m_waitn[5]),
	.v_fbw_addr(m_addr[0]), .v_fbcw_addr(m_addr[1]), .v_fbaw_addr(m_addr[2]),
	.v_fbcr_addr(m_addr[3]), .v_fbar_addr(m_addr[4]), .v_tex_addr(m_addr[5]),
	.v_fbw_burst(m_burst[0]), .v_fbcw_burst(m_burst[1]), .v_fbaw_burst(m_burst[2]),
	.v_fbcr_burst(m_burst[3]), .v_fbar_burst(m_burst[4]), .v_tex_burst(m_burst[5]),
	.v_fbw_be(m_be[0]), .v_fbcw_be(m_be[1]), .v_fbaw_be(m_be[2]),
	.v_fbcr_be(m_be[3]), .v_fbar_be(m_be[4]), .v_tex_be(m_be[5]),
	.v_fbw_wdata(m_wdata[0]), .v_fbcw_wdata(m_wdata[1]), .v_fbaw_wdata(m_wdata[2]),
	.v_fbw_wdata_hi(m_wdata_hi[0]), .v_fbw_be_hi(m_be_hi[0]),
	.v_fbcw_wdata_hi(m_wdata_hi[1]), .v_fbcw_be_hi(m_be_hi[1]), .v_fbaw_wdata_hi(m_wdata_hi[2]), .v_fbaw_be_hi(m_be_hi[2]),
	.v_fbcr_rdata_hi(m_rdata_hi), .v_fbar_rdata_hi(m_rdata_hi),
	.v_mf_wdata_hi(m_wdata_hi[6]), .v_mf_be_hi(m_be_hi[6]), .v_mf_rdata_hi(m_rdata_hi),
	.v_fbcr_wdata(m_wdata[3]), .v_fbar_wdata(m_wdata[4]), .v_tex_wdata(m_wdata[5]),
	.v_fbw_rvalid(m_rvalid[0]), .v_fbcw_rvalid(m_rvalid[1]), .v_fbaw_rvalid(m_rvalid[2]),
	.v_fbcr_rvalid(m_rvalid[3]), .v_fbar_rvalid(m_rvalid[4]), .v_tex_rvalid(m_rvalid[5]),
	.v_fbcr_rready(m_rready[3]), .v_fbar_rready(m_rready[4]), .v_tex_rready(m_rready[5]),
	.v_tex_rdata_hi(m_rdata_hi), .v_tex_wdata_hi(m_wdata_hi[5]), .v_tex_be_hi(m_be_hi[5]),
	.v_fbw_rdata(m_rdata), .v_fbcw_rdata(m_rdata), .v_fbaw_rdata(m_rdata),
	.v_fbcr_rdata(m_rdata), .v_fbar_rdata(m_rdata), .v_tex_rdata(m_rdata),
	.v_mf_read(m_read[6]), .v_mf_write(m_write[6]), .v_mf_waitn(m_waitn[6]), .v_mf_addr(m_addr[6]),
	.v_mf_burst(m_burst[6]), .v_mf_be(m_be[6]), .v_mf_wdata(m_wdata[6]), .v_mf_rvalid(m_rvalid[6]),
	.v_mf_rdata(m_rdata),
	.vblank(vblank), .vpos(), .v_displayed(v_displayed), .v_base0(v_base0), .v_base1(), .v_shown,
	.ev_swapcmd(ev_swapcmd), .ev_v_write(ev_v_write), .ev_v_wait(ev_v_wait), .v_dbg(v_dbg),
	.v_ring_off, .v_ring_bad,
	.run(!board_reset), .ld_we(1'b0), .ld_sel(4'd0), .ld_addr(17'h0), .ld_data(32'h0),
	.ld_v_we(1'b0), .ld_v_addr(22'h0), .ld_v_data(32'h0), .ld_v_busy(),
	.dsp_dbg_exec(dsp_exec), .dsp_dbg_pc(dsp_pc), .dsp_dbg_op(), .dsp_dbg_sel(6'd0), .dsp_dbg_val(),
	.ev_dsp_idle(dsp_idle),
	.ev_dsp_unsup(dsp_unsup),
	.dsp_dbg_pm_we(1'b0), .dsp_dbg_pm_addr(15'h0), .dsp_dbg_pm_wdata(48'h0),
	.dsp_dbg_dm_we(1'b0), .dsp_dbg_dm_addr(15'h0), .dsp_dbg_dm_wdata(32'h0),
	.dsp_dbg_we(1'b0), .dsp_dbg_wsel(8'd0), .dsp_dbg_widx(6'd0), .dsp_dbg_wdata(64'h0)
);

// port S as master 8: frame-buffer offsets onto vraster's FB_BASE
assign m_read[8]  = s_read;
assign m_write[8] = 1'b0;
assign m_addr[8]  = 32'h3F40_0000 + {6'h0, s_addr};
assign m_burst[8] = s_burst;
assign m_be[8]    = 4'hF;
assign m_wdata[8] = 32'h0;
assign s_waitn    = m_waitn[8];
assign s_rvalid   = m_rvalid[8];
assign s_rdata    = m_rdata;
assign s_rdata_hi = m_rdata_hi;

///////////////////////   MEMORY   ///////////////////////////////

hornet_sdram sdram (
	.clk(clk_sys), .clk_mem(clk_sys), .init(sys_reset), .reset(sys_reset), .flush(board_reset),
	.SDRAM_A, .SDRAM_DQ, .SDRAM_DQML, .SDRAM_DQMH, .SDRAM_BA, .SDRAM_nCS, .SDRAM_nWE,
	.SDRAM_nRAS, .SDRAM_nCAS, .SDRAM_CLK(), .SDRAM_CKE,
	.a_req(a_req && !board_reset), .a_addr, .a_be, .a_wdata, .a_ack,
	.b_req(b_req && !board_reset), .b_we, .b_addr, .b_wdata, .b_left, .b_ack, .b_rdata,
	.c_req(c_req && !board_reset), .c_addr, .c_ack, .c_rdata,
	.d_we, .d_addr, .d_din, .d_ready
);

assign DDRAM_CLK = clk_sys;
wire [23:0] ddr_dbg;
wire [77:0] ddr_cmd;
wire [42:0] ddr_ret;
wire        k_rst;                   // probe K's source bit 0: hornet_ddr3's reset
hornet_ddr3 #(.N(9), .WIDE(9'h1FF), .PRI(5)) ddr3 (     // 5: vraster's texture fills
	.clk(clk_sys), .reset(sys_reset || k_rst), .drain(board_reset), .idle(ddr_idle),
	.m_read, .m_write, .m_addr, .m_burst, .m_be, .m_wdata, .m_waitn, .m_rvalid, .m_rready, .m_rdata,
	.m_be_hi(m_be_hi), .m_wdata_hi(m_wdata_hi), .m_rdata_hi(m_rdata_hi),
	.DDRAM_BUSY, .DDRAM_BURSTCNT, .DDRAM_ADDR, .DDRAM_DOUT, .DDRAM_DOUT_READY, .DDRAM_RD,
	.DDRAM_DIN, .DDRAM_BE, .DDRAM_WE,
	.dbg(ddr_dbg), .dbg_cmd(ddr_cmd), .dbg_ret(ddr_ret)
);

///////////////////////   VIDEO   ////////////////////////////////

assign CLK_VIDEO = clk_sys;
assign CE_PIXEL  = vid_ce;
assign VGA_DE = !(vid_hb || vid_vb);
assign VGA_HS = vid_hs;
assign VGA_VS = vid_vs;
assign VGA_R  = vid_r;
assign VGA_G  = vid_g;
assign VGA_B  = vid_b;

assign LED_USER = hw_valid && hw_cg;  // the CG ROM is being copied

`ifdef DEBUG_ISSP
// probe F (scripts/read_issp.tcl's fields_F): bring-up. Counters saturate; source bit 0 clears them.
wire [7:0] issp_src;
reg  [15:0] p_frames, p_cg, p_hw, p_dsp;
reg  [7:0]  p_aack, p_back;
reg         p_vb;
wire        p_clr = issp_src[0];
always @(posedge clk_sys) begin
	p_vb <= vblank;
	if (vblank && !p_vb && p_frames != 16'hFFFF) p_frames <= p_frames + 1'd1;
	if (hw_valid && hw_cg && hw_ready && p_cg != 16'hFFFF) p_cg <= p_cg + 1'd1;
	if (hw_valid && !hw_cg && hw_ready && p_hw != 16'hFFFF) p_hw <= p_hw + 1'd1;
	if (a_ack) p_aack <= p_aack + 1'd1;
	if (b_ack) p_back <= p_back + 1'd1;
	if (p_clr) begin p_frames <= 0; p_cg <= 0; p_hw <= 0; p_aack <= 0; p_back <= 0; end
end
reg [1:0] p_clr_d;                      // into clk_dsp
always @(posedge clk_dsp) begin
	p_clr_d <= {p_clr_d[0], p_clr};
	if (dsp_exec && p_dsp != 16'hFFFF) p_dsp <= p_dsp + 1'd1;
	if (p_clr_d[1]) p_dsp <= 0;
end
`ifdef PROBE_F                          // probe F (bring-up) and K (the loader): when there is room
altsource_probe #(
	.sld_auto_instance_index("YES"), .instance_id("F"), .probe_width(143), .source_width(8),
	.source_initial_value("0"), .enable_metastability("NO"), .lpm_type("altsource_probe")
) u_issp (
	.probe({pll_locked, board_reset, d_ready, dsp_idle, a_req, b_req, s_read,
	        p_back, p_aack, dsp_pc, st_comm, p_dsp, p_hw, p_cg, p_frames}),
	.source(issp_src), .source_clk(clk_sys), .source_ena(1'b1)
);
`else
assign issp_src = 8'h0;
`endif
`ifndef PROBE_K                         // K takes H's room: with both, the stp fit needs 4211 of 4191 LABs
// probe H: one frame's traffic and timing, latched at each vblank (scripts/read_issp.tcl's
// fields_H): the K037122 line builder, ports A/B/C/S, the SHARC's Voodoo writes, DDR3 beats
reg  [7:0]  h_fr, h_swap;
reg  [11:0] r_ovr, h_ovr, r_cmax, h_cmax, r_sbur, h_sbur, r_smax, h_smax, c_run, s_run;
reg  [15:0] r_creq, h_creq, r_mf, h_mf;
reg  [19:0] r_vw, h_vw, r_ddrw, h_ddrw, r_ddrr, h_ddrr;
reg  [23:0] r_cbusy, h_cbusy, r_vwait, h_vwait, r_idle, h_idle, r_bbusy, h_bbusy, r_abusy, h_abusy;
reg         s_wait;
reg  [1:0]  idle_s;
always @(posedge clk_sys) begin
	idle_s <= {idle_s[0], dsp_idle};
	if (vblank && !p_vb) begin
		h_fr <= h_fr + 1'd1;
		h_ovr <= r_ovr; h_cmax <= r_cmax; h_sbur <= r_sbur; h_smax <= r_smax; h_creq <= r_creq;
		h_mf <= r_mf; h_vw <= r_vw; h_ddrw <= r_ddrw; h_ddrr <= r_ddrr; h_cbusy <= r_cbusy;
		h_vwait <= r_vwait; h_idle <= r_idle; h_bbusy <= r_bbusy; h_abusy <= r_abusy;
		r_ovr <= 0; r_cmax <= 0; r_sbur <= 0; r_smax <= 0; r_creq <= 0; r_mf <= 0; r_vw <= 0;
		r_ddrw <= 0; r_ddrr <= 0; r_cbusy <= 0; r_vwait <= 0; r_idle <= 0; r_bbusy <= 0; r_abusy <= 0;
	end else begin
		if (vid_overrun) r_ovr <= r_ovr + 1'd1;
		if (c_req) r_cbusy <= r_cbusy + 1'd1;
		if (c_req && c_ack) r_creq <= r_creq + 1'd1;
		if (c_req && c_run > r_cmax) r_cmax <= c_run;
		if (s_read && s_waitn) r_sbur <= r_sbur + 1'd1;
		if (s_wait && s_rvalid && s_run > r_smax) r_smax <= s_run;
		if (ev_v_write) r_vw <= r_vw + 1'd1;
		if (ev_v_wait) r_vwait <= r_vwait + 1'd1;
		r_ddrw <= r_ddrw + (m_write[0] & m_waitn[0]) + (m_write[1] & m_waitn[1]) + (m_write[2] & m_waitn[2]);
		r_ddrr <= r_ddrr + m_rvalid[3] + m_rvalid[4] + m_rvalid[5];
		if ((m_write[6] && m_waitn[6]) || m_rvalid[6]) r_mf <= r_mf + 1'd1;
		if (idle_s[1]) r_idle <= r_idle + 1'd1;
		if (b_req) r_bbusy <= r_bbusy + 1'd1;
		if (a_req) r_abusy <= r_abusy + 1'd1;
	end
	// a port C request's clocks so far; port S from the burst's acceptance to its first word
	c_run <= (c_req && !c_ack && c_run != 12'hFFF) ? c_run + 1'd1 : 12'd0;
	if (s_read && s_waitn) begin s_wait <= 1'b1; s_run <= 0; end
	else if (s_wait && s_rvalid) s_wait <= 1'b0;
	else if (s_wait && s_run != 12'hFFF) s_run <= s_run + 1'd1;
	if (ev_swapcmd) h_swap <= h_swap + 1'd1;
end
altsource_probe #(
	.sld_auto_instance_index("YES"), .instance_id("H"), .probe_width(305), .source_width(1),
	.source_initial_value("0"), .enable_metastability("NO"), .lpm_type("altsource_probe")
) u_issp_h (
	.probe({dsp_unsup, h_fr, v_base0, v_displayed, h_swap, h_abusy, h_bbusy, h_idle, h_mf, h_ddrr, h_ddrw,
	        h_vwait, h_vw, h_smax, h_sbur, h_cmax, h_cbusy, h_creq, h_ovr}),
	.source(), .source_clk(clk_sys), .source_ena(1'b1)
);
`endif
`ifdef PROBE_DV                         // probes V and D: define in the .qsf when there is room
// probe V: the Voodoo (vraster's io_dbg) a frame at a time, latched at each vblank: triangles,
// fills, clocks drawing / busy / FIFO full / ring in use, texture fills and the clocks they hold
// the pixel pipeline; the live status
wire       vd_tri = v_dbg[15], vd_fill = v_dbg[14];
wire [3:0] vd_cs = v_dbg[13:10];
reg  [15:0] r_tri, q_tri;
reg  [11:0] r_fill, q_fill;
reg  [23:0] r_tclk, q_tclk, r_bclk, q_bclk, r_fclk, q_fclk, r_rclk, q_rclk;
reg  [23:0] r_tfh, q_tfh;               // clocks a texture fill holds the pipeline
reg  [15:0] r_tfn, q_tfn;               // texture fills
reg         tf_q;
reg  [15:0] r_rbad, q_rbad;             // ring entries read back wrong
always @(posedge clk_sys) begin
	if (v_ring_bad && r_rbad != 16'hFFFF) r_rbad <= r_rbad + 1'd1;
	if (vblank && !p_vb) begin
		q_tri <= r_tri; q_fill <= r_fill; q_tclk <= r_tclk; q_bclk <= r_bclk; q_fclk <= r_fclk;
		q_rclk <= r_rclk; q_rbad <= r_rbad; q_tfh <= r_tfh; q_tfn <= r_tfn;
		r_tri <= 0; r_fill <= 0; r_tclk <= 0; r_bclk <= 0; r_fclk <= 0; r_rclk <= 0; r_rbad <= 0;
		r_tfh <= 0; r_tfn <= 0;
	end else begin
		if (vd_tri) r_tri <= r_tri + 1'd1;
		if (vd_fill) r_fill <= r_fill + 1'd1;
		if (vd_cs == 4'd8) r_tclk <= r_tclk + 1'd1;           // C_TRI
		if (vd_cs != 4'd0) r_bclk <= r_bclk + 1'd1;
		if (v_dbg[8]) r_fclk <= r_fclk + 1'd1;                // FIFO full
		if (v_dbg[7]) r_rclk <= r_rclk + 1'd1;                // ring in use
		if (v_dbg[5]) r_tfh <= r_tfh + 1'd1;                // a texture fill holds the pipeline
		if (v_dbg[5] && !tf_q) r_tfn <= r_tfn + 1'd1;
	end
	tf_q <= v_dbg[5];
end
altsource_probe #(
	.sld_auto_instance_index("YES"), .instance_id("V"), .probe_width(204), .source_width(1),
	.source_initial_value("0"), .enable_metastability("NO"), .lpm_type("altsource_probe")
) u_issp_v (
	.probe({q_rbad, h_fr, v_dbg, q_tfh, q_tfn, q_rclk, q_fclk, q_bclk, q_tclk, q_fill, q_tri}),
	// source bit 0: the Voodoo's memory FIFO without its DDR3 ring
	.source(v_ring_off), .source_clk(clk_sys), .source_ena(1'b1)
);
`endif
// probe K: the DDR3 port's command and return path, live (hornet_ddr3's dbg_cmd, dbg_ret), every term
// of board_reset; the return path's state when it first held a tag (t_on), in clocks since
// configuration; whether a command was ever taken; pll_locked's and RESET's rising edges
`ifdef PROBE_K
reg  [31:0] k_clk = 0, k_ton_clk = 0;
reg  [42:0] k_ton_ret = 0;
reg         k_ton_seen = 0, k_ton_br = 0, k_ton_rst = 0, k_take_seen = 0;
reg  [7:0]  k_lock_up = 0, k_reset_up = 0;
reg  [2:0]  k_lock_s = 0, k_reset_s = 0;
always @(posedge clk_sys) begin
	if (k_clk != 32'hFFFF_FFFF) k_clk <= k_clk + 1'd1;
	k_lock_s <= {k_lock_s[1:0], pll_locked};
	k_reset_s <= {k_reset_s[1:0], RESET};
	if (k_lock_s[1] && !k_lock_s[2] && k_lock_up != 8'hFF) k_lock_up <= k_lock_up + 1'd1;
	if (k_reset_s[1] && !k_reset_s[2] && k_reset_up != 8'hFF) k_reset_up <= k_reset_up + 1'd1;
	if (ddr_dbg[11]) k_take_seen <= 1'b1;
	if (ddr_cmd[9] && !k_ton_seen) begin
		k_ton_seen <= 1'b1; k_ton_clk <= k_clk; k_ton_ret <= ddr_ret; k_ton_br <= board_reset; k_ton_rst <= RESET;
	end
end
altsource_probe #(
	.sld_auto_instance_index("YES"), .instance_id("K"), .probe_width(238), .source_width(1),
	.source_initial_value("0"), .enable_metastability("NO"), .lpm_type("altsource_probe")
) u_issp_k (
	// rot_dropped on top: synthesis drops its constant bits from the probe's shift register, and the
	// read pads at the top, so a constant field below the top moves every field above it
	.probe({rot_dropped, k_ton_clk, k_ton_ret, k_ton_br, k_ton_rst, k_ton_seen, k_take_seen, k_lock_up, k_reset_up,
	        ddr_ret,
	        board_reset, pll_locked, buttons[1], status[0],
	        RESET, ddr_idle, ddr_cmd}), .source(k_rst), .source_clk(clk_sys), .source_ena(1'b1)
);
`else
assign k_rst = 1'b0;
`endif
`ifdef PROBE_DV
// probe D: the DDR3 port a frame at a time (hornet_ddr3's dbg), latched at each vblank: clocks
// DDRAM_BUSY, idle, waiting for return-FIFO room, waiting to issue a read, writing; read commands,
// write beats, beats in; read latency (accepted to first beat) sum and worst; commands by master
wire        dd_lv = ddr_dbg[23];
wire [11:0] dd_lat = {1'b0, ddr_dbg[22:12]};
wire        dd_go = ddr_dbg[11];
wire [3:0]  dd_m = ddr_dbg[10:7];
wire        dd_in = ddr_dbg[6], dd_wb = ddr_dbg[5], dd_ra = ddr_dbg[4], dd_room = ddr_dbg[3], dd_busy = ddr_dbg[2];
wire [1:0]  dd_as = ddr_dbg[1:0];
reg  [23:0] r_dbusy, q_dbusy, r_didle, q_didle, r_droom, q_droom, r_drdw, q_drdw, r_dwr, q_dwr;
reg  [19:0] r_drc, q_drc, r_dwb, q_dwb, r_din, q_din;
reg  [27:0] r_dlat, q_dlat;
reg  [11:0] r_dlmax, q_dlmax;
reg  [15:0] r_dc [9], q_dc [9];
always @(posedge clk_sys) begin
	if (vblank && !p_vb) begin
		q_dbusy <= r_dbusy; q_didle <= r_didle; q_droom <= r_droom; q_drdw <= r_drdw; q_dwr <= r_dwr;
		q_drc <= r_drc; q_dwb <= r_dwb; q_din <= r_din; q_dlat <= r_dlat; q_dlmax <= r_dlmax;
		r_dbusy <= 0; r_didle <= 0; r_droom <= 0; r_drdw <= 0; r_dwr <= 0;
		r_drc <= 0; r_dwb <= 0; r_din <= 0; r_dlat <= 0; r_dlmax <= 0;
		for (int i = 0; i < 9; i++) begin q_dc[i] <= r_dc[i]; r_dc[i] <= 0; end
	end else begin
		if (dd_busy) r_dbusy <= r_dbusy + 1'd1;
		if (dd_as == 2'd0 && !dd_go) r_didle <= r_didle + 1'd1;
		if (dd_room) r_droom <= r_droom + 1'd1;
		if (dd_as == 2'd2 && dd_busy) r_drdw <= r_drdw + 1'd1;
		if (dd_as == 2'd3) r_dwr <= r_dwr + 1'd1;
		if (dd_ra) r_drc <= r_drc + 1'd1;
		if (dd_wb) r_dwb <= r_dwb + 1'd1;
		if (dd_in) r_din <= r_din + 1'd1;
		if (dd_lv) begin r_dlat <= r_dlat + dd_lat; if (dd_lat > r_dlmax) r_dlmax <= dd_lat; end
		if (dd_go) r_dc[dd_m] <= r_dc[dd_m] + 1'd1;
	end
end
altsource_probe #(
	.sld_auto_instance_index("YES"), .instance_id("D"), .probe_width(364), .source_width(1),
	.source_initial_value("0"), .enable_metastability("NO"), .lpm_type("altsource_probe")
) u_issp_d (
	.probe({q_dc[8], q_dc[7], q_dc[6], q_dc[5], q_dc[4], q_dc[3], q_dc[2], q_dc[1], q_dc[0],
	        q_dlmax, q_dlat, q_din, q_dwb, q_drc, q_dwr, q_drdw, q_droom, q_didle, q_dbusy}),
	.source(), .source_clk(clk_sys), .source_ena(1'b1)
);
`endif
`endif

endmodule
