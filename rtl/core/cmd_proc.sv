// cmd_proc.sv - Command processor (SPEC §7, §9.1) and the host control block
// of the MiSTer integration (doc/CORE.md §6)
//
// Control block at CTRL, 64-bit words:
//   +0x00 host  doorbell for host-binned frames: [31:0] descriptor, [63:32] frame number
//   +0x08 core  status after each frame: [31:0] frames rendered, [63:32] cycles of the last frame
//   +0x10 core  identity: [31:0] "PNDR" ("PES2" with ES2), [63:32] version
//   +0x18 core  [31:0] packets executed, [32] bin heap overflow (in this session: cleared when a
//               new one starts, identity level 14), [33] bad opcode seen
//   +0x40 core  [31:0] clocks the DDR port made a request wait, [47:32] scanout underruns,
//               [63:48] frames that waited for their framebuffer to leave the screen
//   +0x48 host  the analog picture's position (scanout.sv), Pinedra Collection's: [4:0] 2 pixels
//               right a step, [12:8] a line down a step, two's complement, when [63:32] is "APOS"
//               (0x534F5041; anything else, e.g. another core's memory: no move); taken at every
//               poll, the first too (the daemon writes it at every load of Pinedra Collection's core,
//               Config as it changes). [17:16] with the same tag: the interlaced modes' lines mixed
//               against their flicker (scanout.sv, cfg_blend: 0 not, 1 three parts to one, 2 half
//               and half). analog_set: the tag is there; without it core_top takes the three from
//               the OSD's option word (identity level 19, core 1.5.0). Written 0 after reset as
//               +0x60 since level 19: a word one program wrote does not hold for the next core
//   +0x50 host  waiting for a frame (variable refresh, core_top.sv; version 11): [23:0] the
//               longest time from one refresh of HDMI to the next, in clocks of the core
//               (10 ns), when [63:32] is "WAIT" (0x54494157) and it is not 0; anything else: no
//               waiting. Taken at every poll, the first too
//   +0x58 core  the core's version after reset, with +0x10 (identity level 15): [15:0] PATCH,
//               [31:16] MINOR, [47:32] MAJOR (RELEASE), [63:48] the core clock in MHz, 0 for 100
//               (CLK_MHZ: 125 in the 125 MHz core; every 100 MHz core writes 0, as all before)
//   +0x60 host  the OSD lines hidden (identity level 16, core 1.2.0; core_top.sv, osd_hide): [15:0]
//               the mask main asks the framework for (its lines' H and h flags, fpga/confstr), when
//               [63:32] is "HIDE" (0x45444948); anything else: none hidden. Taken at every poll.
//               The core writes 0 here after reset (with +0x10): the memory outlives a core, and
//               a mask one program set must not hide the lines of the next core loaded
//   +0x68 host  options the ARM holds (level 16; core_top.sv): [15:0] values, [31:16] which bits
//               of the option word's [15:0] are held, when [63:32] is "HOLD" (0x444C4F48);
//               anything else: none. Taken at every poll, written 0 after reset as +0x60
//   +0x70 host  the refresh a program asks for (identity level 18, core 1.4.0; scanout.sv,
//               cfg_scan): the table's entries for 480p [15:0], 480i [31:16], 240p [47:32] and
//               576i [63:48], each [8:0] video clock periods added to a line and [15:9] lines
//               added to a field, signed;
//   +0x78 host  ... 288p's entry [15:0], and [63:32] "SCAN" (0x4E414353) for both words; anything
//               else: none (the timing of doc/CORE.md section 7). Taken at every poll, both written
//               0 after reset as +0x60
//   +0x20 host  [31:0] CMD_BASE (bytes, 64-aligned), [63:32] CMD_SIZE (words, power of two)
//   +0x28 host  [31:0] BIN_BASE (bytes, 64-aligned), [63:32] BIN_SIZE (bytes)
//   +0x30 host  [19:0] CMD_TAIL (word index), [31:20] epoch: one 32-bit word, so a single
//               store of the ARM changes both together; CMD_TAIL is always at a packet boundary;
//               [32] frames shown in order (the driver's vertical sync, core_top.sv), taken at
//               every poll; [63:33] the daemon's hello, a new value at every core load
//               (ports/launcher/pinedrad.sh): with any change of it since the first poll, or a
//               session or host-binned frame, a program is there (alive)
//   +0x38 core  [31:0] CMD_HEAD (word index), [63:32] epoch acknowledged
//   +0x180 core frame descriptor of the last FRAME_END (doc/CORE.md §1)
//
// The core polls +0x00..+0x78 every POLL clocks while it has nothing to do.
// The values present after reset are recorded, not acted on. A new epoch
// starts a ring session: registers to their reset values, CMD_HEAD = 0, and
// the core acknowledges with +0x38 (once no frame renders; meanwhile it runs
// no packet, the new epoch's tail being the new session's). A frame the last session left half
// binned is dropped first (the binner's frame end clears its tile lists). It then executes packets up to CMD_TAIL
// and writes CMD_HEAD back when it has caught up.
//
// Packets are executed in order; DRAW hands the draw to vtx_fetch (one at a
// time), CLEAR waits until setup has drained and gives the binner a clear
// record. FRAME_END waits until the frame is binned, has the binner write the
// tile table, waits for the frame before it to finish rendering and for its
// framebuffer to leave the screen (fb_hold, core_top.sv), writes the
// frame descriptor and starts the tile renderer; the packets after it are
// binned meanwhile (SPEC §4.3, D19), into the other half of the bin heap
// (doc/CORE.md §6). FENCE writes its value once every frame before it has
// finished rendering: a fence behind a rendering frame waits in a queue and
// is written, after the status word, when the frame is done. A DRAW or CLEAR
// that follows a register or texture change first writes a state snapshot
// (256 bytes, doc/CORE.md §4) to the heap half + 256 * index; indices restart
// every frame. With ES2 the registers 0x40 to 0x47 are kept too, in the snapshot's
// words 24 to 27.

