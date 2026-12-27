// input_bridge.sv - Keyboard, mouse and joystick for the programs on the ARM
// (doc/CORE.md §6)
//
// MiSTer's main program takes every input device for itself and passes
// keyboard, mouse and joystick on to the core through hps_io; a Linux program
// beside it sees none of them. The bridge writes each hps_io event into a ring
// in the control block, which the program reads from DDR:
//
//   +0x2000 core  [31:0] events written (n)
//   +0x2800 core  256 entries; event i at +0x2800 + 8 * (i mod 256):
//                 [63:48] i mod 65536, [47:44] type, [31:0] payload
//
// Types: 1 key (ps2_key[9:0]), 2 mouse packet ({wheel, ps2_mouse[23:0]}),
// 3 joystick 0 buttons, 4 joystick 0 sticks ({right, left}); from identity level 20 (core 1.6.0) MiSTer's
// pads 1 to 5 (players 2 to 6) as the framework passes them on, an event each (pad_ev: [36] toggles,
// [35:32] the type, [31:0] the payload): 3 + 2 p a pad's buttons (5 to 13), 4 + 2 p one of its sticks
// (6 to 14: [7:0] x, [15:8] y, [16] 1 the right one). An event writes
// its entry and then the count, through the port the bridge shares with the
// scanout (which only reads): a write starts only while the scanout has no
// read waiting, and holds it off until both are accepted.
//
// The bridge also writes core_top's display word whenever it gives a new one
// (every HDMI blank, or scanout field), after any event waiting:
//
//   +0x2008 core  [15:0] blanks or fields counted, [16] 1: HDMI, 0: the scanout, [17] the
//                 output stage waits for frames when asked (core_top.sv, hdmi_waits), [18] it
//                 is asked to now (waiting is on), [63:32] the framebuffer that screen took at it
//
// and hps_io's status (the OSD's options, O[63:0]) after reset and whenever it changes, after
// any event or display word waiting: a program reads its game's own OSD lines there.
//
//   +0x2010 core  [63:0] status[63:0]
//
// and, the same way, a word with a bit flipped each time that bit of the status rose: an OSD line
// that only pulses its bit (main's T and R lines set the bit and clear it again within microseconds,
// too short for a program that polls the status word) leaves its mark here (identity level 17,
// core 1.3.0: Pinedra Collection's line in the games' OSD, doc/CORE.md §6):
//
//   +0x2018 core  [63:0] status bit i rose an odd number of times since reset (bit i)
//
// hps_io's outputs are registered here first (they come from the framework's
// corner of the die); an event is noticed one clock later.

