// ctl_core.sv - The control commands that reach the core
// (doc/FRAMEWORK_INTERFACE.md sections 3, 7, 13.4, 13.5 and 23)
//
// What main passes on to the core and asks about it. Here the whole first word of a control
// transaction is the command. Unknown commands are left alone and answered 0 (the same
// transaction reaches ctl_system.sv, and the two answers are OR-ed).
//
// Inputs for the core, in the forms rtl/core/input_bridge.sv takes:
//
//   0x02  pad 0's buttons, 32 bits in two words
//   0x03, 0x10 to 0x13  pads 1 to 5's buttons (core 1.6.0: up to six players), the same words: an
//         event each (pad_ev, below) at the transaction's end, the high word 0 when main sent the low
//         one alone (it sends both once any pad has had a button above bit 15, and from then on)
//   0x04  mouse: three words carry a PS/2 packet in their low bytes, wheel and further buttons
//         in their high bytes. `mouse` [24] toggles when the transaction ends, with all three
//         words there and none of them saying "ignore" (high byte 0xFF); the other bits and
//         mouse_ext hold that packet then, and are not to be read at any other time.
//   0x05  keyboard: each word is a byte of a PS/2 scan code sequence. When the transaction
//         ends, its last bytes are one event: `key` [7:0] the code, [8] it came with 0xE0,
//         [9] pressed (no 0xF0 before it), and [10] toggles. Two keys have sequences of their
//         own: Print Screen's release ends E0 F0 7C E0 F0 12 and is 0x7C, extended, released
//         (its press, ending E0 12 E0 7C, needs no rule); Pause comes whole when it is pressed,
//         ending F0 14 F0 77, and is 0x77, extended, pressed (it has no release). A word with
//         the high byte 0xFF makes the whole transaction count for nothing, as with the mouse.
//   0x1A, 0x3D  left and right stick (W1's low nibble names the pad, W2 is {y, x}): pad 0's held in
//         stick_l and stick_r; pads 1 to 5's an event each, at W2; other numbers (main's paddles and
//         spinners) none
//
// pad_ev, pads 1 to 5 (MiSTer's players 2 to 6): [36] toggles per event, [35:32] its type in the
// core's input ring (doc/CORE.md section 6), [31:0] its payload; held until the next event, which
// comes a transaction later at the soonest (the bridge takes one within a few clocks). No state per
// pad: buttons type 3 + 2 p (5, 7, 9, 11, 13) with the 32 button bits, a stick type 4 + 2 p (6 to
// 14) with [7:0] x, [15:8] y, [16] 1 the right stick. A word that says "ignore" (high byte 0xFF)
// does not hold back a pad's event, as it does the mouse's and the keyboard's: a stick's y of -1 is
// such a byte.
//
// The options (section 7): `opt`, 128 bits, 0 until main writes it (0x1E, a word at a time).
// The core may replace its bits 63:0 (section 23.2: opt_set for one clock, with opt_new);
// bits 127:64 keep what they hold, a word main writes there in that very clock included. Each
// request counts once in the answer to 0x29's command word (4 bits, round and round), and the
// word itself is in the answers to its parameters. Whoever writes last wins; a request and a
// word of main's in bits 63:0 in the same clock: the request.
//
// The configuration string (0x14): each parameter word is answered with the next character
// of conf_rom.sv, 0 beyond its 1024.
//
// The video measurements (0x23, 3.1): the eighteen words of `vmeas` as they are, W1 in
// [15:0]. They come from other clocks and change only when the video does; whoever makes
// them keeps each steady while main reads.
//
// The menu lines the core hides (0x2E, section 23.1): each parameter word is answered with
// `osd_hide` as it is when the word comes; the command word itself with 0.
//
// Fixed answers, to the command word: what the framework has, by the parameters below, whose
// defaults are what Pinedra's core answers today (13.5). To 0x1F's parameters 0x40 ("the
// keyboard's LEDs are left alone"). No info box, no rumble, no disk images: 0.
//
// `rst` as in main_link.sv: not the core's reset.

