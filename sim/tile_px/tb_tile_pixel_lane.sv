// Testbench for tile_pixel_lane: initial contents through the direct port,
// state writes and pixel operations from gen_vectors.py with the registered
// ready handshake, then a readback compared with the model's final tile.
// The tile sits in buffer +buf=<0|1> (default 1); resolve reads of the other
// buffer take the read port at random clocks (+rs=<percent>, default 25).
`timescale 1ns/1ps
module tb_tile_pixel_lane;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic st_wr = 0;
    logic [1:0] st_slot = 0;
    logic [31:0] st_depth = 0, st_stencil_func = 0, st_stencil_op = 0, st_blend = 0, st_blend_alpha = 0, st_blend_color = 0, st_logic = 0;
    logic [31:0] st_multisample = 0;
    logic st_msaa = 0;
    logic [3:0] st_color_mask = 0;
    logic op_valid = 0, op_ready, busy, front_v;
    logic [9:0] op_addr = 0;
    logic [31:0] op_color = 0;
    logic [95:0] op_z = 0;
    logic [3:0] op_cov = 0;
    logic [1:0] op_slot = 0;
    logic direct = 0, dir_we = 0, dir_inval = 0;
    logic [9:0] dir_addr = 0, dir_waddr = 0;
    logic [127:0] dir_color = 0, dir_zs = 0, dir_color_q, dir_zs_q;
    logic        zw_v, zw_px;                // the banks' writes (for the depth copy; unchecked here)
    logic [9:0]  zw_addr, zw_gen;
    logic [127:0] zw_zs;
    logic wb_v, wb_buf, hold, hold_next;
    logic [1:0] ret_slot;
    logic ret_v;
    logic [9:0] g_cur [2];
    logic [31:0] g_color [2], g_zs [2];
    logic rs_rd = 0;
    logic [9:0] rs_addr = 0;
    logic bsel = 1;
    int rs_pct = 25;
    initial begin
        if (!$value$plusargs("buf=%d", bsel)) bsel = 1;
        if (!$value$plusargs("rs=%d", rs_pct)) rs_pct = 25;
        g_cur[0] = 10'd5; g_cur[1] = 10'd9;
        g_color[0] = 32'h1122_3344; g_color[1] = 32'h5566_7788;
        g_zs[0] = 32'h00FF_FFFF; g_zs[1] = 32'h0012_3456;
    end
    // resolve reads of the other buffer at random clocks, never in direct mode
    always @(posedge clk) begin
        rs_rd   <= !direct && (($urandom % 100) < rs_pct);
        rs_addr <= {!bsel, 9'($urandom)};
    end

    tile_pixel_lane dut (.*);

    int errors = 0, ops = 0, states = 0, waits = 0, splits = 0, rs_taken = 0;
    logic xb_q = 0;
    always @(posedge clk) begin
        if (dut.xbusy && !xb_q) splits++;
        xb_q <= dut.xbusy;
        if (rs_rd && !hold && !direct) rs_taken++;
    end

    task automatic tick();
        @(posedge clk); #1;
    endtask

    logic op_taken;
    always_ff @(posedge clk) op_taken <= op_ready & op_valid;

    initial begin
        int fd, rc;
        string tag;
        int a, sl, cv, ms;
        logic [31:0] c [4], zz [4];
        logic [31:0] r0, r1, r2, r3, r4, r5, r6, r7, r8, col;
        logic [95:0] zh;
        logic [127:0] ec [512], ez [512];
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: vectors.txt missing"); $finish; end
        repeat (3) tick();
        rst <= 0;
        tick();
        direct <= 1;
        tick();
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%s", tag);
            if (rc != 1) break;
            if (tag == "I" || tag == "E") begin
                rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h", a, c[0], c[1], c[2], c[3], zz[0], zz[1], zz[2], zz[3]);
                if (tag == "I") begin
                    dir_we <= 1; dir_addr <= {bsel, 9'(a)}; dir_waddr <= {bsel, 9'(a)};
                    dir_color <= {c[3], c[2], c[1], c[0]};
                    dir_zs    <= {zz[3], zz[2], zz[1], zz[0]};
                    tick();
                end else begin
                    ec[a] = {c[3], c[2], c[1], c[0]};
                    ez[a] = {zz[3], zz[2], zz[1], zz[0]};
                end
            end else if (tag == "S") begin
                rc = $fscanf(fd, "%d %h %h %h %h %h %h %h %h %d %h", sl, r0, r1, r2, r3, r4, r5, r6, r7, ms, r8);
                dir_we <= 0; direct <= 0;
                tick();
                while (busy) begin tick(); waits++; end
                st_wr <= 1; st_slot <= 2'(sl); st_depth <= r0; st_stencil_func <= r1; st_stencil_op <= r2;
                st_blend <= r3; st_blend_alpha <= r8; st_blend_color <= r4; st_logic <= r5; st_color_mask <= 4'(r6);
                st_multisample <= r7; st_msaa <= ms[0];
                tick();
                st_wr <= 0;
                states++;
            end else if (tag == "O") begin
                rc = $fscanf(fd, "%h %h %h %h %d", a, col, zh, cv, sl);
                dir_we <= 0; direct <= 0;
                op_valid <= 1; op_addr <= {bsel, 9'(a)}; op_color <= col; op_z <= zh; op_cov <= 4'(cv); op_slot <= 2'(sl);
                tick();
                while (!op_taken) begin tick(); waits++; end
                op_valid <= 0;
                ops++;
                if (($urandom % 5) == 0) tick();
            end
        end
        $fclose(fd);
        op_valid <= 0;
        tick();
        while (busy) tick();
        direct <= 1; dir_we <= 0;
        tick();
        for (int i = 0; i < 512 + 1; i++) begin
            dir_addr <= {bsel, 9'(i)};
            tick();
            if (i >= 1) begin
                int j = i - 1;
                if (dir_color_q !== ec[j] || dir_zs_q !== ez[j]) begin
                    if (errors < 8)
                        $display("ERROR: pixel %0d:\n  got color %032x zs %032x\n  exp color %032x zs %032x",
                                 j, dir_color_q, dir_zs_q, ec[j], ez[j]);
                    errors++;
                end
            end
        end
        // the other buffer was never written: every entry reads as its start value (in samples 0
        // and 1; samples 2 and 3 read as 0 since SPEC D29)
        for (int i = 0; i < 512 + 1; i++) begin
            dir_addr <= {!bsel, 9'(i)};
            tick();
            if (i >= 1 && (dir_color_q !== {64'd0, {2{g_color[!bsel]}}} || dir_zs_q !== {64'd0, {2{g_zs[!bsel]}}})) begin
                if (errors < 8) $display("ERROR: unwritten entry %0d of buffer %0d: color %032x zs %032x", i - 1, !bsel,
                                         dir_color_q, dir_zs_q);
                errors++;
            end
        end
        $display("%0d operations, %0d state changes, %0d split pixels, %0d wait cycles, %0d resolve reads",
                 ops, states, splits, waits, rs_taken);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("ERROR: timeout, busy=%0d ops=%0d", busy, ops);
        $finish;
    end
endmodule
