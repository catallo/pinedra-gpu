// ctl_system.sv - The control commands that set the framework itself
// (doc/FRAMEWORK_INTERFACE.md section 2)
//
// Main's settings for the video and audio outputs and the board, and its questions about the
// picture. The command is the low byte of a control transaction's first word (main_link's
// ctl_cmd); what this part does not know it leaves alone and answers 0, since the same
// transaction reaches the core's part (ctl_core.sv) and the two answers are OR-ed.
//
//   0x01  the configuration word (2.1): `cfg`, and `cfg_set` for one clock
//   0x20  the HDMI mode (2.2): the timing in vm_*, vm_start at its second word (a PLL write
//         still pending is dropped), vm_done once the timing is whole (its ninth parameter,
//         which is also the PLL's first address and carries "low latency" in bit 15), and every
//         complete group of three words after the timing as one write for the pixel clock's
//         PLL: pll_wr with pll_addr, pll_data. Answers 1 to the command word (section 18.1):
//         "this output repeats pixels", and not "it does main's own variable refresh".
//   0x25  the LEDs main takes over and their state
//   0x26  the volume: 31 (mute) until main sets it
//   0x27, 0x37  the picture's height and width on HDMI, "free scale"
//   0x2A  the scaler's filter tables (section 24.3): address and value words in pairs, each pair
//         one write of the tables' logic memory (t_we for a clock with t_wa, t_wd); an address
//         of 512 or more is not written. At power-up (the end of `rst`) both tables are written
//         with nearest-pixel weights first: 512 clocks, one entry a clock.
//   0x2B  the scaler's filter choice
//   0x2F  main's linear framebuffer (2.3). lfb_busy is 1 from its first parameter to the
//         transaction's end: its values belong together only while it is 0.
//   0x30  wait for vertical sync: `hold` keeps main_link's acknowledge back until HDMI's
//         vertical sync next rises, and no longer than VS_WAIT_MAX clocks (an output without
//         a clock must not stop main for good)
//   0x40  the core's framebuffer (2.5): a checksum to the command word, then its description
//   0x41  colour for composite and S-Video screens (section 19, yc_enc.sv): P0's three bits in
//         yc_p0 (the encoder on, composite, PAL's rules), the carrier's phase increment of 40
//         bits from P1 to P3 in yc_inc, the burst's place of 17 bits from P4 and P5 in yc_bst.
//         Each word is taken as it comes and the others stay: main's short form, P0 = 0 alone,
//         switches the encoder off and keeps the rest. P6 bit 0 in yc_sub: the carrier itself on
//         the vertical sync pin, for a board with an encoder of its own (section 32).
//   0x3E  the shadow mask (section 24.5): each word by its bits 15:13, 0 the settings (mk_on,
//         mk_turn, mk_dbl from bits 3, 2, 1), 1 the cell's last row, 2 its last column (bits
//         3:0), 3 an entry (bits 10:0): the transaction's n-th entry word (from 0) is written at
//         n (row n / 16, column n mod 16; m_we for a clock with m_wa, m_wd), the 257th and those
//         after it nowhere. The mask is off after `rst`.
//   0x42  0x100 + the core's vertical syncs counted, 8 bits
//
// Accepted and ignored: 0x38, 0x39, 0x3A.
//
// The mode's timing and the framebuffer's values change a word at a time; whoever uses them
// takes them when the mode is switched (section 8) or while lfb_busy is 0.
//
// `rst` as in main_link.sv: not the core's reset. Main does not send its settings again after
// a reset of the core.

