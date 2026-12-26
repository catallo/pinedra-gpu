// probe_duts.sv - Devices under test for the Fmax probes of doc/TIMING.md §5
// (probes 2 to 4: carry chains, DSP shapes, M10K).
//
// Every DUT has the same shape: registered inputs come from the harness
// (probe_wrap.sv), the DUT registers its own outputs, and the harness
// reduces them. The register-to-register path INSIDE the DUT is therefore
// what TimeQuest reports as the limiting path. Each module states what
// design rule of TIMING.md §2 it calibrates.

// ---------------------------------------------------------------------
// Probe 2: carry chains and logic levels (rule 5)
// ---------------------------------------------------------------------

// 32-bit add alone in a stage.
module dut_add32 (input logic clk, input logic [63:0] d, output logic [31:0] q);
    always_ff @(posedge clk) q <= d[31:0] + d[63:32];
endmodule

// 48-bit add alone in a stage (edge functions, plane stepping).
module dut_add48 (input logic clk, input logic [95:0] d, output logic [47:0] q);
    always_ff @(posedge clk) q <= d[47:0] + d[95:48];
endmodule

// 64-bit add alone in a stage (what NOT to do per rule 5; measured for the table).
module dut_add64 (input logic clk, input logic [127:0] d, output logic [63:0] q);
    always_ff @(posedge clk) q <= d[63:0] + d[127:64];
endmodule

// 32-bit signed compare alone.
module dut_cmp32 (input logic clk, input logic [63:0] d, output logic [1:0] q);
    always_ff @(posedge clk) q <= {$signed(d[31:0]) < $signed(d[63:32]), d[31:0] == d[63:32]};
endmodule

// A typical stage: 4:1 mux (2 LUT levels) in front of a 32-bit add.
module dut_mux4_add32 (input logic clk, input logic [129:0] d, output logic [31:0] q);
    logic [31:0] a;
    always_comb begin
        case (d[129:128])
            2'd0: a = d[31:0];
            2'd1: a = d[63:32];
            2'd2: a = d[95:64];
            default: a = d[127:96];
        endcase
    end
    always_ff @(posedge clk) q <= a + d[127:96];
endmodule

// 48-bit add followed by a sign test and a 2:1 select in the same stage
// (rule 5 forbids it; measured to show why).
module dut_add48_cmp (input logic clk, input logic [143:0] d, output logic [47:0] q);
    logic [47:0] s;
    always_comb s = d[47:0] + d[95:48];
    always_ff @(posedge clk) q <= s[47] ? d[143:96] : s;
endmodule

// Six LUT levels of random logic between registers (rule: ≤ 6 levels).
module dut_lut6 (input logic clk, input logic [63:0] d, output logic [31:0] q);
    logic [31:0] l1, l2, l3, l4, l5;
    always_comb begin
        l1 = (d[31:0] & d[63:32]) ^ {d[30:0], d[63]};
        l2 = (l1 | d[47:16]) ^ {l1[15:0], l1[31:16]};
        l3 = (l2 & ~d[39:8]) ^ {l2[7:0], l2[31:8]};
        l4 = (l3 ^ d[55:24]) | {l3[23:0], l3[31:24]};
        l5 = (l4 & d[61:30]) ^ {l4[3:0], l4[31:4]};
    end
    always_ff @(posedge clk) q <= (l5 | d[33:2]) ^ {l5[11:0], l5[31:12]};
endmodule

// ---------------------------------------------------------------------
// Probe 3: DSP shapes (rule 4)
// ---------------------------------------------------------------------

// 27x27 signed multiply, input and output registers only.
module dut_mul27_p1 (input logic clk, input logic [53:0] d, output logic [53:0] q);
    always_ff @(posedge clk) q <= $signed(d[26:0]) * $signed(d[53:27]);
endmodule

// 27x27 with one pipeline register after the product (the DSP's own).
module dut_mul27_p2 (input logic clk, input logic [53:0] d, output logic [53:0] q);
    logic [53:0] p;
    always_ff @(posedge clk) begin
        p <= $signed(d[26:0]) * $signed(d[53:27]);
        q <= p;
    end
endmodule

// 18x18 signed, input and output registers.
module dut_mul18_p1 (input logic clk, input logic [35:0] d, output logic [35:0] q);
    always_ff @(posedge clk) q <= $signed(d[17:0]) * $signed(d[35:18]);
endmodule

// three independent 9x9 unsigned products (one DSP block in 9-bit mode).
module dut_mul9x3_p1 (input logic clk, input logic [53:0] d, output logic [53:0] q);
    always_ff @(posedge clk) begin
        q[17:0]  <= d[8:0]   * d[17:9];
        q[35:18] <= d[26:18] * d[35:27];
        q[53:36] <= d[44:36] * d[53:45];
    end
endmodule

// 32x32 unsigned full product, input and output registers only
// (interpolators: block-floating mantissas).
module dut_mul32_p1 (input logic clk, input logic [63:0] d, output logic [63:0] q);
    always_ff @(posedge clk) q <= d[31:0] * d[63:32];
endmodule

// 32x32 unsigned with one pipeline register.
module dut_mul32_p2 (input logic clk, input logic [63:0] d, output logic [63:0] q);
    logic [63:0] p;
    always_ff @(posedge clk) begin
        p <= d[31:0] * d[63:32];
        q <= p;
    end
