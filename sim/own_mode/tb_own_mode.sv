// tb_own_mode.sv - Bench of fpga/own/vid_mode.sv
//
// Plays main's side (a mode's timing, the PLL's writes, the configuration word) and Intel's
// PLL Reconfig block on its own clock (it takes a write only while its wait signal is low,
// raises it behind a write to "start" and keeps it up until the PLL has locked again), and
// checks doc/FRAMEWORK_INTERFACE.md section 8: every write reaches the block once, unchanged
// and in order; the start (address 2, data 0) is added once the mode is whole and the
// configuration word has followed, at HDMI's next vertical sync, or at once when no mode
// runs, or after a time when there is no sync; a new mode begun before that takes it back;
// the output stops with the start and runs again, with the new timing, once the block is at
// rest and the PLL has stayed locked; a PLL that does not lock gets the block reset.

`timescale 1ns/1ps
module tb_own_mode;
    localparam int VS_WAIT = 4000, TRY = 60000, LOCKED = 500;
    logic clk = 0, mclk = 0, rst = 1, mrst = 1;
    always #5 clk = ~clk;
    always #10.3 mclk = ~mclk;

    logic        vm_start = 0, vm_done = 0, cfg_set = 0, pll_wr = 0;
    logic [5:0]  pll_addr = 0;
    logic [31:0] pll_data = 0;
    logic [11:0] vm_w = 0, vm_hfp = 0, vm_hs = 0, vm_hbp = 0, vm_h = 0, vm_vfp = 0, vm_vs = 0, vm_vbp = 0;
    logic        vm_rep = 0, vm_hpol = 0, vm_vpol = 0;
    logic        hdmi_vs = 0, pll_locked = 0;
    logic        run, t_hpol, t_vpol, t_rep, m_write, m_wait, m_reset;
    logic [12:0] t_hact, t_hfp, t_hs, t_hbp;
    logic [11:0] t_vact, t_vfp, t_vs, t_vbp, m_w;
    logic [5:0]  m_addr;
    logic [31:0] m_data;

    vid_mode #(.VS_WAIT(VS_WAIT), .TRY(TRY), .LOCKED(LOCKED)) dut (.*);

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 25) $display("ERROR %0t: %s", $time, s);
    endtask

    // ---- the block and the PLL ----
    logic [37:0] sent [$];                           // what main has sent and the block has not had yet
    int n_dropped = 0;                               // writes sent that the block must not get
    int pushed = 0, popped = 0, due = 0;             // writes sent, writes the block has had, those a start waits for
    int          busy = 0;                           // clocks of reconfiguration left
    int          unlock = 0;                         // clocks the PLL stays out of lock
    bit          slow = 0;
    bit          dead = 0;                           // the PLL does not lock on this mode
    int          n_writes = 0, n_starts = 0, n_resets = 0;
    longint      t_start = 0;                        // when the last start came
    logic        m_reset_q = 0;
    bit          start_ok = 0;                       // a start is due
    assign m_wait = busy != 0 || !pll_locked || m_reset;
    always @(posedge mclk) begin
        m_reset_q <= m_reset;
        if (m_reset && !m_reset_q) begin n_resets++; dead = 0; busy = 0; unlock = 30; end
        if (m_reset) pll_locked <= 0;
        else if (unlock != 0) begin unlock--; pll_locked <= 0; end
        else if (!dead) pll_locked <= 1;
        if (busy != 0 && !dead) busy--;
        if (m_write && !m_wait) begin
            n_writes++;
            if (m_addr == 6'd2) begin
                if (m_data != 0) err("a start with data");
                if (!start_ok) err("a start that is not due");
                start_ok = 0;
                n_starts++;
                t_start = $time;
                busy = slow ? 3000 : $urandom_range(20, 400);
                unlock = busy + $urandom_range(0, 200);
                pll_locked <= 0;
                if (popped < due) err("the start before the mode's last write");
            end else begin
                if (sent.size() == 0) err($sformatf("a write nobody sent: %0d %08x", m_addr, m_data));
                else begin
                    automatic logic [37:0] e = sent.pop_front();
                    popped++;
                    if ({m_addr, m_data} !== e) err($sformatf("write %0d %08x, sent was %0d %08x", m_addr, m_data, e[37:32], e[31:0]));
                end
            end
        end
    end
    // a write is held until taken
    logic        w_q = 0;
    logic [37:0] w_hold;
    always @(posedge mclk) begin
        w_q <= m_write && m_wait;
        if (m_write && w_q && {m_addr, m_data} !== w_hold) err("a write changed while the block made it wait");
        w_hold <= {m_addr, m_data};
    end

    // ---- HDMI's vertical sync while the output runs ----
    int vs_period = 3000;
    bit vs_on = 1;
    initial forever begin
        repeat (vs_period) @(posedge clk);
        if (run && vs_on) begin
            hdmi_vs = 1;
            repeat (40) @(posedge clk);
            hdmi_vs = 0;
        end
    end
    longint t_vs_rise = 0;
    always @(posedge hdmi_vs) t_vs_rise = $time;

    // ---- the output: stops with a start, runs again with the block at rest and the PLL locked ----
    logic run_q = 0;
    longint t_lock = 0, t_fall = 0;
    always @(posedge pll_locked) t_lock = $time;
    always @(posedge clk) if (!rst) begin
        run_q <= run;
        if (run && !run_q) begin
            if (m_wait) err("the output runs while the block is not at rest");
            if ($time - t_lock < LOCKED * 10) err("the output runs before the PLL has stayed locked");
        end
        if (!run && run_q) t_fall = $time;
    end

    // ---- main ----
    int n_late = 0;
    int exp_w, exp_hfp, exp_hs, exp_hbp, exp_h, exp_vfp, exp_vs, exp_vbp, exp_rep;
    task automatic pulse(ref logic s);
        @(negedge clk); s = 1; @(negedge clk); s = 0;
    endtask
    // a mode's words as ctl_system gives them: the timing, the first PLL address with "done", then the writes
    task automatic send_mode(input int nwr, input bit rep);
        vm_w = 12'($urandom_range(160, 2000)); vm_hfp = 12'($urandom_range(1, 200)); vm_hs = 12'($urandom_range(1, 200));
        vm_hbp = 12'($urandom_range(1, 300)); vm_h = 12'($urandom_range(120, 1200)); vm_vfp = 12'($urandom_range(1, 40));
        vm_vs = 12'($urandom_range(1, 10)); vm_vbp = 12'($urandom_range(1, 60));
        vm_rep = rep; vm_hpol = 1'($urandom); vm_vpol = 1'($urandom);
        repeat ($urandom_range(2, 30)) @(negedge clk);
        sent.push_back({6'd0, 32'd0});               // the block's way of working, before main's writes
        pushed++;
        pulse(vm_start);
        repeat ($urandom_range(20, 100)) @(negedge clk);
        pulse(vm_done);
        for (int i = 0; i < nwr; i++) begin
            repeat ($urandom_range(3, 60)) @(negedge clk);
            pll_addr = 6'($urandom_range(3, 12)); pll_data = $urandom;
            if (pll_addr > 6'd10) pll_addr = 6'($urandom_range(11, 63));
            // N, M, C, K, bandwidth and charge pump reach the block, K with all its bits and the others with 18; an
            // address main has no use for does not
            if (pll_addr inside {6'd3, 6'd4, 6'd5, 6'd7, 6'd8, 6'd9}) begin
                sent.push_back({pll_addr, pll_addr == 6'd7 ? pll_data : {14'd0, pll_data[17:0]}});
                pushed++;
            end else n_dropped++;
            pulse(pll_wr);
        end
    endtask
    task automatic expect_mode();
        exp_w = int'(vm_w); exp_hfp = int'(vm_hfp); exp_hs = int'(vm_hs); exp_hbp = int'(vm_hbp);
        exp_h = int'(vm_h); exp_vfp = int'(vm_vfp); exp_vs = int'(vm_vs); exp_vbp = int'(vm_vbp); exp_rep = int'(vm_rep);
    endtask
    task automatic check_mode(input string what);
        int k = 1;                                   // pixel repetition is the transmitter's: the timing is main's
        if (int'(t_hact) != k * exp_w || int'(t_hfp) != k * exp_hfp || int'(t_hs) != k * exp_hs || int'(t_hbp) != k * exp_hbp ||
            int'(t_vact) != exp_h || int'(t_vfp) != exp_vfp || int'(t_vs) != exp_vs || int'(t_vbp) != exp_vbp ||
            int'(m_w) != exp_w || int'(t_rep) != exp_rep)
            err($sformatf("%s: the timing in use is not the mode's (%0d x %0d, expected %0d x %0d)", what, t_hact, t_vact, k * exp_w, exp_h));
    endtask
    // the configuration word, and the change that follows
    task automatic config_and_switch(input string what, input bit with_vs);
        int s0 = n_starts;
        longint t_cfg;
        bit was_running = run;
        expect_mode();
        start_ok = 1;
        due = pushed; pulse(cfg_set);
        t_cfg = $time;
        wait (n_starts == s0 + 1);
        if (was_running && with_vs && (t_vs_rise < t_cfg)) err({what, ": the start did not wait for a vertical sync"});
        if (was_running && !with_vs && ($time - t_cfg < longint'(VS_WAIT) * 10)) err({what, ": the start came before the wait for a sync was over"});
        if (run) err({what, ": the output still runs behind the start"});
        if (was_running && with_vs && (t_fall < t_vs_rise || t_fall - t_vs_rise > 200)) err({what, ": the output did not stop at the vertical sync"});
        check_mode(what);
        wait (run);
        check_mode(what);
        repeat (50) @(negedge clk);
    endtask

    initial begin
        repeat (5) @(negedge clk);
        rst = 0;
        repeat (3) @(negedge mclk);
        mrst = 0;
        // before main says anything: 1920 x 1080, running once the PLL has locked
        wait (run);
        if (t_hact != 1920 || t_hfp != 88 || t_hs != 44 || t_hbp != 148 || t_vact != 1080 || t_vfp != 4 || t_vs != 5 || t_vbp != 36 || m_w != 1920)
            err("the mode before main's first is not 1920 x 1080");
        if (n_writes != 0) err("writes before main said anything");
        if (n_resets != 1) err("block and PLL not reset once at the start");

        // modes, one after another
        repeat (6) begin
            send_mode($urandom_range(1, 12), 0);
            repeat ($urandom_range(5, 9000)) @(negedge clk);
            config_and_switch("a mode", 1);
        end
        // pixel repetition
        send_mode(4, 1); config_and_switch("pixel repetition", 1);
        // a configuration word without a mode: nothing
        due = pushed; pulse(cfg_set);
        repeat (2 * VS_WAIT) @(negedge clk);
        if (!run) err("a configuration word alone stopped the output");
        // a mode taken back: begun again before the sync
        send_mode(5, 0);
        vs_on = 0;
        due = pushed; pulse(cfg_set);
        repeat (300) @(negedge clk);
        send_mode(7, 0);
        vs_on = 1;
        repeat (2 * vs_period) @(negedge clk);
        if (!run) err("a start that was taken back was written");
        config_and_switch("the mode behind one taken back", 1);
        // no vertical sync: the start comes after the wait
        send_mode(3, 0);
        vs_on = 0;
        config_and_switch("without a sync", 0);
        vs_on = 1;
        // a mode while the one before is still being switched to: at once, the writes in order
        slow = 1;
        send_mode(6, 0);
        expect_mode();
        start_ok = 1;
        due = pushed; pulse(cfg_set);
        wait (!run);
        send_mode(8, 0);
        if (run) n_late++;                           // (the first change was over already)
        config_and_switch("a mode behind a mode", 1);
        if (sent.size() != 0) err("writes lost");
        slow = 0;
        if (n_late != 0) err("bench: the second mode came after the first change was over");
        // thirty writes at once, then more: the queue holds them
        send_mode(30, 0); config_and_switch("thirty writes", 1);
        // a PLL that does not lock: the block is reset, and the next mode is taken
        send_mode(4, 0);
        expect_mode();
        dead = 1;
        start_ok = 1;
        due = pushed; pulse(cfg_set);
        begin
            automatic int r0 = n_resets;
            wait (n_resets == r0 + 1);
            wait (run);
            check_mode("behind a reset");
        end
        send_mode(5, 0); config_and_switch("a mode behind a reset", 1);

        repeat (1000) @(negedge clk);
        if (sent.size() != 0) err($sformatf("%0d writes never reached the block", sent.size()));
        $display("tb_own_mode: %0d writes, %0d starts, %0d resets, %0d errors", n_writes, n_starts, n_resets, errors);
        if (errors == 0 && n_starts >= 13 && n_resets == 2) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #200ms;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