module input_bridge #(
    parameter logic [31:0] CTRL = 32'h3100_0000
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [10:0] ps2_key,             // [10] toggles per event
    input  logic [24:0] ps2_mouse,           // [24] toggles per packet
    input  logic [15:0] ps2_mouse_ext,
    input  logic [31:0] joy,
    input  logic [15:0] joy_l, joy_r,
    input  logic [36:0] pad_ev,              // pads 1 to 5's events (core 1.6.0), held until the next
    input  logic        disp_new,            // pulse: a new display word
    input  logic [50:0] disp_word,           // {base, waiting on, the output waits, screen, count}
    input  logic [63:0] status,              // hps_io's
    input  logic [191:0] dbg_word,           // the core's state, written at +0x2020, +0x2028, +0x2030 after each display word
    input  logic        fld_new,             // pulse: the scanout took a field (doc/CORE.md +0x2038)
    input  logic [41:0] fld_word,            // {the framebuffer it took, the lower lines' field begins, interlaced, count}
    output logic        m_we,
    output logic [28:0] m_addr,
    output logic [63:0] m_din,
    input  logic        m_busy,
    input  logic        port_rd              // the scanout's read request
);
    localparam logic [28:0] COUNT = 29'((CTRL + 32'h2000) >> 3);
    localparam logic [28:0] RING  = 29'((CTRL + 32'h2800) >> 3);
    localparam logic [28:0] DISP  = 29'((CTRL + 32'h2008) >> 3);
    localparam logic [28:0] STAT  = 29'((CTRL + 32'h2010) >> 3);
    localparam logic [28:0] TRIG  = 29'((CTRL + 32'h2018) >> 3);
    localparam logic [28:0] DBGW  = 29'((CTRL + 32'h2020) >> 3);

    logic [10:0] k_in;
    logic [24:0] m_in;
    logic [7:0]  x_in;
    logic [31:0] j_in, a_in;
    logic [36:0] e_in;
    logic        k_last, m_last, e_last;
    logic        e_pend;                     // a pad's event noticed, not yet in the queue (e_in holds it)
    logic [31:0] j_last, a_last;
    always_ff @(posedge clk) begin
        k_in <= ps2_key; m_in <= ps2_mouse; x_in <= ps2_mouse_ext[7:0]; j_in <= joy; a_in <= {joy_r, joy_l};
        e_in <= pad_ev;
    end

    // one event a clock into the queue: key, mouse, buttons, sticks, then another pad's event, in that
    // order
    logic        q_wr, q_pop, q_v;
    logic [35:0] q_din, q_dout;
    logic [4:0]  q_count;
    sync_fifo #(.W(36), .DEPTH(16)) u_q (.clk, .rst, .wr(q_wr), .din(q_din), .pop(q_pop),
        .dout(q_dout), .dvalid(q_v), .count(q_count));

    logic armed;                             // the inputs' values after reset are not events
    always_ff @(posedge clk) begin
        q_wr <= 1'b0;
        if (!armed) begin
            k_last <= k_in[10]; m_last <= m_in[24]; j_last <= j_in; a_last <= a_in;
            e_last <= e_in[36]; e_pend <= 1'b0;
            armed <= 1'b1;
        end else if (q_count < 5'd14) begin
            if (k_in[10] != k_last) begin
                k_last <= k_in[10];
                q_wr <= 1'b1; q_din <= {4'd1, 22'd0, k_in[9:0]};
            end else if (m_in[24] != m_last) begin
                m_last <= m_in[24];
                q_wr <= 1'b1; q_din <= {4'd2, x_in[7:0], m_in[23:0]};
            end else if (j_in != j_last) begin
                j_last <= j_in;
                q_wr <= 1'b1; q_din <= {4'd3, j_in};
            end else if (a_in != a_last) begin
                a_last <= a_in;
                q_wr <= 1'b1; q_din <= {4'd4, a_in};
            end else if (e_pend) begin
                e_pend <= 1'b0;
                q_wr <= 1'b1; q_din <= e_in[35:0];
            end
        end
        // (after the queue's turn: a new event's flag wins over the old one's write in the same clock)
        if (armed && e_in[36] != e_last) begin
            e_last <= e_in[36];
            e_pend <= 1'b1;
        end
        if (rst) begin armed <= 1'b0; q_wr <= 1'b0; e_pend <= 1'b0; end
    end

    // the newest display word, until it is written
    logic        dp, dwr;                    // a word to write; the write in flight is the display word
    logic [50:0] dw;
    logic        xp, xwr;                    // the debug words to write, one in flight
    logic [1:0]  xk;                         // which of the three
    logic        fp, fwr;                    // the scanout's field word to write; its write in flight
    logic [41:0] fw;
    always_ff @(posedge clk) begin
        if (disp_new) begin dp <= 1'b1; dw <= disp_word; end
        else if (m_we && !m_busy && dwr) dp <= 1'b0;
        if (m_we && !m_busy && dwr) begin xp <= 1'b1; xk <= 2'd0; end
        else if (m_we && !m_busy && xwr) begin xp <= xk != 2'd2; xk <= xk + 2'd1; end
        if (fld_new) begin fp <= 1'b1; fw <= fld_word; end
        else if (m_we && !m_busy && fwr) fp <= 1'b0;
        if (rst) begin dp <= 1'b0; xp <= 1'b0; fp <= 1'b0; end
    end

    // the status word: written once after reset, then whenever it differs from the one written
    logic [63:0] s_in, s_put;
    logic        s_first, swr;               // the write in flight is the status word
    always_ff @(posedge clk) begin
        s_in <= status;
        if (m_we && !m_busy && swr) begin s_put <= m_din; s_first <= 1'b0; end
        if (rst) s_first <= 1'b1;
    end
    wire s_pend = s_first || s_in != s_put;

    // the trigger word: a status bit's rise flips its bit (not the values the status has after
    // reset: armed is set one clock after s_prev took them); written like the status word
    logic [63:0] s_prev, tg, t_put;
    logic        t_first, twr;               // the write in flight is the trigger word
    always_ff @(posedge clk) begin
        s_prev <= s_in;
        if (armed) tg <= tg ^ (s_in & ~s_prev);
        if (m_we && !m_busy && twr) begin t_put <= m_din; t_first <= 1'b0; end
        if (rst) begin tg <= 64'd0; t_first <= 1'b1; end
    end
    wire t_pend = t_first || tg != t_put;

    // the writes: the entry, then the count; or the display word; or the status word; or the
    // trigger word
    logic [31:0] n;
    logic        second;
    assign q_pop = m_we && !m_busy && second && !dwr && !swr && !twr && !xwr && !fwr;
    always_ff @(posedge clk) begin
        if (m_we) begin
            if (!m_busy) begin
                if (dwr || swr || twr || xwr || fwr) begin
                    m_we <= 1'b0; dwr <= 1'b0; swr <= 1'b0; twr <= 1'b0; xwr <= 1'b0; fwr <= 1'b0;
                end else if (!second) begin
                    m_addr <= COUNT; m_din <= {32'd0, n + 32'd1};
                    second <= 1'b1;
                end else begin
                    m_we <= 1'b0; n <= n + 32'd1;
                end
            end
        end else if (q_v && !q_pop && !port_rd) begin
            m_we <= 1'b1; second <= 1'b0; dwr <= 1'b0; swr <= 1'b0; twr <= 1'b0; xwr <= 1'b0; fwr <= 1'b0;
            m_addr <= RING + {21'd0, n[7:0]};
            m_din <= {n[15:0], q_dout[35:32], 12'd0, q_dout[31:0]};
        end else if (dp && !port_rd) begin
            m_we <= 1'b1; dwr <= 1'b1;
            m_addr <= DISP; m_din <= {dw[50:19], 13'd0, dw[18:0]};
        end else if (s_pend && !port_rd) begin
            m_we <= 1'b1; swr <= 1'b1;
            m_addr <= STAT; m_din <= s_in;
        end else if (t_pend && !port_rd) begin
            m_we <= 1'b1; twr <= 1'b1;
            m_addr <= TRIG; m_din <= tg;
        end else if (fp && !port_rd) begin
            // the scanout's field: [63:32] the framebuffer it took, [17] the lower lines' field begins, [16] the mode
            // is interlaced, [7:0] its takes counted
            m_we <= 1'b1; fwr <= 1'b1;
            m_addr <= DBGW + 29'd3; m_din <= {fw[41:10], 14'd0, fw[9:8], 8'd0, fw[7:0]};
        end else if (xp && !port_rd) begin
            m_we <= 1'b1; xwr <= 1'b1;
            m_addr <= DBGW + {27'd0, xk}; m_din <= dbg_word[64 * xk +: 64];
        end
        if (rst) begin m_we <= 1'b0; dwr <= 1'b0; swr <= 1'b0; twr <= 1'b0; xwr <= 1'b0; fwr <= 1'b0; n <= 32'd0; end
    end
endmodule
