// Testbench: record_prep -> quad_coverage + quad_planes, against model vectors.
`timescale 1ns/1ps
module tb_quad_planes;
    localparam int NP = 10;                 // w r g b a fog s0 t0 s1 t1
    localparam int NO = 10;                 // slots out: w r g b a fog s0 t0 s1 t1 (one emission a row)
    logic clk = 0, rst = 1;
    always #5 clk = ~clk;

    // record_prep
    logic        start = 0, pdone;
    logic signed [63:0] e_r [3];
    logic signed [31:0] dedx [3], dedy [3];
    logic signed [47:0] cz [3];
    logic signed [47:0] cp [NP][3];
    logic [11:0] bx0, by0, bx1, by1, qx0, qy0, qx1, qy1;
    logic signed [47:0] e_org [3];
    logic signed [64:0] z_p0;
    logic signed [64:0] p_p0 [NP];
    logic        item_valid = 0;
    logic [4:0]  item_idx = 0;
    logic        item_last = 0;
    logic signed [47:0] item_c0 = 0, item_c1 = 0, item_c2 = 0;
    record_prep #(.NP(NP)) prep (.clk(clk), .rst(rst), .start(start), .bx0(bx0), .by0(by0), .qx0(qx0), .qy0(qy0),
        .item_valid(item_valid), .item_idx(item_idx), .item_last(item_last), .item_c0(item_c0), .item_c1(item_c1), .item_c2(item_c2),
        .done(pdone), .e_org(e_org), .z_p0(z_p0), .p_p0(p_p0));

    // walker + stepper
    logic stall = 0, load = 0, w_ready, s_ready, hold;
    logic [1:0] ten;
    logic [2:0] tl; logic msaa;
    logic q_valid, q_done;
    logic [NP:0] q_row0;
    logic [11:0] q_x, q_y;
    logic [15:0] q_mask;
    quad_coverage #(.NROW0(NP + 1)) walker (.clk(clk), .rst(rst), .load_ready(w_ready), .load(load),
        .e_origin0(e_org[0]), .e_origin1(e_org[1]), .e_origin2(e_org[2]),
        .dedx0(dedx[0][23:0]), .dedx1(dedx[1][23:0]), .dedx2(dedx[2][23:0]),
        .dedy0(dedy[0][23:0]), .dedy1(dedy[1][23:0]), .dedy2(dedy[2][23:0]),
        .top_left(tl), .msaa(msaa), .qx0(qx0), .qy0(qy0), .qx1(qx1), .qy1(qy1),
        .bx0(bx0), .by0(by0), .bx1(bx1), .by1(by1),
        .stall(stall || (hold && q_valid)), .out_valid(q_valid), .out_qx(q_x), .out_qy(q_y), .out_mask(q_mask), .out_row0(q_row0), .done(q_done), .idle());
    logic signed [47:0] cp1 [NP], cp2 [NP];
    always_comb for (int p = 0; p < NP; p++) begin cp1[p] = cp[p][1]; cp2[p] = cp[p][2]; end
    logic        px_valid [2];
    logic [11:0] px_x [2], px_y [2];
    logic [3:0]  px_cov [2];
    logic [95:0] px_z [2];
    logic [27:0] px_p [2][NO];
    logic [2:0]  px_slot [2];
    quad_planes #(.NP(NP)) stepper (.clk(clk), .rst(rst), .stall(stall), .load_ready(s_ready), .load(load),
        .z_p0(z_p0), .cz1(cz[1]), .cz2(cz[2]), .p_p0(p_p0), .cp1(cp1), .cp2(cp2),
        .msaa(msaa), .slot(3'd0), .hold(hold),
        .q_valid(q_valid), .q_x(q_x), .q_y(q_y), .q_mask(q_mask), .q_row0(q_row0), .q_done(q_done),
        .px_valid(px_valid), .px_x(px_x), .px_y(px_y), .px_cov(px_cov), .px_z(px_z), .px_p(px_p), .px_slot(px_slot), .tag(8'd0), .px_tag(), .idle());

    // expected pixels
    typedef struct { logic [11:0] x, y; logic [3:0] cov; logic [95:0] z; logic [27:0] p [NO]; } px_t;
    px_t exp_q [$];
    int errors = 0, checked = 0, records = 0;

    always_ff @(posedge clk) begin
        stall <= ($urandom % 5) == 0;
        if (!stall) begin
            for (int l = 0; l < 2; l++) begin
                if (px_valid[l]) begin
                    px_t e;
                    logic bad;
                    if (exp_q.size() == 0) begin $display("ERROR: unexpected pixel (%0d,%0d)", px_x[l], px_y[l]); errors++; end
                    else begin
                        e = exp_q.pop_front();
                        bad = (px_x[l] !== e.x) || (px_y[l] !== e.y) || (px_cov[l] !== e.cov) || (px_z[l] !== e.z);
                        for (int p = 0; p < NO; p++) if (px_p[l][p] !== e.p[p]) bad = 1;
                        if (bad) begin
                            if (errors < 6) begin
                                $display("ERROR: pixel %0d got (%0d,%0d) cov %h z %h", checked, px_x[l], px_y[l], px_cov[l], px_z[l]);
                                $display("       expected (%0d,%0d) cov %h z %h", e.x, e.y, e.cov, e.z);
                                for (int p = 0; p < NO; p++) $display("       p%0d got %h exp %h", p, px_p[l][p], e.p[p]);
                            end
                            errors++;
                        end
                        checked++;
                    end
                end
            end
        end
    end

    initial begin
        int fd, rc, n;
        string tag;
        logic [63:0] v64 [3];
        logic [31:0] v32 [6];
        int tlv, msv, b0, b1, b2, b3, q0, q1, q2, q3, tv;
        logic [47:0] c48 [33];
        int px, py, pc;
        logic [23:0] z4 [4];
        logic [27:0] p6 [NO];
        px_t e;
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: vectors.txt missing"); $finish; end
        repeat (3) @(posedge clk); #1;
        rst <= 0;
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%s", tag);
            if (rc != 1) break;
            if (tag != "R") continue;
            rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h %h %d %h %h %h %h %h %h %h %h %d %d",
                         v64[0], v64[1], v64[2], v32[0], v32[1], v32[2], v32[3], v32[4], v32[5],
                         tlv, msv, b0, b1, b2, b3, q0, q1, q2, q3, n, tv);
            for (int i = 0; i < 33; i++) rc = $fscanf(fd, "%h", c48[i]);
            for (int i = 0; i < n; i++) begin
                rc = $fscanf(fd, "%s %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h", tag, px, py, pc,
                             z4[0], z4[1], z4[2], z4[3], p6[0], p6[1], p6[2], p6[3], p6[4], p6[5], p6[6], p6[7], p6[8], p6[9]);
                e.x = 12'(px); e.y = 12'(py); e.cov = 4'(pc);
                e.z = {z4[3], z4[2], z4[1], z4[0]};
                for (int p = 0; p < NO; p++) e.p[p] = p6[p];
                exp_q.push_back(e);
            end
            // inputs for this record (held until the next record's setup)
            for (int k = 0; k < 3; k++) begin e_r[k] = v64[k]; dedx[k] = v32[k]; dedy[k] = v32[3 + k]; end
            for (int k = 0; k < 3; k++) cz[k] = c48[k];
            for (int p = 0; p < NP; p++) for (int k = 0; k < 3; k++) cp[p][k] = c48[3 + 3 * p + k];
            bx0 = 12'(b0); by0 = 12'(b1); bx1 = 12'(b2); by1 = 12'(b3);
            qx0 = 12'(q0); qy0 = 12'(q1); qx1 = 12'(q2); qy1 = 12'(q3);
            tl = 3'(tlv); msaa = msv[0]; ten = 2'(tv);
            // setup
            start <= 1; @(posedge clk); #1; start <= 0;
            // stream the items, with random gaps
            for (int it = 0; it < 4 + NP; it++) begin
                while (($urandom % 3) == 0) begin item_valid <= 0; @(posedge clk); #1; end
                item_valid <= 1; item_idx <= 5'(it); item_last <= (it == 3 + NP);
                if (it < 3) begin
                    item_c0 <= 48'(e_r[it]); item_c1 <= 48'(dedx[it]); item_c2 <= 48'(dedy[it]);
                end else if (it == 3) begin
                    item_c0 <= cz[0]; item_c1 <= cz[1]; item_c2 <= cz[2];
                end else begin
                    item_c0 <= cp[it - 4][0]; item_c1 <= cp[it - 4][1]; item_c2 <= cp[it - 4][2];
                end
                @(posedge clk); #1;
            end
            item_valid <= 0;
            while (!pdone) begin @(posedge clk); #1; end
            // load walker and stepper together
            while (!(w_ready && s_ready)) begin @(posedge clk); #1; end
            load <= 1; @(posedge clk); #1; load <= 0;
            // the setup unit's outputs and these inputs are captured by the load;
            // the stepper registers its inputs one clock after the load, so hold one more clock
            @(posedge clk); #1;
            records++;
        end
        $fclose(fd);
        while (exp_q.size() != 0) @(posedge clk);
        repeat (20) @(posedge clk);
        $display("%0d records, %0d pixels checked", records, checked);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("ERROR: timeout, %0d pixels checked, %0d expected left", checked, exp_q.size());
        $finish;
    end
endmodule
