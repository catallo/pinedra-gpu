// The command processor with ES2 = 0 and 1, each with a ring of its own (gen.py): the identity tag, the draws that
// come out of the ring, the packets counted and the flag for an unknown opcode. A packet of a wrong length shows as
// a wrong draw or count. The units behind the command processor are always ready here.
`timescale 1ns/1ps
module tb_es2_cmd;
    localparam logic [31:0] CTRL = 32'h3100_0000, RING = 32'h3000_0000, HEAP = 32'h3200_0000;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int nwords [2], npackets [2], ndraws [2], bad [2];
    logic [1:0] finished;

    generate for (genvar g = 0; g < 2; g = g + 1) begin : c
        // ---- memory: 64-bit words, one read at a time, random wait requests
        logic [63:0] mem [logic [28:0]];
        logic m_rd, m_we, m_busy = 0, m_ready = 0; logic [28:0] m_addr; logic [7:0] m_bcnt, m_be;
        logic [63:0] m_din, m_dout = '0;
        logic [28:0] wa, ra; int wn = 0, rn = 0, rwait = 0;
        function automatic logic [63:0] rd(input logic [31:0] a);
            return mem.exists(a[31:3]) ? mem[a[31:3]] : 64'd0;
        endfunction
        always @(posedge clk) begin
            m_busy <= $urandom_range(3) == 0; m_ready <= 1'b0;
            if (m_we && !m_busy) begin
                logic [28:0] a; logic [63:0] x;
                a = (wn == 0) ? m_addr : wa;
                x = rd({a, 3'd0});
                for (int b = 0; b < 8; b++) if (m_be[b]) x[8*b +: 8] = m_din[8*b +: 8];
                mem[a] = x;
                wa = a + 29'd1; wn = (wn == 0) ? int'(m_bcnt) - 1 : wn - 1;
            end
            if (m_rd && !m_busy) begin ra = m_addr; rn = int'(m_bcnt); rwait = 9; end
            else if (rwait > 0) rwait--;
            else if (rn > 0) begin m_ready <= 1'b1; m_dout <= rd({ra, 3'd0}); ra = ra + 29'd1; rn--; end
        end

        // ---- the units behind: ready, and a frame takes a few clocks
        logic d_valid, d_ready, fe_req, fe_done = 0, r_start; logic [5:0] frame = '0;
        logic [31:0] d_vbase, d_count, d_ibase;
        always @(posedge clk) begin d_ready <= $urandom_range(2) == 0; fe_done <= fe_req; frame <= {frame[4:0], r_start}; end
        cmd_proc #(.CTRL(CTRL), .VERSION(32'd7), .POLL(64), .POLL_BUSY(64), .ES2(g == 1)) u (.clk, .rst,
            .m_rd, .m_we, .m_addr, .m_bcnt, .m_din, .m_be, .m_busy, .m_dout, .m_dout_ready(m_ready),
            .r_start, .r_desc(), .r_done(frame[5]), .r_bad(1'b0), .r_cycles(32'd0),
            .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt(),
            .x_flags(), .x_fmt(), .x_sx0(), .x_sy0(), .x_sx1(), .x_sy1(), .x_cull(), .x_pof(), .x_pou(), .x_fbw(), .x_fbh(),
            .x_state(), .f_idle(1'b1), .s_idle(1'b1), .b_idle(1'b1), .bin_base(), .bin_lines(), .tiles_x(), .tiles_y(),
            .clr_valid(), .clr_ready(1'b1), .clr_x0(), .clr_y0(), .clr_x1(), .clr_y1(), .clr_mask(), .clr_state(),
            .fe_req, .fe_done, .table_base(32'd0), .b_overflow(1'b0), .b_ovf_clear(), .st_stall(32'd0), .st_underrun(16'd0),
            .st_held(16'd0), .frame_fb(), .fb_hold(1'b0), .fb_waited(), .in_order(), .alive(), .analog_h(), .analog_v(),
            .analog_mix(), .analog_set(), .wait_max(), .osd_hide(), .hold_v(), .hold_m(), .scan_cfg(), .frame_busy());

        // ---- the draws, against the ring's
        logic [31:0] ring [0:8191]; logic [95:0] draws [0:1023]; int nd = 0;
        always @(posedge clk) if (d_valid && d_ready) begin
            if (nd >= ndraws[g] || {d_vbase, d_count, d_ibase} !== draws[nd]) begin
                if (bad[g] < 5) $display("ES2=%0d: draw %0d is %h %h %h", g, nd, d_vbase, d_count, d_ibase);
                bad[g]++;
            end
            nd++;
        end
        task automatic expect64(input string what, input logic [31:0] a, input logic [63:0] want);
            if (rd(a) !== want) begin $display("ES2=%0d: %s is %h, not %h", g, what, rd(a), want); bad[g]++; end
        endtask
        task automatic run_to(input int tail, input logic [31:0] fence);
            int k; k = 0;
            mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'd1, 20'(tail)};
            while ((rd(CTRL + 32'h1000) != 64'(fence) || rd(CTRL + 32'h38) != {32'd1, 12'd0, 20'(tail)}) && k < 400000) begin
                @(posedge clk); #1; k++;
            end
            if (k == 400000) begin $display("ES2=%0d: the ring does not end", g); bad[g]++; end
        endtask
        initial begin
            finished[g] = 1'b0;
            wait (!rst);
            $readmemh(g == 1 ? "es2.hex" : "gl.hex", ring, 0, nwords[g] - 1);
            $readmemh(g == 1 ? "es2_draws.hex" : "gl_draws.hex", draws, 0, ndraws[g] - 1);
            // after the ring: an opcode that neither core knows, and a fence
            ring[nwords[g]] = 32'h0900_0000; ring[nwords[g] + 1] = 32'h0500_0000;
            ring[nwords[g] + 2] = CTRL + 32'h1000; ring[nwords[g] + 3] = 32'hBAD;
            for (int i = 0; i < nwords[g] + 4; i += 2) mem[29'((RING >> 3) + (i >> 1))] = {ring[i + 1], ring[i]};
            repeat (2000) @(posedge clk); #1;
            expect64("the identity", CTRL + 32'h10, {32'd7, g == 1 ? "2SEP" : "RDNP"});
            mem[29'((CTRL + 32'h20) >> 3)] = {32'd8192, RING};
            mem[29'((CTRL + 32'h28) >> 3)] = {32'h0100_0000, HEAP};
            run_to(nwords[g], 32'h600D);
            expect64("the status word", CTRL + 32'h18, {30'd0, g == 0, 1'b0, 32'(npackets[g])});
            run_to(nwords[g] + 4, 32'hBAD);
            expect64("the status word after opcode 9", CTRL + 32'h18, {30'd0, 1'b1, 1'b0, 32'(npackets[g] + 2)});
            if (nd != ndraws[g]) begin $display("ES2=%0d: %0d draws of %0d", g, nd, ndraws[g]); bad[g]++; end
            finished[g] = 1'b1;
        end
    end endgenerate

    initial begin
        int fd, n;
        fd = $fopen("info.txt", "r"); n = 0;
        for (int g = 0; g < 2; g++) n += $fscanf(fd, "%d %d %d", nwords[g], npackets[g], ndraws[g]);
        if (n != 6) $fatal(1, "info.txt");
        repeat (10) @(posedge clk); #1; rst = 0;
        wait (&finished);
        $display("cmd: %0d and %0d packets, %0d wrong", npackets[0], npackets[1], bad[0] + bad[1]);
        if (bad[0] + bad[1] != 0) $fatal; $finish;
    end
endmodule
