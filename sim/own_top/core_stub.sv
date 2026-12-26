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
    // core_stub.sv - In the core's place for the framework's bench: the same ports, a
    // framebuffer of 640 x 480, the scanout's 480p timing, and nothing drawn; it waits for a frame
    // when the bench says so, and gives 240 lines at 15 kHz (a pixel every eighth clock) when
    // the bench says that; it hides menu lines and asks for option bits when told (section 23),
    // and says "Full screen" (section 26) while the bench's `fill` is 1
    assign {ddr_rd, ddr_we} = 2'b00;
    assign ddr_addr = 29'd0; assign ddr_burstcnt = 8'd1; assign ddr_din = 64'd0; assign ddr_be = 8'd0;
    assign tx_rd = 1'b0; assign tx_addr = 29'd0; assign tx_burstcnt = 8'd8;
    assign fb_base = 32'h3000_0000; assign fb_w = 12'd640; assign fb_h = 12'd480; assign fb_stride = 14'd2560;
    logic rend = 1'b0;                               // the bench sets it
    assign rendering = rend;
    logic wt = 1'b0;                                 // and this
    always_ff @(posedge clk) hdmi_wait <= wt;
    logic [15:0] refr = 16'd0;                       // the blank level's rises, as the core counts refreshes
    logic [2:0]  vbl_q;
    always_ff @(posedge clk) begin
        vbl_q <= {vbl_q[1:0], hdmi_vbl};
        if (vbl_q[1] && !vbl_q[2]) refr <= refr + 16'd1;
    end
    wire unused_waits = hdmi_waits;
    wire unused_2x = clk_2x;
    assign alive = 1'b0;
    // The menu (section 23), as the core has it: the mask of hidden lines a register, 0 after
    // reset, set to `hide` when the bench turns `hide_t` (the ARM writes it); a request for the
    // option word's bits 63:0 for one clock when the bench turns `ask_t`, with `ask`, which
    // stays on opt_new until the next
    logic [15:0] hide = 16'd0;
    logic [63:0] ask = 64'd0;
    logic        hide_t = 1'b0, ask_t = 1'b0, hide_q, ask_q;
    always_ff @(posedge clk) begin
        hide_q  <= hide_t;
        ask_q   <= ask_t;
        opt_set <= 1'b0;
        if (hide_t != hide_q) osd_hide <= hide;
        if (ask_t != ask_q) begin
            opt_set <= 1'b1;
            opt_new <= ask;
        end
        if (rst) begin osd_hide <= 16'd0; opt_set <= 1'b0; opt_new <= 64'd0; end
    end
    // "Full screen" (section 26): a register of the core's, 0 after reset, the bench's `fill`
    logic fill = 1'b0;
    always_ff @(posedge clk) pic_fill <= rst ? 1'b0 : fill;
    logic        v15 = 1'b0;                         // and this: the scanout's 240p
    logic [2:0]  sub;
    logic [9:0]  px, ln;
    wire  [9:0]  lines = v15 ? 10'd262 : 10'd525, act = v15 ? 10'd240 : 10'd480;
    wire  [9:0]  hs0 = v15 ? 10'd664 : 10'd653, hs1 = v15 ? 10'd722 : 10'd749;
    wire  [9:0]  vs0 = v15 ? 10'd243 : 10'd490, vs1 = v15 ? 10'd246 : 10'd492;
    always_ff @(posedge clk) begin
        sub <= sub + 3'd1;
        if (sub == (v15 ? 3'd7 : 3'd3)) begin
            sub <= 3'd0;
            px <= (px == 10'd793) ? 10'd0 : px + 10'd1;
            if (px == 10'd793) ln <= (ln >= lines - 10'd1) ? 10'd0 : ln + 10'd1;
            vid_de <= px < 10'd640 && ln < act;
            vid_hs <= px >= hs0 && px < hs1;
            if (px == hs0) vid_vs <= ln >= vs0 && ln < vs1;
            {vid_r, vid_g, vid_b} <= (px < 10'd640 && ln < act) ? {px[7:0], ln[7:0], 8'h55} : 24'd0;
        end
        if (rst) begin sub <= 3'd0; px <= 10'd0; ln <= 10'd0; shown <= 1'b0; end
        else shown <= 1'b1;
    end
    assign vid_f1 = 1'b0;
    assign vid_15k = v15;
    assign vid_pe = !sub[2];                         // the four clocks after a pixel's start (sub 0 to 3)
    // the video's timing changed (section 25): a clock's pulse at the end of the field's active
    // lines after the bench turns `ret_t`
    logic        ret_t = 1'b0, ret_q, ret_p;
    always_ff @(posedge clk) begin
        ret_q       <= ret_t;
        vid_retimed <= 1'b0;
        if (ret_t != ret_q) ret_p <= 1'b1;
        if (ret_p && ln == act && px == 10'd0 && sub == 3'd0) begin
            vid_retimed <= 1'b1;
            ret_p       <= 1'b0;
        end
        if (rst) begin vid_retimed <= 1'b0; ret_p <= 1'b0; end
    end
    assign str_we = 1'b0;
    assign str_wa = 10'd0;
    assign str_wd = 8'd0;
endmodule
