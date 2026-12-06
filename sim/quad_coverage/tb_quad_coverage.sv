// Testbench for quad_coverage: a loader feeds records from gen_vectors.py
// whenever the walker accepts one (so setups overlap walks), a checker pops
// the expected quads from one global queue; random stalls on the output.
// Inputs change 1 ns after a clock edge so every edge samples stable values.
//
// +ez: early depth rejection against a random depth copy (a fixed depth per
// quad and small differences per pixel, some entries of another tile) and a
// random test per record (on, LESS or LEQUAL, buffer, bound). A quad whose
// predecessor in the walk is its left neighbour, and whose four pixels all
// fail, must leave with mask 0; every other quad with the model's mask.
`timescale 1ns/1ps
module tb_quad_coverage;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic        load = 0, load_ready, stall = 0, out_valid, done;
    logic signed [47:0] e0, e1, e2;
    logic signed [23:0] dx0, dx1, dx2, dy0, dy1, dy2;
    logic [2:0]  tl;
    logic        msaa;
    logic [11:0] qx0, qy0, qx1, qy1, bx0, by0, bx1, by1, out_qx, out_qy;
    logic [15:0] out_mask;
    logic        z_en = 0, z_lt = 0, z_buf = 0, out_zrej;
    logic [23:0] z_bnd = 0;                 // the record's depth bound (the renderer forms it since 2026-11-17)
    logic [9:0]  g_cur [2];
    logic [23:0] g_z [2];
    logic [8:0]  zc_addr, zc_a;
    logic [9:0]  zc_gen [4];
    logic [23:0] zc_z [4];
    // the depth copy: read as depth_copy.sv is, the entries in the clock after the address
    logic [9:0]  cg [4][512];
    logic [23:0] cz [4][512];
    always_ff @(posedge clk) zc_a <= zc_addr;
    always_comb for (int p = 0; p < 4; p++) begin zc_gen[p] = cg[p][zc_a]; zc_z[p] = cz[p][zc_a]; end
    bit          ez = 0;

    quad_coverage dut (
        .clk(clk), .rst(rst), .load_ready(load_ready), .load(load),
        .e_origin0(e0), .e_origin1(e1), .e_origin2(e2),
        .dedx0(dx0), .dedx1(dx1), .dedx2(dx2), .dedy0(dy0), .dedy1(dy1), .dedy2(dy2),
        .top_left(tl), .msaa(msaa), .qx0(qx0), .qy0(qy0), .qx1(qx1), .qy1(qy1),
        .bx0(bx0), .by0(by0), .bx1(bx1), .by1(by1),
        .stall(stall), .out_valid(out_valid), .out_qx(out_qx), .out_qy(out_qy), .out_mask(out_mask), .done(done), .idle(),
        .z_en(z_en), .z_lt(z_lt), .z_buf(z_buf), .z_bnd(z_bnd), .g_cur(g_cur), .g_z(g_z),
        .zc_addr(zc_addr), .zc_gen(zc_gen), .zc_z(zc_z), .out_zrej(out_zrej)
    );

    // global expectation queue
    logic [11:0] exp_qx [$], exp_qy [$];
    logic [15:0] exp_mask [$];
    logic        exp_last [$];
    logic        exp_zr [$];
    int errors = 0, records = 0, quads = 0, checked = 0, dones = 0, zrejs = 0, zexp = 0;
    bit  loading_done = 0;

    always_ff @(posedge clk) begin
        stall <= ($urandom % 4) == 0;
        if (out_valid && !stall) begin
            if (exp_qx.size() == 0) begin
                $display("ERROR: unexpected quad (%0d,%0d)", out_qx, out_qy); errors++;
            end else begin
                logic [11:0] x = exp_qx.pop_front(), y = exp_qy.pop_front();
                logic [15:0] m = exp_mask.pop_front();
                logic        l = exp_last.pop_front();
                logic        zr = exp_zr.pop_front();
                if (zr) m = 16'd0;
                if (out_qx !== x || out_qy !== y || out_mask !== m || done !== l || (out_zrej && !zr)) begin
                    if (errors < 10)
                        $display("ERROR: quad %0d: got (%0d,%0d) %04x done=%0d zrej=%0d expected (%0d,%0d) %04x done=%0d zrej=%0d",
                                 checked, out_qx, out_qy, out_mask, done, out_zrej, x, y, m, l, zr);
                    errors++;
                end
                if (out_zrej) zrejs++;
                if (zr) zexp++;
                checked++;
                if (done) dones++;
            end
        end
    end

    initial begin
        int fd, r, n;
        string tag;
        logic [47:0] v0, v1, v2;
        logic [23:0] a0, a1, a2, b0, b1, b2;
        int tlv, msv, q0, q1, q2, q3, c0, c1, c2, c3;
        logic [11:0] fx, fy, lx, ly;
        logic [23:0] zb;
        logic        en, lt, bf;
        logic [11:0] px, py;
        ez = $test$plusargs("ez");
        g_cur[0] = 10'd5; g_cur[1] = 10'd9;
        g_z[0] = 24'h80_0000 + 24'($urandom % 24'h10_0000); g_z[1] = 24'($urandom);
        for (int a = 0; a < 512; a++) begin
            logic [23:0] lv;
            lv = 24'($urandom);
            for (int p = 0; p < 4; p++) begin
                cz[p][a] = lv + 24'($urandom % 64);
                cg[p][a] = (($urandom % 16) == 0) ? 10'd7 : g_cur[a >> 8];
            end
        end
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: vectors.txt missing (run gen_vectors.py)"); $finish; end
        repeat (3) @(posedge clk); #1;
        rst <= 0;
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%s", tag);
            if (r != 1) break;
            if (tag == "R") begin
                r = $fscanf(fd, "%h %h %h %h %h %h %h %h %h %h %d %h %h %h %h %h %h %h %h %d",
                            v0, v1, v2, a0, a1, a2, b0, b1, b2, tlv, msv, q0, q1, q2, q3, c0, c1, c2, c3, n);
                fx = 12'(q0); fy = 12'(q1); lx = 12'(q2); ly = 12'(q3);
                en = ez && ($urandom % 4) != 0; lt = $urandom % 2; bf = $urandom % 2;
                zb = 24'($urandom);
                for (int i = 0; i < n; i++) begin
                    logic zr;
                    r = $fscanf(fd, "%s %h %h %h", tag, q0, q1, q2);
                    exp_qx.push_back(12'(q0)); exp_qy.push_back(12'(q1)); exp_mask.push_back(16'(q2));
                    exp_last.push_back(i == n - 1);
                    // only after the left neighbour in the walk; every pixel fails
                    zr = en && i > 0 && 12'(q1) == py && 12'(q0) == px + 12'd2;
                    for (int p = 0; p < 4; p++) begin
                        logic [8:0]  a;
                        logic [23:0] st;
                        a = {bf, 4'(q1 >> 1), 4'(q0 >> 1)};
                        st = (cg[p][a] == g_cur[bf]) ? cz[p][a] : g_z[bf];
                        if (!(lt ? zb >= st : zb > st)) zr = 1'b0;
                    end
                    exp_zr.push_back(zr);
                    px = 12'(q0); py = 12'(q1);
                end
                // wait until the walker accepts a record, then present it for one cycle
                while (1) begin
                    @(posedge clk); #1;
                    if (load_ready) break;
                end
                e0 <= v0; e1 <= v1; e2 <= v2;
                dx0 <= a0; dx1 <= a1; dx2 <= a2; dy0 <= b0; dy1 <= b1; dy2 <= b2;
                tl <= 3'(tlv); msaa <= msv[0];
                qx0 <= fx; qy0 <= fy; qx1 <= lx; qy1 <= ly;
                bx0 <= 12'(c0); by0 <= 12'(c1); bx1 <= 12'(c2); by1 <= 12'(c3);
                z_en <= en; z_lt <= lt; z_buf <= bf; z_bnd <= zb;
                load <= 1;
                @(posedge clk); #1;
                load <= 0;
                records++; quads += n;
            end
        end
        $fclose(fd);
        loading_done = 1;
        // drain
        while (exp_qx.size() != 0) @(posedge clk);
        repeat (20) @(posedge clk);
        $display("%0d records, %0d quads checked, %0d record ends, %0d rejected by depth (%0d expected)",
                 records, checked, dones, zrejs, zexp);
        if (checked != quads) begin $display("ERROR: %0d of %0d quads", checked, quads); errors++; end
        if (dones != records) begin $display("ERROR: %0d done pulses for %0d records", dones, records); errors++; end
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("ERROR: timeout: pstate=%0d walking=%0d cur=(%0d,%0d) phase=%0d gen_last=%0d out_valid=%0d done=%0d stall=%0d checked=%0d queue=%0d",
                 dut.pstate, dut.walking, dut.cur_qx, dut.cur_qy, dut.phase, dut.gen_last, out_valid, done, stall, checked, exp_qx.size());
        $finish;
    end
endmodule