endmodule

// 27x27 multiply-accumulate with a 64-bit accumulator (DSP accumulate mode).
module dut_mac27 (input logic clk, input logic [53:0] d, output logic [63:0] q);
    always_ff @(posedge clk) q <= q + 64'($signed($signed(d[26:0]) * $signed(d[53:27])));
endmodule

// mul8: round(a*b/255) exactly as SPEC §9.9 defines it, in ALMs
// (blender and TexEnv products; rule: 8-bit color math may live in ALMs).
module dut_mul8 (input logic clk, input logic [15:0] d, output logic [7:0] q);
    logic [15:0] p;
    logic [16:0] t;
    always_comb begin
        p = d[7:0] * d[15:8];
        t = p + 17'd128;
        t = t + (t >> 8);
    end
    always_ff @(posedge clk) q <= t[15:8];
endmodule

// ---------------------------------------------------------------------
// Probe 4: M10K and crossbars (rules 6, 7)
// ---------------------------------------------------------------------

// Simple dual-port 1024x32, write port and read port, registered output
// (the two-cycle read of rule 6).
module dut_ram_sdp (input logic clk, input logic [63:0] d, output logic [31:0] q);
    logic [31:0] mem [0:1023];
    logic [31:0] rd;
    always_ff @(posedge clk) begin
        if (d[63]) mem[d[41:32]] <= d[31:0];
        rd <= mem[d[9:0]];
        q  <= rd;
    end
endmodule

// 4096x64 simple dual port (one tile-buffer bank at 4 samples x 32 x 32 / 8 banks x 2),
// registered output.
module dut_ram_bank64 (input logic clk, input logic [95:0] d, output logic [63:0] q);
    logic [63:0] mem [0:4095];
    logic [63:0] rd;
    always_ff @(posedge clk) begin
        if (d[95]) mem[d[75:64]] <= d[63:0];
        rd <= mem[d[11:0]];
        q  <= rd;
    end
endmodule

// Read-modify-write loop on a 1024x32 bank with the one-register bypass
// of TIMING.md §3.7: the value written in cycle n is forwarded to a read of
// the same address in cycle n+1. The modify step is a 32-bit add.
module dut_ram_rmw (input logic clk, input logic [41:0] d, output logic [31:0] q);
    logic [31:0] mem [0:1023];
    logic [31:0] rd, fwd_data, wr_data;
    logic [9:0]  ra, wa, fwd_addr;
    logic        fwd_valid;
    always_ff @(posedge clk) begin
        ra <= d[9:0];
        rd <= mem[d[9:0]];
        // modify: forwarded or read value plus the operand
        wr_data   <= ((fwd_valid && fwd_addr == ra) ? fwd_data : rd) + d[41:10];
        wa        <= ra;
        fwd_data  <= wr_data;
        fwd_addr  <= wa;
        fwd_valid <= 1'b1;
        mem[wa]   <= wr_data;
        q         <= wr_data;
    end
endmodule

// Eight 1024x32 banks and a full 8x8 crossbar: each of 8 consumers reads
// from a bank chosen by 3 address bits (the texture cache of §3.6).
module dut_ram_8bank_xbar (input logic clk, input logic [103:0] d, output logic [255:0] q);
    logic [31:0] mem0 [0:1023], mem1 [0:1023], mem2 [0:1023], mem3 [0:1023],
                 mem4 [0:1023], mem5 [0:1023], mem6 [0:1023], mem7 [0:1023];
    logic [31:0] rd [0:7];
    logic [2:0]  sel [0:7];
    logic [9:0]  a   [0:7];
    always_comb begin
        for (int i = 0; i < 8; i++) begin
            a[i]   = d[13*i +: 10];
            sel[i] = d[13*i + 10 +: 3];
        end
    end
    always_ff @(posedge clk) begin
        // one write port per bank (data from the harness), one read per bank
        mem0[a[0]] <= d[31:0];   rd[0] <= mem0[a[1]];
        mem1[a[1]] <= d[63:32];  rd[1] <= mem1[a[2]];
        mem2[a[2]] <= d[95:64];  rd[2] <= mem2[a[3]];
        mem3[a[3]] <= d[31:0];   rd[3] <= mem3[a[4]];
        mem4[a[4]] <= d[63:32];  rd[4] <= mem4[a[5]];
        mem5[a[5]] <= d[95:64];  rd[5] <= mem5[a[6]];
        mem6[a[6]] <= d[31:0];   rd[6] <= mem6[a[7]];
        mem7[a[7]] <= d[63:32];  rd[7] <= mem7[a[0]];
        // crossbar stage: consumer i takes bank sel[i]
        for (int i = 0; i < 8; i++)
            q[32*i +: 32] <= rd[sel[i]];
    end
endmodule

// A 32x32 LUTRAM declared as an SV array with the MLAB attribute: does
// Quartus 17 infer an MLAB from it, or build register banks (rule 7)?
module dut_mlab_infer (input logic clk, input logic [42:0] d, output logic [31:0] q);
    (* ramstyle = "MLAB" *) logic [31:0] mem [0:31];
    always_ff @(posedge clk) begin
        if (d[42]) mem[d[41:37]] <= d[31:0];
        q <= mem[d[36:32]];
    end
endmodule

