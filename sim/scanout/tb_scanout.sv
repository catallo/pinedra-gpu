// tb_scanout: rtl/core/scanout.sv against sim/scanout/run.py's reference.
// The DDR model holds no data: the word at byte address A is
// {hash(A + 4), hash(A)}, so the reference knows every pixel. Read latency
// and the share of busy clocks come from plusargs. The output is dumped once
// per pixel clock, run-length encoded, from the first active pixel of a field
// for +fields= fields. PIX: the scanout's core clocks a 25 MHz period (4: the
// 100 MHz core, 5: the 125 MHz one; Makefile PIX=5).
`timescale 1ns/1ps
module tb_scanout #(parameter int PIX = 4);
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        cfg_31k, cfg_50hz;
    logic [1:0]  cfg_lines;
    logic [4:0]  cfg_hpos, cfg_vpos;
    logic [1:0]  cfg_blend;
    logic [79:0] cfg_scan;
    logic [31:0] fb_base;
    logic [11:0] fb_w, fb_h;
    logic [13:0] fb_stride;
    logic        m_rd, m_busy = 1'b1, m_dout_ready = 1'b0;
    logic [28:0] m_addr;
    logic [7:0]  m_bcnt;
    logic [63:0] m_dout = 64'd0;
    logic [7:0]  vid_r, vid_g, vid_b;
    logic        vid_hs, vid_vs, vid_de, vid_f1, vid_15k, vid_pe, underrun;
    logic [31:0] shown_base;
    logic        taken, retimed;
    scanout #(.PIX_CLKS(PIX)) dut (.*);
    int retimes = 0;
    always_ff @(posedge clk) if (retimed) retimes <= retimes + 1;

    function automatic logic [31:0] hsh(input logic [31:0] a);
        logic [31:0] x;
        x = a * 32'h9E37_79B1; x = x ^ (x >> 16);
        x = x * 32'h85EB_CA6B; x = x ^ (x >> 13);
        return x;
    endfunction

    int lat = 14, busy_pct = 25, fields = 3;
    typedef struct { logic [28:0] a; int n; longint t; } rq_t;
    rq_t rq [$];
    longint cyc = 0;
    int nbeat = 0, underruns = 0;

    // DDR: a command is taken when m_rd && !m_busy; its beats follow after lat clocks, in order
    always_ff @(posedge clk) begin
        cyc <= cyc + 1;
        m_busy <= ($urandom_range(99) < busy_pct);
        if (m_rd && !m_busy) rq.push_back('{m_addr, int'(m_bcnt), cyc + lat});
        m_dout_ready <= 1'b0;
        if (rq.size() > 0 && rq[0].t <= cyc && $urandom_range(3) != 0) begin
            logic [31:0] ba;
            ba = {rq[0].a, 3'b000} + 32'(8 * nbeat);
            m_dout <= {hsh(ba + 32'd4), hsh(ba)};
            m_dout_ready <= 1'b1;
            if (nbeat + 1 == rq[0].n) begin nbeat = 0; void'(rq.pop_front()); end
            else nbeat = nbeat + 1;
        end
        if (underrun) underruns <= underruns + 1;
    end

    // the timing in core clocks, over the dumped fields: the line sync's rises (each line's length)
    // and the field sync's (each field's), their shortest and longest
    longint hs_t = -1, vs_t = -1, hmin = 1 << 30, hmax = 0, vmin = 1 << 40, vmax = 0;
    logic hs_dd = 1'b0, vs_dd = 1'b0;
    always_ff @(posedge clk) begin
        hs_dd <= vid_hs; vs_dd <= vid_vs;
        if (starts >= 1 && starts <= fields) begin
            if (vid_hs && !hs_dd) begin
                if (hs_t >= 0) begin hmin <= (cyc - hs_t < hmin) ? cyc - hs_t : hmin; hmax <= (cyc - hs_t > hmax) ? cyc - hs_t : hmax; end
                hs_t <= cyc;
            end
            if (vid_vs && !vs_dd) begin
                if (vs_t >= 0) begin vmin <= (cyc - vs_t < vmin) ? cyc - vs_t : vmin; vmax <= (cyc - vs_t > vmax) ? cyc - vs_t : vmax; end
                vs_t <= cyc;
            end
        end
    end

    // the framework's analog path (fpga/own/pinedra_top.sv; doc/FRAMEWORK_INTERFACE.md section 28): its 25 MHz
    // clock rises with every PIX-th rise of the core's, at any one of the PIX (phase p); at 15 kHz it takes a
    // pixel where ce_vid, registered from vid_pe, is 1, as the overlay takes the line sync. The rises of the
    // line sync so taken, over the dumped fields: their shortest and longest distance in core clocks, for each
    // phase. +oldce=1: ce_vid running free, as before core 1.6.3
    int oldce = 0;
    int vq = 0;
    logic [PIX-1:0] fce = '1, fhs = '0;
    longint ft [PIX];
    longint fmin [PIX];
    longint fmax [PIX];
    initial for (int p = 0; p < PIX; p++) begin ft[p] = -1; fmin[p] = 1 << 30; fmax[p] = 0; end
    always_ff @(posedge clk) begin
        vq <= (vq == PIX - 1) ? 0 : vq + 1;
        for (int p = 0; p < PIX; p++)
            if (vq == p) begin
                fce[p] <= !vid_15k ? 1'b1 : (oldce != 0) ? ~fce[p] : vid_pe;
                if (fce[p]) begin
                    fhs[p] <= vid_hs;
                    if (vid_hs && !fhs[p] && starts >= 1 && starts <= fields) begin
                        if (ft[p] >= 0) begin
                            if (cyc - ft[p] < fmin[p]) fmin[p] <= cyc - ft[p];
                            if (cyc - ft[p] > fmax[p]) fmax[p] <= cyc - ft[p];
                        end
                        ft[p] <= cyc;
                    end
                end
            end
    end

    // output: one sample per pixel clock (the clock after dut.ce), run-length encoded
    int fd, armed = 0, starts = 0, run = 0, vsyncs = 0, skip = 0;
    logic vs_d = 1'b0;
    always_ff @(posedge clk) begin vs_d <= vid_vs; if (vid_vs && !vs_d) vsyncs <= vsyncs + 1; end
    logic [27:0] cur, prev, rv;
    logic        ce_d = 1'b0;
    always_ff @(posedge clk) ce_d <= dut.ce;
    always_ff @(posedge clk) if (ce_d && !rst) begin
        cur = {vid_hs, vid_vs, vid_de, vid_f1, vid_r, vid_g, vid_b};
        if (vid_vs) armed = 1;                         // a field starts with the first active pixel after a vsync
        if (armed != 0 && vid_de && !prev[25] && starts <= fields && vsyncs > skip) begin
            if (starts == 0) $fdisplay(fd, "first_field %0d", vid_f1);
            starts = starts + 1;
            armed = 0;
        end
        if (starts >= 1 && starts <= fields) begin
            if (run > 0 && cur != rv) begin $fdisplay(fd, "%0d %07h", run, rv); run = 0; end
            rv = cur;
            run = run + 1;
        end
        prev = cur;
    end

    initial begin
        int v31, v50, vl, vw, vh, vs, vb, vhp, vvp, vbl, sc [5];
        string out;
        if (!$value$plusargs("m31=%d", v31)) v31 = 1;
        if (!$value$plusargs("pal=%d", v50)) v50 = 0;
        if (!$value$plusargs("lines=%d", vl)) vl = 0;
        if (!$value$plusargs("w=%d", vw)) vw = 640;
        if (!$value$plusargs("h=%d", vh)) vh = 480;
        if (!$value$plusargs("stride=%d", vs)) vs = 2560;
        if (!$value$plusargs("base=%h", vb)) vb = 32'h3000_0000;
        if (!$value$plusargs("hpos=%d", vhp)) vhp = 0;               // steps, -16 to 15
        if (!$value$plusargs("vpos=%d", vvp)) vvp = 0;
        if (!$value$plusargs("blend=%d", vbl)) vbl = 0;              // 0 not, 1 three to one, 2 half and half
        if (!$value$plusargs("out=%s", out)) out = "dump.txt";
        void'($value$plusargs("lat=%d", lat));
        void'($value$plusargs("busy=%d", busy_pct));
        void'($value$plusargs("fields=%d", fields));
        void'($value$plusargs("oldce=%d", oldce));
        cfg_31k = v31[0]; cfg_50hz = v50[0]; cfg_lines = vl[1:0];
        cfg_hpos = vhp[4:0]; cfg_vpos = vvp[4:0]; cfg_blend = vbl[1:0];
        // +scan0= to +scan4=: the refresh table's 16-bit entries (480p, 480i, 240p, 576i, 288p), hex
        if (!$value$plusargs("scan0=%h", sc[0])) sc[0] = 0;
        if (!$value$plusargs("scan1=%h", sc[1])) sc[1] = 0;
        if (!$value$plusargs("scan2=%h", sc[2])) sc[2] = 0;
        if (!$value$plusargs("scan3=%h", sc[3])) sc[3] = 0;
        if (!$value$plusargs("scan4=%h", sc[4])) sc[4] = 0;
        cfg_scan = {sc[4][15:0], sc[3][15:0], sc[2][15:0], sc[1][15:0], sc[0][15:0]};
        fb_w = vw[11:0]; fb_h = vh[11:0]; fb_stride = vs[13:0]; fb_base = vb;
        prev = '0;
        // +pre=1: run the other scan rate first and switch after two vsyncs
        if ($value$plusargs("pre=%d", skip) && skip != 0) begin
            cfg_31k = !v31[0];
            skip = 4;
        end
        fd = $fopen(out, "w");
        repeat (8) @(posedge clk);
        rst = 0;
        if (skip != 0) begin
            wait (vsyncs == 2);
            cfg_31k = v31[0];
        end
        wait (starts > fields);
        if (run > 0) $fdisplay(fd, "%0d %07h", run, rv);
        $fdisplay(fd, "underruns %0d", underruns);
        $fdisplay(fd, "hper %0d %0d", hmin, hmax);
        $fdisplay(fd, "vper %0d %0d", vmin, vmax);
        for (int p = 0; p < PIX; p++) $fdisplay(fd, "fper %0d %0d %0d", p, fmin[p], fmax[p]);
        $fdisplay(fd, "retimed %0d", retimes);
        $fclose(fd);
        $display("tb_scanout: %0d fields, %0d clocks, %0d underruns", fields, cyc, underruns);
        $finish;
    end
endmodule
