// dp_cache_probe.sv - Timing probe (2026-11-17): the texture cache's RAM blocks read twice
// in every clock of the core, at twice its clock ("double pumping"), so that one copy of the
// cache serves two passes a clock (both texture stages of a pixel, or a third lane's pixels)
// instead of a second copy that the chip has no RAM for (doc/BUDGET.md, "Two textures a clock").
//
// The RAMs as rtl/texture/tex_cache.sv has them: eight data RAMs (four banks keyed by texel
// parity, a copy per pixel of the pair), 2048 x 32 each, and 32 tag RAMs (eight taps, four
// ways), 64 x 26 each, all forced into M10K. Per RAM two read addresses a core clock (pass A,
// pass B) from registers at 100 MHz; the RAM reads at 200 MHz, its address register taking A in
// one half of the core clock and B in the other; its registered output goes into an A and a B
// register at 200 MHz and from there into registers at 100 MHz. Fills write at 100 MHz (the
// write port's own clock). Behind the tag RAMs, at 100 MHz, the hit compares of both passes:
// eight taps, four ways, 20-bit tags. The stimulus comes from an LFSR, everything read is XORed
// into one output, so nothing is swept away.
//
// What it answers: whether the 200 MHz half closes on this chip's speed grade (TIMING.md: an
// M10K's registered read 2.4 ns, the block's limit 240 MHz), alone, with the core's 100 MHz
// on the other side of every transfer. The constraints are the plain edge relations (a
// transfer from 100 to 200 MHz gets 5 ns, back 5 ns), no multicycle exceptions.
//
// (Builds: see doc/BUDGET.md, "Sprite trimming, and two textures a clock by double pumping".)
// STAGED = 0: the addresses go from their 100 MHz registers through the A/B switch straight into
// the RAM's address register (first build: 214.5 MHz inside the 200 MHz half, +0.28 ns at
// 200 MHz, the worst paths the 100 MHz registers into the RAMs' address registers and the one
// phase flip-flop that steers all forty switches). STAGED = 1: both addresses are taken into
// 200 MHz registers first, and every RAM has its own phase flip-flop.