// ---------------------------------------------------------------------
// Follow-ups after the first run (TIMING_LOG.md 2026-10-25): the two
// failures were product-plus-adder stages. Split variants:
// ---------------------------------------------------------------------

// 27x27 MAC with the product registered before the 64-bit accumulate.
module dut_mac27_p2 (input logic clk, input logic [53:0] d, output logic [63:0] q);
    logic [53:0] p;
    always_ff @(posedge clk) begin
        p <= $signed(d[26:0]) * $signed(d[53:27]);
        q <= q + 64'($signed(p));
    end
endmodule

// mul8 in ALMs as two stages: the 8x8 product, then the §9.9 rounding.
module dut_mul8_p2 (input logic clk, input logic [15:0] d, output logic [7:0] q);
    logic [15:0] p;
    logic [16:0] t;
    always_ff @(posedge clk) p <= d[7:0] * d[15:8];
    always_comb begin
        t = p + 17'd128;
        t = t + (t >> 8);
    end
    always_ff @(posedge clk) q <= t[15:8];
endmodule

// The bare 8x8 unsigned product in ALMs (what one stage of it costs).
module dut_mul8x8_alm (input logic clk, input logic [15:0] d, output logic [15:0] q);
    (* multstyle = "logic" *) logic [15:0] p;
    always_comb p = d[7:0] * d[15:8];
    always_ff @(posedge clk) q <= p;
endmodule

