`timescale 1ns/1ps
module tb_recip27;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [26:0] w_in = 0, r_out;
    logic        valid_in = 0, valid_out, zero_out;
    logic [4:0]  k_out;
    recip27 dut (.clk(clk), .w_in(w_in), .valid_in(valid_in), .k_out(k_out), .r_out(r_out), .zero_out(zero_out), .valid_out(valid_out));

    logic [26:0] exp_w [$], exp_r [$];
    logic [4:0]  exp_k [$];
    logic        exp_z [$];
    int errors = 0, checked = 0;

    always_ff @(posedge clk) begin
        if (valid_out) begin
            if (exp_r.size() == 0) begin $display("ERROR: unexpected output"); errors++; end
            else begin
                logic [26:0] w = exp_w.pop_front(), r = exp_r.pop_front();
                logic [4:0]  k = exp_k.pop_front();
                logic        z = exp_z.pop_front();
                if (zero_out !== z || (!z && (r_out !== r || k_out !== k))) begin
                    if (errors < 10) $display("ERROR: w=%07x got k=%0d r=%07x z=%0d expected k=%0d r=%07x z=%0d", w, k_out, r_out, zero_out, k, r, z);
                    errors++;
                end
                checked++;
            end
        end
    end

    initial begin
        int fd, rc;
        logic [26:0] w, r;
        int k, z;
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: no vectors.txt"); $finish; end
        repeat (2) @(posedge clk);
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %d", w, k, r, z);
            if (rc != 4) break;
            exp_w.push_back(w); exp_k.push_back(5'(k)); exp_r.push_back(r); exp_z.push_back(z[0]);
            w_in <= w; valid_in <= 1;
            @(posedge clk);
            if (($urandom % 5) == 0) begin valid_in <= 0; @(posedge clk); end   // bubbles
        end
        valid_in <= 0;
        repeat (20) @(posedge clk);
        $display("%0d vectors checked", checked);
        if (exp_r.size() != 0) begin $display("ERROR: %0d outputs missing", exp_r.size()); errors++; end
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