module cmd_proc #(
    parameter logic [31:0] CTRL = 32'h3100_0000,
    parameter logic [31:0] VERSION = 32'd2,
    parameter logic [47:0] RELEASE = 48'd0,  // the core's version, MAJOR, MINOR, PATCH (core_top), to +0x58
    parameter logic [15:0] CLK_MHZ = 16'd0,  // the core clock in MHz to +0x58 [63:48]; 0: 100 MHz (core_top)
    parameter logic [15:0] IFACE = 16'd0,    // the interface level (doc/CORE.md section 6, "Levels") to +0xC0; 0: not written
    parameter int POLL = 4096,
    parameter int POLL_BUSY = 4096,         // the poll interval while a frame renders
    parameter bit ES2 = 1'b0                // the OpenGL ES 2.0 profile (doc/SPEC_ES2.md): tag, packets, registers
) (
    input  logic        clk,
    input  logic        rst,
    // DDR master
    output logic        m_rd,
    output logic        m_we,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    output logic [63:0] m_din,
    output logic [7:0]  m_be,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    // tile renderer
    output logic        r_start,
    output logic [31:0] r_desc,
    input  logic        r_done,
    input  logic        r_bad,
    input  logic [31:0] r_cycles,
    // ES2: VERTS (SPEC_ES2 §4.1), to the renderer: words 1 to 6, then v_start with word 0. Until v_done the next packets
    // go on, but for a DRAW, which may read the vertices, a FENCE, a frame's end and the words of another VERTS
    output logic        v_we,
    output logic [2:0]  v_i,
    output logic [31:0] v_w,
    output logic        v_start,
    output logic [23:0] v_w0,
    output logic [15:0] v_vsize,
    input  logic        v_done,
    // vertex fetch
    output logic        d_valid,
    input  logic        d_ready,
    output logic [31:0] d_vbase, d_count, d_ibase,
    output logic        d_fmt,
    // draw context for setup (stable from dispatch to the next dispatch)
    output logic [2:0]  x_flags,
    output logic        x_fmt,
    output logic [5:0]  x_comps,            // ES2: components of the draw's varyings, for both; 0 in the GL core
    output logic [15:0] x_sx0, x_sy0, x_sx1, x_sy1,
    output logic [2:0]  x_cull,
    output logic [31:0] x_pof, x_pou,
    output logic [11:0] x_fbw, x_fbh,
    output logic [15:0] x_state,
    // pipeline
    input  logic        f_idle,
    input  logic        s_idle,
    input  logic        b_idle,
    // binner
    output logic [31:0] bin_base,            // the half of the bin heap the frame being binned takes
    output logic [21:0] bin_lines,
    output logic [6:0]  tiles_x, tiles_y,
    output logic        clr_valid,
    input  logic        clr_ready,
    output logic [11:0] clr_x0, clr_y0, clr_x1, clr_y1,
    output logic [2:0]  clr_mask,
    output logic [15:0] clr_state,
    output logic        fe_req,
    input  logic        fe_done,
    input  logic [31:0] table_base,
    input  logic        b_overflow,
    output logic        b_ovf_clear,         // pulse: a new session, the binner's overflow flag cleared
    input  logic [31:0] st_stall,             // counters for +0x40
    input  logic [15:0] st_underrun,
    input  logic [15:0] st_held,
    output logic [31:0] frame_fb,            // the framebuffer the frame being binned draws into
    input  logic        fb_hold,             // ... is on screen: its rendering waits
    output logic        fb_waited,           // pulse: a frame waited for fb_hold
    output logic        in_order,            // +0x30 [32]: finished frames are shown in order
    output logic        alive,               // a program is there (+0x30 [63:33] changed, a session)
    output logic [4:0]  analog_h, analog_v,  // +0x48: the analog picture's position
    output logic [1:0]  analog_mix,          // +0x48 [17:16]: the interlaced modes' lines mixed
    output logic        analog_set,          // +0x48 has its tag (core_top: else the OSD's values)
    output logic [23:0] wait_max,            // +0x50: the longest refresh while waiting for a frame, 0: no waiting
    output logic [15:0] osd_hide,            // +0x60: the OSD lines hidden
    output logic [15:0] hold_v, hold_m,      // +0x68: the option bits the ARM holds, their values
    // A program's own OSD lines (identity level 22, doc/CORE.md section 6). The program writes them as
    // one character a word ([7:0]) at +0x3000 (928 words, the string's characters 96 to 1023, ended by
    // a zero) and then a new number into +0x60 [23:16] (with the tag "HIDE"; 0 is no number: nothing
    // happens, and the number taken last stays). At a new number the core copies the 928
    // characters into the framework's string, sixteen a poll between the polls of the control words.
    output logic        str_we,
    output logic [9:0]  str_wa,
    output logic [7:0]  str_wd,
    output logic [79:0] scan_cfg,            // +0x70, +0x78: the refresh a program asks for (scanout.sv)
    output logic        frame_busy
);
    localparam logic [31:0] DESC = CTRL + 32'h180;

    // ------------------------------------------------------------------ write queue (all CP writes)
    logic        wq_wr, wq_pop, wq_v;
    logic [71:0] wq_din, wq_dout;
    logic [6:0]  wq_count;
    logic        wd_wr, wd_pop, wd_v;
    logic [36:0] wd_din, wd_dout;
    logic [4:0]  wd_count;
    sync_fifo #(.W(72), .DEPTH(64)) u_wq (.clk, .rst, .wr(wq_wr), .din(wq_din), .pop(wq_pop),
        .dout(wq_dout), .dvalid(wq_v), .count(wq_count));
    sync_fifo #(.W(37), .DEPTH(16), .RAMSTYLE("M10K")) u_wd (.clk, .rst, .wr(wd_wr), .din(wd_din), .pop(wd_pop),
        .dout(wd_dout), .dvalid(wd_v), .count(wd_count));
    logic [7:0] w_left;
    wire        writes_idle = !wd_v && wd_count == 5'd0 && wq_count == 7'd0 && !m_we;

    // reads: one burst at a time, words unpacked through a beat FIFO
    logic        rd_req;                     // the sequencer wants a read
    logic [28:0] rd_addr_r;
    logic [7:0]  rd_bcnt_r;
    logic        rd_inflight;
    logic [7:0]  rd_got;
    logic        rd_ring, rd_first_odd;
    logic [5:0]  rd_nwords;
    localparam int RA = ES2 ? 6 : 5;         // bits for a pair of the register file, and for a snapshot's word
    logic [RA-1:0] snap_k1, snap_k2;

    assign m_din  = wq_dout[63:0];
    assign m_be   = wq_dout[71:64];
    assign wq_pop = m_we && !m_busy;
    assign wd_pop = m_we && !m_busy && (w_left == 8'd1);

    always_ff @(posedge clk) begin
        if (m_we) begin
            if (!m_busy) begin
                w_left <= w_left - 8'd1;
                if (w_left == 8'd1) m_we <= 1'b0;
            end
        end else if (m_rd) begin
            if (!m_busy) begin m_rd <= 1'b0; rd_inflight <= 1'b1; rd_got <= 8'd0; end
        end else if (wd_v && !wd_pop && {1'b0, wq_count} >= wd_dout[36:29] && wq_v && !rd_inflight) begin
            m_we <= 1'b1; m_addr <= wd_dout[28:0]; m_bcnt <= wd_dout[36:29]; w_left <= wd_dout[36:29];
        end else if (rd_req && !rd_inflight && !wd_v) begin
            m_rd <= 1'b1; m_addr <= rd_addr_r; m_bcnt <= rd_bcnt_r;
        end
        if (m_dout_ready) begin
            rd_got <= rd_got + 8'd1;
            if (rd_got + 8'd1 == m_bcnt) rd_inflight <= 1'b0;
        end
        if (rst) begin
            m_we <= 1'b0; m_rd <= 1'b0; w_left <= 8'd0; rd_inflight <= 1'b0;
        end
    end

    // ------------------------------------------------------------------ register file
    // 24 pairs: pair i holds registers 2i (even memory) and 2i+1 (odd memory);
    // pairs 16..19 texture stage 0 words, 20..23 stage 1; with ES2 24..27
    // registers 0x40 to 0x47, 32..55 texture units 2 to 7. Two plain 32-bit
    // memories, read together as one 64-bit snapshot beat.
    (* ramstyle = "M10K" *) logic [31:0] rf_e [1 << RA];
    (* ramstyle = "M10K" *) logic [31:0] rf_o [1 << RA];
    logic        rf_we;
    logic [RA-1:0] rf_wa, rf_ra;
    logic [63:0] rf_wd, rf_q0, rf_q;
    logic [7:0]  rf_be;                      // 0x0F: even register, 0xF0: odd, 0xFF: both
    always_ff @(posedge clk) begin
        if (rf_we && rf_be[0]) rf_e[rf_wa] <= rf_wd[31:0];
        rf_q0[31:0] <= rf_e[rf_ra];
        rf_q[31:0]  <= rf_q0[31:0];
    end
    always_ff @(posedge clk) begin
        if (rf_we && rf_be[4]) rf_o[rf_wa] <= rf_wd[63:32];
        rf_q0[63:32] <= rf_o[rf_ra];
        rf_q[63:32]  <= rf_q0[63:32];
    end
    function automatic logic [63:0] reset_pair(input logic [RA-1:0] i);
        // SPEC §7.3 reset values, two registers per word
        case (i)
            RA'(0):  return {32'hFFFF_FFFF, 32'h0};             // SCISSOR_MIN, SCISSOR_MAX
            RA'(1):  return {32'h0000_0010, 32'h0};             // CULL, DEPTH
            RA'(3):  return {32'h0, 32'hFFFF_0000};             // STENCIL_FUNC, STENCIL_OP
            RA'(4):  return {32'h0000_0022, 32'h0};             // ALPHA_TEST, BLEND
            RA'(5):  return {32'h0000_0006, 32'h0};             // BLEND_COLOR, LOGIC_OP
            RA'(6):  return {32'h0, 32'h0000_000F};             // COLOR_MASK, FOG
            RA'(12): return {32'h00FF_FFFF, 32'h0};             // CLEAR_COLOR, CLEAR_DEPTH
            RA'(13): return {32'h0000_0001, 32'h0};             // CLEAR_STENCIL, FB_CONFIG
            RA'(26): return {ES2 ? 32'hFFFF_0000 : 32'h0, 32'h0};   // WINDOW, STENCIL_FUNC_BACK
            default: return 64'd0;
        endcase
    endfunction

    // ES2: the components of the varyings of a DRAW, from VARYING_SIZE and their number
    logic [15:0] r_vsize;
    logic [4:0]  nc_half [2];
    logic [5:0]  ncomp;
    always_ff @(posedge clk) begin
        for (int h = 0; h < 2; h++) begin        // four varyings a half; a DRAW's words take longer than both steps
            logic [4:0] c;
            c = 5'd0;
            for (int i = 4 * h; i < 4 * h + 4; i++) if (4'(i) < fa[3:0]) c = c + 5'd1 + 5'(r_vsize[2*i +: 2]);
            nc_half[h] <= ES2 ? c : 5'd0;
        end
        ncomp <= 6'(nc_half[0]) + 6'(nc_half[1]);
    end
    // shadows the processor needs
    logic [31:0] r_smin, r_smax, r_cull, r_pof, r_pou, r_fbcfg;
    logic [31:0] fb_base, fb_stride;
    logic [11:0] fb_w, fb_h;

    // ------------------------------------------------------------------ ring words
    logic        bq_wr, bq_pop, bq_v;
    logic [65:0] bq_din, bq_dout;
    logic [6:0]  bq_count;
    sync_fifo #(.W(66), .DEPTH(16), .RAMSTYLE("M10K")) u_bq (.clk, .rst, .wr(bq_wr), .din(bq_din), .pop(bq_pop),
        .dout(bq_dout), .dvalid(bq_v), .count(bq_count[4:0]));
    assign bq_count[6:5] = 2'b00;
    logic        whalf;
    wire         wd_ok = bq_v && (whalf ? bq_dout[65] : (bq_dout[64] || bq_dout[65]));
    wire  [31:0] wword = (whalf || !bq_dout[64]) ? bq_dout[63:32] : bq_dout[31:0];
    logic        wtake;                      // consume the word presented in wword
    assign bq_pop = bq_v && ((wtake && (whalf || !bq_dout[64] || !bq_dout[65])) || (!bq_dout[64] && !bq_dout[65]));
    always_ff @(posedge clk) begin
        if (rst) whalf <= 1'b0;
        else if (bq_pop) whalf <= 1'b0;
        else if (wtake) whalf <= 1'b1;
    end

    // ------------------------------------------------------------------ sequencer
    typedef enum logic [5:0] {
        S_INIT, S_ID, S_REL, S_IFACE, S_CLR, S_CLR2, S_CLR3, S_CLR4, S_CLR5, S_WAIT, S_POLL, S_LINES, S_POLL_RX, S_HB_RUN, S_HB_STAT, S_ACK,
        S_RING, S_PAY, S_EXEC, S_SNAP, S_SNAP_RD, S_SNAP_PUSH, S_DRAW, S_CLEAR_WAIT, S_CLEAR,
        S_FE_WAIT, S_FE_TABLE, S_FE_PREV, S_FE_HOLD, S_FE_DESC, S_FE_DESCW, S_FE_RUN, S_FENCE_WAIT, S_FIN, S_FIN_FENCE,
        S_CAUGHT_UP, S_STAT, S_DROP, S_DROP_WAIT
    } st_t;
    st_t st, after_snap, ret;

    logic [15:0] tmr;
    logic        armed, session;              // first poll done; a ring session was started
    logic [30:0] hello0;                      // +0x30 [63:33] at the first poll
    logic [31:0] last_frame, last_epoch, frames, packets;
    logic [31:0] cmd_base, bin_size, heap_base;
    logic [19:0] cmd_mask, head, tail, rptr;  // ring indices: CMD_SIZE <= 2^20 words
    // ring reader pipeline: A) words available and to the ring end, B) burst size and address
    logic [19:0] rd_avail, rd_toend;
    logic [3:0]  rd_n;
    logic [28:0] rd_addr_b;
    logic [1:0]  rd_settle;                  // clocks until A and B reflect rptr and tail
    logic [3:0]  pk;                         // poll beat
    logic [7:0]  ln_gen;                     // the lines' number taken last
    logic [5:0]  ln_cnt;                     // the group of sixteen characters to copy next
    logic        ln_pend, ln_turn;           // a copy is under way; its turn (a poll in between)
    logic [63:0] pw [16];                    // kept: 0, 4 to 6 and 14
    logic [63:0] pd; logic pd_v; logic [3:0] pd_k;    // a beat, taken a clock later: the words that stand for themselves
    logic        bad_op;
    // packet
    logic [7:0]  op, fa;
    logic [15:0] fb;
    logic [3:0]  plen, pi;
    logic [31:0] p1, p2, p3;
    // frame
    logic [15:0] snap_idx, snap_cur;         // next index; index of the current state
    logic        dirty, frame_recs, msaa;
    logic        fe_discard;                 // FRAME_END A bit 0: the frame's tiles start with color 0
    logic        fe_offscreen;               // FRAME_END A bit 1: the frame is not shown (a render target)
    logic        fe_keep, fe_load;           // ES2: FRAME_END A bits 2 and 3, depth and stencil stored and loaded
    logic [31:0] depth_base;                 // ES2: their address, from SET_DEPTH
    logic [31:0] cmap_addr, cmap_color;      // ES2: the clear map, from SET_CLEAR_MAP (SPEC_ES2 §7); SET_FB drops it
    logic [31:0] frame_no;
    logic [RA-1:0] sk;                       // snapshot word
    logic        snap_hi;                    // ES2: the snapshot's second half
    logic [2:0]  sv;                         // snapshot read pipeline
    // frames in flight: one renders while the next is binned into the other half of the heap
    logic        heap;                       // the half the frame being binned takes
    logic        r_out;                      // a frame of the ring is rendering
    logic        fe_held;                    // the frame end waited for fb_hold
    logic        fin;                        // it has finished: status and fences still to write
    logic [31:0] fq_a [4], fq_v [4];         // fences behind the rendering frame
    logic [1:0]  fq_h;
    logic [2:0]  fq_n;

    // a half in 64-byte lines; the binner places records by 22-bit line offsets (256 MB a half)
    assign bin_lines = (bin_size[31:29] != 3'd0) ? 22'h3F_FFFF : 22'(bin_size >> 7);
    assign tiles_x = 7'((fb_w + 12'd31) >> 5);
    assign tiles_y = 7'((fb_h + 12'd31) >> 5);
    assign frame_busy = (st != S_WAIT) || r_out || fin;
    assign frame_fb = fb_base;
    logic        v_busy;                     // a VERTS is not done
    assign v_w = p1; assign v_w0 = {fa, fb}; assign v_vsize = r_vsize;

    function automatic logic [3:0] pkt_len(input logic [7:0] o);
        case (o)
            8'h01: return 4'd2;  8'h02: return 4'd4;  8'h05: return 4'd3;  8'h06: return 4'd9;  8'h07: return 4'd4;
            8'h08: return ES2 ? 4'd2 : 4'd1;         // SET_DEPTH
            8'h09: return ES2 ? 4'd3 : 4'd1;         // SET_CLEAR_MAP
            8'h0A: return ES2 ? 4'd7 : 4'd1;         // VERTS
            default: return 4'd1;
        endcase
    endfunction

    task automatic push_word(input logic [31:0] byte_addr, input logic [63:0] d, input logic [7:0] be);
        wq_wr <= 1'b1; wq_din <= {be, d};
        wd_wr <= 1'b1; wd_din <= {8'd1, byte_addr[31:3]};
    endtask
    // a finished frame's status and fences are written from states that only wait
    task automatic go_fin(input st_t back);
        ret <= back; st <= S_FIN;
    endtask

    always_ff @(posedge clk) begin
        wq_wr <= 1'b0; wd_wr <= 1'b0; bq_wr <= 1'b0;
        rf_we <= 1'b0; v_we <= 1'b0; v_start <= 1'b0; r_start <= 1'b0;
        if (v_done) v_busy <= 1'b0;
        fe_req <= 1'b0; wtake <= 1'b0; fb_waited <= 1'b0; b_ovf_clear <= 1'b0;
        sv <= {sv[1:0], 1'b0};
        // ring reader: keep up to 14 words buffered while a session is active.
        // A and B are registered stages; an issue waits until they have seen
        // the current rptr and tail (rd_settle).
        rd_avail <= (tail - rptr) & cmd_mask;
        rd_toend <= (cmd_mask - rptr) + 20'd1;
        rd_n <= (rd_avail < rd_toend) ? ((rd_avail > 20'd14) ? 4'd14 : 4'(rd_avail))
                                      : ((rd_toend > 20'd14) ? 4'd14 : 4'(rd_toend));
        rd_addr_b <= 29'((cmd_base >> 3) + {12'd0, rptr[19:1]});
        if (rd_settle != 2'd0) rd_settle <= rd_settle - 2'd1;
        if (st == S_RING || st == S_PAY) begin
            if (!rd_req && !m_rd && !rd_inflight && rptr != tail && bq_count < 7'd8 && rd_settle == 2'd0) begin
                rd_req <= 1'b1;
                rd_addr_r <= rd_addr_b;
                rd_bcnt_r <= 8'(({4'd0, rptr[0]} + {1'b0, rd_n} + 5'd1) >> 1);
                rd_first_odd <= rptr[0];
                rd_nwords <= 6'(rd_n);
                rptr <= (rptr + {16'd0, rd_n}) & cmd_mask;
                rd_settle <= 2'd3;
            end
        end
        if (m_rd && !m_busy) rd_req <= 1'b0;
        if (m_dout_ready && rd_ring) begin
            logic [1:0] mask;
            // word slots 2b and 2b+1 of the burst; valid: [odd, odd + n)
            mask = 2'b11;
            if (rd_got == 8'd0 && rd_first_odd) mask[0] = 1'b0;
            if ({rd_got[5:0], 1'b1} >= 7'(rd_nwords) + 7'(rd_first_odd)) mask[1] = 1'b0;
            bq_wr <= 1'b1; bq_din <= {mask, m_dout};
        end

        pd_v <= st == S_POLL && m_dout_ready; pd_k <= pk; pd <= m_dout;
        if (pd_v) case (pd_k)
            4'd9: begin
                {analog_v, analog_h} <= (pd[63:32] == 32'h534F_5041) ? {pd[12:8], pd[4:0]} : 10'd0;
                analog_mix <= (pd[63:32] == 32'h534F_5041) ? pd[17:16] : 2'd0;
                analog_set <= pd[63:32] == 32'h534F_5041;
            end
            4'd10: wait_max <= (pd[63:32] == 32'h5449_4157) ? pd[23:0] : 24'd0;
            4'd12: begin
                osd_hide <= (pd[63:32] == 32'h4544_4948) ? pd[15:0] : 16'd0;
                if (pd[63:32] == 32'h4544_4948 && pd[23:16] != 8'd0 && pd[23:16] != ln_gen) begin
                    ln_gen <= pd[23:16]; ln_cnt <= 6'd0; ln_pend <= 1'b1;
                end
            end
            4'd13: {hold_m, hold_v} <= (pd[63:32] == 32'h444C_4F48) ? pd[31:0] : 32'd0;
            4'd15: scan_cfg <= (pd[63:32] == 32'h4E41_4353) ? {pd[15:0], pw[14]} : 80'd0;
            default: ;
        endcase
        case (st)
        S_INIT: begin                     // register file to its reset values
            rf_we <= 1'b1; rf_wa <= sk; rf_wd <= reset_pair(sk); rf_be <= 8'hFF;
            sk <= sk + RA'(1);
            if (sk == RA'(ES2 ? 55 : 23)) begin
                sk <= '0;
                r_smin <= 32'd0; r_smax <= 32'hFFFF_FFFF; r_cull <= 32'd0; r_pof <= 32'd0; r_pou <= 32'd0;
                if (ES2) r_vsize <= 16'd0;
                r_fbcfg <= 32'd1;
                // a session's start writes the status words before its epoch is acknowledged
                // (S_CAUGHT_UP, S_STAT, S_ACK): the overflow flag the program reads after the
                // acknowledgement is its session's, not the word an earlier session or core left in
                // memory (identity level 14; before, the first was written at the ring's first catch-up)
                st <= armed ? S_CAUGHT_UP : S_ID;
            end
        end
        S_ID: begin
            push_word(CTRL + 32'h10, {VERSION, ES2 ? 32'h3253_4550 : 32'h5244_4E50}, 8'hFF);
            st <= S_REL;
        end
        S_REL: begin                      // the core's version beside it (identity level 15)
            push_word(CTRL + 32'h58, {CLK_MHZ, RELEASE}, 8'hFF);
            st <= IFACE != 16'd0 ? S_IFACE : S_CLR;
        end
        S_IFACE: begin                    // the interface level beside the identity, whose tag and level it repeats
            push_word(CTRL + 32'hC0, {ES2 ? 32'h3253_4550 : 32'h5244_4E50, VERSION[15:0], IFACE}, 8'hFF);
            st <= S_CLR;
        end
        S_CLR: begin                      // the ARM's OSD words cleared: none of them outlives a core (level 16)
            push_word(CTRL + 32'h60, 64'd0, 8'hFF);
            st <= S_CLR2;
        end
        S_CLR2: begin
            push_word(CTRL + 32'h68, 64'd0, 8'hFF);
            st <= S_CLR3;
        end
        S_CLR3: begin                     // the refresh's words (level 18): a program's rate leaves with its core
            push_word(CTRL + 32'h70, 64'd0, 8'hFF);
            st <= S_CLR4;
        end
        S_CLR4: begin
            push_word(CTRL + 32'h78, 64'd0, 8'hFF);
            st <= S_CLR5;
        end
        S_CLR5: begin                     // the position word (level 19): the OSD's values unless a program writes it
            push_word(CTRL + 32'h48, 64'd0, 8'hFF);
            st <= S_WAIT;
        end
        S_WAIT: if (fin) go_fin(S_WAIT); else begin
            tmr <= tmr + 16'd1;
            if (tmr >= 16'((r_out ? POLL_BUSY : POLL) - 1) && writes_idle) begin
                tmr <= 16'd0;
                rd_req <= 1'b1; rd_bcnt_r <= 8'd16;
                pk <= 4'd0;
                if (ln_pend && ln_turn) begin
                    rd_addr_r <= 29'((CTRL + 32'h3000) >> 3) + 29'({ln_cnt, 4'd0});
                    ln_turn <= 1'b0;
                    st <= S_LINES;
                end else begin
                    rd_addr_r <= 29'(CTRL >> 3);
                    ln_turn <= 1'b1;
                    st <= S_POLL;
                end
            end
        end
        S_LINES: if (m_dout_ready) begin  // sixteen characters of a program's OSD lines (str_we below)
            pk <= pk + 4'd1;
            if (pk == 4'd15) begin
                ln_cnt <= ln_cnt + 6'd1;
                if (ln_cnt == 6'd57) ln_pend <= 1'b0;
                st <= S_WAIT;
            end
        end
        S_POLL: if (m_dout_ready) begin
            pw[pk] <= m_dout;
            pk <= pk + 4'd1;
            if (pk == 4'd15) st <= S_POLL_RX;
        end
        S_POLL_RX: begin
            in_order <= pw[6][32];
            if (armed && pw[6][63:33] != hello0) alive <= 1'b1;
            if (!armed) begin
                armed <= 1'b1;
                hello0 <= pw[6][63:33];
                last_frame <= pw[0][63:32];
                last_epoch <= {20'd0, pw[6][31:20]};
                tail <= pw[6][19:0]; head <= pw[6][19:0]; rptr <= pw[6][19:0]; rd_settle <= 2'd3;
                st <= S_WAIT;
            end else if (!ES2 && pw[0][63:32] != last_frame && !r_out && !fin && !v_busy) begin
                // host-binned frame (never while a frame of the ring renders)
                alive <= 1'b1;
                last_frame <= pw[0][63:32];
                r_desc <= pw[0][31:0];
                r_start <= 1'b1;
                st <= S_HB_RUN;
            end else if ({20'd0, pw[6][31:20]} != last_epoch && !r_out && !fin && frame_recs) begin
                // the last session stopped in the middle of a frame (its program was killed): the
                // binner's tile lists hold that frame's records until a frame end clears them
                st <= S_DROP;
            end else if ({20'd0, pw[6][31:20]} != last_epoch && !r_out && !fin && !v_busy) begin
                // new ring session (once the last one's frames are done)
                alive <= 1'b1;
                last_epoch <= {20'd0, pw[6][31:20]};
                cmd_base <= pw[4][31:0]; cmd_mask <= 20'(pw[4][63:32] - 32'd1);
                heap_base <= pw[5][31:0]; bin_base <= pw[5][31:0]; bin_size <= pw[5][63:32]; heap <= 1'b0;
                tail <= pw[6][19:0]; head <= 20'd0; rptr <= 20'd0; rd_settle <= 2'd3;
                fb_base <= 32'd0; fb_w <= 12'd0; fb_h <= 12'd0; fb_stride <= 32'd0;
                if (ES2) begin depth_base <= 32'd0; cmap_addr <= 32'd0; end
                snap_idx <= 16'd0; dirty <= 1'b1; frame_recs <= 1'b0;
                sk <= '0;
                session <= 1'b1;
                // the overflow flag a session reads in +0x18 is its own (identity level 14): the
                // status word written before its epoch is acknowledged has it clear
                b_ovf_clear <= 1'b1;
                st <= S_INIT;
            end else if (session && pw[6][31:20] == last_epoch[11:0] && pw[6][19:0] != head) begin
                // this session's tail only: a new epoch waits above for the last session's frames,
                // and its tail (0 for a fresh session) taken as this one's ran the old ring round to it
                tail <= pw[6][19:0]; rd_settle <= 2'd3;
                st <= S_RING;
            end else
                st <= S_WAIT;
        end
        S_HB_RUN: if (!ES2 && r_done) begin
            frames <= frames + 32'd1;
            st <= S_HB_STAT;
        end
        S_HB_STAT: begin
            push_word(CTRL + 32'h08, {r_cycles, frames}, 8'hFF);
            st <= S_WAIT;
        end
        S_ACK: begin
            push_word(CTRL + 32'h38, {last_epoch, 12'd0, head}, 8'hFF);
            st <= (tail != head) ? S_RING : S_WAIT;
        end
        // ---------------------------------------------------------- packets
        S_RING: begin
            if (fin) go_fin(S_RING);
            else if (head == tail) st <= S_CAUGHT_UP;
            else if (wd_ok && !wtake) begin
                op <= wword[31:24]; fa <= wword[23:16]; fb <= wword[15:0];
                plen <= pkt_len(wword[31:24]); pi <= 4'd1;
                wtake <= 1'b1;
                head <= (head + 20'd1) & cmd_mask;
                if (wword[31:24] > (ES2 ? 8'h0A : 8'h07)) bad_op <= 1'b1;
                st <= (pkt_len(wword[31:24]) == 4'd1) ? S_EXEC : S_PAY;
            end
        end
        S_PAY: if (wd_ok && !wtake && !(ES2 && op == 8'h0A && v_busy)) begin
            wtake <= 1'b1;
            head <= (head + 20'd1) & cmd_mask;
            case (pi)
                4'd1: p1 <= wword;
                4'd2: p2 <= wword;
                4'd3: p3 <= wword;
                default: ;
            endcase
            if (ES2 && op == 8'h0A) begin p1 <= wword; v_we <= 1'b1; v_i <= pi[2:0]; end
            // texture descriptor words go straight into the register file
            if (op == 8'h06) begin
                rf_we <= 1'b1;
                rf_wa <= RA'(5'd16 + {fa[0], 2'b00} + 5'((pi - 4'd1) >> 1));
                if (ES2 && fa[2:1] != 2'd0) rf_wa <= RA'(6'd24 + {1'b0, fa[2:0], 2'b00} + 6'((pi - 4'd1) >> 1));
                rf_wd <= {wword, wword};
                rf_be <= ((pi - 4'd1) & 4'd1) ? 8'hF0 : 8'h0F;
                dirty <= 1'b1;
            end
            pi <= pi + 4'd1;
            if (pi + 4'd1 == plen) st <= S_EXEC;
        end
        S_EXEC: begin
            packets <= packets + 32'd1;
            st <= S_RING;
            case (op)
                8'h01: if (fb < 16'h20 || (ES2 && fb[15:3] == 13'h8)) begin      // SET_REG
                    rf_we <= 1'b1; rf_wa <= (ES2 && fb[6]) ? RA'({3'b110, fb[2:1]}) : RA'(fb[5:1]);
                    rf_wd <= {p1, p1}; rf_be <= fb[0] ? 8'hF0 : 8'h0F;
                    dirty <= 1'b1;
                    case ({ES2 && fb[6], fb[4:0]})
                        6'h00: r_smin <= p1;  6'h01: r_smax <= p1;  6'h02: r_cull <= p1;
                        6'h04: r_pof <= p1;   6'h05: r_pou <= p1;   6'h1B: r_fbcfg <= p1;
                        6'h23: if (ES2) r_vsize <= p1[15:0];
                        default: ;
                    endcase
                end
                8'h02: if (p2 != 32'd0) begin        // DRAW
                    after_snap <= S_DRAW;
                    st <= dirty ? S_SNAP : S_DRAW;
                end
                8'h03: st <= S_CLEAR_WAIT;           // CLEAR
                8'h04: begin                         // FRAME_END
                    fe_discard <= fa[0]; fe_offscreen <= fa[1];
                    if (ES2) begin fe_keep <= fa[2]; fe_load <= fa[3]; end
                    st <= S_FE_WAIT;
                end
                8'h05: st <= S_FENCE_WAIT;           // FENCE
                8'h08: if (ES2) depth_base <= p1;    // SET_DEPTH
                8'h09: if (ES2) begin cmap_addr <= p1; cmap_color <= p2; end   // SET_CLEAR_MAP
                8'h0A: if (ES2 && p1 != 32'd0) begin v_start <= 1'b1; v_busy <= 1'b1; end    // VERTS: word 6 is the count
                8'h07: begin                         // SET_FB
                    fb_base <= p1; fb_w <= p2[11:0]; fb_h <= p2[27:16]; fb_stride <= p3;
                    cmap_addr <= 32'd0;
                end
                default: ;
            endcase
        end
        // ---------------------------------------------------------- state snapshot
        // room for a burst: the count does not have the last five words of the burst before yet
        S_SNAP: if (wq_count <= 7'd27 && wd_count < 5'd15) begin
            // ES2: two bursts, of words 0 to 31 and 32 to 63
            wd_wr <= 1'b1; wd_din <= {8'd32, 29'((bin_base >> 3) + (ES2 ? {12'd0, snap_idx, snap_hi, 5'd0} : {13'd0, snap_idx, 5'd0}))};
            sk <= RA'({snap_hi, 5'd0});
            st <= S_SNAP_RD;
        end
        S_SNAP_RD: begin                  // 24 register-file words, then zeros (ES2: 28, zeros, 24, zeros)
            rf_ra <= sk;
            sv[0] <= 1'b1;
            sk <= sk + RA'(1);
            if (sk[4:0] == 5'd31) begin
                st <= (ES2 && !snap_hi) ? S_SNAP : S_SNAP_PUSH;
                snap_hi <= ES2 && !snap_hi;
            end
        end
        S_SNAP_PUSH: if (sv == 3'd0) begin
            snap_cur <= snap_idx;
            snap_idx <= snap_idx + 16'd1;
            dirty <= 1'b0;
            st <= after_snap;
        end
        // ---------------------------------------------------------- draw
        S_DRAW: if (fin && !d_valid) go_fin(S_DRAW); else begin
            if (!d_valid && d_ready && !v_busy) begin
                d_valid <= 1'b1;
                d_vbase <= p1; d_count <= p2; d_ibase <= p3; d_fmt <= fa[0];
                x_flags <= fb[2:0]; x_fmt <= fa[0]; x_comps <= ncomp;
                x_sx0 <= r_smin[15:0]; x_sy0 <= r_smin[31:16]; x_sx1 <= r_smax[15:0]; x_sy1 <= r_smax[31:16];
                x_cull <= r_cull[2:0]; x_pof <= r_pof; x_pou <= r_pou; x_fbw <= fb_w; x_fbh <= fb_h;
                x_state <= snap_cur;
                if (!frame_recs) begin frame_recs <= 1'b1; msaa <= r_fbcfg[0]; end
            end
            if (d_valid && d_ready) begin
                d_valid <= 1'b0;
                st <= S_RING;
            end
        end
        // ---------------------------------------------------------- clear
        S_CLEAR_WAIT: if (fin) go_fin(S_CLEAR_WAIT); else if (f_idle && s_idle && !d_valid) begin
            logic [15:0] x1, y1;
            x1 = (r_smax[15:0] < {4'd0, fb_w}) ? r_smax[15:0] : {4'd0, fb_w};
            y1 = (r_smax[31:16] < {4'd0, fb_h}) ? r_smax[31:16] : {4'd0, fb_h};
            if (x1 <= r_smin[15:0] || y1 <= r_smin[31:16])
                st <= S_RING;               // empty rectangle: nothing to bin
            else begin
                clr_x0 <= r_smin[11:0]; clr_y0 <= r_smin[27:16]; clr_x1 <= x1[11:0]; clr_y1 <= y1[11:0];
                clr_mask <= fa[2:0];
                after_snap <= S_CLEAR;
                st <= dirty ? S_SNAP : S_CLEAR;
                if (!frame_recs) begin frame_recs <= 1'b1; msaa <= r_fbcfg[0]; end
            end
        end
        S_CLEAR: begin
            if (!clr_valid) begin clr_valid <= 1'b1; clr_state <= snap_cur; end
            else if (clr_ready) begin clr_valid <= 1'b0; st <= S_RING; end
        end
        // ---------------------------------------------------------- frame end
        S_FE_WAIT: if (fin) go_fin(S_FE_WAIT); else if (f_idle && s_idle && b_idle && !d_valid && !clr_valid && !v_busy) begin
            fe_req <= 1'b1;
            st <= S_FE_TABLE;
        end
        S_FE_TABLE: if (fe_done) st <= S_FE_PREV;
        // the frame before must be done: the renderer and the descriptor are free again
        S_FE_PREV: if (fin) go_fin(S_FE_PREV); else if (!r_out) begin fe_held <= 1'b0; st <= S_FE_HOLD; end
        // its framebuffer off the screen (fb_hold is registered: a clock after the frame before
        // finished, it knows the base that frame puts on screen)
        S_FE_HOLD: if (!fb_hold) begin fb_waited <= fe_held; st <= S_FE_DESC; end else fe_held <= 1'b1;
        S_FE_DESC: if (wq_count <= 7'd48 && wd_count < 5'd15) begin
            wd_wr <= 1'b1; wd_din <= {8'd8, DESC[31:3]};
            sk <= '0;
            st <= S_FE_DESCW;
        end
        S_FE_DESCW: begin
            logic [63:0] w;
            case (sk[2:0])
                3'd0: w = {frame_no, 32'h4652_4D50};
                3'd1: w = {4'd0, fb_h, 4'd0, fb_w, fb_base};
                3'd2: w = {27'd0, ES2 && fe_load, ES2 && fe_keep, fe_offscreen, fe_discard, msaa, fb_stride};
                3'd3: w = {9'd0, tiles_y, 9'd0, tiles_x, table_base};
                3'd4: w = {ES2 ? depth_base : 32'd0, bin_base};
                3'd6: w = ES2 ? {cmap_color, cmap_addr} : 64'd0;
                default: w = 64'd0;
            endcase
            wq_wr <= 1'b1; wq_din <= {8'hFF, w};
            sk <= sk + RA'(1);
            if (sk == RA'(7)) st <= S_FE_RUN;
        end
        S_FE_RUN: if (writes_idle) begin   // the descriptor is in memory
            r_desc <= DESC; r_start <= 1'b1; r_out <= 1'b1;
            cmap_addr[0] <= 1'b0;            // FORGET is for one frame
            frame_no <= frame_no + 32'd1;
            // the next frame takes the other half of the heap, its snapshots from index 0
            heap <= !heap;
            bin_base <= heap ? heap_base : heap_base + {1'b0, bin_size[31:7], 6'd0};
            snap_idx <= 16'd0; dirty <= 1'b1; frame_recs <= 1'b0;
            st <= S_RING;
        end
        // ---------------------------------------------------------- fence
        S_FENCE_WAIT: if (fin) go_fin(S_FENCE_WAIT);
        else if (v_busy) ;
        else if (r_out) begin                // after the rendering frame
            if (fq_n != 3'd4) begin
                fq_a[2'(fq_h + 2'(fq_n))] <= p1; fq_v[2'(fq_h + 2'(fq_n))] <= p2;
                fq_n <= fq_n + 3'd1;
                st <= S_RING;
            end
        end else if (f_idle && s_idle && b_idle && !d_valid && !clr_valid && wq_count <= 7'd56 && wd_count < 5'd14) begin
            push_word(p1, {p2, p2}, p1[2] ? 8'hF0 : 8'h0F);
            st <= S_RING;
        end
        // ---------------------------------------------------------- a frame has finished rendering
        S_FIN: if (wq_count <= 7'd60 && wd_count < 5'd14) begin
            push_word(CTRL + 32'h08, {r_cycles, frames}, 8'hFF);
            st <= S_FIN_FENCE;
        end
        S_FIN_FENCE: if (fq_n == 3'd0) begin
            fin <= 1'b0;
            st <= ret;
        end else if (wq_count <= 7'd60 && wd_count < 5'd14) begin
            push_word(fq_a[fq_h], {fq_v[fq_h], fq_v[fq_h]}, fq_a[fq_h][2] ? 8'hF0 : 8'h0F);
            fq_h <= fq_h + 2'd1; fq_n <= fq_n - 3'd1;
        end
        // a frame end that renders nothing, then the new session (S_POLL_RX again, same poll words)
        S_DROP: if (f_idle && s_idle && b_idle && !d_valid && !clr_valid && !v_busy) begin
            fe_req <= 1'b1;
            st <= S_DROP_WAIT;
        end
        S_DROP_WAIT: if (fe_done) begin
            frame_recs <= 1'b0;
            st <= S_POLL_RX;
        end
        // room for the three status words: they may come right behind a snapshot that still waits for the port, and
        // would take the place of its words
        S_CAUGHT_UP: if (!rd_req && !rd_inflight && !m_rd && wq_count <= 7'd56 && wd_count < 5'd12) begin
            push_word(CTRL + 32'h18, {30'd0, bad_op, b_overflow, packets}, 8'hFF);
            st <= S_STAT;
        end
        S_STAT: begin
            push_word(CTRL + 32'h40, {st_held, st_underrun, st_stall}, 8'hFF);
            st <= S_ACK;
        end
        default: st <= S_WAIT;
        endcase
        // the rendering frame is done (its fences are the queue's)
        if (r_done && r_out) begin
            r_out <= 1'b0; fin <= 1'b1;
            frames <= frames + 32'd1;
        end
        // snapshot words arriving from the register file (three clocks after rf_ra)
        if (sv[2]) begin
            wq_wr <= 1'b1;
            wq_din <= {8'hFF, (snap_k2 < RA'(ES2 ? 28 : 24) || (ES2 && snap_k2 >= RA'(32) && snap_k2 < RA'(56))) ? rf_q : 64'd0};
        end
        if (rst) begin
            v_busy <= 1'b0; v_start <= 1'b0; v_we <= 1'b0;
            st <= S_INIT; armed <= 1'b0; session <= 1'b0; frames <= 32'd0; packets <= 32'd0; bad_op <= 1'b0;
            in_order <= 1'b0; alive <= 1'b0; analog_h <= 5'd0; analog_v <= 5'd0; wait_max <= 24'd0;
            analog_mix <= 2'd0; analog_set <= 1'b0; osd_hide <= 16'd0; hold_v <= 16'd0; hold_m <= 16'd0; scan_cfg <= 80'd0;
            ln_gen <= 8'd0; ln_cnt <= 6'd0; ln_pend <= 1'b0; ln_turn <= 1'b0;
            tmr <= 16'd0; rd_req <= 1'b0; d_valid <= 1'b0; clr_valid <= 1'b0; sk <= '0;
            frame_no <= 32'd1; sv <= 3'd0; rptr <= 20'd0; head <= 20'd0; tail <= 20'd0;
            heap <= 1'b0; r_out <= 1'b0; fin <= 1'b0; fq_h <= 2'd0; fq_n <= 3'd0; frame_recs <= 1'b0;
            rd_settle <= 2'd3;
            snap_cur <= 16'd0; snap_hi <= 1'b0;
            cmd_mask <= 20'd15; cmd_base <= 32'd0;
        end
    end
    // the read in flight belongs to the ring (not the poll); snapshot word index pipeline
    always_ff @(posedge clk) begin
        snap_k1 <= rf_ra; snap_k2 <= snap_k1;
        if (rst) rd_ring <= 1'b0;
        else if (m_rd && !m_busy) rd_ring <= (st != S_POLL && st != S_LINES);
    end
    assign str_we = (st == S_LINES) && m_dout_ready;
    assign str_wa = 10'd96 + 10'({ln_cnt, pk});
    assign str_wd = m_dout[7:0];
endmodule