// lerp8 of SPEC §9.9 (a + ((b - a) * t) / 255 with exact endpoints) in one ALM stage.
module dut_lerp8 (input logic clk, input logic [23:0] d, output logic [7:0] q);
    logic signed [9:0]  diff;
    logic signed [17:0] p;
    logic signed [18:0] t;
    always_comb begin
        diff = $signed({2'b00, d[15:8]}) - $signed({2'b00, d[7:0]});
        p = diff * $signed({1'b0, d[23:16]});
        t = p + 19'sd128;
        t = t + (t >>> 8);
    end
    always_ff @(posedge clk) q <= d[7:0] + 8'(t >>> 8);
endmodule

// ---------------------------------------------------------------------
// Probe 7: the quad walker (rtl/raster/quad_coverage.sv) under the harness.
// ---------------------------------------------------------------------
// With the depth copy its early depth test reads (rtl/tile/depth_copy.sv), the
// lanes' writes from the harness.
module dut_quad_coverage (input logic clk, input logic [890:0] d, output logic [43:0] q);
    logic [8:0]  zc_addr;
    logic [9:0]  zc_gen [4], g_cur [2], zw_addr [2], zw_gen [2];
    logic [23:0] zc_z [4], g_z [2];
    logic        zw_v [2], zw_px [2];
    logic [127:0] zw_zs [2];
    always_comb begin
        g_cur[0] = d[532:523]; g_cur[1] = d[542:533]; g_z[0] = d[566:543]; g_z[1] = d[590:567];
        for (int l = 0; l < 2; l++) begin
            zw_v[l] = d[591 + 150*l]; zw_px[l] = d[592 + 150*l];
            zw_addr[l] = d[593 + 150*l +: 10]; zw_gen[l] = d[603 + 150*l +: 10]; zw_zs[l] = d[613 + 150*l +: 128];
        end
    end
    quad_coverage u (
        .clk(clk), .rst(1'b0),
        .load(d[0]), .stall(d[1]), .load_ready(/* unused in the probe */),
        .e_origin0(d[49:2]), .e_origin1(d[97:50]), .e_origin2(d[145:98]),
        .dedx0(d[169:146]), .dedx1(d[193:170]), .dedx2(d[217:194]),
        .dedy0(d[241:218]), .dedy1(d[265:242]), .dedy2(d[289:266]),
        .top_left(d[292:290]), .msaa(d[293]),
        .qx0(d[305:294]), .qy0(d[317:306]), .qx1(d[329:318]), .qy1(d[341:330]),
        .bx0(d[353:342]), .by0(d[365:354]), .bx1(d[377:366]), .by1(d[389:378]),
        .out_valid(q[0]), .out_qx(q[12:1]), .out_qy(q[24:13]), .out_mask(q[40:25]), .done(q[41]), .idle(),
        .z_en(d[390]), .z_lt(d[391]), .z_buf(d[392]), .z_p0(d[457:393]), .z_kbox(d[522:458]),
        .g_cur(g_cur), .g_z(g_z), .zc_addr(zc_addr), .zc_gen(zc_gen), .zc_z(zc_z), .out_zrej(q[42])
    );
    depth_copy c (
        .clk(clk), .rst(1'b0), .msaa(d[293]), .zw_v(zw_v), .zw_px(zw_px), .zw_addr(zw_addr), .zw_zs(zw_zs),
        .zw_gen(zw_gen), .dpend(q[43]), .ra(zc_addr), .rd_gen(zc_gen), .rd_z(zc_z));
endmodule

// ---------------------------------------------------------------------
// Probe 6: the 27-bit reciprocal pipeline (rtl/interp/recip27.sv).
// ---------------------------------------------------------------------
module dut_recip27 (input logic clk, input logic [27:0] d, output logic [33:0] q);
    recip27 u (.clk(clk), .w_in(d[26:0]), .valid_in(d[27]),
               .k_out(q[4:0]), .r_out(q[31:5]), .zero_out(q[32]), .valid_out(q[33]));
endmodule

// ---------------------------------------------------------------------
// Probe 8: the bilinear filter at two pixels per clock (rtl/texture/).
// ---------------------------------------------------------------------
module dut_bilinear2 (input logic clk, input logic [287:0] d, output logic [63:0] q);
    bilinear p0 (.clk(clk), .t00(d[31:0]), .t10(d[63:32]), .t01(d[95:64]), .t11(d[127:96]),
                 .fu(d[135:128]), .fv(d[143:136]), .result(q[31:0]));
    bilinear p1 (.clk(clk), .t00(d[175:144]), .t10(d[207:176]), .t01(d[239:208]), .t11(d[271:240]),
                 .fu(d[279:272]), .fv(d[287:280]), .result(q[63:32]));
endmodule

module dut_tex_filter2 (input logic clk, input logic [288:0] d, output logic [63:0] q);
    tex_filter p0 (.clk(clk), .three_point(d[288]), .t00(d[31:0]), .t10(d[63:32]), .t01(d[95:64]), .t11(d[127:96]),
                 .fu(d[135:128]), .fv(d[143:136]), .result(q[31:0]));
    tex_filter p1 (.clk(clk), .three_point(d[288]), .t00(d[175:144]), .t10(d[207:176]), .t01(d[239:208]), .t11(d[271:240]),
                 .fu(d[279:272]), .fv(d[287:280]), .result(q[63:32]));
endmodule

// ---------------------------------------------------------------------
// Probe 5: the binary32 multiply and add pipelines (rtl/setup/).
// ---------------------------------------------------------------------
module dut_f32_mul (input logic clk, input logic [63:0] d, output logic [31:0] q);
    f32_mul u (.clk(clk), .a(d[31:0]), .b(d[63:32]), .r(q));
endmodule

module dut_f32_add (input logic clk, input logic [63:0] d, output logic [31:0] q);
    f32_add u (.clk(clk), .a(d[31:0]), .b(d[63:32]), .r(q));
endmodule

// ---------------------------------------------------------------------
// Interpolators: perspective division at two pixels per clock (rtl/interp/persp_divide.sv),
// one s, t pair per pixel as built (texture stage 1 shares it).
// ---------------------------------------------------------------------
module dut_persp2 (input logic clk, input logic [1425:0] d, output logic [335:0] q);
    genvar p, i;
    generate
        for (p = 0; p < 2; p++) begin : px
            logic [27:0] pt [2], pc [5];
            logic signed [7:0]  dt [2], dc [5];
            logic signed [31:0] s16 [2];
            logic [7:0] c8 [5];
            for (i = 0; i < 2; i++) begin : t
                assign pt[i] = d[713*p + 64 + 64*i +: 28];
                assign dt[i] = d[713*p + 640 + 8*i +: 8];
                assign q[168*p + 32*i +: 32] = s16[i];
            end
            for (i = 0; i < 5; i++) begin : c
                assign pc[i] = d[713*p + 320 + 64*i +: 28];
                assign dc[i] = d[713*p + 672 + 8*i +: 8];
                assign q[168*p + 128 + 8*i +: 8] = c8[i];
            end
            persp_divide #(.NT(2), .NC(5)) u (.clk(clk), .valid_in(d[713*p + 712]), .p_w(d[713*p +: 28]),
                                              .p_t(pt), .p_c(pc), .d_t(dt), .d_c(dc), .valid_out(), .s16(s16), .c8(c8));
        end
    endgenerate
endmodule

// ---------------------------------------------------------------------
// Tile buffer: one lane of the per-sample pipeline (rtl/tile/tile_lane.sv).
// ---------------------------------------------------------------------
module dut_tile_lane (input logic clk, input logic [301:0] d, output logic [65:0] q);
    tile_lane u (
        .clk(clk), .rst(1'b0),
        .st_wr(d[0]), .st_slot(d[2:1]), .st_depth(d[34:3]), .st_stencil_func(d[66:35]), .st_stencil_op(d[98:67]),
        .st_blend(d[130:99]), .st_blend_color(d[162:131]), .st_logic(d[194:163]), .st_color_mask(d[198:195]),
        .op_valid(d[199]), .op_ready(q[0]), .op_addr(d[208:200]), .op_color(d[240:209]), .op_z(d[264:241]),
        .op_slot(d[266:265]), .busy(q[1]),
        .direct(d[267]), .dir_we(d[268]), .dir_addr(d[277:269]), .dir_color(d[301:270] ^ d[31:0]),
        .dir_depth(d[292:269]), .dir_stencil(d[300:293]),
        .dir_color_q(q[33:2]), .dir_depth_q(q[57:34]), .dir_stencil_q(q[65:58])
    );
endmodule

// ---------------------------------------------------------------------
// Texture addressing: one LOD unit and two tap units (two pixels per clock).
// ---------------------------------------------------------------------
module dut_texaddr (input logic clk, input logic [840:0] d, output logic [323:0] q);
    logic [25:0] lb [12];
    logic [25:0] ln0 [4], ln1 [4];
    logic [5:0]  of0 [4], of1 [4];
    genvar i;
    generate
        for (i = 0; i < 12; i++) begin : b
            assign lb[i] = d[515 + 26*i +: 26];
        end
        for (i = 0; i < 4; i++) begin : o
            assign q[34 + 32*i +: 26]  = ln0[i];
            assign q[34 + 32*i + 26 +: 6] = of0[i];
            assign q[179 + 32*i +: 26] = ln1[i];
            assign q[179 + 32*i + 26 +: 6] = of1[i];
        end
    endgenerate
    tex_lod ul (.clk(clk), .valid_in(d[0]), .u0(d[48:1]), .v0(d[96:49]), .u1(d[144:97]), .v1(d[192:145]),
                .u2(d[240:193]), .v2(d[288:241]), .lod_bias(d[304:289]), .min_filter(d[307:305]),
                .mag_filter(d[308]), .max_level(d[312:309]),
                .valid_out(q[0]), .lambda(q[16:1]), .l0(q[20:17]), .l1(q[24:21]), .f(q[32:25]), .linear(q[33]));
    tex_tap t0 (.clk(clk), .valid_in(d[313]), .u(d[361:314]), .v(d[409:362]), .level(d[413:410]), .linear(d[414]),
                .log2w(d[418:415]), .log2h(d[422:419]), .bpp_class(d[424:423]), .wrap_s(d[426:425]), .wrap_t(d[428:427]),
                .base(lb[d[413:410]]), .valid_out(q[162]), .line(ln0), .offset(of0), .fu(q[170:163]), .fv(q[178:171]));
    tex_tap t1 (.clk(clk), .valid_in(d[429]), .u(d[477:430]), .v(d[514:467] ^ d[95:48]), .level(d[3:0]),
                .linear(d[5]), .log2w(d[418:415]), .log2h(d[422:419]), .bpp_class(d[424:423]),
                .wrap_s(d[426:425]), .wrap_t(d[428:427]),
                .base(lb[d[3:0]]), .valid_out(q[307]), .line(ln1), .offset(of1), .fu(q[315:308]), .fv(q[323:316]));
endmodule

// ---------------------------------------------------------------------
// Tile buffer: one pixel lane (rtl/tile/tile_pixel_lane.sv).
// ---------------------------------------------------------------------
module dut_tile_pixel_lane (input logic clk, input logic [804:0] d, output logic [261:0] q);
    logic [9:0]  g_cur [2];
    logic [31:0] g_color [2], g_zs [2];
    assign g_cur[0] = d[666:657];   assign g_cur[1] = d[676:667];
    assign g_color[0] = d[708:677]; assign g_color[1] = d[740:709];
    assign g_zs[0] = d[772:741];    assign g_zs[1] = d[804:773];
    tile_pixel_lane u (
        .clk(clk), .rst(1'b0),
        .st_wr(d[0]), .st_slot(d[2:1]), .st_depth(d[34:3]), .st_stencil_func(d[66:35]), .st_stencil_op(d[98:67]),
        .st_blend(d[130:99]), .st_blend_alpha(d[98:67]),     // alpha's own factors: the stencil op's bits again
        .st_blend_color(d[162:131]), .st_logic(d[194:163]), .st_color_mask(d[198:195]),
        .st_multisample(d[230:199]), .st_msaa(d[231]),
        .op_valid(d[232]), .op_ready(q[0]), .op_addr({d[643], d[241:233]}), .op_color(d[273:242]), .op_z(d[369:274]),
        .op_cov(d[373:370]), .op_slot(d[375:374]), .busy(q[1]),
        .ret_v(), .ret_slot(), .wb_v(q[258]), .wb_buf(q[259]),
        .g_cur(g_cur), .g_color(g_color), .g_zs(g_zs),
        .rs_rd(d[645]), .rs_addr(d[655:646]), .hold(q[260]), .hold_next(q[261]),
        .direct(d[376]), .dir_we(d[377]), .dir_inval(d[656]), .dir_addr({d[644], d[386:378]}),
        .dir_waddr({d[644], d[386:378]} ^ d[9:0]), .dir_color(d[514:387]), .dir_zs(d[642:515]),
        .dir_color_q(q[129:2]), .dir_zs_q(q[257:130])
    );
endmodule

// ---------------------------------------------------------------------
// Raster front: record_prep -> quad_coverage + quad_planes (NP = 6), as in
// sim/quad_planes.
// ---------------------------------------------------------------------
module dut_raster_front (input logic clk, input logic [1495:0] d, output logic [1024:0] q);
    localparam int NP = 6;
    logic signed [63:0] e_r [3];
    logic signed [31:0] dedx [3], dedy [3];
    logic signed [47:0] cz [3];
    logic signed [47:0] cp [NP][3];
    logic signed [47:0] cp1 [NP], cp2 [NP];
    logic signed [47:0] e_org [3];
    logic signed [64:0] z_p0;
    logic signed [64:0] p_p0 [NP];
    logic        pdone, w_ready, s_ready, q_valid, q_done;
    logic [NP:0] q_row0;
    logic [11:0] q_x, q_y;
    logic [15:0] q_mask;
    logic        px_valid [2];
    logic [11:0] px_x [2], px_y [2];
    logic [3:0]  px_cov [2];
    logic [95:0] px_z [2];
    logic [27:0] px_p [2][NP];
    logic [2:0]  px_slot [2];
    genvar i, j;
    generate
        for (i = 0; i < 3; i++) begin : e
            assign e_r[i]  = d[64*i +: 64];
            assign dedx[i] = d[192 + 32*i +: 32];
            assign dedy[i] = d[288 + 32*i +: 32];
            assign cz[i]   = d[384 + 48*i +: 48];
        end
        for (i = 0; i < NP; i++) begin : p
            for (j = 0; j < 3; j++) begin : c
                assign cp[i][j] = d[528 + 144*i + 48*j +: 48];
            end
            assign cp1[i] = cp[i][1];
            assign cp2[i] = cp[i][2];
        end
        for (i = 0; i < 2; i++) begin : o
            assign q[512*i] = px_valid[i];
            assign q[512*i + 1 +: 12]  = px_x[i];
            assign q[512*i + 13 +: 12] = px_y[i];
            assign q[512*i + 25 +: 4]  = px_cov[i];
            assign q[512*i + 29 +: 96] = px_z[i];
            for (j = 0; j < NP; j++) begin : pp
                assign q[512*i + 125 + 64*j +: 28] = px_p[i][j];
            end
            assign q[512*i + 509 +: 3] = px_slot[i];
        end
    endgenerate
    assign q[1024] = pdone ^ w_ready ^ s_ready;
    record_prep #(.NP(NP)) prep (.clk(clk), .rst(1'b0), .start(d[1392]), .bx0(d[1404:1393]), .by0(d[1416:1405]),
        .qx0(d[1428:1417]), .qy0(d[1440:1429]),
        .item_valid(d[1391]), .item_idx(d[388:384]), .item_c0(d[47:0]), .item_c1(d[111:64]), .item_c2(d[175:128]),
        .done(pdone), .e_org(e_org), .z_p0(z_p0), .p_p0(p_p0));
    quad_coverage #(.NROW0(NP + 1)) walker (.clk(clk), .rst(1'b0), .load_ready(w_ready), .load(d[1441]),
        .e_origin0(e_org[0]), .e_origin1(e_org[1]), .e_origin2(e_org[2]),
        .dedx0(dedx[0][23:0]), .dedx1(dedx[1][23:0]), .dedx2(dedx[2][23:0]),
        .dedy0(dedy[0][23:0]), .dedy1(dedy[1][23:0]), .dedy2(dedy[2][23:0]),
        .top_left(d[1444:1442]), .msaa(d[1445]), .qx0(d[1428:1417]), .qy0(d[1440:1429]),
        .qx1(d[1457:1446]), .qy1(d[1469:1458]), .bx0(d[1404:1393]), .by0(d[1416:1405]),
        .bx1(d[1481:1470]), .by1(d[1493:1482]),
        .stall(d[1494]), .out_valid(q_valid), .out_qx(q_x), .out_qy(q_y), .out_mask(q_mask), .out_row0(q_row0), .done(q_done));
    quad_planes #(.NP(NP)) stepper (.clk(clk), .rst(1'b0), .stall(d[1494]), .load_ready(s_ready), .load(d[1441]),
        .z_p0(z_p0), .cz1(cz[1]), .cz2(cz[2]), .p_p0(p_p0), .cp1(cp1), .cp2(cp2),
        .msaa(d[1445]), .slot({1'b0, d[1495:1494]}),
        .q_valid(q_valid), .q_x(q_x), .q_y(q_y), .q_mask(q_mask), .q_row0(q_row0), .q_done(q_done),
        .px_valid(px_valid), .px_x(px_x), .px_y(px_y), .px_cov(px_cov), .px_z(px_z), .px_p(px_p), .px_slot(px_slot), .tag(8'd0), .px_tag(), .idle());
endmodule

// ---------------------------------------------------------------------
// The integrated tile renderer (rtl/core/tile_renderer.sv) with random DDR
// and control inputs.
// ---------------------------------------------------------------------
module dut_tile_renderer (input logic clk, input logic [102:0] d, output logic [388:0] q);
    tile_renderer u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]), .start(d[4]), .desc_addr(d[36:5]),
        .busy(q[0]), .done(q[1]),
        .ddr_rd(q[2]), .ddr_we(q[3]), .ddr_addr(q[32:4]), .ddr_burstcnt(q[40:33]), .ddr_din(q[104:41]),
        .ddr_be(q[112:105]), .ddr_busy(d[37]), .ddr_dout(d[101:38]), .ddr_dout_ready(d[102]),
        .wo_we(q[241]), .wo_addr(q[270:242]), .wo_bcnt(q[278:271]), .wo_din(q[342:279]), .wo_be(q[350:343]),
        .wo_busy(d[37] ^ d[38]),
        .rf_rd(q[351]), .rf_addr(q[380:352]), .rf_bcnt(q[388:381]), .rf_busy(d[37] ^ d[39]),
        .rf_dout_ready(d[102] ^ d[40]),
        .stat_tiles(q[144:113]), .stat_records(q[176:145]), .stat_pixels(q[208:177]), .stat_cycles(q[240:209]));
endmodule

// The renderer's record reader (rtl/core/rec_fetch.sv): tile walk, list chunks, record FIFO.
module dut_rec_fetch (input logic clk, input logic [132:0] d, output logic [251:0] q);
    rec_fetch u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]), .start(d[4]), .table_base(d[36:5]), .tiles_x(d[52:37]),
        .tiles_y(d[68:53]), .m_rd(q[0]), .m_addr(q[29:1]), .m_bcnt(q[37:30]), .m_busy(d[69]), .m_dout(d[133-1:69]),
        .m_dout_ready(d[130]), .c_v(q[38]), .c_pop(d[131]), .c_kind(q[40:39]), .c_tx(q[47:41]), .c_ty(q[54:48]),
        .c_lines(q[58:55]), .d_v(q[59]), .d_pop(d[132]), .d_out(q[251:60]));
