`timescale 1ns/1ps
module tb_f32;
    localparam int LAT_MUL = 5, LAT_ADD = 7;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [31:0] a = 0, b = 0, r_mul, r_add;
    f32_mul um (.clk(clk), .a(a), .b(b), .r(r_mul));
    f32_add ua (.clk(clk), .a(a), .b(b), .r(r_add));

    int errors = 0, checked = 0;

    task automatic run_file(input string fname, input bit is_mul);
        int fd, rc, lat = 0, n = 0;
        logic [31:0] va, vb, vr, expv, got;
        logic [31:0] q [$];
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("ERROR: no %s", fname); $finish; end
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h", va, vb, vr);
            if (rc != 3) break;
            a <= va; b <= vb; q.push_back(vr);
            @(posedge clk); #1;
            lat++;
            if (lat >= (is_mul ? LAT_MUL : LAT_ADD)) begin
                expv = q.pop_front(); got = is_mul ? r_mul : r_add;
                if (got !== expv) begin
                    if (errors < 12) $display("ERROR: %s vector %0d: got %08x expected %08x", fname, n, got, expv);
                    errors++;
                end
                checked++; n++;
            end
        end
        while (q.size() != 0) begin
            @(posedge clk); #1;
            expv = q.pop_front(); got = is_mul ? r_mul : r_add;
            if (got !== expv) begin
                if (errors < 12) $display("ERROR: %s vector %0d: got %08x expected %08x", fname, n, got, expv);
                errors++;
            end
            checked++; n++;
        end
        $fclose(fd);
        $display("%s: %0d vectors", fname, n);
    endtask

    initial begin
        run_file("vectors_mul.txt", 1);
        run_file("vectors_add.txt", 0);
        $display("%0d vectors checked", checked);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
