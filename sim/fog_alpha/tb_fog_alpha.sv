`timescale 1ns/1ps
module tb_fog_alpha;
    logic clk = 0;
    always #5 clk = ~clk;
    logic st_wr = 0, in_valid = 0, out_valid;
    logic [1:0] st_slot = 0, in_slot = 0;
    logic [31:0] st_fog = 0, st_fog_color = 0, st_alpha_test = 0, in_color = 0, out_color;
    logic [7:0] in_fog = 0;
    fog_alpha dut (.*);
    int errors = 0, n = 0;
    typedef struct { logic keep; logic [31:0] c; } e_t;
    e_t q [$];
    always_ff @(posedge clk) begin
        // outputs three clocks after the input; out_valid is low for killed pixels,
        // so the checker follows a valid-delay line instead
    end
    logic [2:0] vd;
    always_ff @(posedge clk) vd <= {vd[1:0], in_valid};
    always_ff @(posedge clk) begin
        if (vd[2]) begin
            e_t e = q.pop_front();
            if (out_valid !== e.keep || (e.keep && out_color !== e.c)) begin
                if (errors < 8) $display("ERROR: %0d: got valid %0d %08x expected %0d %08x", n, out_valid, out_color, e.keep, e.c);
                errors++;
            end
            n++;
        end
    end
    initial begin
        int fd, rc, k;
        logic [31:0] fg, fc, at, c, r;
        int f;
        e_t e;
        vd = 0;
        fd = $fopen("vectors.txt", "r");
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %h %h %d %h", fg, fc, at, c, f, k, r);
            if (rc != 7) break;
            // write the state into slot (n mod 4), then the pixel using it
            st_wr <= 1; st_slot <= in_slot + 2'd1; st_fog <= fg; st_fog_color <= fc; st_alpha_test <= at;
            in_valid <= 0;
            @(posedge clk); #1;
            st_wr <= 0;
            in_valid <= 1; in_slot <= in_slot + 2'd1; in_color <= c; in_fog <= 8'(f);
            e.keep = k[0]; e.c = r; q.push_back(e);
            @(posedge clk); #1;
            in_valid <= 0;
        end
        repeat (6) @(posedge clk);
        $display("%0d vectors checked", n);
        if (errors == 0 && q.size() == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