endmodule

// The setup unit's binary32 part (rtl/setup/setup_fp.sv): microcode ROM,
// five register-file read ports, multiplier, adder, auxiliary unit, quantizer.
module dut_setup_fp (input logic clk, input logic [47:0] d, output logic [76:0] q);
    setup_fp #(.UCODE("../../../rtl/setup/setup_ucode.hex")) u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .in_we(d[4]), .in_waddr(d[11:5]), .in_wdata(d[43:12]),
        .go(d[44]), .go_half(d[45]), .go_variant({d[46], d[45] ^ d[44], d[47]}), .go_swap(d[46] ^ d[47]),
        .go_slot(d[1:0]),
        .busy(q[0]), .done(q[1]), .done_slot(q[3:2]), .rec_we(q[4]), .rec_waddr(q[12:5]), .rec_wdata(q[76:13]));
endmodule

// Whole triangle setup (rtl/setup/setup_unit.sv): integer front end, binary32
// program unit, record buffer. Context bits share LFSR bits; only the paths matter.
module dut_setup_unit (input logic clk, input logic [127:0] d, output logic [70:0] q);
    setup_unit #(.UCODE("../../../rtl/setup/setup_ucode.hex")) u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .vw_valid(d[4]), .vw_ready(q[0]), .vw_data(d[36:5]),
        .ctx_flags(d[39:37]), .ctx_fmt(d[40]), .ctx_sx0(d[56:41]), .ctx_sy0(d[72:57]), .ctx_sx1(d[88:73]),
        .ctx_sy1(d[104:89]), .ctx_cull(d[107:105]), .ctx_pof(d[127:96]), .ctx_pou(d[95:64]),
        .ctx_fbw(d[119:108]), .ctx_fbh(d[51:40]), .ctx_state(d[123:108]),
        .rec_valid(q[1]), .rec_slot(q[3:2]), .rec_release(d[124]), .rd_addr({d[126:125], d[10:5]}),
        .rd_data(q[67:4]), .idle(q[68]), .st_tri(q[69]), .st_discard(q[70]));
