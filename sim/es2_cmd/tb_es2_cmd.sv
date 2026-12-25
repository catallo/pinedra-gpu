// The command processor and the record reader with ES2 = 0 and 1, each pair with a ring of its own (gen.py).
//   command processor  the identity tag; the draws that come out of the ring with their format and state; the packets counted;
//                      the flag for an unknown opcode; the last frame's state snapshots in memory. A packet of a
//                      wrong length shows as a wrong draw or count. Then a second session: it starts with the
//                      registers' reset values
//   record reader      afterwards, a tile list with a clear record for each of these snapshots: the groups of words
//                      that come out. They are taken slowly at first, so that the reader's FIFO fills up
// The ring comes in parts, and the memory is busy for long now and then. The units behind the command processor are
// always ready here.
`timescale 1ns/1ps
module tb_es2_cmd;
    localparam logic [31:0] CTRL = 32'h3100_0000, RING = 32'h3000_0000, HEAP = 32'h3200_0000;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int nverts, nwords [2], npackets [2], ndraws [2], nsnaps [2], ndescs [2], bad [2];
    logic [1:0] finished;

    generate for (genvar g = 0; g < 2; g = g + 1) begin : c
        // ---- memory: 64-bit words, one read at a time, random wait requests
        logic [63:0] mem [logic [28:0]];
        logic m_rd, m_we, m_busy = 0, m_ready = 0; logic [28:0] m_addr; logic [7:0] m_bcnt, m_be;
        logic [63:0] m_din, m_dout = '0;
        logic [28:0] wa, ra; int wn = 0, rn = 0, rwait = 0, hold = 0;
        logic f_rd, f_ready = 0; logic [28:0] f_addr; logic [7:0] f_bcnt; logic [63:0] f_dout = '0;
        logic [36:0] fq [$]; int fwait = 0;     // the record reader's reads: {length, address}; 12 clocks at least
        function automatic logic [63:0] rd(input logic [31:0] a);
            return mem.exists(a[31:3]) ? mem[a[31:3]] : 64'd0;
        endfunction
        always @(posedge clk) begin
            // now and then the port is taken for long, as by the other units' bursts: the queue of writes fills up
            if (hold > 0) hold--; else if ($urandom_range(150) == 0) hold = $urandom_range(400);
            m_busy <= hold > 0 || $urandom_range(3) == 0; m_ready <= 1'b0;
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
            f_ready <= 1'b0;
            if (f_rd && !m_busy) begin if (fq.size() == 0) fwait = 12; fq.push_back({f_bcnt, f_addr}); end
            if (fwait > 0) fwait--;
            else if (fq.size() > 0 && $urandom_range(3) != 0) begin
                f_ready <= 1'b1; f_dout <= rd({fq[0][28:0], 3'd0});
                fq[0] = {fq[0][36:29] - 8'd1, fq[0][28:0] + 29'd1};
                if (fq[0][36:29] == 8'd0) void'(fq.pop_front());
            end
        end

        // ---- the units behind: ready, and a frame takes a few clocks
        logic d_valid, d_ready, fe_req, fe_done = 0, r_start; logic [5:0] frame = '0;
        logic [31:0] d_vbase, d_count, d_ibase, x_pof, x_pou, bin_base; logic [15:0] x_sx0, x_sy0, x_sx1, x_sy1, x_state;
        logic [2:0] x_cull; logic d_fmt, x_fmt; logic [5:0] x_comps;
        always @(posedge clk) begin d_ready <= $urandom_range(2) == 0; fe_done <= fe_req; frame <= {frame[4:0], r_start}; end
        cmd_proc #(.CTRL(CTRL), .VERSION(32'd7), .IFACE(16'd29), .POLL(64), .POLL_BUSY(64), .ES2(g == 1)) u (.clk, .rst,
            .m_rd, .m_we, .m_addr, .m_bcnt, .m_din, .m_be, .m_busy, .m_dout, .m_dout_ready(m_ready),
            .r_start, .r_desc, .r_done(frame[5]), .r_bad(1'b0), .r_cycles(32'd0),
            .v_we, .v_i, .v_w, .v_start, .v_w0, .v_vsize, .v_done,
            .d_valid, .d_ready, .d_vbase, .d_count, .d_ibase, .d_fmt,
            .x_flags(), .x_fmt, .x_comps, .x_sx0, .x_sy0, .x_sx1, .x_sy1, .x_cull, .x_pof, .x_pou, .x_fbw(), .x_fbh(),
            .x_state, .f_idle(1'b1), .s_idle(1'b1), .b_idle(1'b1), .bin_base, .bin_lines(), .tiles_x(), .tiles_y(),
            .clr_valid(), .clr_ready(1'b1), .clr_x0(), .clr_y0(), .clr_x1(), .clr_y1(), .clr_mask(), .clr_state(),
            .fe_req, .fe_done, .table_base(32'd0), .b_overflow(1'b0), .b_ovf_clear(), .st_stall(32'd0), .st_underrun(16'd0),
            .st_held(16'd0), .frame_fb(), .fb_hold(1'b0), .fb_waited(), .in_order(), .alive(), .analog_h(), .analog_v(),
            .analog_mix(), .analog_set(), .wait_max(), .osd_hide(), .hold_v(), .hold_m(), .scan_cfg(), .frame_busy());

        // ---- vertices: the packets' words and VARYING_SIZE. Each takes a while, and what must wait for it waits
        logic v_we, v_start, v_done = 0; logic [2:0] v_i; logic [31:0] v_w; logic [23:0] v_w0; logic [15:0] v_vsize;
        logic [7:0][31:0] vt = '0, vw [0:1023]; int nv = 0, vwait = 0;
        always @(posedge clk) begin
            v_done <= vwait == 1; if (vwait > 0) vwait--;
            if (vwait > 0 && (v_we || v_start || r_start || fe_req || (d_valid && !$past(d_valid)))) begin $display("ES2=%0d: did not wait for the vertices", g); bad[g]++; end
            if (v_we) vt[v_i] = v_w;
            if (v_start) begin
                vt[0] = {8'h0A, v_w0}; vt[7] = {16'd0, v_vsize}; vwait = $urandom_range(300) + 2;
                if (nv >= nverts || vt !== vw[nv]) begin
                    if (bad[g] < 5) $display("ES2=%0d: VERTS %0d is %h, not %h", g, nv, vt, vw[nv]);
                    bad[g]++;
                end
                nv++;
            end
        end

        // ---- the frames' descriptors: the clear map, the target, the flags (bit 0, two samples, is not compared) and the
        // depth's address
        logic [31:0] r_desc; logic [223:0] descs [0:511]; int nf = 0;
        always @(posedge clk) if (r_start) begin
            logic [223:0] h; logic [63:0] w2;
            w2 = rd(r_desc + 32'd16); w2[32] = 1'b0;
            h = {rd(r_desc + 32'd48), 32'(rd(r_desc + 32'd32) >> 32), w2, rd(r_desc + 32'd8)};
            if (nf >= ndescs[g] || h !== descs[nf]) begin
                if (bad[g] < 5) $display("ES2=%0d: descriptor %0d is %h, not %h", g, nf, h, descs[nf]);
                bad[g]++;
            end
            nf++;
        end

        // ---- the draws, against the ring's
        logic [31:0] ring [0:8191]; logic [8:0][31:0] draws [0:1023], d; int nd = 0;
        assign d = {d_vbase, d_count, d_ibase, {9'd0, d_fmt ^ x_fmt, g == 1 ? x_comps : 6'(x_fmt), x_state}, x_sy0, x_sx0, x_sy1, x_sx1, 29'(draws[nd][2] >> 3), x_cull, x_pof, x_pou};
        always @(posedge clk) if (d_valid && d_ready) begin
            if (nd >= ndraws[g] || d !== draws[nd]) begin
                if (bad[g] < 5) $display("ES2=%0d: draw %0d is %h, not %h", g, nd, d, draws[nd]);
                bad[g]++;
            end
            nd++;
        end
        task automatic expect64(input string what, input logic [31:0] a, input logic [63:0] want);
            if (rd(a) !== want) begin $display("ES2=%0d: %s is %h, not %h", g, what, rd(a), want); bad[g]++; end
        endtask
        task automatic run_to(input int epoch, input int tail, input logic [31:0] fence);
            int k; k = 0;
            mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'(epoch), 20'(tail)};
            while ((rd(CTRL + 32'h1000) != 64'(fence) || rd(CTRL + 32'h38) != {32'(epoch), 12'd0, 20'(tail)}) && k < 400000) begin
                @(posedge clk); #1; k++;
            end
            if (k == 400000) begin $display("ES2=%0d: the ring does not end", g); bad[g]++; end
        endtask
        // the ring up to `words` in parts of a few packets, as a driver sends a frame before it is complete: the status words
        // then follow right behind a state's snapshot
        task automatic in_parts(input int words);
            int at, left, k; at = 0; left = 1;
            while (at < words) begin
                case (ring[at][31:24])
                    8'h01: at += 2;  8'h02, 8'h07: at += 4;  8'h05: at += 3;  8'h06: at += 9;  8'h08: at += g == 1 ? 2 : 1;  8'h09: at += g == 1 ? 3 : 1;  8'h0A: at += g == 1 ? 7 : 1;  default: at += 1;
                endcase
                left--;
                if (left == 0 && at < words) begin
                    left = $urandom_range(12) + 1; k = 0;
                    mem[29'((CTRL + 32'h30) >> 3)] = {32'd0, 12'd1, 20'(at)};
                    while (rd(CTRL + 32'h38) != {32'd1, 12'd0, 20'(at)} && k < 400000) begin @(posedge clk); #1; k++; end
                    if (k == 400000) begin $display("ES2=%0d: the ring does not go on at %0d", g, at); bad[g]++; end
                end
            end
        endtask
        // ---- the record reader
        localparam int SW = g == 1 ? 57 : 24;   // words of a snapshot that it gives
        localparam int SL = g == 1 ? 64 : 32;   // words of a snapshot
        logic f_start = 0, c_v, d_v, s_v, s_pop = 0; logic [1:0] c_kind; logic [191:0] s_out;
        logic [63:0] snaps [0:32767]; int nw = 0, ncyc = 0; logic f_done = 0;
        rec_fetch #(.SNAP_GROUPS(g == 1 ? 19 : 8), .SNAP_BYTES(8 * SL)) f (.clk, .rst, .start(f_start), .table_base(HEAP - 32'h10000), .tiles_x(16'd1), .tiles_y(16'd1),
            .state_base(bin_base), .m_rd(f_rd), .m_addr(f_addr), .m_bcnt(f_bcnt), .m_busy, .m_dout(f_dout), .m_dout_ready(f_ready),
            .c_v, .c_pop(c_v), .c_kind, .c_tx(), .c_ty(), .c_lines(), .d_v, .d_pop(d_v), .d_out(), .s_v, .s_pop, .s_out);
        always @(posedge clk) begin
            ncyc <= f_start ? 0 : ncyc + 1;
            s_pop <= (ncyc < 3000) ? $urandom_range(60) == 0 : $urandom_range(1) == 0;
            if (c_v && c_kind == 2'd3) f_done <= 1'b1;
            if (s_v && s_pop) begin
                for (int i = 0; i < 3; i++) if (s_out[64*i +: 64] !== snaps[SL * (nw / SW) + nw % SW + i]) begin
                    if (bad[g] < 5) $display("ES2=%0d: the reader's snapshot %0d, word %0d is %h", g, nw / SW, nw % SW + i, s_out[64*i +: 64]);
                    bad[g]++;
                end
                nw += 3;
            end
        end
        task automatic read_records();
            logic [31:0] chunk, rec; int k;
            chunk = HEAP - 32'hF000; rec = HEAP - 32'h80000; k = 0;
            mem[29'((HEAP - 32'h10000) >> 3)] = {32'd0, chunk};
            for (int n = 0; n < nsnaps[g]; n++) begin                   // 15 entries a chunk, then the next one's address
                logic [31:0] e; e = rec | 32'd1;
                if (n % 15 == 0) for (int i = 0; i < 8; i++) mem[29'((chunk >> 3) + i)] = 64'd0;
                mem[29'((chunk >> 3) + (n % 15) / 2)] |= (n % 2 == (n / 15) % 2) ? {32'd0, e} : {e, 32'd0};
                mem[29'(rec >> 3)] = {32'd0, 16'(n), 16'h0001};
                rec += 32'd64;
                if (n % 15 == 14) begin chunk += 32'd64; mem[29'((chunk >> 3) - 1)] |= {chunk, 32'd0}; end
            end
            if (nsnaps[g] % 15 == 0) for (int i = 0; i < 8; i++) mem[29'((chunk >> 3) + i)] = 64'd0;
            @(posedge clk); #1; f_start = 1; @(posedge clk); #1; f_start = 0;
            while (!(f_done && nw == SW * nsnaps[g]) && k < 100000) begin @(posedge clk); #1; k++; end
            repeat (200) @(posedge clk);
            if (nw != SW * nsnaps[g]) begin $display("ES2=%0d: the reader gave %0d words, not %0d", g, nw, SW * nsnaps[g]); bad[g]++; end
        endtask
        initial begin
            finished[g] = 1'b0;
            wait (!rst);
            $readmemh(g == 1 ? "es2.hex" : "gl.hex", ring, 0, nwords[g] - 1);
            $readmemh(g == 1 ? "es2_draws.hex" : "gl_draws.hex", draws, 0, ndraws[g] - 1);
            $readmemh(g == 1 ? "es2_desc.hex" : "gl_desc.hex", descs, 0, ndescs[g] - 1);
            if (g == 1) $readmemh("es2_verts.hex", vw, 0, nverts - 1);
            $readmemh(g == 1 ? "es2_state.hex" : "gl_state.hex", snaps, 0, SL * nsnaps[g] + SL - 1);
            // after the ring: an opcode that neither core knows, and a fence
            ring[nwords[g]] = g == 1 ? 32'h0B00_0000 : 32'h0900_0000; ring[nwords[g] + 1] = 32'h0500_0000;   // the first unknown opcode
            ring[nwords[g] + 2] = CTRL + 32'h1000; ring[nwords[g] + 3] = 32'hBAD;
            for (int i = 0; i < nwords[g] + 4; i += 2) mem[29'((RING >> 3) + (i >> 1))] = {ring[i + 1], ring[i]};
            repeat (2000) @(posedge clk); #1;
            while (!u.armed) begin @(posedge clk); #1; end          // the first poll: a session that is there already is an old one
            expect64("the identity", CTRL + 32'h10, {32'd7, g == 1 ? "2SEP" : "RDNP"});
            mem[29'((CTRL + 32'h20) >> 3)] = {32'd8192, RING};
            mem[29'((CTRL + 32'h28) >> 3)] = {32'h0100_0000, HEAP};
            repeat (40) @(posedge clk); #1;           // a poll that began before has not seen the ring's place: the tail comes after it
            in_parts(nwords[g]);
            run_to(1, nwords[g], 32'h600D);
            expect64("the status word", CTRL + 32'h18, {30'd0, g == 0, 1'b0, 32'(npackets[g])});
            run_to(1, nwords[g] + 4, 32'hBAD);
            expect64("the identity", CTRL + 32'h10, {32'd7, g == 1 ? 32'h3253_4550 : 32'h5244_4E50});
            expect64("the interface level", CTRL + 32'hC0, {g == 1 ? 32'h3253_4550 : 32'h5244_4E50, 16'd7, 16'd29});
            expect64("the status word after an unknown opcode", CTRL + 32'h18, {30'd0, 1'b1, 1'b0, 32'(npackets[g] + 2)});
            for (int n = 0; n < nsnaps[g]; n++) for (int i = 0; i < SL; i++)
                if (rd(bin_base + 32'(8 * SL * n + 8 * i)) !== snaps[SL * n + i]) begin
                    if (bad[g] < 5) $display("ES2=%0d: snapshot %0d, word %0d is %h, not %h", g, n, i, rd(bin_base + 32'(8 * SL * n + 8 * i)), snaps[SL * n + i]);
                    bad[g]++;
                end
            read_records();
            // the second session: DRAW 1 2 3 with eight varyings, and a fence
            mem[29'(RING >> 3)] = {32'd1, 32'h0218_0000}; mem[29'((RING >> 3) + 1)] = {32'd3, 32'd2};
            mem[29'((RING >> 3) + 2)] = {CTRL + 32'h1000, 32'h0500_0000}; mem[29'((RING >> 3) + 3)] = 64'h5E55;
            run_to(2, 7, 32'h5E55);
            for (int i = 0; i < SL; i++) expect64($sformatf("word %0d of a new session's snapshot", i), HEAP + 32'(8 * i), snaps[SL * nsnaps[g] + i]);
            if (nd != ndraws[g]) begin $display("ES2=%0d: %0d draws of %0d", g, nd, ndraws[g]); bad[g]++; end
            if (nf != ndescs[g]) begin $display("ES2=%0d: %0d frames of %0d", g, nf, ndescs[g]); bad[g]++; end
            if (nv != (g == 1 ? nverts : 0)) begin $display("ES2=%0d: %0d VERTS of %0d", g, nv, nverts); bad[g]++; end
            finished[g] = 1'b1;
        end
    end endgenerate

    initial begin
        int fd, n;
        fd = $fopen("info.txt", "r"); n = 0;
        for (int g = 0; g < 2; g++) n += $fscanf(fd, "%d %d %d %d %d", nwords[g], npackets[g], ndraws[g], nsnaps[g], ndescs[g]);
        n += $fscanf(fd, "%d", nverts);
        if (n != 11) $fatal(1, "info.txt");
        repeat (10) @(posedge clk); #1; rst = 0;
        wait (&finished);
        $display("cmd: %0d and %0d packets, %0d and %0d snapshots, %0d wrong", npackets[0], npackets[1], nsnaps[0], nsnaps[1], bad[0] + bad[1]);
        if (bad[0] + bad[1] != 0) $fatal; $finish;
    end
endmodule