module dp_cache_top #(parameter bit STAGED = 1'b1, parameter int SLICES = 8) (input logic clk50, output logic out);
    logic clk, clk2, locked;
    altera_pll #(
        .fractional_vco_multiplier("false"),
        .reference_clock_frequency("50.0 MHz"),
        .operation_mode("direct"),
        .number_of_clocks(2),
        .output_clock_frequency0("100.000000 MHz"), .phase_shift0("0 ps"), .duty_cycle0(50),
        .output_clock_frequency1("200.000000 MHz"), .phase_shift1("0 ps"), .duty_cycle1(50),
        .pll_type("General"),
        .pll_subtype("General")
    ) u_pll (
        .rst(1'b0), .outclk({clk2, clk}), .locked(locked), .fboutclk(), .fbclk(1'b0), .refclk(clk50));

    localparam int ND = 8, NT = 32;
    localparam int NI = 128;
    logic [NI-1:0] d;
    probe_lfsr #(.W(NI)) u_lfsr (.clk(clk), .d(d));

    // the 200 MHz half's phase: which pass the RAMs read in this half of the core clock
    logic ph = 1'b0;
    always_ff @(posedge clk2) ph <= ~ph;

    // ---- data RAMs: SLICES = 8 cuts each into eight 2048 x 4 RAMs (one M10K each), every one
    // with its own staged address registers and phase flip-flop, so that no address register
    // drives more than one block (the third build's worst path: one register into a RAM's eight) ----
    localparam int SW = 32 / SLICES;
    logic [31:0] dq_a [ND], dq_b [ND];
    genvar k, sl;
    generate for (k = 0; k < ND; k++) begin : g_d
        logic [10:0] aa, ab, wa;
        logic [31:0] wd;
        logic        we;
        always_ff @(posedge clk) begin
            aa <= d[11 * (k % 8) +: 11] ^ 11'(k);
            ab <= d[11 * ((k + 3) % 8) +: 11] ^ 11'(3 * k + 1);
            wa <= d[11 * ((k + 5) % 8) +: 11];
            wd <= d[32 * (k % 4) +: 32];
            we <= d[100 + k];
        end
        for (sl = 0; sl < SLICES; sl++) begin : g_s
            (* ramstyle = "M10K, no_rw_check" *) logic [SW-1:0] mem [2048];
            always_ff @(posedge clk) if (we) mem[wa] <= wd[SW * sl +: SW];
            (* dont_merge *) logic [10:0] aa2, ab2;
            (* dont_merge *) logic phl = 1'b0;
            logic [10:0] ra;
            logic [SW-1:0] q, qr, qa2, qb2;
            logic        ph1, ph2;
            always_ff @(posedge clk2) begin
                phl <= ~phl;
                aa2 <= aa; ab2 <= ab;
                if (STAGED) begin ra <= phl ? ab2 : aa2; ph1 <= phl; end
                else begin ra <= ph ? ab : aa; ph1 <= ph; end
                q   <= mem[ra];
                ph2 <= ph1;
                qr  <= q;
                if (ph2) qb2 <= qr; else qa2 <= qr;
            end
            always_ff @(posedge clk) begin
                dq_a[k][SW * sl +: SW] <= qa2;
                dq_b[k][SW * sl +: SW] <= qb2;
            end
        end
    end endgenerate

    // ---- tag RAMs and the hit compares of both passes ----
    logic [3:0] hit_a [8], hit_b [8];
    logic [25:0] tq_a [NT], tq_b [NT];
    generate for (k = 0; k < NT; k++) begin : g_t
        logic [5:0]  aa, ab, wa;
        logic [25:0] wd;
        logic        we;
        always_ff @(posedge clk) begin
            aa <= d[6 * (k % 20) +: 6];
            ab <= d[6 * ((k + 7) % 20) +: 6];
            wa <= d[6 * ((k + 11) % 20) +: 6];
            wd <= d[26 * (k % 4) +: 26];
            we <= d[96 + (k % 32)];
        end
        (* ramstyle = "M10K, no_rw_check" *) logic [25:0] mem [64];
        always_ff @(posedge clk) if (we) mem[wa] <= wd;
        (* dont_merge *) logic [5:0] aa2, ab2;
        logic [5:0]  ra;
        logic [25:0] q, qr, qa2, qb2;
        logic        ph1, ph2;
        (* dont_merge *) logic phl = 1'b0;      // one a RAM: synthesis would merge them into one
        always_ff @(posedge clk2) begin
            phl <= ~phl;
            aa2 <= aa; ab2 <= ab;
            if (STAGED) begin ra <= phl ? ab2 : aa2; ph1 <= phl; end
            else begin ra <= ph ? ab : aa; ph1 <= ph; end
            q   <= mem[ra];
            ph2 <= ph1;
            qr  <= q;
            if (ph2) qb2 <= qr; else qa2 <= qr;
        end
        always_ff @(posedge clk) begin
            tq_a[k] <= qa2;
            tq_b[k] <= qb2;
        end
    end endgenerate
    logic [19:0] tag_a [8], tag_b [8];
    always_ff @(posedge clk)
        for (int t = 0; t < 8; t++) begin
            tag_a[t] <= d[13 * t +: 20];
            tag_b[t] <= d[13 * t + 7 +: 20];
            for (int w = 0; w < 4; w++) begin
                hit_a[t][w] <= tq_a[4 * t + w][25] && tq_a[4 * t + w][19:0] == tag_a[t];
                hit_b[t][w] <= tq_b[4 * t + w][25] && tq_b[4 * t + w][19:0] == tag_b[t];
            end
        end

    // ---- everything into one output ----
    localparam int NO = ND * 64 + 64;
    logic [NO-1:0] q;
    always_comb begin
        for (int i = 0; i < ND; i++) q[64 * i +: 64] = {dq_a[i], dq_b[i]};
        for (int t = 0; t < 8; t++) q[ND * 64 + 8 * t +: 8] = {hit_a[t], hit_b[t]};
    end
    probe_reduce #(.W(NO)) u_red (.clk(clk), .q(q), .out(out));
endmodule
