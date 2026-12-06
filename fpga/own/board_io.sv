// board_io.sv - Buttons, LEDs, the I/O expander and the reset button
// (doc/FRAMEWORK_INTERFACE.md sections 12.2 to 12.5)
//
// On the board's 50 MHz clock (CLK2), which is there before any PLL.
//
// The I/O expander of the newer I/O boards (an MCP23009 at address 0x20 on its own I2C pins,
// here at 500 kHz): after a wait its registers are written (direction 0xF8, input polarity
// 0x38, configuration 0x24, pull-ups 0xFF, the interrupt registers 0), then for ever the
// port register is written with the three LEDs (bits 2:0 = power, disk, user; 0 = lit) and
// read: bit 7 no card in the second SD slot, 6 the board's mode switch, 5 the OSD button,
// 4 the reset button, 3 the user button, 1 = pressed. Once a read has been answered the
// expander counts as present; when one is not, it does not, and its registers are written
// again before the next read.
//
// The buttons: the DE10-Nano's own keys (key 0 OSD, key 1 user, low when pressed), with the
// expander's bits when one is present, else with the older boards' pins (low when pressed;
// only with an I/O board there, "digital I/O" off, and once all three have been up for
// T_ARM clocks after the FPGA was loaded). OSD and user are sampled every T_DEB clocks and
// change after eight equal samples.
//
// The reset button resets the HPS, and the core first: a core that is writing to memory
// when the HPS resets leaves the memory port dead until power is cut. So core_rst rises once
// the button has been down for T_RST0 clocks (the expander's bit: seen in four reads
// running), the HPS's cold reset request (hps_cold_n, low) T_RST1 clocks later, and both
// stay while the button is down and for T_RST2 clocks at least.

