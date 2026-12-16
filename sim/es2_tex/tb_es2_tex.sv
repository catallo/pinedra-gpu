// The texture unit, with a memory that answers late and refuses at times, against the model's texels (gen.py).
module tb_es2_tex;
    localparam int MAXR = 1 << 17;
    localparam logic [28:0] BASE = 29'h20000;        // 0x100000 in 64-bit words
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    logic [63:0] mem [0:(1 << 21) - 1]; logic [199:0] in [0:MAXR-1]; logic [63:0] want [0:MAXR-1]; logic [63:0] desc [0:95];
    logic [2:0] d_we = 0; logic [4:0] d_at [3]; logic [63:0] d_w [3];
    logic tq_v = 0, tq_rdy, tr_v, inval = 0; logic [199:0] q = '0; logic [1:0][31:0] tr_rgba;
    logic m_rd, m_busy = 0, m_ready = 0; logic [28:0] m_addr; logic [7:0] m_bcnt; logic [63:0] m_dout = '0; logic [31:0] misses;
    int rows = 0, ni = 0, no = 0, bad = 0, busy = 20, t0 = 0, cyc = 0;
    texel_unit u (.clk, .rst, .d_we, .d_at, .d_w, .inval, .tq_v, .tq_rdy, .tq_row(q[198]), .tq_slot(q[197:196]), .tq_samp(q[195:193]),
        .tq_bias(q[192]), .tq_c(q[191:0]), .tr_v, .tr_rgba, .m_rd, .m_addr, .m_bcnt, .m_busy, .m_dout, .m_dout_ready(m_ready), .st_misses(misses));

    // ---- memory ----
    logic [28:0] rq [$]; int rt [$]; int beat = 0;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        m_busy <= $urandom_range(99) < busy; m_ready <= 1'b0;
        if (m_rd && !m_busy) begin
            if (m_bcnt != 8'd8) begin $display("a read of %0d words", m_bcnt); bad++; end
            rq.push_back(m_addr); rt.push_back(cyc + 20 + $urandom_range(busy));
        end
        if (rq.size() > 0 && cyc >= rt[0] && $urandom_range(99) >= busy) begin
            m_ready <= 1'b1; m_dout <= mem[21'(rq[0] - BASE) + 21'(beat)];
            beat <= beat == 7 ? 0 : beat + 1;
            if (beat == 7) begin void'(rq.pop_front()); void'(rt.pop_front()); end
        end
    end
    // ---- texels ----
    always @(posedge clk) if (tr_v) begin
        if (no >= rows || tr_rgba !== want[no]) begin
            if (bad < 8) $display("row %0d, texture %0d: %h, not %h", no, in[no][197:193], tr_rgba, want[no]);
            bad++;
        end
        no++;
    end
    // ---- requests ----
    int fd; logic [87:0] x; string pause;
    initial begin
        for (int i = 0; i < 1 << 21; i++) mem[i] = 'x;
        void'($value$plusargs("busy=%d", busy));
        fd = $fopen("mem.hex", "r"); while ($fscanf(fd, "%h", x) == 1) mem[x[84:64]] = x[63:0]; $fclose(fd);
        $readmemh("desc.hex", desc);
        fd = $fopen("in.hex", "r"); while ($fscanf(fd, "%h", in[rows]) == 1) rows++; $fclose(fd);
        $readmemh("out.hex", want, 0, rows - 1);
        repeat (5) @(posedge clk); #1; rst = 0;
        // the words arrive three a clock, as the state snapshot brings them: each k with a descriptor of its own
        for (int i = 0; i < 34; i++) begin
            for (int k = 0; k < 3; k++) begin d_we[k] = i - k >= 0 && i - k < 32; d_at[k] = 5'(i - k); d_w[k] = desc[(3*(i - k) + k + 96) % 96]; end
            @(posedge clk); #1;
        end
        d_we = 0; inval = 1; @(posedge clk); #1; inval = 0;
        t0 = cyc;
        while (ni < rows) begin
            // a quad comes when the core has room for its texels: at most 16 are on their way
            tq_v = (ni - no < 31 || ni % 2 == 1) && $urandom_range(99) >= busy; q = in[ni];
            @(posedge clk); if (tq_v && tq_rdy) ni++; #1;
        end
        tq_v = 0;
        for (int i = 0; no < rows && i < 20000; i++) @(posedge clk);
        repeat (100) @(posedge clk);
        if (no != rows) begin $display("%0d rows of %0d", no, rows); bad++; end
        $display("tex: %0d quads, %0d lines read, %0d clocks, %0d wrong", rows / 2, misses, cyc - t0, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
