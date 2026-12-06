// Testbench for ddr_probe: an Avalon burst slave model with random
// waitrequest and a fixed read latency, protocol checks, and a readout of
// the result table the probe writes. Run with `make` (Verilator --binary).

`timescale 1ns/1ps

module tb_ddr_probe;
    localparam int          CLK_HZ       = 100_000_000;
    localparam logic [31:0] TEST_CLOCKS  = 32'd6000;
    localparam int          NUM_TESTS    = 20;
    localparam logic [28:0] TRAFFIC_BASE = 29'h0640_0000;
    localparam int          TRAFFIC_BITS = 12;             // small window keeps the model's memory small
    localparam logic [28:0] RESULT_BASE  = 29'h0620_0000;
    localparam logic [28:0] FB_BASE      = 29'h0600_0000;
    localparam int          READ_LATENCY = 24;
    localparam int          BUSY_PCT     = 30;

    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        ddr_rd, ddr_we, ddr_busy, ddr_dout_ready;
    logic [28:0] ddr_addr;
    logic [7:0]  ddr_burstcnt, ddr_be;
    logic [63:0] ddr_din, ddr_dout;
    logic        run = 0, fb_fill_req = 0, fb_fill_busy, active;
    logic [31:0] pass_count;
    logic [4:0]  test_index;

    ddr_probe #(
        .TRAFFIC_BASE(TRAFFIC_BASE), .TRAFFIC_BITS(TRAFFIC_BITS), .RESULT_BASE(RESULT_BASE),
        .TEST_CLOCKS(TEST_CLOCKS), .NUM_TESTS(NUM_TESTS)
    ) dut (
        .clk(clk), .rst(rst), .run(run), .clk_hz(32'(CLK_HZ)),
        .ddr_rd(ddr_rd), .ddr_we(ddr_we), .ddr_addr(ddr_addr), .ddr_burstcnt(ddr_burstcnt),
        .ddr_din(ddr_din), .ddr_be(ddr_be), .ddr_busy(ddr_busy), .ddr_dout(ddr_dout),
        .ddr_dout_ready(ddr_dout_ready),
        .fb_fill_req(fb_fill_req), .fb_base(FB_BASE), .fb_words(24'd64), .fb_width(12'd16),
        .fb_fill_busy(fb_fill_busy), .pass_count(pass_count), .test_index(test_index), .active(active)
    );

    // ------------------------------------------------------------------
    // Slave model
    // ------------------------------------------------------------------
    logic [63:0] mem [logic [28:0]];

    // write burst tracking
    logic        wr_in_burst = 0;
    logic [28:0] wr_addr;
    logic [7:0]  wr_left;
    int          wr_beats_seen = 0;       // accepted write beats during the current probe test
    int          errors = 0;

    // read queue: accepted read commands
    typedef struct { logic [28:0] addr; logic [7:0] len; longint t_accept; } rd_cmd_t;
    rd_cmd_t rd_q[$];
    longint  cyc = 0;

    // random waitrequest; never busy during the drain of a read burst return
    always_ff @(posedge clk) begin
        cyc <= cyc + 1;
        ddr_busy <= (($urandom % 100) < BUSY_PCT);
    end

    wire accept = (ddr_rd | ddr_we) & ~ddr_busy;

    always_ff @(posedge clk) begin
        if (accept) begin
            if (ddr_rd && ddr_we) begin $display("ERROR: rd and we together at %0t", $time); errors++; end
            if (ddr_we) begin
                if (!wr_in_burst) begin
                    if (ddr_burstcnt == 0) begin $display("ERROR: write burstcount 0"); errors++; end
                    wr_addr     <= ddr_addr;
                    wr_left     <= ddr_burstcnt - 8'd1;
                    wr_in_burst <= (ddr_burstcnt != 8'd1);
                    mem[ddr_addr] = ddr_din;
                end else begin
                    mem[wr_addr + 29'd1] = ddr_din;
                    wr_addr <= wr_addr + 29'd1;
                    wr_left <= wr_left - 8'd1;
                    if (wr_left == 8'd1) wr_in_burst <= 0;
                end
                if (active) wr_beats_seen++;
            end else if (ddr_rd) begin
                if (wr_in_burst) begin $display("ERROR: read issued inside a write burst at %0t", $time); errors++; end
                if (ddr_burstcnt == 0 || ddr_burstcnt > 128) begin $display("ERROR: read burstcount %0d", ddr_burstcnt); errors++; end
                rd_q.push_back('{ddr_addr, ddr_burstcnt, cyc});
            end
        end
    end

    // read return: one burst at a time, READ_LATENCY after acceptance, beats back to back
    initial begin
        ddr_dout_ready = 0;
        ddr_dout = '0;
        forever begin
            @(posedge clk);
            if (rd_q.size() > 0) begin
                rd_cmd_t c = rd_q.pop_front();
                while (cyc < c.t_accept + READ_LATENCY) @(posedge clk);
                for (int i = 0; i < int'(c.len); i++) begin
                    ddr_dout_ready <= 1;
                    ddr_dout       <= mem.exists(c.addr + 29'(i)) ? mem[c.addr + 29'(i)] : {32'hDEAD0000, 32'(i)};
                    @(posedge clk);
                end
                ddr_dout_ready <= 0;
            end
        end
    end

    // ------------------------------------------------------------------
    // Result readout: when the header's "last completed test" beat lands
    // ------------------------------------------------------------------
    function automatic string mode_name(input logic [2:0] m);
        case (m)
            3'd0: return "write seq ";
            3'd1: return "read seq  ";
            3'd2: return "alt W/R   ";
            3'd3: return "alt W/Rrnd";
            3'd4: return "read rnd  ";
            default: return "?";
        endcase
    endfunction

    int tests_reported = 0;
    always @(posedge clk) begin
        if (accept && ddr_we && !wr_in_burst && ddr_addr == RESULT_BASE + 29'd3) begin
            logic [4:0]  idx = ddr_din[36:32];
            logic [28:0] row = RESULT_BASE + 29'd4 + {22'd0, idx, 2'b00};
            logic [63:0] r0 = mem[row], r1 = mem[row + 1], r2 = mem[row + 2], r3 = mem[row + 3];
            real seconds = real'(TEST_CLOCKS) / real'(CLK_HZ);
            real mbs_w = real'(r0[63:32]) * 8.0 / seconds / 1.0e6;
            real mbs_r = real'(r0[31:0])  * 8.0 / seconds / 1.0e6;
            real lat   = (r2[31:0] != 0) ? real'(r2[63:32]) / real'(r2[31:0]) : 0.0;
            #1;
            $display("test %2d %s wlen %3d rlen %3d pipe %0d | W %7.1f MB/s  R %7.1f MB/s | busy %0d/%0d cmd cycles | idle read latency %5.1f clk (n=%0d)",
                     idx, mode_name(r3[51:49]), r3[48:41], r3[40:33], r3[32],
                     mbs_w, mbs_r, r1[31:0], r1[63:32], lat, r2[31:0]);
            // the probe's own write count must match what the slave accepted during the test
            if (int'(r0[63:32]) != wr_beats_seen) begin
                $display("ERROR: probe counted %0d write beats, slave accepted %0d", r0[63:32], wr_beats_seen);
                errors++;
            end
            wr_beats_seen = 0;
            tests_reported++;
        end
    end

    // ------------------------------------------------------------------
    // Stimulus
    // ------------------------------------------------------------------
    initial begin
        repeat (4) @(posedge clk);
        rst <= 0;
        repeat (4) @(posedge clk);
        // framebuffer fill first: 64 words, 16 pixels wide -> 8 rows
        fb_fill_req <= 1;
        @(posedge clk);
        wait (fb_fill_busy);
        wait (!fb_fill_busy);
        begin
            int bad = 0;
            for (int w = 0; w < 64; w++) begin
                int x = (w * 2) % 16, y = (w * 2) / 16;
                logic [31:0] px = {8'hFF, 8'(x >> 1), 8'(y), 8'(x ^ y)};
                if (!mem.exists(FB_BASE + 29'(w)) || mem[FB_BASE + 29'(w)] !== {px, px}) bad++;
            end
            if (bad != 0) begin $display("ERROR: framebuffer pattern: %0d of 64 words wrong", bad); errors++; end
            else $display("framebuffer fill: 64 words OK");
        end
        // run one full pass of the program
        run <= 1;
        wait (pass_count == 1);
        run <= 0;
        wait (!active);
        repeat (50) @(posedge clk);
        if (tests_reported != NUM_TESTS) begin $display("ERROR: %0d of %0d tests reported", tests_reported, NUM_TESTS); errors++; end
        if (mem[RESULT_BASE][63:32] != 32'h5049_4E45) begin $display("ERROR: header magic"); errors++; end
        if (errors == 0) $display("PASS");
        else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(64'd400_000_000);
        $display("ERROR: timeout");
        $finish;
    end
endmodule