module ctl_core #(
    parameter logic [7:0] ANS_SCALER  = 8'h42,       // 0x2B: [1:0] 2 the table as address and value pairs, [2] 0 64 phases
                                                     // in 128ths, [5:4] no scanline setting, [6] the core shows a framebuffer
                                                     // (0x46 until 2026-11-24, section 24.2)
    parameter logic       ANS_LFB     = 1'b1,        // 0x2F: main's linear framebuffer can be shown
    parameter logic       ANS_GAMMA   = 1'b0,        // 0x32: the video goes through a gamma table
    parameter logic       ANS_AFILTER = 1'b1,        // 0x39: the audio filter can be set
    parameter logic       ANS_MASK    = 1'b1,        // 0x3E: there is a shadow mask
    parameter             STR_HEX     = "cfgstr.hex" // simulation: the string's file
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         ctl_stb,
    input  logic         str_we,                     // a program's OSD lines: a character for the string
    input  logic [9:0]   str_wa,
    input  logic [7:0]   str_wd,
    input  logic [15:0]  ctl_cmd,
    input  logic [10:0]  ctl_idx,
    input  logic [15:0]  ctl_word,
    input  logic         ctl_end,
    output logic [15:0]  ans,

    output logic [10:0]  key,
    output logic [24:0]  mouse,
    output logic [15:0]  mouse_ext,                  // [7:0] the wheel, [15:8] further buttons
    output logic [31:0]  pad,
    output logic [15:0]  stick_l, stick_r,           // x in the low byte, y in the high byte
    output logic [36:0]  pad_ev,                     // pads 1 to 5's events (above)

    output logic [127:0] opt,
    input  logic         opt_set,                    // the core takes the option word's bits 63:0 (23.2)
    input  logic [63:0]  opt_new,                    // with these, in opt_set's clock
    input  logic [15:0]  osd_hide,                   // the menu lines the core hides (0x2E, 23.1)

    input  logic [287:0] vmeas
);
    wire [15:0] w = ctl_word;

    logic       skip;                                // a word of this transaction said "ignore"
    logic       m_all;                               // the mouse packet's third word is there
    logic       k_any;                               // a keyboard byte is there
    logic [7:0] k0, k1, k2, k3;                      // the last four bytes, k0 the latest
    logic [3:0] pad_n;                               // the pad a stick command names
    logic [31:0] pw;                                 // a pad's buttons (pads 1 to 5), as they come
    logic        pw_got;                             // their low word is there
    logic [3:0] opt_n;
    logic       str;                                 // the answer is the string's character
    logic [15:0] fix;                                // any other answer

    // the string: character idx - 1, two clocks after the address
    logic [7:0] ch;
    conf_rom #(.HEX(STR_HEX)) u_str (.clk, .addr(ctl_idx[9:0] - 10'd1), .q(ch), .we(str_we), .wa(str_wa), .wd(str_wd));

    wire [2:0] oi = 3'(ctl_idx[3:0] - 4'd1);         // the option word's word for idx 1 to 8
    wire [4:0] vi = ctl_idx[4:0] - 5'd1;             // the measurement for idx 1 to 18
    wire       o_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd8;
    wire       v_rng = ctl_idx >= 11'd1 && ctl_idx <= 11'd18;
    wire [511:0] vm = {224'd0, vmeas};

    always_ff @(posedge clk) begin
        if (ctl_stb) begin
            fix <= 16'd0;
            str <= 1'b0;
            if (ctl_idx == 11'd0) begin
                skip  <= 1'b0;
                m_all <= 1'b0;
                k_any <= 1'b0;
                k0 <= 8'd0; k1 <= 8'd0; k2 <= 8'd0; k3 <= 8'd0;
                pw <= 32'd0;
                pw_got <= 1'b0;
            end else if (w[15:8] == 8'hFF)
                skip <= 1'b1;

            case (ctl_cmd)
            16'h0002: begin
                if (ctl_idx == 11'd1) pad[15:0]  <= w;
                if (ctl_idx == 11'd2) pad[31:16] <= w;
            end
            16'h0003, 16'h0010, 16'h0011, 16'h0012, 16'h0013: begin
                if (ctl_idx == 11'd1) begin pw[15:0] <= w; pw_got <= 1'b1; end
                if (ctl_idx == 11'd2) pw[31:16] <= w;
            end
            16'h0004: case (ctl_idx)
                11'd1: begin mouse[7:0]   <= w[7:0]; mouse_ext[7:0]   <= {w[14], w[14:8]}; end
                11'd2: begin mouse[15:8]  <= w[7:0]; mouse_ext[11:8]  <= w[11:8]; end
                11'd3: begin mouse[23:16] <= w[7:0]; mouse_ext[15:12] <= w[11:8]; m_all <= 1'b1; end
                default: ;
                endcase
            16'h0005: if (ctl_idx != 11'd0) begin
                k0 <= w[7:0];
                k1 <= k0;
                k2 <= k1;
                k3 <= k2;
                k_any <= 1'b1;
            end
            16'h0014: str <= ctl_idx >= 11'd1 && ctl_idx <= 11'd1024;
            16'h001A, 16'h003D: begin
                if (ctl_idx == 11'd1) pad_n <= w[3:0];
                if (ctl_idx == 11'd2 && pad_n == 4'd0) begin
                    if (ctl_cmd[5]) stick_r <= w;            // 0x3D
                    else            stick_l <= w;            // 0x1A
                end
                if (ctl_idx == 11'd2 && pad_n >= 4'd1 && pad_n <= 4'd5)
                    pad_ev <= {~pad_ev[36], 4'(4'd4 + {pad_n[2:0], 1'b0}), 15'd0, ctl_cmd[5], w};
            end
            16'h001E: if (o_rng) opt[{oi, 4'd0} +: 16] <= w;
            16'h001F: if (ctl_idx != 11'd0) fix <= 16'h0040;
            16'h0023: if (v_rng) fix <= vm[{vi, 4'd0} +: 16];
            16'h0029: begin
                if (ctl_idx == 11'd0) fix <= {12'h00A, opt_n};
                if (o_rng) fix <= opt[{oi, 4'd0} +: 16];
            end
            16'h002E: if (ctl_idx != 11'd0) fix <= osd_hide;
            16'h002B: if (ctl_idx == 11'd0) fix <= {8'd0, ANS_SCALER};
            16'h002F: if (ctl_idx == 11'd0) fix <= {15'd0, ANS_LFB};
            16'h0032: if (ctl_idx == 11'd0) fix <= {15'd0, ANS_GAMMA};
            16'h0039: if (ctl_idx == 11'd0) fix <= {15'd0, ANS_AFILTER};
            16'h003E: if (ctl_idx == 11'd0) fix <= {15'd0, ANS_MASK};
            default: ;
            endcase
        end

        if (ctl_end && !skip) begin
            if (ctl_cmd == 16'h0004 && m_all) mouse[24] <= ~mouse[24];
            if (ctl_cmd == 16'h0005 && k_any) begin
                key[7:0] <= k0;
                key[8]   <= k1 == 8'hE0 || (k1 == 8'hF0 && k2 == 8'hE0);
                key[9]   <= k1 != 8'hF0;
                if ({k3, k2, k1, k0} == 32'h7CE0F012) key[7:0] <= 8'h7C;                 // Print Screen up
                if ({k3, k2, k1, k0} == 32'hF014F077) key[9:8] <= 2'b11;                 // Pause
                key[10]  <= ~key[10];
            end
        end

        // pads 1 to 5's buttons at the transaction's end (0x03: pad 1, type 5; 0x10 to 0x13: pads 2 to 5,
        // types 7 to 13)
        if (ctl_end && pw_got && (ctl_cmd == 16'h0003 || ctl_cmd[15:2] == 14'h0004))
            pad_ev <= {~pad_ev[36], ctl_cmd[4] ? 4'(4'd7 + {ctl_cmd[1:0], 1'b0}) : 4'd5, pw};

        if (opt_set) begin                           // after main's 0x1E above: this wins in bits 63:0
            opt[63:0] <= opt_new;
            opt_n     <= opt_n + 4'd1;
        end

        ans <= str ? {8'd0, ch} : fix;

        if (rst) begin
            key <= 11'd0;
            mouse <= 25'd0;
            mouse_ext <= 16'd0;
            pad <= 32'd0;
            stick_l <= 16'd0; stick_r <= 16'd0;
            pad_ev <= 37'd0;
            pw_got <= 1'b0;
            opt <= 128'd0;
            opt_n <= 4'd0;
            str <= 1'b0;
        end
    end
endmodule
