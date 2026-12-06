// tb_own_board.sv - Bench of fpga/own/board_io.sv
//
// An I/O expander that keeps to I2C (a start, its address, a register, a byte; a repeated
// start to read; it acknowledges only what is its own) with the buttons behind it, the older
// boards' button pins and the DE10-Nano's keys, and the times shortened. Checked against
// doc/FRAMEWORK_INTERFACE.md sections 12.2 to 12.5: the registers written before anything
// is read, the LEDs written and the buttons read in turn, an expander that is not there or
// goes away, the debouncing (eight equal samples), the older pins only with a board, with
// "digital I/O" off and after they have been up for a while, and the reset button's order:
// the core first, the HPS a while later, both for a least time and while the button is down.

`timescale 1ns/1ps
module tb_own_board;
    localparam int T_ARM = 4000, T_DEB = 300, T_RST0 = 50, T_RST1 = 700, T_RST2 = 6000, T_MCP = 500, T_Q = 5;
    logic clk = 0;
    always #10 clk = ~clk;

    logic [1:0] key_n = 2'b11;
    logic [3:2] sw = 2'b00;
    logic       pin_user_n = 1, pin_osd_n = 1, pin_reset_n = 1, io_en_n = 0, sd_cd = 1;
    logic       scl_low, sda_low, sda_in;
    logic       led_power = 0, led_disk = 0, led_user = 0;
    logic       btn_osd, btn_user, mcp, io_dig, sd_none, core_rst, hps_cold_n;

    board_io #(.T_ARM(T_ARM), .T_DEB(T_DEB), .T_RST0(T_RST0), .T_RST1(T_RST1), .T_RST2(T_RST2), .T_MCP(T_MCP), .T_Q(T_Q)) dut (.*);

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 25) $display("ERROR %0t: %s", $time, s);
    endtask

    // ---- the expander ----
    bit         there = 1;                           // it is on the bus
    logic [7:0] regs [16];
    logic [7:0] pins = 8'h00;                        // what its inputs see (bits 7:3), before the polarity register
    logic       x_sda_low = 0;                       // it pulls the data line
    wire        scl = ~scl_low;
    wire        sda = ~(sda_low | x_sda_low);
    assign sda_in = sda;
    logic       scl_q = 1, sda_q = 1;
    typedef enum int { X_IDLE, X_ADDR, X_REG, X_DATA, X_SEND } xst_t;
    xst_t       xst = X_IDLE;
    int         bitn = 0;
    logic [7:0] sr = 0, ptr = 0, v = 0;
    bit         mine = 0, rdn = 0;
    int         n_wr = 0, n_rd = 0, n_start = 0;
    int         dig_n = 0;                           // clocks with io_dig set (written here alone)
    always @(posedge clk) if (io_dig) dig_n <= dig_n + 1;
    longint     t_scl = 0;
    int         min_half = 1000000;
    // the port register reads the pins that are inputs, turned by the polarity register
    function automatic logic [7:0] reg_out(input logic [7:0] p);
        return (p == 8'h09) ? (((pins & regs[0]) ^ regs[1]) | (regs[10] & ~regs[0])) : regs[p[3:0]];
    endfunction
    always @(posedge clk) begin
        scl_q <= scl; sda_q <= sda;
        if (scl !== scl_q) begin
            if (xst != X_IDLE && t_scl != 0 && $time - t_scl < min_half) min_half = int'($time - t_scl);
            t_scl = $time;
        end
        if (scl && scl_q && sda_q && !sda) begin                 // a start
            xst = X_ADDR; bitn = 0; x_sda_low <= 0;
            n_start++;
        end else if (scl && scl_q && !sda_q && sda) begin        // a stop
            xst = X_IDLE; x_sda_low <= 0;
        end else if (scl && !scl_q) begin                        // the clock rises: a bit is taken
            if (xst == X_SEND) begin
                // not acknowledged: the byte was the last, the line is left alone
                if (bitn == 8) begin
                    if (!sda) err("the expander's byte was acknowledged: it would send another");
                    else xst = X_IDLE;
                end
            end else if (xst != X_IDLE && bitn < 8) sr = {sr[6:0], sda};
            bitn++;
        end else if (!scl && scl_q && xst != X_IDLE) begin       // the clock falls: the next bit, or the acknowledge
            x_sda_low <= 0;
            case (xst)
            X_ADDR: if (bitn == 8) begin
                        mine = there && sr[7:1] == 7'h20; rdn = sr[0];
                        if (mine) x_sda_low <= 1;
                    end else if (bitn == 9) begin
                        bitn = 0;
                        if (!mine) xst = X_IDLE;
                        else if (rdn) begin xst = X_SEND; v = reg_out(ptr); x_sda_low <= ~v[7]; n_rd++; end
                        else xst = X_REG;
                    end
            X_REG:  if (bitn == 8) begin ptr = sr; x_sda_low <= 1; end
                    else if (bitn == 9) begin bitn = 0; xst = X_DATA; end
            X_DATA: if (bitn == 8) begin
                        if (ptr > 8'h0A) err($sformatf("a write to register %02x, which there is not", ptr));
                        else regs[ptr[3:0]] = sr;
                        if (ptr == 8'h09) regs[10] = sr;
                        n_wr++;
                        x_sda_low <= 1;
                    end else if (bitn == 9) begin
                        bitn = 0;
                        if (!regs[5][5]) ptr++;
                    end
            X_SEND: if (bitn < 8) x_sda_low <= ~v[7 - bitn];
                    else if (bitn == 9) begin bitn = 0; v = reg_out(ptr); x_sda_low <= ~v[7]; end
            default: ;
            endcase
        end
    end
    // (the model's clock is the bench's own; the lines change far slower)

    task automatic ticks(input int n);  repeat (n) @(posedge clk); @(negedge clk); endtask
    task automatic check_regs();
        if (regs[5] !== 8'h24) err($sformatf("configuration register %02x", regs[5]));
        if (regs[0] !== 8'hF8) err($sformatf("direction register %02x", regs[0]));
        if (regs[1] !== 8'h38) err($sformatf("polarity register %02x", regs[1]));
        if (regs[6] !== 8'hFF) err($sformatf("pull-up register %02x", regs[6]));
        if (regs[2] !== 0 || regs[3] !== 0 || regs[4] !== 0) err("an interrupt register not 0");
    endtask
    // the buttons behind the expander: bit 5 OSD, 4 reset, 3 user, low when pressed (the polarity register turns them)
    task automatic xbtn(input bit osd, input bit rst, input bit user);
        pins[5] = ~osd; pins[4] = ~rst; pins[3] = ~user;
    endtask

    initial begin
        foreach (regs[i]) regs[i] = 8'hxx;
        xbtn(0, 0, 0);
        // ---- with an expander ----
        ticks(T_MCP - 10);
        if (n_start != 0) err("the expander addressed before the wait was over");
        wait (mcp);
        check_regs();
        if (n_rd != 1) err("the expander present before or after its first read");
        // LEDs: 0 = lit
        for (int k = 0; k < 8; k++) begin
            {led_power, led_disk, led_user} = 3'(k);
            ticks(3000);
            if (regs[9][2:0] !== ~3'(k)) err($sformatf("LEDs %03b written as %03b", 3'(k), regs[9][2:0]));
            if (regs[9][7:3] !== 0) err("the port register's upper bits written");
        end
        if (min_half < 2 * T_Q * 20 - 20) err($sformatf("a clock phase of %0d ns", min_half));
        // the mode switch and the card
        pins[6] = 1; pins[7] = 1; ticks(3000);
        if (!io_dig || !sd_none) err("the expander's mode switch or card bit not passed on");
        pins[6] = 0; pins[7] = 0; ticks(3000);
        if (io_dig || sd_none) err("the expander's mode switch or card bit stuck");
        // a single read with the mode switch on (a misread) changes nothing: the mode counts only once two
        // reads in a row agree, as MiSTer's framework since 2026-10-16 (the model fixes a read's byte as it
        // counts it, so exactly the next read sees the switch on)
        begin
            int n0, d0;
            n0 = n_rd; wait (n_rd != n0);
            d0 = dig_n;
            pins[6] = 1; n0 = n_rd; wait (n_rd != n0);
            pins[6] = 0; ticks(3000);
            if (dig_n != d0) err("one read of the mode switch taken as digital I/O");
        end
        sw[2] = 1; ticks(20); if (!sd_none) err("switch 2 does not say: no card"); sw[2] = 0;
        // OSD and user: eight samples
        xbtn(1, 0, 0);
        ticks(6 * T_DEB); if (btn_osd) err("the OSD button counted before eight samples");
        ticks(4 * T_DEB + 2500); if (!btn_osd || btn_user) err("the OSD button not passed on");
        xbtn(0, 0, 1);
        ticks(12 * T_DEB + 2500); if (btn_osd || !btn_user) err("the user button not passed on");
        // a bounce: nothing
        xbtn(1, 0, 1); ticks(3 * T_DEB); xbtn(0, 0, 1); ticks(12 * T_DEB);
        if (btn_osd) err("a bounce counted as the OSD button");
        xbtn(0, 0, 0); ticks(12 * T_DEB + 2500);
        // the DE10-Nano's keys
        key_n = 2'b10; ticks(12 * T_DEB); if (!btn_osd) err("key 0 is not the OSD button");
        key_n = 2'b01; ticks(12 * T_DEB); if (!btn_user || btn_osd) err("key 1 is not the user button");
        key_n = 2'b11; ticks(12 * T_DEB);
        // the older boards' pins do not count beside an expander
        pin_osd_n = 0; pin_reset_n = 0; ticks(12 * T_DEB);
        if (btn_osd || core_rst) err("the older boards' pins counted beside an expander");
        pin_osd_n = 1; pin_reset_n = 1;
        // the reset button: the core, then the HPS; for a least time
        begin
            longint t0, t1, t2;
            xbtn(0, 1, 0);
            wait (core_rst); t0 = $time;
            if (!hps_cold_n) err("the HPS reset with the core, not after it");
            wait (!hps_cold_n); t1 = $time;
            if (t1 - t0 < (T_RST1 - 2) * 20) err("the HPS reset too soon after the core");
            ticks(500); xbtn(0, 0, 0);
            wait (hps_cold_n); t2 = $time;
            if (core_rst) err("the core released later than the HPS");
            if (t2 - t0 < longint'(T_RST2) * 20) err("the reset shorter than its least time");
            // held while the button is down
            ticks(3000);
            xbtn(0, 1, 0);
            wait (!hps_cold_n);
            ticks(3 * T_RST2);
            if (hps_cold_n || !core_rst) err("the reset ended with the button still down");
            xbtn(0, 0, 0);
            wait (hps_cold_n);
        end
        // ---- the expander goes away: the older boards' pins ----
        there = 0;
        wait (!mcp);
        ticks(T_ARM + 500);
        pin_osd_n = 0; ticks(12 * T_DEB); if (!btn_osd) err("the older boards' OSD pin not passed on");
        pin_osd_n = 1; pin_user_n = 0; ticks(12 * T_DEB); if (!btn_user || btn_osd) err("the older boards' user pin not passed on");
        pin_user_n = 1; ticks(12 * T_DEB);
        if (!sd_none) err("the older boards' card detect not passed on");
        sd_cd = 0; ticks(10); if (sd_none) err("the older boards' card detect stuck"); sd_cd = 1;
        sw[3] = 1; ticks(10); if (!io_dig) err("switch 3 is not digital I/O");
        pin_osd_n = 0; pin_reset_n = 0; ticks(12 * T_DEB);
        if (btn_osd || core_rst) err("the older boards' pins counted with digital I/O on");
        sw[3] = 0; pin_osd_n = 1; pin_reset_n = 1; ticks(12 * T_DEB);
        io_en_n = 1; pin_osd_n = 0; pin_reset_n = 0; ticks(12 * T_DEB);
        if (btn_osd || core_rst) err("the older boards' pins counted without a board");
        io_en_n = 0; pin_osd_n = 1; pin_reset_n = 1; ticks(12 * T_DEB);
        pin_reset_n = 0; ticks(T_RST0 + 20);
        if (!core_rst) err("the older boards' reset pin does not reset the core");
        pin_reset_n = 1;
        wait (!core_rst);
        // ---- and comes back: its registers are written again ----
        foreach (regs[i]) regs[i] = 8'hxx;
        there = 1;
        wait (mcp);
        check_regs();

        $display("tb_own_board: %0d starts, %0d bytes written, %0d read, %0d errors", n_start, n_wr, n_rd, errors);
        if (errors == 0 && n_wr > 50 && n_rd > 50) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #2s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
