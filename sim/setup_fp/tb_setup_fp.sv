// tb_setup_fp: the setup unit's binary32 part against the reference model.
// Triangles run back to back; the next triangle's IN-bank half is loaded
// while the current program runs, and record slots rotate as in the unit.
`timescale 1ns/1ps
module tb_setup_fp;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        in_we = 0;
    logic [6:0]  in_waddr = 0;
    logic [31:0] in_wdata = 0;
    logic        go = 0, go_half = 0, go_swap = 0;
    logic [2:0]  go_variant = 0;
    logic [1:0]  go_slot = 0;
    logic        busy, done, rec_we;
    logic [1:0]  done_slot;
    logic [7:0]  rec_waddr;
    logic [63:0] rec_wdata;

    setup_fp dut (.*);

    // record buffer as the unit would hold it
    logic [63:0] recmem [256];
    bit          recval [256];
    always_ff @(posedge clk) if (rec_we) begin recmem[rec_waddr] <= rec_wdata; recval[rec_waddr] <= 1; end

    // vectors
    int          var_q [$], swap_q [$], nin_q [$], nexp_q [$];
    int          in_a [$];
    logic [31:0] in_d [$];
    int          ex_k [$];
    logic [63:0] ex_d [$];
    int          in_off [$], ex_off [$];

    task automatic load_half(input int t, input int half);
        for (int j = 0; j < nin_q[t]; j++) begin
            in_we <= 1; in_waddr <= 7'({half[0], 6'(in_a[in_off[t] + j])}); in_wdata <= in_d[in_off[t] + j];
            @(posedge clk); #1;
        end
        in_we <= 0;
    endtask

    initial begin
        int fd, rc, v, sw, ni, ne, a, ntri, errors, cyc0, cycles, maxc;
        logic [63:0] d;
        string tag;
        fd = $fopen("vectors.txt", "r");
        ntri = 0;
        forever begin
            rc = $fscanf(fd, "%s %d %d %d %d\n", tag, v, sw, ni, ne);
            if (tag != "T") break;
            var_q.push_back(v); swap_q.push_back(sw); nin_q.push_back(ni); nexp_q.push_back(ne);
            in_off.push_back(in_a.size()); ex_off.push_back(ex_k.size());
            for (int j = 0; j < ni; j++) begin rc = $fscanf(fd, "%h %h\n", a, d); in_a.push_back(a); in_d.push_back(d[31:0]); end
            for (int j = 0; j < ne; j++) begin rc = $fscanf(fd, "%h %h\n", a, d); ex_k.push_back(a); ex_d.push_back(d); end
            ntri++;
        end
        $fclose(fd);
        $display("%0d triangles", ntri);
        repeat (3) @(posedge clk); #1;
        rst <= 0;
        @(posedge clk); #1;
        load_half(0, 0);
        errors = 0; cycles = 0; maxc = 0;
        for (int t = 0; t < ntri; t++) begin
            int slot;
            slot = t % 4;
            for (int k = 0; k < 64; k++) recval[{slot[1:0], 6'(k)}] = 0;
            while (busy) begin @(posedge clk); #1; end
            go <= 1; go_half <= t[0]; go_variant <= 3'(var_q[t]); go_swap <= swap_q[t][0]; go_slot <= 2'(slot);
            @(posedge clk); #1;
            go <= 0;
            cyc0 = $time / 10;
            if (t + 1 < ntri) load_half(t + 1, (t + 1) % 2);
            while (!done) begin @(posedge clk); #1; end
            cycles += $time / 10 - cyc0;
            if ($time / 10 - cyc0 > maxc) maxc = $time / 10 - cyc0;
            if (done_slot != 2'(slot)) begin $display("ERROR: done slot %0d, expected %0d", done_slot, slot); errors++; end
            for (int j = 0; j < nexp_q[t]; j++) begin
                int k;
                k = ex_k[ex_off[t] + j];
                if (!recval[{slot[1:0], 6'(k)}] || recmem[{slot[1:0], 6'(k)}] !== ex_d[ex_off[t] + j]) begin
                    if (errors < 20)
                        $display("ERROR: triangle %0d (variant %0d, swap %0d) word %0d: got %016x (written %0d) expected %016x",
                                 t, var_q[t], swap_q[t], k, recmem[{slot[1:0], 6'(k)}], recval[{slot[1:0], 6'(k)}], ex_d[ex_off[t] + j]);
                    errors++;
                end
            end
        end
        $display("%0d triangles, %0d word errors, %0d cycles per triangle on average (start to done), max %0d",
                 ntri, errors, cycles / ntri, maxc);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
endmodule
