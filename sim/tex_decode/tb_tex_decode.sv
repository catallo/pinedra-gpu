`timescale 1ns/1ps
module tb_tex_decode;
    logic clk = 0;
    always #5 clk = ~clk;
    logic [3:0]  fmt = 0;
    logic [31:0] word = 0, pal_wdata = 0, rgba;
    logic [1:0]  byte_ofs = 0;
    logic        pal_we = 0;
    logic [7:0]  pal_waddr = 0;
    tex_decode dut (.*);
    int          fq [$], oq [$];
    logic [31:0] wq [$], eq [$];
    initial begin
        int fd, rc, f, o, errors;
        logic [31:0] w, e;
        fd = $fopen("vectors.txt", "r");
        for (int i = 0; i < 256; i++) begin
            rc = $fscanf(fd, "%h\n", w);
            pal_we <= 1; pal_waddr <= 8'(i); pal_wdata <= w; @(posedge clk); #1;
        end
        pal_we <= 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%d %h %d %h\n", f, w, o, e);
            if (rc != 4) break;
            fq.push_back(f); wq.push_back(w); oq.push_back(o); eq.push_back(e);
        end
        $fclose(fd);
        errors = 0;
        for (int i = 0; i < fq.size() + 2; i++) begin
            if (i < fq.size()) begin fmt <= 4'(fq[i]); word <= wq[i]; byte_ofs <= 2'(oq[i]); end
            @(posedge clk); #1;
            if (i >= 2 && rgba !== eq[i - 2]) begin
                if (errors < 10) $display("ERROR: format %0d word %08x offset %0d: got %08x expected %08x",
                                          fq[i - 2], wq[i - 2], oq[i - 2], rgba, eq[i - 2]);
                errors++;
            end
        end
        $display("%0d texels, %0d errors", fq.size(), errors);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end
endmodule
