// tb_setup_unit: whole triangle setup against the reference model. A driver
// streams vertex words with their context (random gaps), a reader plays the
// binner (reads each complete record, random delays, releases it).
`timescale 1ns/1ps
module tb_setup_unit;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        vw_valid = 0, vw_ready;
    logic [31:0] vw_data = 0;
    logic [2:0]  ctx_flags = 0, ctx_cull = 0;
    logic        ctx_fmt = 0;
    logic [15:0] ctx_sx0 = 0, ctx_sy0 = 0, ctx_sx1 = 0, ctx_sy1 = 0, ctx_state = 0;
    logic [31:0] ctx_pof = 0, ctx_pou = 0;
    logic [11:0] ctx_fbw = 0, ctx_fbh = 0;
    logic        rec_valid, rec_release = 0, idle, st_tri, st_discard;
    logic [1:0]  rec_slot;
    logic [7:0]  rd_addr = 0;
    logic [63:0] rd_data;

    setup_unit dut (.*);

    // vectors
    typedef struct { int flags, fmt, cull, fbw, fbh, st, nw; logic [31:0] smin, smax, pof, pou; int wofs; } tri_t;
    tri_t tq [$];
    logic [31:0] wq [$];
    int          rec_n [$];          // expected records in order (word count)
    logic [63:0] rec_w [$];
    int          rec_ofs [$];
    int          ndisc_exp = 0;

    int ndisc = 0, ntri = 0;
    always_ff @(posedge clk) begin
        if (st_discard) ndisc <= ndisc + 1;
        if (st_tri) ntri <= ntri + 1;
    end

    // driver
    initial begin
        int fd, rc, a, b, c, d, e, f, g, h, i, j, k;
        logic [63:0] x;
        string tag;
        fd = $fopen("vectors.txt", "r");
        forever begin
            tri_t t;
            rc = $fscanf(fd, "%s %d %d %h %h %d %h %h %h %h %h %d\n", tag, a, b, c, d, e, f, g, h, i, j, k);
            if (tag != "T") break;
            t.flags = a; t.fmt = b; t.smin = c; t.smax = d; t.cull = e; t.pof = f; t.pou = g;
            t.fbw = h; t.fbh = i; t.st = j; t.nw = k; t.wofs = wq.size();
            for (int n = 0; n < k; n++) begin rc = $fscanf(fd, "%h\n", x); wq.push_back(x[31:0]); end
            tq.push_back(t);
            rc = $fscanf(fd, "%s %d\n", tag, a);
            if (tag == "D") ndisc_exp++;
            else begin
                rec_ofs.push_back(rec_w.size()); rec_n.push_back(a);
                for (int n = 0; n < a; n++) begin rc = $fscanf(fd, "%h\n", x); rec_w.push_back(x); end
            end
        end
        $fclose(fd);
        $display("%0d triangles, %0d records expected", tq.size(), rec_n.size());
        repeat (3) @(posedge clk); #1;
        rst <= 0;
        @(posedge clk); #1;
        foreach (tq[n]) begin
            ctx_flags <= tq[n].flags; ctx_fmt <= tq[n].fmt; ctx_cull <= tq[n].cull;
            ctx_sx0 <= tq[n].smin[15:0]; ctx_sy0 <= tq[n].smin[31:16]; ctx_sx1 <= tq[n].smax[15:0]; ctx_sy1 <= tq[n].smax[31:16];
            ctx_pof <= tq[n].pof; ctx_pou <= tq[n].pou; ctx_fbw <= tq[n].fbw; ctx_fbh <= tq[n].fbh; ctx_state <= tq[n].st;
            for (int m = 0; m < tq[n].nw; m++) begin
                if ($urandom % 4 == 0) begin vw_valid <= 0; repeat ($urandom % 3) @(posedge clk); #1; end
                vw_valid <= 1; vw_data <= wq[tq[n].wofs + m];
                @(posedge clk);
                while (!vw_ready) @(posedge clk);
                #1;
            end
            vw_valid <= 0;
        end
    end

    // reader (the binner's side)
    initial begin
        int errors, got;
        errors = 0; got = 0;
        @(negedge rst);
        while (got < rec_n.size() || rec_n.size() == 0) begin
            @(posedge clk); #1;
            if (rec_n.size() == 0) break;
            if (rec_valid) begin
                logic [63:0] r [64];
                int nexp;
                nexp = rec_n[got];
                repeat ($urandom % 20) @(posedge clk);
                #1;
                for (int w = 0; w < nexp + 3; w++) begin
                    if (w < nexp) rd_addr <= {rec_slot, 6'(w)};
                    if (w >= 3) r[w - 3] = rd_data;
                    @(posedge clk); #1;
                end
                for (int w = 0; w < nexp; w++)
                    if (r[w] !== rec_w[rec_ofs[got] + w]) begin
                        if (errors < 20) $display("ERROR: record %0d word %0d: got %016x expected %016x", got, w, r[w], rec_w[rec_ofs[got] + w]);
                        errors++;
                    end
                rec_release <= 1; @(posedge clk); #1; rec_release <= 0;
                got++;
            end
        end
        repeat (400) @(posedge clk);
        if (ndisc != ndisc_exp) begin $display("ERROR: %0d discards, expected %0d", ndisc, ndisc_exp); errors++; end
        if (!idle) begin $display("ERROR: not idle at the end"); errors++; end
        $display("%0d triangles in, %0d records checked, %0d discarded, %0d word errors, %0d cycles",
                 ntri, got, ndisc, errors, $time / 10);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
    initial begin #500_000_000; $display("ERROR: timeout"); $finish; end
endmodule
