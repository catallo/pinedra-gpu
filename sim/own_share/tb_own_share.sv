// port_share.sv behind mem_guard.sv, wired as in pinedra_top.sv: a texture cache's bursts and a sound ring's single reads on
// two clocks, a port with random waits, and resets at any time. Every word must be the one of its address, in order, none
// may be missing, and both users must go on after a reset.
module tb_own_share;
    logic clk = 0, sclk = 0; always #4 clk = ~clk; always #20.3 sclk = ~sclk;
    logic wish = 1; logic [2:0] stop = '1, sstop = '1, yr = '1, cr = '1;
    logic y_rst; wire srst = yr[2] | sstop[2]; wire crst = cr[2];
    always_ff @(posedge clk) begin stop <= {stop[1:0], wish}; cr <= {cr[1:0], y_rst}; end
    always_ff @(posedge sclk) begin sstop <= {sstop[1:0], wish}; yr <= {yr[1:0], y_rst}; end
    logic y_rd, y_busy, y_dr, p_rd, p_busy = 1, p_dr = 0; logic [28:0] y_a, p_a; logic [7:0] y_n, p_n; logic [63:0] y_d, p_d;
    mem_guard #(.AW(29), .DW(64)) u_g2 (.clk, .rst(1'b0), .stop(stop[2]), .u_rst(y_rst), .u_rd(y_rd), .u_we(1'b0), .u_addr(y_a), .u_bcnt(y_n),
        .u_din(64'd0), .u_be(8'd0), .u_busy(y_busy), .u_dout(y_d), .u_dout_ready(y_dr), .p_rd, .p_we(), .p_addr(p_a), .p_bcnt(p_n), .p_din(),
        .p_be(), .p_busy, .p_dout(p_d), .p_dout_ready(p_dr));
    logic t_rd = 0, t_busy, t_dr, s_rd = 0, s_busy, s_dr; logic [28:0] t_a = 0, s_a = 0; logic [63:0] t_d, s_d;
    port_share dut (.clk, .rst(y_rst), .t_rd, .t_addr(t_a), .t_bcnt(8'd8), .t_busy, .t_dout(t_d), .t_dout_ready(t_dr), .sclk, .srst, .s_rd,
        .s_addr(s_a), .s_busy, .s_dout(s_d), .s_dout_ready(s_dr), .p_rd(y_rd), .p_addr(y_a), .p_bcnt(y_n), .p_busy(y_busy), .p_dout(y_d), .p_dout_ready(y_dr));
    function automatic logic [63:0] word(input logic [28:0] a); return {35'h5A5A5A5A5 ^ 35'(a), a}; endfunction

    // the port
    logic [28:0] q [$]; int qt [$], t = 0, bad = 0, nt = 0, ns = 0, nr = 0, rt = 0, rs = 0;
    always @(posedge clk) begin
        t <= t + 1; p_busy <= $urandom_range(3) == 0; p_dr <= 0;
        if (p_rd && !p_busy) for (int i = 0; i < int'(p_n); i++) begin q.push_back(p_a + 29'(i)); qt.push_back(t + 14 + $urandom_range(30)); end
        if (q.size() != 0 && qt[0] <= t) begin p_dr <= 1; p_d <= word(q[0]); void'(q.pop_front()); void'(qt.pop_front()); end
    end
    // the texture cache: up to 16 bursts under way
    logic [28:0] tq [$]; int hold = 0;
    always @(posedge clk) begin
        if (t_dr && !crst && !y_rst) begin           // (between the guard's cut and the core's reset: lost with it)
            if (tq.size() == 0 || t_d !== word(tq[0])) begin bad++; if (bad < 9) $display("%0t: texture word %h, %0d owed", $time, t_d, tq.size()); end
            else begin nt++; rt++; void'(tq.pop_front()); end
        end
        if (t_rd && !t_busy) begin for (int i = 0; i < 8; i++) tq.push_back(t_a + 29'(i)); t_rd <= 0; end
        else if (!t_rd && tq.size() < 128 && $urandom_range(3) != 0) begin t_rd <= 1; t_a <= 29'($urandom); end
        if (crst) begin tq.delete(); t_rd <= 0; end
    end
    // the sound ring: one read under way
    logic pend = 0;
    always @(posedge sclk) begin
        if (s_dr && !srst) begin
            if (!pend || s_d !== word(s_a)) begin bad++; if (bad < 9) $display("%0t: sound word %h for %h, owed %0d", $time, s_d, s_a, pend); end
            else begin ns++; rs++; end
            pend <= 0;
        end
        if (s_rd && !s_busy) begin s_rd <= 0; pend <= 1; end
        else if (!s_rd && !pend && $urandom_range(3) == 0) begin s_rd <= 1; s_a <= 29'($urandom); end
        if (srst) begin s_rd <= 0; pend <= 0; end
    end
    initial begin
        #1000 wish = 0;
        for (int k = 0; k < 300; k++) begin
            #($urandom_range(9000, 3000)); rt = 0; rs = 0; #6000;
            if (rt < 100 || rs < 2) begin bad++; $display("%0t: after reset %0d only %0d texture and %0d sound words", $time, nr, rt, rs); end
            wish = 1; #($urandom_range(400, 40)); wish = 0; nr++;
        end
        $display("%0d resets, %0d texture words, %0d sound words, %0d wrong", nr, nt, ns, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