endmodule

// Command processor (rtl/core/cmd_proc.sv)
module dut_cmd_proc (input logic clk, input logic [139:0] d, output logic [555:0] q);
    cmd_proc #(.POLL(64)) u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .m_rd(q[0]), .m_we(q[1]), .m_addr(q[30:2]), .m_bcnt(q[38:31]), .m_din(q[102:39]), .m_be(q[110:103]),
        .m_busy(d[4]), .m_dout(d[68:5]), .m_dout_ready(d[69]),
        .r_start(q[111]), .r_desc(q[143:112]), .r_done(d[70]), .r_bad(d[71]), .r_cycles(d[103:72]),
        .d_valid(q[144]), .d_ready(d[104]), .d_vbase(q[176:145]), .d_count(q[208:177]), .d_ibase(q[240:209]),
        .d_fmt(q[241]),
        .x_flags(q[244:242]), .x_fmt(q[245]), .x_sx0(q[261:246]), .x_sy0(q[277:262]), .x_sx1(q[293:278]),
        .x_sy1(q[309:294]), .x_cull(q[312:310]), .x_pof(q[344:313]), .x_pou(q[376:345]), .x_fbw(q[388:377]),
        .x_fbh(q[400:389]), .x_state(q[416:401]),
        .f_idle(d[105]), .s_idle(d[106]), .b_idle(d[107]),
        .bin_base(q[448:417]), .bin_lines({q[554:552], q[467:449]}), .tiles_x(q[474:468]), .tiles_y(q[481:475]),
        .clr_valid(q[482]), .clr_ready(d[108]), .clr_x0(q[494:483]), .clr_y0(q[506:495]), .clr_x1(q[518:507]),
        .clr_y1(q[530:519]), .clr_mask(q[533:531]), .clr_state(q[549:534]),
        .fe_req(q[550]), .fe_done(d[109]), .table_base({d[139:110], 2'b00}), .b_overflow(d[3]), .b_ovf_clear(q[555]), .frame_busy(q[551]));
endmodule

// Vertex fetch (rtl/core/vtx_fetch.sv)
module dut_vtx_fetch (input logic clk, input logic [164:0] d, output logic [72:0] q);
    vtx_fetch u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .d_valid(d[4]), .d_ready(q[0]), .d_vbase(d[36:5]), .d_count(d[68:37]), .d_ibase(d[100:69]), .d_fmt(d[101]),
        .m_rd(q[1]), .m_addr(q[30:2]), .m_bcnt(q[38:31]), .m_busy(d[102]), .m_dout(d[163:100]), .m_dout_ready(d[164]),
        .vw_valid(q[39]), .vw_ready(d[2]), .vw_data(q[71:40]), .idle(q[72]));
endmodule

// Binner (rtl/core/binner.sv)
module dut_binner (input logic clk, input logic [201:0] d, output logic [218:0] q);
    binner u (
        .clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .bin_base({d[35:10], 6'd0}), .bin_lines({d[57:55] ^ d[9:7], d[54:36]}), .tiles_x(d[61:55]), .tiles_y(d[68:62]),
        .rec_valid(d[69]), .rec_slot(d[71:70]), .rec_release(q[0]), .rd_addr(q[8:1]), .rd_data(d[135:72]),
        .clr_valid(d[136]), .clr_ready(q[9]), .clr_x0(d[148:137]), .clr_y0(d[160:149]), .clr_x1(d[172:161]),
        .clr_y1(d[184:173]), .clr_mask(d[187:185]), .clr_state(d[201:186]),
        .fe_req(d[4]), .fe_done(q[10]), .table_base(q[42:11]), .ovf_clear(d[6]),
        .m_we(q[43]), .m_addr(q[72:44]), .m_bcnt(q[80:73]), .m_din(q[144:81]), .m_be(q[152:145]), .m_busy(d[5]),
        .idle(q[153]), .overflow(q[154]), .st_records(q[186:155]), .st_refs(q[218:187]), .st_skips());
endmodule

// DDR arbiter (rtl/core/ddr_arb.sv), four masters
module dut_ddr_arb (input logic clk, input logic [127:0] d, output logic [124:0] q);
    // seven masters, as core_top
    logic [28:0] a [7];
    logic [7:0]  c [7], be [7];
    logic [63:0] w [7];
    always_comb for (int i = 0; i < 7; i++) begin
        a[i] = d[13*i +: 29] ^ 29'(i); c[i] = d[8*i + 40 +: 8]; be[i] = d[8*i + 64 +: 8]; w[i] = {d[63:0]} ^ {16{4'(i)}};
    end
    ddr_arb #(.N(7)) u (.clk(clk), .rst(d[0] & d[1] & d[2] & d[3]), .m_rd(d[110:104]), .m_we(d[117:111]),
        .m_addr(a), .m_bcnt(c), .m_din(w), .m_be(be), .m_busy(q[6:0]), .m_dout_ready(q[13:7]),
        .ddr_rd(q[14]), .ddr_we(q[15]), .ddr_addr(q[44:16]), .ddr_burstcnt(q[52:45]), .ddr_din(q[116:53]),
        .ddr_be(q[124:117]), .ddr_busy(d[118]), .ddr_dout_ready(d[119]));
