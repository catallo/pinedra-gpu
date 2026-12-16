// Random pixels through the profile's pixel_lane, with four states in flight, pixels that follow each other at the same
// place, and the resolve's reads of the other tile in between. Every read and the tile at the end must be the model's.
module tb_es2_pixel;
    logic clk = 0, rst = 1; always #5 clk = ~clk;
    logic [295:0] ops [1 << 18]; logic [64:0] init [1024]; logic [63:0] want [512];

    logic st_wr = 0, op_valid = 0, op_ready, op_front, busy, front_v, ret_v, wb_v, wb_buf, rs_rd = 0;
    logic direct = 1, dir_we = 0, dir_keep = 0, dir_inval = 0, zw_v, zw_px;
    logic [1:0] st_slot, op_slot, ret_slot; logic [3:0] st_color_mask; logic [9:0] op_addr, rs_addr, dir_addr = 0, dir_waddr = 0, zw_addr, zw_gen;
    logic [31:0] st_depth, st_stencil_func [2], st_stencil_op [2], st_blend, st_blend_alpha, st_blend_color, op_color;
    logic [31:0] dir_color = 0, dir_zs = 0, dir_color_q, dir_zs_q, zw_zs, g_color [2], g_zs [2]; logic [23:0] op_z; logic [9:0] g_cur [2];
    pixel_lane dut (.*);
    assign g_cur = '{10'd5, 10'd9}; assign g_color = '{32'h11223344, 32'h55667788}; assign g_zs = '{32'h00FFFFFF, 32'h40800000};

    function automatic logic [63:0] start_or(input logic [9:0] a);
        return init[a][64] ? init[a][63:0] : {g_zs[a[9]], g_color[a[9]]};
    endfunction

    // ---- the resolve: two clocks after an address its entry ----
    int bad = 0, reads = 0, taken = 0, given = 0, written = 0, inflight [4]; logic [1:0] rv = '0; logic [9:0] ra [2];
    always @(posedge clk) if (!rst) begin
        rv <= {rv[0], rs_rd && !direct}; ra[0] <= rs_addr; ra[1] <= ra[0];
        rs_rd <= $urandom_range(3) == 0; rs_addr <= {1'b0, 9'($urandom)};
        if (rv[1]) begin
            reads++;
            if ({dir_zs_q, dir_color_q} !== start_or(ra[1])) begin
                if (bad < 5) $display("read %h: %h %h, not %h", ra[1], dir_zs_q, dir_color_q, start_or(ra[1]));
                bad++;
            end
        end
        if (op_valid && op_ready) begin taken++; inflight[op_slot] = inflight[op_slot] + 1; end
        if (ret_v) begin given++; inflight[ret_slot] = inflight[ret_slot] - 1; end
        if (wb_v) begin written++; if (!wb_buf) bad++; end
    end

    initial begin
        logic [287:0] w;
        for (int i = 0; i < 1 << 18; i++) ops[i] = '1;
        for (int i = 0; i < 4; i++) inflight[i] = 0;
        $readmemh("in.hex", ops); $readmemh("init.hex", init); $readmemh("out.hex", want);
        repeat (4) @(posedge clk); #1; rst = 0;
        // both tiles: an unused entry is written, then marked unwritten. Colour and depth in one write or in two
        for (int i = 0; i < 1024; i++) begin
            dir_we = 1; dir_waddr = 10'(i); dir_color = init[i][31:0]; dir_zs = init[i][63:32]; dir_inval = !init[i][64];
            dir_keep = 0;
            if (i % 3 == 0) begin
                dir_zs = $urandom; @(posedge clk); #1;
                dir_zs = init[i][63:32]; dir_color = $urandom; dir_keep = 1;
            end
            @(posedge clk); #1;
        end
        dir_we = 0; repeat (3) @(posedge clk); #1; direct = 0;
        for (int i = 0; !(&ops[i]); i++) begin
            if (ops[i][292]) begin
                st_slot = ops[i][289:288]; w = ops[i][287:0];
                while (inflight[st_slot] != 0) begin @(posedge clk); #1; end
                st_depth = w[0 +: 32]; st_stencil_func = '{w[32 +: 32], w[96 +: 32]}; st_stencil_op = '{w[64 +: 32], w[128 +: 32]};
                st_blend = w[160 +: 32]; st_blend_alpha = w[192 +: 32]; st_blend_color = w[224 +: 32]; st_color_mask = w[259:256];
                st_wr = 1; @(posedge clk); #1; st_wr = 0;
            end else begin
                {op_slot, op_front, op_addr, op_z, op_color} = ops[i][68:0];
                op_addr[9] = 1'b1; op_valid = 1;
                @(posedge clk); while (!op_ready) @(posedge clk);
                #1; op_valid = 0;
                if ($urandom_range(7) == 0) begin @(posedge clk); #1; end
            end
        end
        while (busy) @(posedge clk);
        #1; direct = 1;
        for (int i = 0; i < 512; i++) begin
            dir_addr = {1'b1, 9'(i)}; repeat (2) @(posedge clk); #1;
            if ({dir_zs_q, dir_color_q} !== want[i]) begin
                if (bad < 5) $display("pixel %h: %h %h, not %h", i, dir_zs_q, dir_color_q, want[i]);
                bad++;
            end
        end
        if (taken != given || taken != written) begin $display("%0d pixels taken, %0d given back, %0d written", taken, given, written); bad++; end
        $display("pixel: %0d pixels, %0d reads, %0d wrong", taken, reads, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
