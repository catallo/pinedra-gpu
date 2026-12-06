`timescale 1ns/1ps
module tb_persp;
    logic clk = 0;
    always #5 clk = ~clk;
    logic valid_in = 0, valid_out;
    logic [27:0] p_w = 0;
    logic [27:0] p_t [4], p_c [5];
    logic signed [7:0]  d_t [4], d_c [5];
    logic signed [31:0] s16 [4];
    logic [7:0] c8 [5];
    persp_divide #(.NT(4), .NC(5)) dut (.clk(clk), .valid_in(valid_in), .p_w(p_w), .p_t(p_t), .p_c(p_c),
                                        .d_t(d_t), .d_c(d_c), .valid_out(valid_out), .s16(s16), .c8(c8));

    typedef struct { logic [31:0] s [4]; logic [7:0] c [5]; } exp_t;
    exp_t q [$];
    int errors = 0, checked = 0, lat = -1, cyc = 0, first_in = -1;

    always_ff @(posedge clk) begin
        cyc++;
        if (valid_out) begin
            exp_t e;
            if (lat < 0) lat = cyc - first_in;
            if (q.size() == 0) begin $display("ERROR: unexpected output"); errors++; end
            else begin
                e = q.pop_front();
                for (int i = 0; i < 4; i++)
                    if (s16[i] !== $signed(e.s[i])) begin
                        if (errors < 10) $display("ERROR: vector %0d t%0d: got %08x expected %08x", checked, i, s16[i], e.s[i]);
                        errors++;
                    end
                for (int i = 0; i < 5; i++)
                    if (c8[i] !== e.c[i]) begin
                        if (errors < 10) $display("ERROR: vector %0d c%0d: got %02x expected %02x", checked, i, c8[i], e.c[i]);
                        errors++;
                    end
                checked++;
            end
        end
    end

    initial begin
        int fd, rc;
        logic [27:0] pw, pt0, pt1, pt2, pt3, pc0, pc1, pc2, pc3, pc4;
        int ew, et0, et1, et2, et3, ec0, ec1, ec2, ec3, ec4;
        logic [31:0] s0, s1, s2, s3;
        logic [7:0] c0, c1, c2, c3, c4;
        exp_t e;
        for (int i = 0; i < 4; i++) begin p_t[i] = 0; d_t[i] = 0; end
        for (int i = 0; i < 5; i++) begin p_c[i] = 0; d_c[i] = 0; end
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: no vectors.txt"); $finish; end
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h %h %d %d %d %d %d %d %d %d %d %d %h %h %h %h %h %h %h %h %h",
                         pw, pt0, pt1, pt2, pt3, pc0, pc1, pc2, pc3, pc4, ew, et0, et1, et2, et3, ec0, ec1, ec2, ec3, ec4,
                         s0, s1, s2, s3, c0, c1, c2, c3, c4);
            if (rc != 29) break;
            p_w <= pw; p_t[0] <= pt0; p_t[1] <= pt1; p_t[2] <= pt2; p_t[3] <= pt3;
            p_c[0] <= pc0; p_c[1] <= pc1; p_c[2] <= pc2; p_c[3] <= pc3; p_c[4] <= pc4;
            d_t[0] <= 8'(68 - et0 + ew); d_t[1] <= 8'(68 - et1 + ew); d_t[2] <= 8'(68 - et2 + ew); d_t[3] <= 8'(68 - et3 + ew);
            d_c[0] <= 8'(61 - ec0 + ew); d_c[1] <= 8'(61 - ec1 + ew); d_c[2] <= 8'(61 - ec2 + ew); d_c[3] <= 8'(61 - ec3 + ew); d_c[4] <= 8'(61 - ec4 + ew);
            e.s[0] = s0; e.s[1] = s1; e.s[2] = s2; e.s[3] = s3;
            e.c[0] = c0; e.c[1] = c1; e.c[2] = c2; e.c[3] = c3; e.c[4] = c4;
            q.push_back(e);
            valid_in <= 1;
            if (first_in < 0) first_in = cyc + 1;
            @(posedge clk); #1;
            if (($urandom % 7) == 0) begin valid_in <= 0; @(posedge clk); #1; end
        end
        valid_in <= 0;
        repeat (40) @(posedge clk);
        $display("%0d vectors checked, latency %0d clocks", checked, lat);
        if (q.size() != 0) begin $display("ERROR: %0d outputs missing", q.size()); errors++; end
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
