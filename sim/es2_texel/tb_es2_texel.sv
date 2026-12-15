// texel_coord, texel_lod, texel_level and texel_addr, each fed with the model's numbers; one quad a clock, with gaps.
module tb_es2_texel;
    localparam int N = 200000;
    localparam int DC = 3, DD = 10, DL = 3, DA = 9;     // latencies
    logic clk = 0; always #5 clk = ~clk;

    typedef struct packed {                             // as gen_vectors.py writes it
        logic [11:0] wm1, hm1; logic [15:0] dbias; logic [2:0] minf; logic magf; logic [3:0] maxl;
        logic [1:0] bpp, ws, wt;
        logic [2:0][1:0][32:0] st; logic [2:0][1:0][42:0] uv;       // index 2 is pixel 0; index 1 is s or u
        logic [15:0] lam; logic [21:0] bias; logic [3:0] l0, l1; logic [7:0] f, lin;
        logic [3:0] level, filt; logic [25:0] base; logic [3:0][31:0] addr; logic [7:0] fu, fv;
    } test_t;
    test_t t [0:N-1], x = '0, h [1:DD];              // h[k], hv[k]: k clocks ago
    logic v = 0; logic [DD:1] hv = '0;

    logic signed [42:0] u [3], vv [3];
    generate for (genvar p = 0; p < 3; p = p + 1) begin : g
        texel_coord c (.clk, .s(x.st[2-p][1]), .t(x.st[2-p][0]), .wm1(x.wm1), .hm1(x.hm1), .u(u[p]), .v(vv[p]));
    end endgenerate
    logic lod_v; logic signed [15:0] lambda;
    texel_lod lo (.clk, .valid_in(v), .u0(x.uv[2][1]), .v0(x.uv[2][0]), .u1(x.uv[1][1]), .v1(x.uv[1][0]),
        .u2(x.uv[0][1]), .v2(x.uv[0][0]), .bias(x.dbias), .valid_out(lod_v), .lambda);
    logic [3:0] l0, l1; logic [7:0] f; logic lin;
    texel_level le (.clk, .lambda(x.lam), .bias(x.bias), .min_filter(x.minf), .mag_filter(x.magf), .max_level(x.maxl),
        .l0, .l1, .f, .linear(lin));
    logic addr_v; logic [25:0] line [4]; logic [5:0] offset [4]; logic [7:0] fu, fv;
    texel_addr ad (.clk, .valid_in(v), .u(x.uv[2][1]), .v(x.uv[2][0]), .level(x.level), .linear(x.filt[0]),
        .wm1(x.wm1), .hm1(x.hm1), .bpp_class(x.bpp), .wrap_s(x.ws), .wrap_t(x.wt), .base(x.base),
        .valid_out(addr_v), .line, .offset, .fu, .fv);

    int bad = 0, n [4] = '{default: 0}, i = 0;
    function automatic void check(input int unit, input logic ok, input string what);
        n[unit]++;
        if (!ok) begin if (bad < 10) $display("%s: wrong at test %0d", what, n[unit] - 1); bad++; end
    endfunction
    always @(posedge clk) begin
        hv <= {hv[DD-1:1], v}; h[1] <= x;
        for (int k = 2; k <= DD; k++) h[k] <= h[k-1];
        if (hv[DC]) begin
            logic ok; ok = 1;
            for (int p = 0; p < 3; p++) ok &= u[p] === h[DC].uv[2-p][1] && vv[p] === h[DC].uv[2-p][0];
            check(0, ok, "coord");
        end
        if (lod_v !== hv[DD] && n[1] > 0) check(1, 0, "lod, valid");
        else if (hv[DD]) check(1, lambda === h[DD].lam, "lod");
        if (hv[DL]) check(2, {l0, l1, f, lin} === {h[DL].l0, h[DL].l1, h[DL].f, h[DL].lin[0]}, "level");
        if (addr_v !== hv[DA] && n[3] > 0) check(3, 0, "addr, valid");
        else if (hv[DA]) begin
            logic ok; ok = {fu, fv} === {h[DA].fu, h[DA].fv};
            for (int k = 0; k < (h[DA].filt[0] ? 4 : 1); k++) ok &= {line[k], offset[k]} === h[DA].addr[3-k];
            check(3, ok, "addr");
        end
    end
    initial begin
        $readmemh("texel.hex", t);
        repeat (3) @(posedge clk);
        while (i < N) begin
            #1; v = $urandom_range(7) != 0; x = t[i]; if (v) i++;
            @(posedge clk);
        end
        #1; v = 0; repeat (30) @(posedge clk);
        for (int k = 0; k < 4; k++) if (n[k] != N) begin $display("unit %0d: %0d results of %0d", k, n[k], N); bad++; end
        $display("texel: %0d tests of 4 units, %0d wrong", N, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
