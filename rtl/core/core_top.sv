// core_top.sv - The Pinedra core as the MiSTer integration sees it
// (doc/CORE.md §5, §6): command processor, vertex fetch, triangle setup,
// binning and the tile renderer, sharing the framework's DDRAM port, and the
// scanout for the analog video port (§7), and the input bridge that hands
// keyboard, mouse and joystick to the programs on the ARM (§6).
//
// The host drives the core through the control block at CTRL (cmd_proc.sv):
// a command ring (SPEC §7) for hardware-binned frames, and the bring-up
// doorbell for frames it has binned itself.
//
// Safety: every DDR address is forced into the top 512 MB of the HPS SDRAM
// (bytes 0x2000_0000 .. 0x3FFF_FFFF, the region MiSTer leaves to the FPGA),
// so no command stream or descriptor, however corrupt, can write into
// Linux's memory.

module core_top #(
    parameter logic [31:0] CTRL = 32'h3100_0000,
    parameter logic [31:0] VERSION = 32'd22,     // identity level (doc/CORE.md §6): 22 = core 1.7.0
    // the core's version (SemVer, doc/DISTRIBUTION.md "Versions"), written after reset with the
    // identity into the control block's 0x58 (level 15 on): the V line of fpga/confstr/pinedra.txt
    // says the same, which fpga/mkconfstr.py checks at every compile. A new number is a new
    // design: it is set before a seed sweep, not after
    parameter logic [15:0] VER_MAJOR = 16'd1,
    parameter logic [15:0] VER_MINOR = 16'd7,     // 1.7.0 (identity level 22): a program's own lines in the OSD (cmd_proc.sv, the
                                                  // framework's string) and the interface level's word at 0xC0; three points within
                                                  // a texture level on request (descriptor word 1 bit 27, tex_filter.sv); the 1.6.5
                                                  // work, which was never released by itself, and one W18 for both fields (vid_meter.sv)
    parameter logic [15:0] VER_PATCH = 16'd0,     // 1.6.5: the interlaced modes' field sync begins with a line sync's beginning, or half
                                                  // a line before one (scanout.sv). 1.6.4 was a test core only (equalizing pulses in the
                                                  // interlaced composite sync: no effect where it was tried, not kept). 1.6.3: the
                                                  // analog path takes the scanout's pixels where they start (vid_pe)
                                                  // falls, as MiSTer's (I/O boards' DAC: static with 1.6.1). 1.6.1: an I/O board with an expander (A/V Pro 9.2): the
                                                  // sound pins from registers in their I/O cells, the mode
                                                  // switch after two agreeing reads (fpga/own, as MiSTer's
                                                  // framework since 2026-10-16); 1.6.0: MiSTer's second pad passed on (input ring types 5
                                                  // and 6, doc/CORE.md §6); 1.5.0: the OSD's Video page
    parameter int POLL = 4096,
    // the core clock in MHz (fpga/own/pinedra_top.sv): 100, or 125 in the fast core (PND_CLK125). The scanout counts
    // CLK_MHZ / 25 clocks a 25 MHz period; 0x58 [63:48] says it to programs (0 at 100: as every core before)
    parameter int CLK_MHZ = 100,
    // the OpenGL ES 2.0 profile (doc/SPEC_ES2.md §8), with its setup_unit and tile_renderer from the file list. The
    // instance that sets it also sets VERSION, whose levels are the profile's own, and UCODE
    parameter bit ES2 = 1'b0,
    parameter bit TEXPORT = 1'b0,            // the texture cache and the record reader read through the port tx_*, not ddr_*
    parameter UCODE = "setup_ucode.hex"
) (
    input  logic        clk,
    input  logic        clk_2x,              // twice clk, from the same PLL, edge on edge (FRAMEWORK_INTERFACE.md 22);
                                             // used only when built with PND_TEX_DP (rtl/texture/tex_cache.sv)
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
    output logic        tx_rd,               // TEXPORT: reads, the data in order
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
    output logic        vid_pe,              // 15 kHz: the framework takes a pixel at the video clock after it is 1
                                             // (scanout.sv; doc/FRAMEWORK_INTERFACE.md section 4; core 1.6.3)
    output logic        vid_retimed,         // pulse: the analog video's line or field length changed (a mode, a
                                             // program's refresh, CTRL + 0x70; core 1.4.0): the framework's "new
                                             // mode" (doc/FRAMEWORK_INTERFACE.md section 25), so that HDMI follows
    input  logic [10:0] ps2_key,             // hps_io's keyboard, mouse and joystick 0 (input_bridge.sv)
    input  logic [24:0] ps2_mouse,
    input  logic [15:0] ps2_mouse_ext,
    input  logic [31:0] joy,
    input  logic [15:0] joy_l, joy_r,
    input  logic [36:0] pad_ev,                  // MiSTer's pads 1 to 5 (identity level 20, core 1.6.0): the
                                                 // framework's events (input_bridge.sv)
    input  logic [63:0] status,              // hps_io's: the OSD's options (input_bridge.sv)
    // The OSD's lines hidden and options held by the ARM (identity level 16, core 1.2.0; CTRL +
    // 0x60 and 0x68, cmd_proc.sv; doc/FRAMEWORK_INTERFACE.md section 23): osd_hide is the mask
    // main asks for (0x2E). While an option bit the ARM holds differs from its value, the core
    // asks for its option word to be taken: opt_set high for one clock with opt_new, the option
    // word's bits 63:0 as they are with the held bits set (main then reads the word back, 0x29)
    output logic [15:0] osd_hide,
    output logic        opt_set,
    output logic [63:0] opt_new,
    // a program's own OSD lines (identity level 22), a character a clock for the framework's string (cmd_proc.sv,
    // CTRL + 0x3000 and 0x60 [23:16])
    output logic        str_we,
    output logic [9:0]  str_wa,
    output logic [7:0]  str_wd,
    // "Full screen" (option bit 7, the OSD's Video page; core 1.5.0): the framework reports no aspect
    // ratio for the picture while it is 1, so MiSTer's scaler fills the HDMI mode with it
    // (doc/FRAMEWORK_INTERFACE.md section 26); the analog scanout does not change
    output logic        pic_fill,
    output logic        alive,               // a program is there (cmd_proc.sv): no popup
    output logic        shown                // a frame has finished since reset: black before it
);
    localparam int COMPS = ES2 ? 32 : 0;     // components of varyings in a vertex and a record at most
    localparam int FW = ES2 ? 6 : 1;         // bits for a vertex format: their number, or the GL core's two formats
    localparam int N = 8;                    // 0 renderer, 1 command processor, 2 vertex fetch, 3 binner, 4 texture cache,
                                             // 5 scanout and input bridge, 6 tile write-out, 7 record reader
    logic [N-1:0] m_rd, m_we, m_busy, m_rdy;
    logic [28:0]  m_addr [N];
    logic [7:0]   m_bcnt [N], m_be [N];
    logic [63:0]  m_din [N];
    logic [28:0]  a_addr;

    // The read data leaves the f2sdram interface at one place on the die and fans out to readers
    // all over it: one register stage at the port (dq_data), then one copy per reader with its
    // ready, which the fitter places next to the reader (dont_merge: synthesis would fold
    // identical registers back into one). The renderer, which covers much of the die, takes
    // three: records and state snapshots (its record reader's), sequencer, tile load. The readers see a DDR two clocks
    // slower, nothing else changes.
    logic [63:0] dq_data;
    logic        dq_ready;
    logic [N-1:0] a_rdy;
    always_ff @(posedge clk) begin
        dq_data  <= ddr_dout;
        dq_ready <= ddr_dout_ready && !rst;
    end
    (* dont_merge *) logic [63:0] dq_ren, dq_rsq, dq_rld, dq_cp, dq_vtx, dq_tex, dq_scan;
    logic        tm_rd, tm_busy, tm_rdy, tx_v, rf_rd, rf_busy, rf_rdy;
    logic [28:0] rf_addr;
    logic [7:0]  rf_bcnt;
    logic [1:0]  x_busy, x_rdy;
    logic [28:0] tm_addr;
    logic [7:0]  tm_bcnt;
    logic [63:0] tx_q;
    always_ff @(posedge clk) begin
        dq_ren <= TEXPORT ? tx_q : dq_data; dq_rsq <= dq_data; dq_rld <= dq_data;
        dq_cp <= dq_data; dq_vtx <= dq_data; dq_scan <= dq_data;
        m_rdy <= a_rdy;
        if (rst) m_rdy <= '0;
        // the texture cache's: a register at its port, one at the cache
        tx_q <= tx_dout; tx_v <= tx_dout_ready && !rst;
        dq_tex <= TEXPORT ? tx_q : dq_data;
        tm_rdy <= !rst && (TEXPORT ? x_rdy[0] : a_rdy[4]);
        rf_rdy <= !rst && (TEXPORT ? x_rdy[1] : a_rdy[7]);
    end
    // Port tx_*: a frame's records and snapshots are written through ddr_* before its descriptor, which the renderer
    // reads back through ddr_* before the record reader starts; the textures it drew before, likewise.
    generate if (TEXPORT) begin : g_tx
        logic [28:0] xa [2], xo;
        logic [7:0]  xn [2], xe [2];
        logic [63:0] xd [2];
        assign xa[0] = tm_addr; assign xa[1] = rf_addr; assign xn[0] = tm_bcnt; assign xn[1] = rf_bcnt;
        assign xe[0] = '0; assign xe[1] = '0; assign xd[0] = '0; assign xd[1] = '0;
        /* verilator lint_off PINCONNECTEMPTY */
        ddr_arb #(.N(2)) u_xarb (.clk, .rst, .m_rd({rf_rd, tm_rd}), .m_we(2'b00), .m_addr(xa), .m_bcnt(xn), .m_din(xd), .m_be(xe),
            .m_busy(x_busy), .m_dout_ready(x_rdy), .ddr_rd(tx_rd), .ddr_we(), .ddr_addr(xo), .ddr_burstcnt(tx_burstcnt), .ddr_din(),
            .ddr_be(), .ddr_busy(tx_busy), .ddr_dout_ready(tx_v));
        /* verilator lint_on PINCONNECTEMPTY */
        assign tx_addr = {3'b001, xo[25:0]};
    end else begin : g_tx
        assign tx_rd = 1'b0; assign tx_addr = '0; assign tx_burstcnt = '0; assign x_busy = '0; assign x_rdy = '0;
    end endgenerate
    assign m_rd[4] = !TEXPORT && tm_rd; assign m_addr[4] = tm_addr; assign m_bcnt[4] = tm_bcnt;
    assign m_rd[7] = !TEXPORT && rf_rd; assign m_addr[7] = rf_addr; assign m_bcnt[7] = rf_bcnt;
    assign tm_busy = TEXPORT ? x_busy[0] : m_busy[4];
    assign rf_busy = TEXPORT ? x_busy[1] : m_busy[7];

    ddr_arb #(.N(N)) u_arb (.clk, .rst, .m_rd, .m_we, .m_addr, .m_bcnt, .m_din, .m_be, .m_busy,
        .m_dout_ready(a_rdy), .ddr_rd, .ddr_we, .ddr_addr(a_addr), .ddr_burstcnt, .ddr_din, .ddr_be,
        .ddr_busy, .ddr_dout_ready(dq_ready));
    assign ddr_addr = {3'b001, a_addr[25:0]};          // bytes 0x2000_0000 .. 0x3FFF_FFFF only

    // ---- tile renderer ----
    logic        r_start, r_busy, r_done, r_bad, r_offscreen;
    logic        v_we, v_start, v_done;      // ES2: a VERTS packet, cmd_proc's to the renderer
    logic [2:0]  v_i;
    logic [31:0] v_w;
    logic [23:0] v_w0;
    logic [15:0] v_vsize;
    logic [31:0] r_desc;
    logic [31:0] r_fb_base;
    logic [11:0] r_fb_w, r_fb_h;
    logic [13:0] r_fb_stride;
    logic [31:0] st_tiles, st_recs, st_pix, st_cyc;
    tile_renderer u_render (
        .clk, .clk_2x, .rst, .start(r_start), .desc_addr(r_desc), .busy(r_busy), .done(r_done),
        .ddr_rd(m_rd[0]), .ddr_we(m_we[0]), .ddr_addr(m_addr[0]), .ddr_burstcnt(m_bcnt[0]), .ddr_din(m_din[0]),
        .ddr_be(m_be[0]), .ddr_busy(m_busy[0]), .ddr_dout(dq_ren), .sq_dout(dq_rsq),
        .ld_dout(dq_rld), .ddr_dout_ready(m_rdy[0]),
        .tm_rd, .tm_addr, .tm_bcnt, .tm_busy, .tm_dout(dq_tex), .tm_dout_ready(tm_rdy),
        .rf_rd, .rf_addr, .rf_bcnt, .rf_busy, .rf_dout_ready(rf_rdy),
        .wo_we(m_we[6]), .wo_addr(m_addr[6]), .wo_bcnt(m_bcnt[6]), .wo_din(m_din[6]), .wo_be(m_be[6]), .wo_busy(m_busy[6]),
        .out_fb_base(r_fb_base), .out_fb_w(r_fb_w), .out_fb_h(r_fb_h), .out_fb_stride(r_fb_stride),
        .out_offscreen(r_offscreen), .bad_desc(r_bad),
        .v_we, .v_i, .v_w, .v_start, .v_w0, .v_vsize, .v_done,
        .stat_tiles(st_tiles), .stat_records(st_recs), .stat_pixels(st_pix), .stat_cycles(st_cyc)
        );

    assign m_we[4] = 1'b0; assign m_din[4] = 64'd0; assign m_be[4] = 8'd0;
    assign m_rd[6] = 1'b0;
    assign m_we[7] = 1'b0; assign m_din[7] = 64'd0; assign m_be[7] = 8'd0;

    // HDMI (the scaler's FB_*) and the scanout show a frame once it is finished (doc/CORE.md §5).
    // The scaler takes FB_BASE in its vertical blank, so a finished frame's base waits while the
    // blank lasts: the scaler never samples a base that is changing, and hdmi_base is the one it
    // took. The scanout's (scan_base) it takes at the end of a field. A frame the renderer starts
    // must not draw into a framebuffer either output still shows, or will take in the coming blank
    // (fb_base): cmd_proc waits while fb_hold, unless every frame draws into the one framebuffer
    // shown. Blanks that stop for 84 ms (the scaler frozen, no HDMI) end the waiting for HDMI.
    // Every HDMI blank, or every field of the scanout when the OSD says so or HDMI has none,
    // hands the input bridge a count of refreshes (CTRL + 0x2008, the driver's vertical sync).
    // HDMI's blanks go on with the TV off, so only the OSD can pick the analog one. One count for
    // whichever screen is followed (core 1.4.0): until then each screen had its own, and when the
    // OSD's "VSync follows" changed, the word jumped to the other's, which the driver took for the
    // core loaded again and ended the program.
    // In order (in_order, CTRL + 0x30 [32], with the driver's vertical sync): a frame finished
    // before that screen has taken the one before waits for it (fb_seen), so every frame is shown;
    // one finished while another waits takes its place.
    // Waiting for a frame (variable refresh; CTRL + 0x50, cmd_proc.sv): where the output stage can
    // lengthen a frame's front porch line by line (our own framework, doc/FRAMEWORK_INTERFACE.md
    // section 17: it takes fb_base when the porch ends and raises its blank level then), hdmi_wait
    // holds the porch until a frame has been published since the last take (fresh) or wait_max
    // clocks have passed since it (the last frame is shown again). So a frame is on the screen as
    // soon as it is finished, and no sooner than the mode's own frame after the one before. Not
    // while the vertical sync follows the scanout, HDMI has no blanks, or nothing has been shown.
    logic [23:0] wait_max, take_age;
    logic        fresh;
    logic [2:0]  vbl_q;
    logic [22:0] vbl_age;
    logic        hdmi_live;
    logic [31:0] hdmi_base, scan_base, frame_fb;
    logic        d_pend, fb_hold;
    logic [31:0] d_base;
    logic [11:0] d_w, d_h;
    logic [13:0] d_stride;
    wire  [31:0] fb_next = d_pend ? d_base : fb_base;
    logic [15:0] disp_refr;                  // the followed screen's blanks or fields counted
    logic        scan_taken, disp_new, v_analog;
    logic        in_order, fb_seen;
    logic [4:0]  analog_h, analog_v;          // the analog picture's position (cmd_proc.sv, CTRL + 0x48)
    logic        analog_set;                  // CTRL + 0x48 has its tag: its position and mix, not the OSD's
    logic [4:0]  pos_h, pos_v;                // the position the scanout takes: 0x48's or the option word's
    logic [1:0]  pos_mix;
    logic [15:0] hold_v, hold_m;              // the option bits the ARM holds (cmd_proc.sv, CTRL + 0x68)
    logic [11:0] opt_gap;                     // after a request: this many clocks before the next
    logic [1:0]  analog_mix;                  // the interlaced modes' lines mixed (CTRL + 0x48 [17:16])
    logic [79:0] scan_cfg;                    // the refresh a program asks for (CTRL + 0x70, 0x78; scanout.sv)
    // the screen the vertical sync follows takes fb_base (as disp_new below)
    wire         seen = (vbl_q[1] && !vbl_q[2] && !v_analog) || (scan_taken && (v_analog || !hdmi_live));
    logic [50:0] disp_word;                  // {the base that screen takes, waiting on, the output waits, screen, count}
    wire  [1:0]  disp_wait = {wait_max != 24'd0, hdmi_waits};
    always_ff @(posedge clk) begin
        vbl_q <= {vbl_q[1:0], hdmi_vbl};
        v_analog <= vsync_analog;
        disp_new <= 1'b0;
        if (vbl_q[1] && !vbl_q[2]) begin
            vbl_age <= 23'd0; hdmi_live <= 1'b1; hdmi_base <= fb_base;
        end else if (vbl_age != '1)
            vbl_age <= vbl_age + 23'd1;
        else
            hdmi_live <= 1'b0;
        // the scanout's field where both come in one clock (as before: its word was written last)
        if ((vbl_q[1] && !vbl_q[2] && !v_analog) || (scan_taken && (v_analog || !hdmi_live))) begin
            disp_refr <= disp_refr + 16'd1;
            disp_new <= 1'b1;
            disp_word <= {fb_base, disp_wait, !(scan_taken && (v_analog || !hdmi_live)), disp_refr + 16'd1};
        end
        if (seen) fb_seen <= 1'b1;
        // an off-screen frame (a render target, or a frame that goes on: FRAME_END A bit 1) is not
        // shown: the screens keep the framebuffer they have
        if (r_done && !r_bad && !r_offscreen) shown <= 1'b1;
        if (r_done && !r_bad && !r_offscreen) begin
            d_pend <= 1'b1; d_base <= r_fb_base; d_w <= r_fb_w; d_h <= r_fb_h; d_stride <= r_fb_stride;
        end else if (d_pend && !(vbl_q[1] && hdmi_live) && (fb_seen || !in_order)) begin
            d_pend <= 1'b0; fb_seen <= 1'b0;
            fb_base <= d_base; fb_w <= d_w; fb_h <= d_h; fb_stride <= d_stride;
            fresh <= 1'b1;
        end
        // the take (the blank level's rise, as above; no frame is published in that clock)
        if (vbl_q[1] && !vbl_q[2]) begin fresh <= 1'b0; take_age <= 24'd0; end
        else if (take_age != '1) take_age <= take_age + 24'd1;
        hdmi_wait <= wait_max != 24'd0 && hdmi_live && !v_analog && shown && !fresh && take_age < wait_max;
        fb_hold <= frame_fb != fb_next &&
                   (frame_fb == fb_base || frame_fb == scan_base || (hdmi_live && frame_fb == hdmi_base));
        if (rst) begin
            fb_base <= 32'h3000_0000; fb_w <= 12'd640; fb_h <= 12'd480; fb_stride <= 14'd2560;
            d_pend <= 1'b0; fb_seen <= 1'b1; vbl_age <= 23'd0; hdmi_live <= 1'b0; hdmi_base <= 32'h3000_0000;
            shown <= 1'b0;
            disp_refr <= 16'd0; disp_new <= 1'b0;
            fresh <= 1'b0; take_age <= 24'd0; hdmi_wait <= 1'b0;
        end
    end

    // ---- scanout and input bridge: one port, the scanout reads and the bridge writes ----
    // counters the command processor reports at CTRL + 0x40: clocks the DDR port made a request
    // wait (how busy the memory shared with the HDMI scaler and the ARM is), scanout underruns,
    // frames that waited for a framebuffer still on screen (fb_hold)
    logic        scan_underrun, fb_waited;
    logic [31:0] st_stall;
    logic [15:0] st_underrun, st_held;
    always_ff @(posedge clk) begin
        if (ddr_busy && (ddr_rd || ddr_we)) st_stall <= st_stall + 32'd1;
        if (scan_underrun && st_underrun != 16'hFFFF) st_underrun <= st_underrun + 16'd1;
        if (fb_waited && st_held != 16'hFFFF) st_held <= st_held + 16'd1;
        if (rst) begin st_stall <= 32'd0; st_underrun <= 16'd0; st_held <= 16'd0; end
    end
    logic        s_rd, i_we;
    logic [28:0] s_addr, i_addr;
    logic [7:0]  s_bcnt;
    logic [63:0] i_din;
    assign m_rd[5] = s_rd && !i_we;
    assign m_we[5] = i_we;
    assign m_addr[5] = i_we ? i_addr : s_addr;
    assign m_bcnt[5] = i_we ? 8'd1 : s_bcnt;
    assign m_din[5] = i_din; assign m_be[5] = 8'hFF;
    // Until the first frame (shown) the memory at fb_base holds what was there: after power-on
    // random bits, white on the screen. The scanout's colours are black until then, and so is
    // HDMI (fpga/Pinedra_MiSTer.sv: FB_FORCE_BLANK; main's OSD, its info box too, still shows).
    logic [7:0] sc_r, sc_g, sc_b;
    assign vid_r = shown ? sc_r : 8'd0;
    assign vid_g = shown ? sc_g : 8'd0;
    assign vid_b = shown ? sc_b : 8'd0;
    scanout #(.PIX_CLKS(CLK_MHZ / 25)) u_scan (
        .clk, .rst, .cfg_31k(vid_31k), .cfg_50hz(vid_50hz), .cfg_lines(vid_lines),
        .cfg_hpos(pos_h), .cfg_vpos(pos_v), .cfg_blend(pos_mix), .cfg_scan(scan_cfg),
        .fb_base, .fb_w, .fb_h, .fb_stride,
        .m_rd(s_rd), .m_addr(s_addr), .m_bcnt(s_bcnt), .m_busy(m_busy[5] || i_we), .m_dout(dq_scan),
        .m_dout_ready(m_rdy[5]), .vid_r(sc_r), .vid_g(sc_g), .vid_b(sc_b), .vid_hs, .vid_vs, .vid_de, .vid_f1, .vid_15k,
        .vid_pe, .underrun(scan_underrun), .shown_base(scan_base), .taken(scan_taken), .retimed(vid_retimed));
    input_bridge #(.CTRL(CTRL)) u_input (
        .clk, .rst, .ps2_key, .ps2_mouse, .ps2_mouse_ext, .joy, .joy_l, .joy_r, .pad_ev,
        .disp_new, .disp_word, .status,
        .m_we(i_we), .m_addr(i_addr), .m_din(i_din), .m_busy(m_busy[5]), .port_rd(s_rd));

    // ---- command processor ----
    logic        d_valid, d_ready, d_fmt;
    logic [31:0] d_vbase, d_count, d_ibase;
    logic [2:0]  x_flags, x_cull;
    logic        x_fmt;
    logic [5:0]  x_comps;
    logic [15:0] x_sx0, x_sy0, x_sx1, x_sy1, x_state;
    logic [31:0] x_pof, x_pou;
    logic [11:0] x_fbw, x_fbh;
    logic        f_idle, s_idle, b_idle;
    logic [31:0] bin_base, table_base;
    logic [21:0] bin_lines;
    logic [6:0]  tiles_x, tiles_y;
    logic        clr_valid, clr_ready, fe_req, fe_done, b_overflow, b_ovf_clear, cp_busy;
    logic [11:0] clr_x0, clr_y0, clr_x1, clr_y1;
    logic [2:0]  clr_mask;
    logic [15:0] clr_state;
    // the interface level of this file and the files it instantiates, in the GL core's numbering: the GL
    // core's own level, and what a variant built with them tells every program but its own driver
    // (doc/CORE.md section 6, "Levels"). It rises here with the GL core's level, for every variant at once
    localparam logic [15:0] IFACE = 16'd22;
    cmd_proc #(.CTRL(CTRL), .VERSION(VERSION), .RELEASE({VER_MAJOR, VER_MINOR, VER_PATCH}),
        .CLK_MHZ(CLK_MHZ == 100 ? 16'd0 : 16'(CLK_MHZ)), .IFACE(IFACE), .POLL(POLL), .ES2(ES2)) u_cp (
        .clk, .rst, .m_rd(m_rd[1]), .m_we(m_we[1]), .m_addr(m_addr[1]), .m_bcnt(m_bcnt[1]), .m_din(m_din[1]),
        .m_be(m_be[1]), .m_busy(m_busy[1]), .m_dout(dq_cp), .m_dout_ready(m_rdy[1]),
        .r_start, .r_desc, .r_done, .r_bad, .r_cycles(st_cyc), .v_we, .v_i, .v_w, .v_start, .v_w0, .v_vsize, .v_done,
        .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt,
        .x_flags, .x_fmt, .x_comps, .x_sx0, .x_sy0, .x_sx1, .x_sy1, .x_cull, .x_pof, .x_pou, .x_fbw, .x_fbh, .x_state,
        .f_idle, .s_idle, .b_idle, .bin_base, .bin_lines, .tiles_x, .tiles_y,
        .clr_valid, .clr_ready, .clr_x0, .clr_y0, .clr_x1, .clr_y1, .clr_mask, .clr_state,
        .fe_req, .fe_done, .table_base, .b_overflow, .b_ovf_clear, .st_stall, .st_underrun, .st_held,
        .frame_fb, .fb_hold, .fb_waited, .in_order, .alive, .analog_h, .analog_v, .analog_mix, .analog_set, .wait_max,
        .osd_hide, .hold_v, .hold_m, .scan_cfg, .frame_busy(cp_busy), .str_we, .str_wa, .str_wd
        );

    // The OSD's Video page (core 1.5.0, identity level 19; doc/CORE.md §7, "The OSD's Video page"): the
    // analog picture's position from option bits 12:8 (H, 2 pixels a step) and 17:13 (V, a line a
    // step), two's complement as CTRL + 0x48's, the flicker filter from bits 19:18 (3: off), whatever a
    // game's OSD set (MiSTer saves it under the game's name); while CTRL + 0x48 has its tag (the daemon's
    // for Pinedra Collection, the driver's pnd_gl_position) that word's three. Bit 7, Full screen, to
    // the framework as pic_fill. The scanout takes the position and the mix at a field's end.
    always_ff @(posedge clk) begin
        pos_h <= analog_set ? analog_h : status[12:8];
        pos_v <= analog_set ? analog_v : status[17:13];
        pos_mix <= analog_set ? analog_mix : (status[19:18] == 2'd3 ? 2'd0 : status[19:18]);
        pic_fill <= status[7];
        if (rst) begin
            pos_h <= 5'd0; pos_v <= 5'd0; pos_mix <= 2'd0; pic_fill <= 1'b0;
        end
    end

    // Options the ARM holds (CTRL + 0x68): Pinedra Collection's analog video settings, the same for
    // every game of Pinedra's, while its lines are hidden (0x60). A held bit that differs from its
    // value (the option word main loaded with the game's settings file, a reset of the settings
    // in the OSD) is set back through the framework: one request, then 4,095 clocks (41 us) for
    // the word to come back changed before the next; main may write its own copy in between
    // (it reads the core's word only when it polls), and then the core asks again.
    wire opt_off = |((status[15:0] ^ hold_v) & hold_m);
    always_ff @(posedge clk) begin
        opt_set <= 1'b0;
        if (opt_gap != 12'd0)
            opt_gap <= opt_gap - 12'd1;
        else if (opt_off) begin
            opt_set <= 1'b1;
            opt_new <= {status[63:16], (status[15:0] & ~hold_m) | (hold_v & hold_m)};
            opt_gap <= 12'hFFF;
        end
        if (rst) begin
            opt_set <= 1'b0;
            opt_gap <= 12'd0;
            opt_new <= 64'd0;
        end
    end
    assign rendering = r_busy;

    logic        vw_valid, vw_ready;
    logic [31:0] vw_data;
    assign m_we[2] = 1'b0; assign m_din[2] = 64'd0; assign m_be[2] = 8'd0;
    // ---- vertex fetch ----
    generate if (ES2) begin : g_fe
        tri_cache #(.COMPS(COMPS)) u_fetch (
            .clk, .rst, .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt(FW'(x_comps)),
            .ctx_sx0(x_sx0), .ctx_sy0(x_sy0), .ctx_sx1(x_sx1), .ctx_sy1(x_sy1), .ctx_cull(x_cull), .ctx_fbw(x_fbw), .ctx_fbh(x_fbh),
            .m_rd(m_rd[2]), .m_addr(m_addr[2]), .m_bcnt(m_bcnt[2]), .m_busy(m_busy[2]), .m_dout(dq_vtx),
            .m_dout_ready(m_rdy[2]), .vw_valid, .vw_ready, .vw_data, .idle(f_idle));
    end else begin : g_vf
        vtx_fetch #(.COMPS(COMPS)) u_fetch (
            .clk, .rst, .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt(FW'(d_fmt)),
            .m_rd(m_rd[2]), .m_addr(m_addr[2]), .m_bcnt(m_bcnt[2]), .m_busy(m_busy[2]), .m_dout(dq_vtx),
            .m_dout_ready(m_rdy[2]), .vw_valid, .vw_ready, .vw_data, .idle(f_idle));
    end endgenerate

    // ---- triangle setup ----
    logic        rec_valid, rec_release, st_tri, st_disc;
    logic [1:0]  rec_slot;
    logic [FW == 1 ? 7 : 8:0] rd_addr;       // {slot, word}
    logic [63:0] rd_data;
    wire [2:0]  s_flags = x_flags;
    wire [15:0] s_state = x_state;
    wire [FW-1:0] c_fmt = ES2 ? FW'(x_comps) : FW'(x_fmt);
    wire [2:0]  c_cull = x_cull;
    wire [15:0] c_sx0 = x_sx0, c_sy0 = x_sy0, c_sx1 = x_sx1, c_sy1 = x_sy1;
    wire [31:0] c_pof = x_pof, c_pou = x_pou;
    wire [11:0] c_fbw = x_fbw, c_fbh = x_fbh;
    setup_unit #(.UCODE(UCODE)) u_setup (
        .clk, .rst, .vw_valid, .vw_ready, .vw_data, .ctx_flags(s_flags), .ctx_fmt(c_fmt),
        .ctx_sx0(c_sx0), .ctx_sy0(c_sy0), .ctx_sx1(c_sx1), .ctx_sy1(c_sy1), .ctx_cull(c_cull),
        .ctx_pof(c_pof), .ctx_pou(c_pou), .ctx_fbw(c_fbw), .ctx_fbh(c_fbh), .ctx_state(s_state),
        .rec_valid, .rec_slot, .rec_release, .rd_addr, .rd_data, .idle(s_idle), .st_tri, .st_discard(st_disc));

    // ---- binner ----
    logic [31:0] b_records, b_refs;
    assign m_rd[3] = 1'b0;
    binner #(.COMPS(COMPS)) u_bin (
        .clk, .rst, .bin_base, .bin_lines, .tiles_x, .tiles_y,
        .rec_valid, .rec_slot, .rec_release, .rd_addr, .rd_data,
        .clr_valid, .clr_ready, .clr_x0, .clr_y0, .clr_x1, .clr_y1, .clr_mask, .clr_state,
        .fe_req, .fe_done, .table_base, .ovf_clear(b_ovf_clear),
        .m_we(m_we[3]), .m_addr(m_addr[3]), .m_bcnt(m_bcnt[3]), .m_din(m_din[3]), .m_be(m_be[3]), .m_busy(m_busy[3]),
        .idle(b_idle), .overflow(b_overflow), .st_records(b_records), .st_refs(b_refs), .st_skips());
endmodule
