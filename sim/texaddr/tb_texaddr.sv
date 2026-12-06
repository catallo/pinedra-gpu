// Testbench for tex_lod and tex_tap: both fed from gen_vectors.py lines in
// the same cycle; outputs are matched against queues by their valid flags.
`timescale 1ns/1ps
module tb_texaddr;
    logic clk = 0;
    always #5 clk = ~clk;

    // tex_lod
    logic v_in = 0, lod_v;
    logic signed [47:0] u0 = 0, v0 = 0, u1 = 0, v1 = 0, u2 = 0, v2 = 0;
    logic signed [15:0] bias = 0, lambda;
    logic [2:0] minf = 0; logic magf = 0; logic [3:0] maxl = 0;
    logic [3:0] l0, l1; logic [7:0] fr; logic lin;
    tex_lod ulod (.clk(clk), .valid_in(v_in), .u0(u0), .v0(v0), .u1(u1), .v1(v1), .u2(u2), .v2(v2),
                  .lod_bias(bias), .min_filter(minf), .mag_filter(magf), .max_level(maxl),
                  .valid_out(lod_v), .lambda(lambda), .l0(l0), .l1(l1), .f(fr), .linear(lin));
    // tex_tap
    logic [3:0] tlevel = 0, lw = 0, lh = 0; logic tlin = 0;
    logic [1:0] bppc = 0, ws = 0, wt = 0;
    logic [25:0] lbase [12];
    logic tap_v;
    logic [25:0] line [4]; logic [5:0] off [4]; logic [7:0] fu, fv;
    tex_tap utap (.clk(clk), .valid_in(v_in), .u(u0), .v(v0), .level(tlevel), .linear(tlin),
                  .log2w(lw), .log2h(lh), .bpp_class(bppc), .wrap_s(ws), .wrap_t(wt), .base(lbase[tlevel]),
                  .valid_out(tap_v), .line(line), .offset(off), .fu(fu), .fv(fv));

    typedef struct { logic [15:0] lam; logic [3:0] l0, l1; logic [7:0] f; logic lin; } lod_e;
    typedef struct { logic [25:0] ln [4]; logic [5:0] of [4]; logic [7:0] fu, fv; } tap_e;
    lod_e ql [$];
    tap_e qt [$];
    int errors = 0, nl = 0, nt = 0;

    always_ff @(posedge clk) begin
        if (lod_v) begin
            lod_e e = ql.pop_front();
            if (lambda !== $signed(e.lam) || l0 !== e.l0 || l1 !== e.l1 || fr !== e.f || lin !== e.lin) begin
                if (errors < 10) $display("ERROR: lod %0d: got lam %04x l0 %0d l1 %0d f %02x lin %0d expected %04x %0d %0d %02x %0d",
                                          nl, lambda, l0, l1, fr, lin, e.lam, e.l0, e.l1, e.f, e.lin);
                errors++;
            end
            nl++;
        end
        if (tap_v) begin
            tap_e e = qt.pop_front();
            logic bad = (fu !== e.fu) || (fv !== e.fv);
            for (int t = 0; t < 4; t++) if (line[t] !== e.ln[t] || off[t] !== e.of[t]) bad = 1;
            if (bad) begin
                if (errors < 10) $display("ERROR: tap %0d: got %07x/%02x %07x/%02x %07x/%02x %07x/%02x fu %02x fv %02x expected %07x/%02x %07x/%02x %07x/%02x %07x/%02x %02x %02x",
                                          nt, line[0], off[0], line[1], off[1], line[2], off[2], line[3], off[3], fu, fv,
                                          e.ln[0], e.of[0], e.ln[1], e.of[1], e.ln[2], e.of[2], e.ln[3], e.of[3], e.fu, e.fv);
                errors++;
            end
            nt++;
        end
    end

    initial begin
        int fd, rc;
        int a_lw, a_lh, a_lv, a_bpp, a_ws, a_wt, a_minf, a_magf, a_bias;
        logic [47:0] c [6];
        logic [25:0] b [12];
        int e_lam, e_l0, e_l1, e_f, e_lin, e_fu, e_fv;
        logic [25:0] e_ln [4];
        int e_of [4];
        lod_e el; tap_e et;
        for (int i = 0; i < 12; i++) lbase[i] = 0;
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) begin $display("ERROR: no vectors.txt"); $finish; end
        @(posedge clk); #1;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h", a_lw, a_lh, a_lv, a_bpp, a_ws, a_wt, a_minf, a_magf, a_bias);
            if (rc != 9) break;
            for (int i = 0; i < 6; i++) rc = $fscanf(fd, "%h", c[i]);
            for (int i = 0; i < 12; i++) rc = $fscanf(fd, "%h", b[i]);
            rc = $fscanf(fd, "%h %h %h %h %h", e_lam, e_l0, e_l1, e_f, e_lin);
            for (int t = 0; t < 4; t++) rc = $fscanf(fd, "%h %h", e_ln[t], e_of[t]);
            rc = $fscanf(fd, "%h %h", e_fu, e_fv);
            u0 <= c[0]; v0 <= c[1]; u1 <= c[2]; v1 <= c[3]; u2 <= c[4]; v2 <= c[5];
            bias <= 16'(a_bias); minf <= 3'(a_minf); magf <= a_magf[0]; maxl <= 4'(a_lv);
            tlevel <= 4'(e_l0); tlin <= e_lin[0]; lw <= 4'(a_lw); lh <= 4'(a_lh); bppc <= 2'(a_bpp);
            ws <= 2'(a_ws); wt <= 2'(a_wt);
            for (int i = 0; i < 12; i++) lbase[i] <= b[i];
            el.lam = 16'(e_lam); el.l0 = 4'(e_l0); el.l1 = 4'(e_l1); el.f = 8'(e_f); el.lin = e_lin[0];
            for (int t = 0; t < 4; t++) begin et.ln[t] = e_ln[t]; et.of[t] = 6'(e_of[t]); end
            et.fu = 8'(e_fu); et.fv = 8'(e_fv);
            ql.push_back(el); qt.push_back(et);
            v_in <= 1;
            @(posedge clk); #1;
            if (($urandom % 6) == 0) begin v_in <= 0; @(posedge clk); #1; end
        end
        v_in <= 0;
        repeat (20) @(posedge clk);
        $display("%0d lod and %0d tap vectors checked", nl, nt);
        if (ql.size() != 0 || qt.size() != 0) begin $display("ERROR: outputs missing"); errors++; end
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