module ctl_system #(
    parameter int VS_WAIT_MAX = 8_388_608            // 84 ms at 100 MHz
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        ctl_stb,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] ctl_cmd,                     // the low byte counts here
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [10:0] ctl_idx,
    input  logic [15:0] ctl_word,
    input  logic        ctl_end,
    output logic [15:0] ans,
    output logic        hold,

    output logic [15:0] cfg,
    output logic        cfg_set,

    output logic [11:0] vm_w, vm_hfp, vm_hs, vm_hbp,
    output logic [11:0] vm_h, vm_vfp, vm_vs, vm_vbp,
    output logic        vm_rep, vm_vrr,              // pixel repetition, variable refresh rate
    output logic        vm_hpol, vm_vpol,
    output logic        vm_lowlat,
    output logic        vm_start, vm_done,
    output logic        pll_wr,
    output logic [5:0]  pll_addr,
    output logic [31:0] pll_data,

    output logic [7:0]  led_take, led_state,
    output logic [4:0]  volume,
    output logic [11:0] set_w, set_h,
    output logic        free_scale,
    output logic [2:0]  filter,
    output logic        t_we,                        // a write of the filter tables (vid_scale.sv)
    output logic [8:0]  t_wa,
    output logic [9:0]  t_wd,
    output logic        mk_on, mk_turn, mk_dbl,      // the shadow mask (vid_mask.sv)
    output logic [3:0]  mk_rows, mk_cols,            // its cell's last row and column
    output logic        m_we,                        // a write of its cell
    output logic [7:0]  m_wa,
    output logic [10:0] m_wd,

    output logic        lfb_en, lfb_flt,
    output logic [5:0]  lfb_fmt,
    output logic [31:0] lfb_base,
    output logic [11:0] lfb_w, lfb_h,
    output logic [11:0] lfb_l, lfb_r, lfb_t, lfb_b,  // the borders
    output logic [13:0] lfb_stride,
    output logic        lfb_busy,

    output logic [2:0]  yc_p0,                       // [0] the colour encoder on, [1] composite, [2] PAL's rules
    output logic [39:0] yc_inc,                      // the carrier's phase increment a video clock
    output logic [16:0] yc_bst,                      // the burst's place: [16:10] its first clock, [9:0] its last
    output logic        yc_sub,                      // the carrier on the vertical sync pin (section 32)

    input  logic        fb_en,                       // the core shows a framebuffer of its own
    input  logic [5:0]  fb_fmt,
    input  logic [11:0] fb_w, fb_h,
    input  logic [31:0] fb_base,
    input  logic [13:0] fb_stride,
    input  logic [11:0] ar_x, ar_y,                  // the picture's aspect ratio
    input  logic        ar_px,                       // "a size in pixels, not a ratio"

    input  logic        core_vs,                     // the core's vertical sync
    input  logic        hdmi_vs                      // HDMI's, any clock
);
    wire [7:0]  cmd = ctl_cmd[7:0];
    wire [15:0] w   = ctl_word;

    // the checksum main asks for often: it fetches the rest when this changes
    logic [7:0] sum;
    always_ff @(posedge clk)
        sum <= {lfb_en, fb_en, fb_fmt}
             ^ fb_w[7:0] ^ {4'd0, fb_w[11:8]} ^ fb_h[7:0] ^ {4'd0, fb_h[11:8]}
             ^ ar_x[7:0] ^ {4'd0, ar_x[11:8]} ^ ar_y[7:0] ^ {4'd0, ar_y[11:8]}
             ^ {7'd0, ar_px};

    localparam int WB = $clog2(VS_WAIT_MAX + 1);
    logic [WB-1:0] wait_n;
    logic [2:0]    hv, cv;                           // the two vertical syncs, brought in
    logic [7:0]    vs_n;
    logic [1:0]    pll_ph;                           // which word of a PLL group comes next
    logic [15:0]   pll_lo;
    logic [15:0]   ta;                               // 0x2A: the address of the pair under way
    logic [8:0]    m_n;                              // 0x3E: the entries so far in the transaction
    logic          ti_on;                            // the tables' first content is being written
    logic [8:0]    ti_n;

    initial volume = 5'd31;

    always_ff @(posedge clk) begin
        cfg_set  <= 1'b0;
        vm_start <= 1'b0;
        vm_done  <= 1'b0;
        pll_wr   <= 1'b0;
        t_we     <= 1'b0;
        m_we     <= 1'b0;

        // the tables at power-up: nearest pixels, 128 at tap 1 in phases 0 to 31 and at tap 2
        // in phases 32 to 63, 0 elsewhere (both tables)
        if (ti_on) begin
            t_we  <= 1'b1;
            t_wa  <= ti_n;
            t_wd  <= ((ti_n[1:0] == 2'd1 && !ti_n[7]) || (ti_n[1:0] == 2'd2 && ti_n[7])) ? 10'd128 : 10'd0;
            ti_n  <= ti_n + 9'd1;
            if (ti_n == 9'd511) ti_on <= 1'b0;
        end

        cv <= {cv[1:0], core_vs};
        if (cv[1] && !cv[2]) vs_n <= vs_n + 8'd1;

        hv <= {hv[1:0], hdmi_vs};
        if (hold) wait_n <= wait_n + 1'b1;
        if ((hv[1] && !hv[2]) || wait_n == WB'(VS_WAIT_MAX - 1)) hold <= 1'b0;

        if (ctl_stb) begin
            ans <= 16'd0;
            if (ctl_idx == 11'd0) pll_ph <= 2'd0;
            case (cmd)
            8'h01: if (ctl_idx == 11'd1) begin
                cfg     <= w;
                cfg_set <= 1'b1;
            end
            8'h20: begin
                case (ctl_idx)
                // bit 0: the output repeats pixels. Bit 1 would say that it does main's own
                // variable refresh, and it does not: with that bit and MiSTer.ini's variable
                // refresh on, main lengthens the front porch itself, sets P0's bit 14 and expects
                // the output to cut the porch short. Ours plays every front porch in full and
                // waits only when the core asks (section 17), so every frame would come at the
                // lowest rate. Answered 1, main sends the mode as it is (section 18.1). P0's bit
                // 14 is kept in vm_vrr and used by nothing.
                11'd0: ans <= 16'd1;
                11'd1: begin vm_w <= w[11:0]; vm_rep <= w[15]; vm_vrr <= w[14]; end
                11'd2: begin vm_hfp <= w[11:0]; vm_start <= 1'b1; end
                11'd3: begin vm_hs <= w[11:0]; vm_hpol <= w[15]; end
                11'd4: vm_hbp <= w[11:0];
                11'd5: vm_h <= w[11:0];
                11'd6: vm_vfp <= w[11:0];
                11'd7: begin vm_vs <= w[11:0]; vm_vpol <= w[15]; end
                11'd8: vm_vbp <= w[11:0];
                11'd9: begin vm_lowlat <= w[15]; vm_done <= 1'b1; end
                default: ;
                endcase
                if (ctl_idx >= 11'd9) begin
                    case (pll_ph)
                    2'd0: pll_addr <= w[5:0];
                    2'd1: pll_lo <= w;
                    default: begin
                        pll_data <= {w, pll_lo};
                        pll_wr   <= 1'b1;
                    end
                    endcase
                    pll_ph <= (pll_ph == 2'd2) ? 2'd0 : pll_ph + 2'd1;
                end
            end
            8'h25: if (ctl_idx == 11'd1) begin
                led_take  <= w[15:8];
                led_state <= w[7:0];
            end
            8'h26: if (ctl_idx == 11'd1) volume <= w[4:0];
            8'h27: if (ctl_idx == 11'd1) set_h <= w[11:0];
            8'h2A: if (ctl_idx != 11'd0) begin
                if (ctl_idx[0])
                    ta <= w;
                else if (ta < 16'd512 && !ti_on) begin
                    t_we <= 1'b1;
                    t_wa <= ta[8:0];
                    t_wd <= w[9:0];
                end
            end
            8'h2B: if (ctl_idx == 11'd1) filter <= w[2:0];
            8'h2F: begin
                if (ctl_idx != 11'd0) lfb_busy <= 1'b1;
                case (ctl_idx)
                11'd1: begin lfb_en <= w[15]; lfb_flt <= w[14]; lfb_fmt <= w[5:0]; end
                11'd2: lfb_base[15:0]  <= w;
                11'd3: lfb_base[31:16] <= w;
                11'd4: lfb_w <= w[11:0];
                11'd5: lfb_h <= w[11:0];
                11'd6: lfb_l <= w[11:0];
                11'd7: lfb_r <= w[11:0];
                11'd8: lfb_t <= w[11:0];
                11'd9: lfb_b <= w[11:0];
                11'd10: lfb_stride <= w[13:0];
                default: ;
                endcase
            end
            8'h30: if (ctl_idx == 11'd0) begin
                hold   <= 1'b1;
                wait_n <= '0;
            end
            8'h37: if (ctl_idx == 11'd1) begin
                set_w      <= w[11:0];
                free_scale <= w[15];
            end
            8'h40: case (ctl_idx)
                11'd0: ans <= {8'd0, sum};
                11'd1: ans <= {3'd0, ar_px, ar_x};
                11'd2: ans <= {3'd0, ar_px, ar_y};
                11'd3: ans <= {8'd0, lfb_en, fb_en, fb_fmt};
                11'd4: ans <= {4'd0, fb_w};
                11'd5: ans <= {4'd0, fb_h};
                11'd6: ans <= fb_base[15:0];
                11'd7: ans <= fb_base[31:16];
                11'd8: ans <= {2'd0, fb_stride};
                default: ;
                endcase
            8'h41: case (ctl_idx)
                11'd1: yc_p0 <= w[2:0];
                11'd2: yc_inc[15:0]  <= w;
                11'd3: yc_inc[31:16] <= w;
                11'd4: yc_inc[39:32] <= w[7:0];
                11'd5: yc_bst[15:0]  <= w;
                11'd6: yc_bst[16]    <= w[0];
                11'd7: yc_sub        <= w[0];
                default: ;
                endcase
            8'h3E: begin
                if (ctl_idx == 11'd0) m_n <= 9'd0;
                else case (w[15:13])
                    3'd0: begin mk_on <= w[3]; mk_turn <= w[2]; mk_dbl <= w[1]; end
                    3'd1: mk_rows <= w[3:0];
                    3'd2: mk_cols <= w[3:0];
                    3'd3: begin
                        if (!m_n[8]) begin
                            m_we <= 1'b1;
                            m_wa <= m_n[7:0];
                            m_wd <= w[10:0];
                        end
                        if (!m_n[8]) m_n <= m_n + 9'd1;
                    end
                    default: ;
                    endcase
            end
            8'h42: if (ctl_idx == 11'd0) ans <= {8'h01, vs_n};
            default: ;
            endcase
        end
        if (ctl_end) lfb_busy <= 1'b0;

        if (rst) begin
            hold <= 1'b0;
            cfg <= 16'd0;
            cfg_set <= 1'b0; vm_start <= 1'b0; vm_done <= 1'b0; pll_wr <= 1'b0;
            led_take <= 8'd0;
            volume <= 5'd31;
            set_w <= 12'd0; set_h <= 12'd0; free_scale <= 1'b0;
            filter <= 3'd0;
            t_we <= 1'b0; ti_on <= 1'b1; ti_n <= 9'd0;
            mk_on <= 1'b0; m_we <= 1'b0;
            lfb_en <= 1'b0; lfb_busy <= 1'b0;
            yc_p0 <= 3'd0;
            yc_sub <= 1'b0;
        end
    end
endmodule