endmodule

// Texture cache (rtl/texture/tex_cache.sv): in order, eight tag copies, two copies of four parity banks
module dut_tex_cache (input logic clk, input logic [159:0] d, output logic [441:0] q);
    logic [25:0] ln [8];
    logic [5:0]  of [8];
    logic [31:0] w [8];
    logic [1:0]  by [8];
    always_comb for (int k = 0; k < 8; k++) begin
        ln[k] = d[26 + 13*k +: 26];
        of[k] = d[6*k +: 6] ^ 6'(k);
    end
    tex_cache #(.PW(64)) u (.clk(clk), .rst(d[0] & d[1] & d[2] & d[3]),
        .in_valid(d[4]), .in_ready(q[0]), .in_use(d[12:5]), .in_line(ln), .in_off(of), .in_bpp(d[14:13]),
        .in_pay(d[159:96]), .inval(d[15] & d[16] & d[17]),
        .out_valid(q[1]), .out_ready(d[18]), .out_word(w), .out_byte(by), .out_bpp(q[3:2]), .out_pay(q[67:4]),
        .m_rd(q[68]), .m_addr(q[97:69]), .m_bcnt(q[105:98]), .m_busy(d[19]), .m_dout(d[83:20]), .m_dout_ready(d[84]),
        .st_pairs(q[137:106]), .st_misses(q[169:138]), .idle(q[170]));
    always_comb for (int k = 0; k < 8; k++) begin
        q[171 + 32*k +: 32] = w[k];
    end
    assign q[441:427] = {by[0], by[1], by[2], by[3], by[4], by[5], by[6], 1'b0};
endmodule

// Texture environment, one pixel per clock (rtl/shade/texenv.sv)
module dut_texenv (input logic clk, input logic [172:0] d, output logic [32:0] q);
    texenv u (.clk(clk), .valid_in(d[0]), .ct(d[32:1]), .cc(d[64:33]), .cf(d[96:65]), .cp(d[128:97]),
        .cfg_rgb(d[150:129]), .cfg_a(d[172:151]), .valid_out(q[0]), .result(q[32:1]));
endmodule

// Analog video scanout (rtl/core/scanout.sv)
module dut_scanout (input logic clk, input logic [140:0] d, output logic [67:0] q);
    scanout u (.clk(clk), .rst(d[0] & d[1] & d[2] & d[3]), .cfg_31k(d[4]), .cfg_50hz(d[5]), .cfg_lines(d[7:6]),
        .fb_base(d[39:8]), .fb_w(d[51:40]), .fb_h(d[63:52]), .fb_stride(d[77:64]),
        .m_rd(q[0]), .m_addr(q[29:1]), .m_bcnt(q[37:30]), .m_busy(d[78]), .m_dout({d[140:80], d[2:0]}),
        .m_dout_ready(d[79]), .vid_r(q[45:38]), .vid_g(q[53:46]), .vid_b(q[61:54]),
        .vid_hs(q[62]), .vid_vs(q[63]), .vid_de(q[64]), .vid_f1(q[65]), .vid_15k(q[66]), .underrun(q[67]));
endmodule

// ---------------------------------------------------------------------
