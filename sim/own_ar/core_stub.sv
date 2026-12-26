module core_top #(
    parameter logic [31:0] CTRL = 32'h3100_0000,
    parameter logic [31:0] VERSION = 32'd11,
    parameter int          CLK_MHZ = 100,                // the core's clock (pinedra_top: 125 in PND_CLK125)
    parameter int POLL = 4096,
    parameter UCODE = "setup_ucode.hex"
) (
    input  logic        clk,
    input  logic        clk_2x,              // twice clk (section 22): not used here
    input  logic        rst,
    output logic        ddr_rd,
    output logic        ddr_we,
    output logic [28:0] ddr_addr,
    output logic [7:0]  ddr_burstcnt,
    output logic [63:0] ddr_din,
    output logic [7:0]  ddr_be,
    input  logic        ddr_busy,
    input  logic [63:0] ddr_dout,
    input  logic        ddr_dout_ready,
    output logic        tx_rd,
    output logic [28:0] tx_addr,
    output logic [7:0]  tx_burstcnt,
    input  logic        tx_busy,
    input  logic [63:0] tx_dout,
    input  logic        tx_dout_ready,
    output logic [31:0] fb_base,             // the framebuffer of the last finished frame
    output logic [11:0] fb_w, fb_h,
    output logic [13:0] fb_stride,
    output logic        rendering,
    input  logic        hdmi_vbl,            // the HDMI scaler's vertical blank (FB_VBL), any clock
    output logic        hdmi_wait,           // 1: do not end the frame's front porch yet (waiting for a frame)
    input  logic        hdmi_waits,          // constant: the output stage obeys hdmi_wait
    input  logic        vid_31k, vid_50hz,   // analog video mode (scanout.sv)
    input  logic [1:0]  vid_lines,
    input  logic        vsync_analog,        // the vertical sync follows the scanout, not HDMI (OSD)
    output logic [7:0]  vid_r, vid_g, vid_b,
    output logic        vid_hs, vid_vs, vid_de, vid_f1, vid_15k,
    output logic        vid_pe,              // 15 kHz: the pixel taken at the video clock after it (section 28)
    output logic        vid_retimed,         // pulse: the video's line or field length changed (section 25)
    input  logic [10:0] ps2_key,             // hps_io's keyboard, mouse and joystick 0 (input_bridge.sv)
    input  logic [24:0] ps2_mouse,
    input  logic [15:0] ps2_mouse_ext,
    input  logic [31:0] joy,
    input  logic [15:0] joy_l, joy_r,
    input  logic [36:0] pad_ev,              // pads 1 to 5's events (core 1.6.0)
    input  logic [63:0] status,              // hps_io's: the OSD's options (input_bridge.sv)
    output logic [15:0] osd_hide,            // the menu lines hidden, for main's 0x2E (section 23.1)
    output logic        str_we,              // a program's OSD lines for the string (none here)
    output logic [9:0]  str_wa,
    output logic [7:0]  str_wd,
    output logic        opt_set,             // one clock: the option word's bits 63:0 are to be opt_new (23.2)
    output logic [63:0] opt_new,
    output logic        pic_fill,            // "Full screen": no aspect ratio reported for the picture (section 26)
    output logic        alive,               // a program is there (cmd_proc.sv): no popup
    output logic        shown                // a frame has finished since reset: black before it
);
    // core_stub.sv - In the core's place for the bench of sections 20 and 26 (tb_own_ar_top.sv):
    // the same ports, a framebuffer whose size the bench sets (`w`, `h`, rows of 4 * w bytes; the
    // core's own registers behind them), "Full screen" while the bench's `fill` is 1 (a register
    // of the core's, 0 after reset), the scanout's 480p timing, and nothing drawn
    assign {ddr_rd, ddr_we} = 2'b00;
    assign ddr_addr = 29'd0; assign ddr_burstcnt = 8'd1; assign ddr_din = 64'd0; assign ddr_be = 8'd0;
    logic [11:0] w = 12'd640, h = 12'd480;           // the bench sets them
    logic        fill = 1'b0;                        // and this
    assign tx_rd = 1'b0; assign tx_addr = 29'd0; assign tx_burstcnt = 8'd8;
    assign fb_base = 32'h3000_0000;
    always_ff @(posedge clk) begin
        fb_w      <= w;
        fb_h      <= h;
        fb_stride <= {w, 2'b00};
        pic_fill  <= rst ? 1'b0 : fill;
    end
    assign rendering = 1'b0;
    assign hdmi_wait = 1'b0;
    assign alive = 1'b0;
    assign osd_hide = 16'd0; assign opt_set = 1'b0; assign opt_new = 64'd0;   // nothing hidden, nothing asked
    logic [1:0]  sub;
    logic [9:0]  px, ln;
    always_ff @(posedge clk) begin
        sub <= sub + 2'd1;
        if (sub == 2'd3) begin
            px <= (px == 10'd793) ? 10'd0 : px + 10'd1;
            if (px == 10'd793) ln <= (ln >= 10'd524) ? 10'd0 : ln + 10'd1;
            vid_de <= px < 10'd640 && ln < 10'd480;
            vid_hs <= px >= 10'd653 && px < 10'd749;
            if (px == 10'd653) vid_vs <= ln >= 10'd490 && ln < 10'd492;
            {vid_r, vid_g, vid_b} <= (px < 10'd640 && ln < 10'd480) ? {px[7:0], ln[7:0], 8'h55} : 24'd0;
        end
        if (rst) begin sub <= 2'd0; px <= 10'd0; ln <= 10'd0; shown <= 1'b0; end
        else shown <= 1'b1;
    end
    assign vid_f1 = 1'b0;
    assign vid_15k = 1'b0;
    assign vid_pe = 1'b1;
    assign vid_retimed = 1'b0;                       // its timing never changes
    wire unused = &{1'b0, clk_2x, ddr_busy, ddr_dout, ddr_dout_ready, hdmi_vbl, hdmi_waits, vid_31k, vid_50hz, vid_lines,
                    vsync_analog, ps2_key, ps2_mouse, ps2_mouse_ext, joy, joy_l, joy_r, pad_ev, status};
    assign str_we = 1'b0;
    assign str_wa = 10'd0;
    assign str_wd = 8'd0;
endmodule
