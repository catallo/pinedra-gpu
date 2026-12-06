// tb_own_guard.sv - Bench of fpga/own/mem_guard.sv
//
// A user that reads and writes in bursts, a port that keeps Avalon's rules strictly and says
// so when they are broken, and a reset wish at every point of a write burst and of a read:
// first one scene replayed with the wish a clock later each time, then wishes at any time in
// traffic of any kind. The user's own reset arrives at once or three clocks late (as the
// core's does), and in those clocks it goes on asking.
//
// What must hold:
//   - the port never sees a burst broken off, a read inside a write burst, or an address or
//     length that changes within a burst;
//   - while the user is cut off, no read is given and no byte is enabled;
//   - otherwise the port sees exactly what the user gives;
//   - when the user's reset ends, the port has nothing under way;
//   - the reset ends, within a bounded time after the wish has gone;
//   - a user released reads back what the port holds, beat for beat.

`timescale 1ns/1ps
module tb_own_guard;
    localparam int AW = 29, DW = 64;
    logic clk = 0, rst = 1, stop = 0;
    always #5 clk = ~clk;

    logic          u_rst;
    logic          u_rd = 0, u_we = 0, u_busy, u_dout_ready;
    logic [AW-1:0] u_addr = 0;
    logic [7:0]    u_bcnt = 0, u_be = 0;
    logic [DW-1:0] u_din = 0, u_dout;
    logic          p_rd, p_we, p_busy, p_dout_ready;
    logic [AW-1:0] p_addr;
    logic [7:0]    p_bcnt, p_be;
    logic [DW-1:0] p_din, p_dout;

    mem_guard #(.AW(AW), .DW(DW)) dut (.*);

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 20) $display("ERROR %0t: %s", $time, s);
    endtask

    function automatic logic [63:0] held(input logic [AW-1:0] a);     // what the port's memory holds
        logic [63:0] h = {35'd0, a} * 64'h9E3779B97F4A7C15;
        return h ^ (h >> 29);
    endfunction

    // ---- the port ----
    int busy_pct = 30, gap_pct = 20;                 // how often it makes a beat wait
    int lat_min = 3, lat_max = 14;
    logic busy_r = 1;
    assign p_busy = busy_r;
    // a write burst under way
    int            pw_left = 0;
    logic [AW-1:0] pw_addr;
    logic [7:0]    pw_bcnt;
    // reads taken: beats to give, in order
    logic [AW-1:0] rq_addr [$];
    int            rq_time [$];                      // not before this clock
    int            now = 0;
    longint        n_wbeats = 0, n_rbeats = 0, n_fill = 0, n_dropped = 0;

    always @(negedge clk) busy_r = int'($urandom_range(0, 99)) < busy_pct;

    logic          pd_valid = 0;
    logic [DW-1:0] pd_data = 0;
    assign p_dout_ready = pd_valid;
    assign p_dout = pd_data;

    always @(posedge clk) begin
        now <= now + 1;
        // commands
        if (p_rd && p_we) err("port: read and write together");
        if (p_we && !p_busy) begin
            n_wbeats++;
            if (pw_left == 0) begin
                if (p_bcnt == 0) err("port: a burst of no beats");
                pw_left <= int'(p_bcnt) - 1;
                pw_addr <= p_addr;
                pw_bcnt <= p_bcnt;
            end else begin
                if (p_addr !== pw_addr || p_bcnt !== pw_bcnt) err("port: address or length changed within a write burst");
                pw_left <= pw_left - 1;
            end
            if (p_be == 0) n_fill++;
        end
        if (p_rd && !p_busy) begin
            if (pw_left != 0) err("port: a read inside a write burst");
            if (p_bcnt == 0) err("port: a read of no beats");
            for (int i = 0; i < int'(p_bcnt); i++) begin
                rq_addr.push_back(p_addr + AW'(i));
                rq_time.push_back(now + $urandom_range(lat_min, lat_max));
            end
        end
        // read data
        pd_valid <= 0;
        if (rq_addr.size() != 0 && rq_time[0] <= now && int'($urandom_range(0, 99)) >= gap_pct) begin
            pd_valid <= 1;
            pd_data  <= held(rq_addr[0]);
            void'(rq_addr.pop_front());
            void'(rq_time.pop_front());
            n_rbeats++;
        end
    end

    // ---- what must hold at the port ----
    logic u_rst_q = 1;
    int   since_stop = 0;
    always @(posedge clk) if (!rst) begin
        u_rst_q <= u_rst;
        if (u_rst) begin
            if (p_rd) err("a read while the user is cut off");
            if (p_we && p_be != 0) err("a byte enabled while the user is cut off");
        end else begin
            if (p_rd !== u_rd || p_we !== u_we) err("the port does not see the user's command");
            if ((p_rd || p_we) && (p_addr !== u_addr || p_bcnt !== u_bcnt)) err("the port does not see the user's address");
            if (p_we && (p_din !== u_din || p_be !== u_be)) err("the port does not see the user's data");
        end
        if (u_busy !== p_busy || u_dout_ready !== p_dout_ready || (p_dout_ready && u_dout !== p_dout))
            err("busy or read data changed on the way to the user");
        if (u_rst_q && !u_rst) begin
            if (pw_left != 0) err($sformatf("user released with %0d beats of a write burst missing", pw_left));
            if (rq_addr.size() != 0 || pd_valid) err($sformatf("user released with %0d read beats owed", rq_addr.size()));
        end
        since_stop <= stop ? 0 : since_stop + 1;
        if (u_rst && since_stop > 6000) begin
            err("the user's reset does not end");
            since_stop <= 0;
        end
        if (u_rst && pd_valid) n_dropped++;
    end

    // ---- the user ----
    int  rst_late = 0;                               // clocks its reset arrives late
    logic [3:0] rl = '1;
    wire  user_rst = rst_late == 0 ? u_rst : rl[rst_late - 1];
    always @(posedge clk) rl <= {rl[2:0], u_rst};

    int idle_pct = 30, max_len = 40;
    // its state
    typedef enum int { U_IDLE, U_WR, U_RD, U_PAUSE } ust_t;
    ust_t          ust = U_IDLE;
    int            u_beats = 0;
    logic [AW-1:0] ex_addr [$];                      // read beats it waits for
    longint        n_ok = 0;
    // coverage: where the wish found it
    int cov [8];

    always @(posedge clk) begin
        if (user_rst) begin
            ust <= U_IDLE;
            u_rd <= 0; u_we <= 0;
            // what a user in reset shows on its other lines is anything
            u_addr <= AW'($urandom); u_bcnt <= 8'($urandom); u_be <= 8'($urandom); u_din <= {$urandom, $urandom};
            ex_addr.delete();
        end else begin
            // read data, for it alone now
            if (u_dout_ready) begin
                if (ex_addr.size() == 0) err("user: read data nobody asked for");
                else begin
                    if (u_dout !== held(ex_addr[0])) err("user: wrong read data");
                    else n_ok++;
                    void'(ex_addr.pop_front());
                end
            end
            case (ust)
            U_IDLE: if (int'($urandom_range(0, 99)) >= idle_pct) begin
                int len = ($urandom_range(0, 19) == 0) ? 255 : $urandom_range(1, max_len);
                u_addr <= AW'($urandom);
                u_bcnt <= 8'(len);
                u_beats <= len;
                if ($urandom_range(0, 1) == 1 && ex_addr.size() < 2000) begin
                    u_rd <= 1; ust <= U_RD;
                end else begin
                    u_we <= 1; ust <= U_WR;
                    u_din <= {$urandom, $urandom}; u_be <= 8'($urandom) | 8'h01;
                end
            end
            U_RD: if (!u_busy) begin
                for (int i = 0; i < u_beats; i++) ex_addr.push_back(u_addr + AW'(i));
                u_rd <= 0; ust <= U_IDLE;
            end
            U_WR: if (!u_busy) begin
                u_din <= {$urandom, $urandom}; u_be <= 8'($urandom) | 8'h01;
                if (u_beats == 1) begin
                    u_we <= 0; ust <= U_IDLE;
                end else if ($urandom_range(0, 9) == 0) begin
                    // a pause between two beats of a burst
                    u_we <= 0;
                    u_beats <= u_beats - 1;
                    ust <= U_PAUSE;
                end else
                    u_beats <= u_beats - 1;
            end
            U_PAUSE: if ($urandom_range(0, 2) == 0) begin
                u_we <= 1; ust <= U_WR;              // the burst goes on
            end
            default: ;
            endcase
        end
    end

    // where a wish finds the port
    logic stop_q = 0;
    always @(posedge clk) begin
        stop_q <= stop;
        if (stop && !stop_q) begin
            if (pw_left == 0 && rq_addr.size() == 0 && !p_rd && !p_we) cov[0]++;      // idle
            if (p_we && p_busy && pw_left == 0) cov[1]++;                           // a first beat waiting
            if (p_we && p_busy && pw_left != 0) cov[2]++;                           // a later beat waiting
            if (pw_left != 0 && !p_we) cov[3]++;                                    // a pause in a burst
            if (pw_left == 1 && p_we && !p_busy) cov[4]++;                          // the last beat being taken
            if (p_rd && p_busy) cov[5]++;                                           // a read waiting
            if (rq_addr.size() != 0) cov[6]++;                                      // read data owed
            if (p_rd && !p_busy) cov[7]++;                                          // a read being taken
        end
    end

    task automatic wish(input int len);
        @(negedge clk); stop = 1;
        repeat (len) @(negedge clk);
        stop = 0;
    endtask
    task automatic settle();
        wait (!u_rst);
        repeat ($urandom_range(20, 400)) @(negedge clk);
    endtask

    int unsigned seed0;
    initial begin
        seed0 = $urandom;
        repeat (4) @(negedge clk);
        if (!u_rst) err("the user is not held while the clock is not good");
        rst = 0;
        wait (!u_rst);

        // one scene, the wish a clock later each time: every point of a write burst and a read
        for (int late = 0; late < 2; late++) begin
            rst_late = late * 3;
            for (int k = 0; k < 400; k++) begin
                // the same traffic each time
                void'($urandom(32'd77 + late));
                idle_pct = 10; max_len = 12; busy_pct = 35; gap_pct = 30;
                wait (!u_rst);
                repeat (10) @(negedge clk);
                repeat (k) @(negedge clk);
                void'($urandom(k * 7919 + 13));
                wish($urandom_range(1, 30));
                wait (!u_rst);
                repeat (40) @(negedge clk);
            end
        end
        // any traffic, wishes at any time
        void'($urandom(seed0));
        for (int n = 0; n < 6000; n++) begin
            if (n % 200 == 0) begin
                rst_late = ($urandom_range(0, 1) == 1) ? 3 : 0;
                idle_pct = $urandom_range(0, 90); max_len = $urandom_range(1, 64);
                busy_pct = $urandom_range(0, 85); gap_pct = $urandom_range(0, 70);
                lat_min = $urandom_range(1, 6); lat_max = lat_min + $urandom_range(0, 30);
            end
            repeat ($urandom_range(1, 300)) @(negedge clk);
            wish(($urandom_range(0, 3) == 0) ? 1 : $urandom_range(1, 60));
            if ($urandom_range(0, 3) != 0) settle();
        end
        stop = 0;
        settle();
        repeat (2000) @(negedge clk);

        $display("tb_own_guard: %0d write beats (%0d with no byte enabled), %0d read beats (%0d dropped), %0d read back by the user, %0d errors",
                 n_wbeats, n_fill, n_rbeats, n_dropped, n_ok, errors);
        $display("  wishes found the port: idle %0d, first beat waiting %0d, later beat waiting %0d, pause in a burst %0d, last beat taken %0d, read waiting %0d, read data owed %0d, read taken %0d",
                 cov[0], cov[1], cov[2], cov[3], cov[4], cov[5], cov[6], cov[7]);
        foreach (cov[i]) if (cov[i] < 20) begin errors++; $display("ERROR: case %0d was met only %0d times", i, cov[i]); end
        if (errors == 0 && n_fill > 1000 && n_dropped > 1000 && n_ok > 10000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
endmodule
