// Testbench for tile_lane: loads the initial bank contents through the direct
// port, streams state writes and sample operations from gen_vectors.py with
// the registered-ready handshake, then reads the banks back and compares.
`timescale 1ns/1ps
module tb_tile_lane;
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic st_wr = 0;
    logic [1:0] st_slot = 0;
    logic [31:0] st_depth = 0, st_stencil_func = 0, st_stencil_op = 0, st_blend = 0, st_blend_color = 0, st_logic = 0;
    logic [3:0] st_color_mask = 0;
    logic op_valid = 0, op_ready, busy;
    logic [8:0] op_addr = 0;
    logic [31:0] op_color = 0;
    logic [23:0] op_z = 0;
    logic [1:0] op_slot = 0;
    logic direct = 0, dir_we = 0;
    logic [8:0] dir_addr = 0;
    logic [31:0] dir_color = 0, dir_color_q;
    logic [23:0] dir_depth = 0, dir_depth_q;
    logic [7:0] dir_stencil = 0, dir_stencil_q;

    tile_lane dut (.*);

    int errors = 0, ops = 0, states = 0, waits = 0;

    task automatic tick();
        @(posedge clk); #1;
    endtask

    initial begin
        int fd, rc;
        string tag;
        int a, c, d, s, sl;
        int r0, r1, r2, r3, r4, r5, r6;
        logic [31:0] ec [512];
        logic [23:0] ed [512];
        logic [7:0]  es [512];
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
            if (tag == "I") begin
                rc = $fscanf(fd, "%h %h %h %h", a, c, d, s);
                dir_we <= 1; dir_addr <= 9'(a); dir_color <= c; dir_depth <= 24'(d); dir_stencil <= 8'(s);
                tick();
            end else if (tag == "S") begin
                rc = $fscanf(fd, "%d %h %h %h %h %h %h %h", sl, r0, r1, r2, r3, r4, r5, r6);
                dir_we <= 0; direct <= 0;
                // drain before changing a slot (the slot may be in use by operations in flight)
                tick();
                while (busy) begin tick(); waits++; end
                st_wr <= 1; st_slot <= 2'(sl); st_depth <= r0; st_stencil_func <= r1; st_stencil_op <= r2;
                st_blend <= r3; st_blend_color <= r4; st_logic <= r5; st_color_mask <= 4'(r6);
                tick();
                st_wr <= 0;
                states++;
            end else if (tag == "O") begin
                rc = $fscanf(fd, "%h %h %h %d", a, c, d, sl);
                dir_we <= 0; direct <= 0;
                // present the operation and hold it until a cycle with op_ready
                op_valid <= 1; op_addr <= 9'(a); op_color <= c; op_z <= 24'(d); op_slot <= 2'(sl);
                tick();
                while (!op_ready_was) begin tick(); waits++; end
                op_valid <= 0;
                ops++;
                if (($urandom % 5) == 0) tick();     // bubbles
            end else if (tag == "E") begin
                rc = $fscanf(fd, "%h %h %h %h", a, c, d, s);
                ec[a] = c; ed[a] = 24'(d); es[a] = 8'(s);
            end
        end
        $fclose(fd);
        op_valid <= 0;
        tick();
        while (busy) tick();
        // read back
        direct <= 1; dir_we <= 0;
        tick();
        // dir_addr set after edge i is read at edge i+1 and lands in dir_*_q at edge i+2,
        // which is what the body of iteration i+1 sees after its tick
        for (int i = 0; i < 512 + 1; i++) begin
            dir_addr <= 9'(i);
            tick();
            if (i >= 1) begin
                int j = i - 1;
                if (dir_color_q !== ec[j] || dir_depth_q !== ed[j] || dir_stencil_q !== es[j]) begin
                    if (errors < 12)
                        $display("ERROR: sample %0d: got color %08x depth %06x stencil %02x expected %08x %06x %02x",
                                 j, dir_color_q, dir_depth_q, dir_stencil_q, ec[j], ed[j], es[j]);
                    errors++;
                end
            end
        end
        $display("%0d operations, %0d state changes, %0d wait cycles", ops, states, waits);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    // op_ready as sampled at the edge that would accept the operation
    logic op_ready_was;
    always_ff @(posedge clk) op_ready_was <= op_ready & op_valid;

    initial begin
        #400_000_000;
        $display("ERROR: timeout, busy=%0d ops=%0d", busy, ops);
        $finish;
    end
endmodule
