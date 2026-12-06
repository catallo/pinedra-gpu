// ddr_probe.sv - DDR port traffic generator (doc/TIMING.md section 5, probe 1)
//
// Drives the MiSTer framework's 64-bit Avalon burst port with a fixed program
// of traffic patterns and records, per test, how many beats moved in a fixed
// number of clocks, how many cycles the port held the command off with
// waitrequest, and the idle read latency. Results are written to a table in
// DDR so the ARM can read them with devmem.
//
// Port protocol (as the predecessor's arbiter established it on hardware):
// ddr_busy is Avalon waitrequest. A command (rd or we together with addr,
// burstcnt, din, be) must be held until the first cycle busy is low; that
// cycle is the acceptance. A write burst presents its beats one per accepted
// cycle with we held high; address and burstcount are sampled with the first
// beat. Read data returns as burstcnt beats flagged by ddr_dout_ready.
//
// Design rules of doc/TIMING.md apply: single clock, registered outputs, no
// combinational path from an input to an output, adders at most 32 bits.
//
// Result table layout (64-bit beats, each written as {hi32, lo32}):
//   RESULT_BASE + 0 : {32'h50494E45 "PINE", version}
//   RESULT_BASE + 1 : {pass_count, clk_hz}
//   RESULT_BASE + 2 : {num_tests, test_clocks}
//   RESULT_BASE + 3 : {last completed test index, 0}
//   RESULT_BASE + 4 + 4*i + 0 : {beats_written, beats_read}
//   RESULT_BASE + 4 + 4*i + 1 : {cmd_cycles, busy_cycles}
//   RESULT_BASE + 4 + 4*i + 2 : {lat_sum, lat_count}
//   RESULT_BASE + 4 + 4*i + 3 : {test descriptor, 0}
// beats * 8 bytes / (test_clocks / clk_hz) is the throughput of test i.