module board_io #(
    parameter int T_ARM  = 65_000_000,               // 1.3 s
    parameter int T_DEB  = 100_000,                  // 2 ms
    parameter int T_RST0 = 500,                      // 10 us
    parameter int T_RST1 = 50_000,                   // 1 ms
    parameter int T_RST2 = 5_000_000,                // 100 ms
    parameter int T_MCP  = 65_000,                   // 1.3 ms
    parameter int T_Q    = 25                        // a quarter of an I2C bit: 500 kHz
) (
    input  logic       clk,

    input  logic [1:0] key_n,                        // the DE10-Nano's keys
    input  logic [3:2] sw,                           // and its switches 2 and 3
    input  logic       pin_user_n, pin_osd_n, pin_reset_n,   // the older I/O boards' buttons
    input  logic       io_en_n,                      // an I/O board is there (low)
    input  logic       sd_cd,                        // the older boards' card detect: high = no card

    output logic       scl_low, sda_low,             // the expander's I2C: 1 pulls the line low
    input  logic       sda_in,

    input  logic       led_power, led_disk, led_user,        // 1 = lit

    output logic       btn_osd, btn_user,            // debounced, 1 = pressed
    output logic       mcp,                          // an expander is present
    output logic       io_dig,                       // "digital I/O"
    output logic       sd_none,                      // no card in the second SD slot
    output logic       core_rst,
    output logic       hps_cold_n
);
    // ---- I2C, a quarter of a bit at a time ----
    typedef enum logic [2:0] { Y_IDLE, Y_START, Y_RESTART, Y_BYTE, Y_STOP } sym_t;
    sym_t        sym;
    logic [$clog2(T_Q)-1:0] qd;
    logic [1:0]  q;
    logic [3:0]  bn;                                 // the bit of a byte: 8 is the acknowledge
    logic [7:0]  sh;                                 // the byte going out, or coming in
    logic        rd_byte;                            // this byte is read
    logic        nack;                               // a byte of this transaction was not acknowledged
    logic        sym_done;
    logic [2:0]  sda_s;

    // ---- what is said to the expander ----
    logic [2:0]  step;                               // within a transaction
    logic        t_read;                             // the transaction reads
    logic [7:0]  t_reg, t_val;
    logic [2:0]  init_n;                             // which register is written next; 7 = all are
    logic [$clog2(T_MCP+1)-1:0] wait_n;
    logic        busy;                               // a transaction is under way
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:3]  mcp_in;                             // (bit 4, the reset button, goes through rst_seen)
    logic        mode_rd, mcp_mode;                  // the mode bit's last read, and the one taken
    /* verilator lint_on UNUSEDSIGNAL */
    logic [1:0]  rst_seen;                           // reads running with the reset button down

    always_comb begin
        case (init_n)
        3'd0:    begin t_reg = 8'h05; t_val = 8'h24; end     // configuration: no address counting, open-drain interrupt
        3'd1:    begin t_reg = 8'h00; t_val = 8'hF8; end     // direction: 2:0 out
        3'd2:    begin t_reg = 8'h01; t_val = 8'h38; end     // polarity: the three buttons turned round
        3'd3:    begin t_reg = 8'h02; t_val = 8'h00; end     // no interrupts
        3'd4:    begin t_reg = 8'h03; t_val = 8'h00; end
        3'd5:    begin t_reg = 8'h04; t_val = 8'h00; end
        3'd6:    begin t_reg = 8'h06; t_val = 8'hFF; end     // pull-ups
        default: begin t_reg = 8'h09; t_val = {5'd0, ~led_power, ~led_disk, ~led_user}; end
        endcase
    end

    initial begin
        sym = Y_IDLE; scl_low = 1'b0; sda_low = 1'b0; busy = 1'b0; mcp = 1'b0; init_n = 3'd0;
        wait_n = '0; t_read = 1'b0; rst_seen = 2'd0; mcp_in = 5'd0; mode_rd = 1'b1; mcp_mode = 1'b0;
    end

    always_ff @(posedge clk) begin
        sda_s    <= {sda_s[1:0], sda_in};
        sym_done <= 1'b0;

        // a symbol: four quarters
        if (sym != Y_IDLE) begin
            if (qd == ($clog2(T_Q))'(T_Q - 1)) begin
                qd <= '0;
                q  <= q + 2'd1;
                case (sym)
                Y_START: case (q)
                    2'd0: begin scl_low <= 1'b0; sda_low <= 1'b0; end
                    2'd1: sda_low <= 1'b1;
                    2'd2: scl_low <= 1'b1;
                    default: ;
                    endcase
                Y_RESTART: case (q)
                    2'd0: sda_low <= 1'b0;
                    2'd1: scl_low <= 1'b0;
                    2'd2: sda_low <= 1'b1;
                    default: scl_low <= 1'b1;
                    endcase
                Y_BYTE: case (q)
                    2'd0: sda_low <= (bn == 4'd8 || rd_byte) ? 1'b0 : ~sh[7];      // released for the acknowledge and for a byte read (which is the last: not acknowledged)
                    2'd1: scl_low <= 1'b0;
                    2'd2: begin
                        if (bn == 4'd8) begin
                            if (!rd_byte && sda_s[2]) nack <= 1'b1;
                        end else
                            sh <= {sh[6:0], sda_s[2]};
                    end
                    default: scl_low <= 1'b1;
                    endcase
                Y_STOP: case (q)
                    2'd0: sda_low <= 1'b1;
                    2'd1: scl_low <= 1'b0;
                    2'd2: sda_low <= 1'b0;
                    default: ;
                    endcase
                default: ;
                endcase
                if (q == 2'd3) begin
                    if (sym == Y_BYTE && bn != 4'd8)
                        bn <= bn + 4'd1;
                    else begin
                        sym      <= Y_IDLE;
                        sym_done <= 1'b1;
                    end
                end
            end else
                qd <= qd + 1'b1;
        end

        // a transaction: start, the address, the register, then the value and stop, or a new
        // start, the address for reading, the byte and stop
        if (busy && sym == Y_IDLE && !sym_done) begin
            qd <= '0; q <= 2'd0; bn <= 4'd0; rd_byte <= 1'b0;
            step <= step + 3'd1;
            case (step)
            3'd0: begin sym <= Y_START; nack <= 1'b0; end
            3'd1: begin sym <= Y_BYTE; sh <= 8'h40; end
            3'd2: begin sym <= Y_BYTE; sh <= t_reg; end
            3'd3: if (t_read) sym <= Y_RESTART;
                  else begin sym <= Y_BYTE; sh <= t_val; end
            3'd4: if (t_read) begin sym <= Y_BYTE; sh <= 8'h41; end
                  else sym <= Y_STOP;
            3'd5: if (t_read) begin sym <= Y_BYTE; rd_byte <= 1'b1; end
                  else begin
                      busy <= 1'b0;                  // a write is done
                      if (init_n != 3'd7) init_n <= init_n + 3'd1;
                      else t_read <= 1'b1;
                  end
            3'd6: sym <= Y_STOP;
            default: begin                           // a read is done
                busy   <= 1'b0;
                t_read <= 1'b0;
                if (!nack) begin
                    mcp      <= 1'b1;
                    mcp_in   <= sh[7:3];
                    // the mode switch only once two reads in a row agree (as MiSTer's framework since
                    // 2026-10-16): one misread "digital I/O" took the analog picture and sound off
                    mode_rd  <= sh[6];
                    if (mode_rd == sh[6]) mcp_mode <= sh[6];
                    rst_seen <= !sh[4] ? 2'd0 : (rst_seen != 2'd3) ? rst_seen + 2'd1 : rst_seen;
                end else begin
                    mcp      <= 1'b0;
                    rst_seen <= 2'd0;
                    init_n   <= 3'd0;                // its registers again, after a wait
                    wait_n   <= '0;
                end
            end
            endcase
        end
        if (!busy) begin
            // the first time, and after an expander that did not answer: a wait
            if (wait_n != ($clog2(T_MCP+1))'(T_MCP)) wait_n <= wait_n + 1'b1;
            else begin
                busy <= 1'b1;
                step <= 3'd0;
            end
        end
    end

    // ---- the buttons ----
    localparam int AB = $clog2(T_ARM + 1), DB = $clog2(T_DEB + 1), RB = $clog2(T_RST2 + 1);
    logic [AB-1:0] arm_n;
    logic          armed;
    logic [DB-1:0] deb_n;
    logic [2:0]    k0_s, k1_s, pu_s, po_s, pr_s, en_s, sw3_s, sw2_s, cd_s;
    logic [3:0]    osd_n, user_n;                    // equal samples
    logic          osd_new, user_new;
    logic [RB-1:0] rst_n;
    logic          rst_run;
    logic [$clog2(T_RST0+1)-1:0] down_n;

    wire old_ok   = !mcp && !en_s[2] && !sw3_s[2] && armed;
    wire raw_osd  = !k0_s[2] || (old_ok && !po_s[2]) || (mcp && mcp_in[5]);
    wire raw_user = !k1_s[2] || (old_ok && !pu_s[2]) || (mcp && mcp_in[3]);
    wire raw_rst  = (old_ok && !pr_s[2]) || (mcp && rst_seen == 2'd3);

    initial begin
        arm_n = '0; armed = 1'b0; btn_osd = 1'b0; btn_user = 1'b0; core_rst = 1'b0; hps_cold_n = 1'b1;
        rst_run = 1'b0; down_n = '0; deb_n = '0;
    end

    always_ff @(posedge clk) begin
        k0_s <= {k0_s[1:0], key_n[0]};   k1_s <= {k1_s[1:0], key_n[1]};
        pu_s <= {pu_s[1:0], pin_user_n}; po_s <= {po_s[1:0], pin_osd_n}; pr_s <= {pr_s[1:0], pin_reset_n};
        en_s <= {en_s[1:0], io_en_n};    sw3_s <= {sw3_s[1:0], sw[3]};   sw2_s <= {sw2_s[1:0], sw[2]};
        cd_s <= {cd_s[1:0], sd_cd};

        io_dig  <= mcp ? mcp_mode : sw3_s[2];
        sd_none <= sw2_s[2] || (mcp ? mcp_in[7] : cd_s[2]);

        // the older boards' pins count once all three have been up for a while
        if (!armed) begin
            if (!pu_s[2] || !po_s[2] || !pr_s[2]) arm_n <= '0;
            else if (arm_n == AB'(T_ARM)) armed <= 1'b1;
            else arm_n <= arm_n + 1'b1;
        end

        // OSD and user: eight equal samples
        if (deb_n == DB'(T_DEB - 1)) begin
            deb_n <= '0;
            osd_new  <= raw_osd;
            user_new <= raw_user;
            osd_n  <= (raw_osd  != osd_new)  ? 4'd1 : (osd_n  != 4'd8) ? osd_n  + 4'd1 : osd_n;
            user_n <= (raw_user != user_new) ? 4'd1 : (user_n != 4'd8) ? user_n + 4'd1 : user_n;
            if (osd_n  >= 4'd7 && raw_osd  == osd_new)  btn_osd  <= osd_new;
            if (user_n >= 4'd7 && raw_user == user_new) btn_user <= user_new;
        end else
            deb_n <= deb_n + 1'b1;

        // the reset button: the core first, then the HPS
        down_n <= !raw_rst ? '0 : (down_n != ($clog2(T_RST0+1))'(T_RST0)) ? down_n + 1'b1 : down_n;
        if (!rst_run) begin
            if (down_n == ($clog2(T_RST0+1))'(T_RST0)) begin
                rst_run  <= 1'b1;
                core_rst <= 1'b1;
                rst_n    <= '0;
            end
        end else begin
            if (rst_n != RB'(T_RST2)) rst_n <= rst_n + 1'b1;
            if (rst_n == RB'(T_RST1)) hps_cold_n <= 1'b0;
            if (rst_n == RB'(T_RST2) && !raw_rst) begin
                rst_run    <= 1'b0;
                core_rst   <= 1'b0;
                hps_cold_n <= 1'b1;
            end
        end
    end
endmodule