module ddr_probe #(
    parameter logic [28:0] TRAFFIC_BASE = 29'h0640_0000,   // byte 0x3200_0000 (word address = byte >> 3)
    parameter int          TRAFFIC_BITS = 23,              // 2^23 words = 64 MB window
    parameter logic [28:0] RESULT_BASE  = 29'h0620_0000,   // byte 0x3100_0000
    parameter logic [31:0] TEST_CLOCKS  = 32'd16_777_216,  // 2^24 clocks = 167.8 ms at 100 MHz
    parameter int          NUM_TESTS    = 20
)(
    input  logic        clk,
    input  logic        rst,
    input  logic        run,          // 1: loop the program; 0: finish the current test, then idle
    input  logic [31:0] clk_hz,

    // Avalon master (MiSTer DDRAM port)
    output logic        ddr_rd,
    output logic        ddr_we,
    output logic [28:0] ddr_addr,
    output logic [7:0]  ddr_burstcnt,
    output logic [63:0] ddr_din,
    output logic [7:0]  ddr_be,
    input  logic        ddr_busy,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] ddr_dout,     // data is not checked, only counted
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        ddr_dout_ready,

    // Framebuffer fill: paints a test pattern into [fb_base, fb_base + fb_words)
    // so the HDMI picture proves the write path. A rising edge of fb_fill_req
    // requests a fill; it runs before the next test starts.
    input  logic        fb_fill_req,
    input  logic [28:0] fb_base,
    input  logic [23:0] fb_words,     // 64-bit words (two pixels each)
    input  logic [11:0] fb_width,     // pixels per row
    output logic        fb_fill_busy,

    output logic [31:0] pass_count,
    output logic [4:0]  test_index,
    output logic        active         // a test is running
);

    // ------------------------------------------------------------------
    // Test program
    // ------------------------------------------------------------------
    // mode: 0 write sequential, 1 read sequential, 2 alternate write/read
    // bursts, 3 alternate with random read addresses, 4 read random.
    // pipe: reads may be issued while earlier bursts are outstanding (up to
    // 4 bursts); otherwise one read burst is in flight at a time.
    typedef struct packed {
        logic [2:0] mode;
        logic [7:0] wlen;
        logic [7:0] rlen;
        logic       pipe;
    } test_t;

    function automatic test_t program_entry(input logic [4:0] i);
        test_t t;
        t.mode = 3'd0; t.wlen = 8'd8; t.rlen = 8'd8; t.pipe = 1'b0;
        case (i)
            5'd0:  begin t.mode = 3'd0; t.wlen = 8'd8;  end
            5'd1:  begin t.mode = 3'd0; t.wlen = 8'd16; end
            5'd2:  begin t.mode = 3'd0; t.wlen = 8'd32; end
            5'd3:  begin t.mode = 3'd0; t.wlen = 8'd64; end
            5'd4:  begin t.mode = 3'd1; t.rlen = 8'd8;  end
            5'd5:  begin t.mode = 3'd1; t.rlen = 8'd16; end
            5'd6:  begin t.mode = 3'd1; t.rlen = 8'd32; end
            5'd7:  begin t.mode = 3'd1; t.rlen = 8'd64; end
            5'd8:  begin t.mode = 3'd1; t.rlen = 8'd8;  t.pipe = 1'b1; end
            5'd9:  begin t.mode = 3'd1; t.rlen = 8'd16; t.pipe = 1'b1; end
            5'd10: begin t.mode = 3'd1; t.rlen = 8'd32; t.pipe = 1'b1; end
            5'd11: begin t.mode = 3'd1; t.rlen = 8'd64; t.pipe = 1'b1; end
            5'd12: begin t.mode = 3'd2; t.wlen = 8'd8;  t.rlen = 8'd8;  end
            5'd13: begin t.mode = 3'd2; t.wlen = 8'd16; t.rlen = 8'd16; end
            5'd14: begin t.mode = 3'd2; t.wlen = 8'd32; t.rlen = 8'd32; end
            5'd15: begin t.mode = 3'd2; t.wlen = 8'd64; t.rlen = 8'd64; end
            5'd16: begin t.mode = 3'd3; t.wlen = 8'd32; t.rlen = 8'd32; end  // resolve writes + bin record reads
            5'd17: begin t.mode = 3'd3; t.wlen = 8'd32; t.rlen = 8'd8;  end  // resolve writes + texture block reads
            5'd18: begin t.mode = 3'd4; t.rlen = 8'd8;  end                  // texture misses alone
            5'd19: begin t.mode = 3'd4; t.rlen = 8'd32; t.pipe = 1'b1; end   // bin records alone, pipelined
            default: ;
        endcase
        return t;
    endfunction

    // ------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------
    typedef enum logic [3:0] {
        S_IDLE, S_FILL_SETUP, S_FILL_BURST, S_TEST_SETUP, S_RUN, S_DRAIN,
        S_RES_SETUP, S_RES_WRITE, S_HDR_SETUP, S_HDR_WRITE, S_NEXT
    } state_t;
    state_t state;

    test_t       prog;
    test_t       cur;
    logic [31:0] timer;
    logic        timer_done;
    logic [31:0] beats_w, beats_r, cmd_cycles, busy_cycles, lat_sum, lat_cnt;
    logic [31:0] lat_timer;
    logic        lat_armed;
    logic [8:0]  outstanding_bursts;        // read bursts issued, not yet fully returned
    logic [15:0] outstanding_beats;
    logic [7:0]  rd_beats_left;             // beats still to come in the burst being returned
    logic [7:0]  beat;                      // write beat counter within a burst
    logic        issuing;                   // a command is on the port (rd|we)
    logic        is_write;
    logic        alternate;                 // next op in alternate modes: 0 write, 1 read
    logic [TRAFFIC_BITS-1:0] seq_ptr;       // sequential pointer (words)
    logic [31:0] lfsr;
    logic [1:0]  res_beat;
    logic [63:0] res_data;
    logic [23:0] fill_left;
    logic [11:0] fill_x;
    logic [7:0]  fill_y;
    logic        fill_req_d, fill_pending;

    assign prog = program_entry(test_index);

    // Command acceptance and read-return events (all from registered state).
    wire accept      = issuing & ~ddr_busy;
    wire accept_read = accept & ~is_write & (state == S_RUN);
    wire burst_done  = ddr_dout_ready & (rd_beats_left == 8'd1);

    // Next-command decision (S_RUN, no command on the port).
    wire do_write = (cur.mode == 3'd0) || ((cur.mode == 3'd2 || cur.mode == 3'd3) && !alternate);
    wire do_read  = (cur.mode == 3'd1) || (cur.mode == 3'd4) || ((cur.mode == 3'd2 || cur.mode == 3'd3) && alternate);
    wire can_read = cur.pipe ? (outstanding_bursts < 9'd4) : (outstanding_bursts == 9'd0);
    wire rand_rd  = (cur.mode == 3'd3) || (cur.mode == 3'd4);

    // Random read address, aligned to the burst length.
    wire [TRAFFIC_BITS-1:0] rlen_mask = ~{{(TRAFFIC_BITS-8){1'b0}}, cur.rlen - 8'd1};
    wire [TRAFFIC_BITS-1:0] rand_off  = lfsr[TRAFFIC_BITS-1:0] & rlen_mask;

    // Framebuffer pattern: pixel = 0xAARRGGBB with R = x/2, G = y, B = x ^ y.
    wire [31:0] fill_pixel = {8'hFF, fill_x[8:1], fill_y, fill_x[7:0] ^ fill_y};

    assign active = (state == S_RUN);

    // ------------------------------------------------------------------
    // Counters that run independently of the sequencer
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            lfsr               <= 32'hACE1_2357;
            beats_r            <= 32'd0;
            outstanding_bursts <= 9'd0;
            outstanding_beats  <= 16'd0;
            rd_beats_left      <= 8'd0;
            lat_armed          <= 1'b0;
            lat_timer          <= 32'd0;
            lat_sum            <= 32'd0;
            lat_cnt            <= 32'd0;
            cmd_cycles         <= 32'd0;
            busy_cycles        <= 32'd0;
            timer              <= 32'd0;
            timer_done         <= 1'b0;
            fill_req_d         <= 1'b0;
        end else begin
            lfsr       <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
            fill_req_d <= fb_fill_req;

            if (state == S_TEST_SETUP) begin
                beats_r            <= 32'd0;
                outstanding_bursts <= 9'd0;
                outstanding_beats  <= 16'd0;
                rd_beats_left      <= prog.rlen;
                lat_armed          <= 1'b0;
                lat_timer          <= 32'd0;
                lat_sum            <= 32'd0;
                lat_cnt            <= 32'd0;
                cmd_cycles         <= 32'd0;
                busy_cycles        <= 32'd0;
                timer              <= TEST_CLOCKS;
                timer_done         <= 1'b0;
            end else begin
                if (ddr_dout_ready)
                    beats_r <= beats_r + 32'd1;

                outstanding_bursts <= outstanding_bursts + (accept_read ? 9'd1 : 9'd0) - (burst_done ? 9'd1 : 9'd0);
                outstanding_beats  <= outstanding_beats + (accept_read ? {8'd0, cur.rlen} : 16'd0)
                                                        - (ddr_dout_ready ? 16'd1 : 16'd0);
                if (burst_done)
                    rd_beats_left <= cur.rlen;
                else if (ddr_dout_ready)
                    rd_beats_left <= rd_beats_left - 8'd1;

                // Idle read latency: from the acceptance of a read issued with
                // nothing outstanding to its first returned beat.
                if (accept_read && outstanding_bursts == 9'd0 && !ddr_dout_ready) begin
                    lat_armed <= 1'b1;
                    lat_timer <= 32'd0;
                end else if (lat_armed) begin
                    lat_timer <= lat_timer + 32'd1;
                    if (ddr_dout_ready) begin
                        lat_sum   <= lat_sum + lat_timer;
                        lat_cnt   <= lat_cnt + 32'd1;
                        lat_armed <= 1'b0;
                    end
                end

                if (state == S_RUN) begin
                    if (issuing)
                        cmd_cycles <= cmd_cycles + 32'd1;
                    if (issuing & ddr_busy)
                        busy_cycles <= busy_cycles + 32'd1;
                    if (timer != 32'd0)
                        timer <= timer - 32'd1;
                    else
                        timer_done <= 1'b1;
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // Main sequencer
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            state        <= S_IDLE;
            ddr_rd       <= 1'b0;
            ddr_we       <= 1'b0;
            ddr_addr     <= '0;
            ddr_burstcnt <= 8'd1;
            ddr_din      <= 64'h0123_4567_89AB_CDEF;
            ddr_be       <= 8'hFF;
            issuing      <= 1'b0;
            is_write     <= 1'b0;
            test_index   <= 5'd0;
            pass_count   <= 32'd0;
            seq_ptr      <= '0;
            fill_pending <= 1'b0;
            fb_fill_busy <= 1'b0;
            beats_w      <= 32'd0;
            alternate    <= 1'b0;
            beat         <= 8'd0;
            res_beat     <= 2'd0;
            cur          <= '0;
            fill_left    <= '0;
            fill_x       <= '0;
            fill_y       <= '0;
            res_data     <= '0;
        end else begin
            if (fb_fill_req & ~fill_req_d)
                fill_pending <= 1'b1;

            case (state)
            // ----------------------------------------------------------
            S_IDLE: begin
                ddr_rd <= 1'b0; ddr_we <= 1'b0; issuing <= 1'b0;
                if (fill_pending) begin
                    fill_pending <= 1'b0;
                    fb_fill_busy <= 1'b1;
                    fill_left    <= fb_words;
                    fill_x       <= 12'd0;
                    fill_y       <= 8'd0;
                    ddr_addr     <= fb_base;
                    state        <= S_FILL_SETUP;
                end else if (run) begin
                    state <= S_TEST_SETUP;
                end
            end
            // ----------------------------------------------------------
            // Framebuffer pattern in 8-word (16-pixel) write bursts.
            // (fill_x, fill_y) always name the pixel pair of the NEXT beat to be
            // loaded into ddr_din; they advance whenever a beat is loaded.
            S_FILL_SETUP: begin
                if (fill_left == 24'd0) begin
                    fb_fill_busy <= 1'b0;
                    state        <= S_IDLE;
                end else begin
                    ddr_burstcnt <= 8'd8;
                    ddr_be       <= 8'hFF;
                    ddr_din      <= {fill_pixel, fill_pixel};
                    if (fill_x + 12'd2 >= fb_width) begin
                        fill_x <= 12'd0;
                        fill_y <= fill_y + 8'd1;
                    end else begin
                        fill_x <= fill_x + 12'd2;
                    end
                    ddr_we       <= 1'b1;
                    is_write     <= 1'b1;
                    issuing      <= 1'b1;
                    beat         <= 8'd0;
                    state        <= S_FILL_BURST;
                end
            end
            S_FILL_BURST: begin
                if (accept) begin
                    fill_left <= fill_left - 24'd1;
                    if (beat != 8'd7) begin
                        ddr_din <= {fill_pixel, fill_pixel};
                        if (fill_x + 12'd2 >= fb_width) begin
                            fill_x <= 12'd0;
                            fill_y <= fill_y + 8'd1;
                        end else begin
                            fill_x <= fill_x + 12'd2;
                        end
                    end
                    if (beat == 8'd7) begin
                        ddr_we   <= 1'b0;
                        issuing  <= 1'b0;
                        ddr_addr <= ddr_addr + 29'd8;
                        state    <= S_FILL_SETUP;
                    end else begin
                        beat <= beat + 8'd1;
                    end
                end
            end
            // ----------------------------------------------------------
            S_TEST_SETUP: begin
                cur       <= prog;
                beats_w   <= 32'd0;
                alternate <= 1'b0;
                seq_ptr   <= '0;
                state     <= S_RUN;
            end
            // ----------------------------------------------------------
            S_RUN: begin
                if (issuing) begin
                    if (accept) begin
                        if (is_write) begin
                            beats_w <= beats_w + 32'd1;
                            ddr_din <= {ddr_din[62:0], ddr_din[63] ^ ddr_din[0]};
                            if (beat == cur.wlen - 8'd1) begin
                                ddr_we    <= 1'b0;
                                issuing   <= 1'b0;
                                alternate <= 1'b1;
                            end else begin
                                beat <= beat + 8'd1;
                            end
                        end else begin
                            ddr_rd    <= 1'b0;
                            issuing   <= 1'b0;
                            alternate <= 1'b0;
                        end
                    end
                end else if (timer_done) begin
                    state <= S_DRAIN;
                end else if (do_write) begin
                    ddr_addr     <= TRAFFIC_BASE + {{(29-TRAFFIC_BITS){1'b0}}, seq_ptr};
                    ddr_burstcnt <= cur.wlen;
                    ddr_be       <= 8'hFF;
                    ddr_we       <= 1'b1;
                    is_write     <= 1'b1;
                    issuing      <= 1'b1;
                    beat         <= 8'd0;
                    seq_ptr      <= seq_ptr + {{(TRAFFIC_BITS-8){1'b0}}, cur.wlen};
                end else if (do_read && can_read) begin
                    if (rand_rd) begin
                        ddr_addr <= TRAFFIC_BASE + {{(29-TRAFFIC_BITS){1'b0}}, rand_off};
                    end else begin
                        ddr_addr <= TRAFFIC_BASE + {{(29-TRAFFIC_BITS){1'b0}}, seq_ptr};
                        seq_ptr  <= seq_ptr + {{(TRAFFIC_BITS-8){1'b0}}, cur.rlen};
                    end
                    ddr_burstcnt <= cur.rlen;
                    ddr_rd       <= 1'b1;
                    is_write     <= 1'b0;
                    issuing      <= 1'b1;
                end
            end
            // ----------------------------------------------------------
            S_DRAIN: begin
                if (outstanding_beats == 16'd0 && !lat_armed) begin
                    res_beat <= 2'd0;
                    ddr_addr <= RESULT_BASE + 29'd4 + {22'd0, test_index, 2'b00};
                    state    <= S_RES_SETUP;
                end
            end
            S_RES_SETUP: begin
                case (res_beat)
                    2'd0: res_data <= {beats_w, beats_r};
                    2'd1: res_data <= {cmd_cycles, busy_cycles};
                    2'd2: res_data <= {lat_sum, lat_cnt};
                    2'd3: res_data <= {12'd0, cur.mode, cur.wlen, cur.rlen, cur.pipe, 32'd0};
                endcase
                state <= S_RES_WRITE;
            end
            S_RES_WRITE: begin
                if (!issuing) begin
                    ddr_din      <= res_data;
                    ddr_burstcnt <= 8'd1;
                    ddr_be       <= 8'hFF;
                    ddr_we       <= 1'b1;
                    is_write     <= 1'b1;
                    issuing      <= 1'b1;
                end else if (accept) begin
                    ddr_we  <= 1'b0;
                    issuing <= 1'b0;
                    if (res_beat == 2'd3) begin
                        res_beat <= 2'd0;
                        ddr_addr <= RESULT_BASE;
                        state    <= S_HDR_SETUP;
                    end else begin
                        ddr_addr <= ddr_addr + 29'd1;
                        res_beat <= res_beat + 2'd1;
                        state    <= S_RES_SETUP;
                    end
                end
            end
            S_HDR_SETUP: begin
                case (res_beat)
                    2'd0: res_data <= {32'h5049_4E45, 32'd1};
                    2'd1: res_data <= {pass_count, clk_hz};
                    2'd2: res_data <= {32'(NUM_TESTS), TEST_CLOCKS};
                    2'd3: res_data <= {27'd0, test_index, 32'd0};
                endcase
                state <= S_HDR_WRITE;
            end
            S_HDR_WRITE: begin
                if (!issuing) begin
                    ddr_din      <= res_data;
                    ddr_burstcnt <= 8'd1;
                    ddr_be       <= 8'hFF;
                    ddr_we       <= 1'b1;
                    is_write     <= 1'b1;
                    issuing      <= 1'b1;
                end else if (accept) begin
                    ddr_we  <= 1'b0;
                    issuing <= 1'b0;
                    ddr_addr <= ddr_addr + 29'd1;
                    if (res_beat == 2'd3) begin
                        state <= S_NEXT;
                    end else begin
                        res_beat <= res_beat + 2'd1;
                        state    <= S_HDR_SETUP;
                    end
                end
            end
            S_NEXT: begin
                if (test_index == 5'(NUM_TESTS - 1)) begin
                    test_index <= 5'd0;
                    pass_count <= pass_count + 32'd1;
                end else begin
                    test_index <= test_index + 5'd1;
                end
                state <= S_IDLE;
            end
            default: state <= S_IDLE;
            endcase
        end
    end

endmodule
