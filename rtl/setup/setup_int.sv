// setup_int.sv - integer front end of triangle setup (SPEC §9.2, §9.3.1 - §9.3.4,
// the inputs of §9.3.5; doc/CORE.md §3.2 header words)
//
// Receives one triangle as 3 x (8 | 10) vertex words (SPEC §6.1), loads the
// setup_fp register bank IN (rtl/setup/setup_ucode.py layout) while the
// previous triangle's program runs on the other half, decides discard
// (zero area, culling, empty box), computes the bounding box, the edge
// functions at the reference point and their slopes, writes the header words
// of the record, and starts the program.
//
// Words are converted on the way in: z (U24), fog and the color channels
// (UNORM8) become binary32, exactly; rhw, s and t are binary32 already.
// With flat shading (§9.2) the color and fog of vertex 2 are written into
// all three vertex regions. The vertex regions keep the original order; a
// reordered triangle (A2 < 0, §9.3.1) is started with `go_swap`, which makes
// setup_fp read vertex 1 and vertex 2 swapped. P and Q are written per
// original vertex for the same reason.
//
// One DSP product per clock serves A2 and the six edge products; 1/area is
// a restoring division, one quotient bit per clock (correctly rounded,
// SPEC §9.3.5). Nothing here is throughput-critical in the GL core: a triangle takes
// about 100 clocks against 130 to 180 for its program.
//
// With COMPS (doc/SPEC_ES2.md §4) a vertex is x, y, z, 1/w and `ctx_fmt` components of varyings, 0 to COMPS, all binary32
// behind z; IN has the layout of rtl/es2/setup_prog.py; the header tells the components and the side.
// The program takes a triangle every 11 clocks for each component and 22 more, so this part takes a word a clock and writes
// the header beside the edges' products, and the division runs beside the next triangle's words: about 35 clocks.

module setup_int #(
    parameter int COMPS = 0,                 // components of varyings in a vertex at most; 0: the GL core's two formats
    parameter int FW = COMPS != 0 ? $clog2(COMPS + 1) : 1, KW = COMPS != 0 ? 6 : 4, IW = COMPS != 0 ? 7 : 6,
    parameter int HW = COMPS != 0 ? 2 : 1    // parts of IN: one is filled while the program works on the others
) (
    input  logic        clk,
    input  logic        rst,
    // vertex words; the context is stable from the first word of a triangle to its last
    input  logic        vw_valid,
    output logic        vw_ready,
    input  logic [31:0] vw_data,
    input  logic [2:0]  ctx_flags,           // [0] tex0, [1] tex1, [2] flat (SPEC §7.4)
    input  logic [FW-1:0] ctx_fmt,
    input  logic [15:0] ctx_sx0, ctx_sy0, ctx_sx1, ctx_sy1,
    input  logic [2:0]  ctx_cull,
    input  logic [31:0] ctx_pof, ctx_pou,
    input  logic [11:0] ctx_fbw, ctx_fbh,
    input  logic [15:0] ctx_state,
    // setup_fp
    output logic        in_we,
    output logic [IW+HW-1:0] in_waddr,
    output logic [31:0] in_wdata,
    output logic        go,
    output logic [HW-1:0] go_half,
    output logic [2:0]  go_variant,
    output logic        go_swap,
    output logic [1:0]  go_slot,
    output logic [5:0]  go_n,                // with COMPS: components
    input  logic        fp_busy,
    // record slots
    input  logic        slot_avail,
    input  logic [1:0]  slot_id,
    output logic        slot_take,
    // header words 0, 1 (integer part), 3..8 of the record
    output logic        hdr_we,
    output logic [5:0]  hdr_waddr,           // {slot, word}
    output logic [63:0] hdr_wdata,
    // statistics
    output logic        st_tri,
    output logic        st_discard,
    output logic        idle                 // between triangles
);
    // IN layout (setup_ucode.py)
    localparam int I_P = 0, I_Q = 1, I_Z = 2, I_RHW = 3, I_R = 4, I_FOG = 8, I_S0 = 9, I_T0 = 10,
                   I_S1 = 11, I_T1 = 12;
    localparam int I_INV = 48, I_POF = 49, I_POU = 50, I_ONE = 51, I_SIXTEEN = 52;

    // ------------------------------------------------------------------ context
    logic [2:0]  flags;
    logic [FW-1:0] fmt;
    logic [15:0] sx0, sy0, sx1, sy1;
    logic [2:0]  cull;
    logic [31:0] pof, pou;
    logic [11:0] fbw, fbh;
    logic [15:0] stidx;
    logic        vol;                        // a record kind of another front end (unused here), {open, number}
    logic [10:0] vinfo;

    // ------------------------------------------------------------------ IN write pipeline
    // push: index (6 bits), value, mode; two stages: magnitude and leading zeros, then pack.
    // Conversions are exact for magnitudes below 2^24 (SPEC §6.2 keeps every input there).
    logic        wp_v, w1_v, w1_raw, w1_s, w1_zero;
    logic [HW-1:0] wp_h, w1_h;               // part of IN written
    logic [IW-1:0] wp_idx, w1_idx;
    logic [31:0] wp_val, w1_rawv;
    logic        wp_raw;                     // value is binary32 already
    logic signed [7:0] wp_eoff, w1_eoff;     // exponent offset (-4: divide by 16)
    logic [24:0] w1_mag;
    logic [4:0]  w1_lz;
    logic [HW-1:0] wh;                       // part of IN being filled

    function automatic logic [4:0] clz25(input logic [24:0] v);
        logic [4:0] n;
        n = 5'd25;
        for (int i = 0; i < 25; i++) if (v[i]) n = 5'(24 - i);
        return n;
    endfunction

    always_ff @(posedge clk) begin
        logic signed [25:0] sv;
        logic [24:0] mag;
        logic [24:0] sh;
        // stage 1
        sv = $signed(wp_val[25:0]);
        mag = sv[25] ? 25'(-sv) : sv[24:0];
        w1_v <= wp_v; w1_h <= wp_h; w1_idx <= wp_idx; w1_raw <= wp_raw; w1_rawv <= wp_val; w1_eoff <= wp_eoff;
        w1_s <= sv[25]; w1_mag <= mag; w1_zero <= (mag == 25'd0); w1_lz <= clz25(mag);
        // stage 2
        in_we <= w1_v; in_waddr <= {VC ? w1_h : wh, w1_idx};
        sh = w1_mag << w1_lz;                  // bit 24 is the leading one
        if (w1_raw)       in_wdata <= w1_rawv;
        else if (w1_zero) in_wdata <= 32'd0;
        else              in_wdata <= {w1_s, 8'(8'd151 - {3'd0, w1_lz} + w1_eoff), sh[23:1]};
        if (rst) begin w1_v <= 1'b0; in_we <= 1'b0; end
    end

    // ------------------------------------------------------------------ receive
    typedef enum logic [3:0] {
        R_WORD, R_EMIT, C_A0, C_A1, C_A2, C_A3, C_A4, C_A5, C_EDGE, C_WAIT, C_HDR, C_GO
    } st_t;
    st_t st;

    logic [1:0]  v;                          // vertex of the current word
    logic [KW-1:0] k;                        // word within the vertex
    logic [31:0] w;                          // current word
    logic [2:0]  ef;                         // field counter within the word
    logic [1:0]  er;                         // region counter (flat shading)
    logic signed [23:0] x [3], y [3];

    localparam bit VC = COMPS != 0;
    wire [KW-1:0] nw = VC ? KW'(4) + KW'(fmt) : fmt[0] ? KW'(10) : KW'(8);
    // fields of word k: count, and whether a field is a color/fog value
    function automatic logic [2:0] nfields(input logic [KW-1:0] kk, input logic f1);
        if (VC) return kk < KW'(2) ? 3'd0 : 3'd1;
        case (kk[3:0])
            4'd2: return 3'd2;
            4'd3, 4'd5, 4'd6: return 3'd1;
            4'd4: return 3'd4;
            4'd7, 4'd8: return f1 ? 3'd1 : 3'd0;
            default: return 3'd0;
        endcase
    endfunction
    wire is_color = (k == KW'(4)) || (k == KW'(2) && ef == 3'd1);
    wire flat = !VC && flags[2];
    // regions to write for the current field: [0]=skip; with flat shading color
    // fields of vertices 0 and 1 are skipped and vertex 2's go to all three
    wire skip_field = flat && is_color && (v != 2'd2);
    wire [1:0] region = (flat && is_color) ? er : v;
    wire last_region = !(flat && is_color) || (er == 2'd2);

    // a place in IN: field f of a corner; a constant
    function automatic logic [IW-1:0] fld(input logic [1:0] r, input logic [3:0] f);
        return VC ? IW'({3'b110, r, f[1:0]}) : IW'({r, f});
    endfunction
    function automatic logic [IW-1:0] cst(input logic [5:0] i);
        return IW'({1'b1, i});
    endfunction

    // With COMPS a triangle whose header is written leaves this machine: its reciprocal and its start are awaited beside the
    // next one's words (h_*). Its part of IN is one of the four, so the next triangle begins only while the program holds two
    // at most, and the reciprocal gets the port to IN before a word of a vertex
    logic        h_v, h_swap, h_off; logic [HW-1:0] h_part; logic [1:0] h_slot; logic [5:0] h_n;
    logic        inv_valid, inv_written;
    wire         first = (v == 2'd0) && (k == '0);
    wire         inv_put = VC && h_v && inv_valid && !inv_written;
    assign vw_ready = (st == R_WORD) && !inv_put && !(h_v && fp_busy && first);
    assign idle = (st == R_WORD) && first && !h_v;

    // ------------------------------------------------------------------ compute state
    logic signed [24:0] d1x, d1y, d2x, d2y;
    logic signed [23:0] xmin01, xmax01, ymin01, ymax01, xmin, xmax, ymin, ymax;
    logic signed [26:0] ma, mb;              // DSP operands
    logic signed [53:0] prod;
    logic signed [53:0] p0;
    logic signed [51:0] a2;
    logic               swapped, discard, side;    // side: the front, for the header with COMPS
    logic [11:0] bx0, by0, bx1, by1;
    logic signed [17:0] lox, hix, loy, hiy;
    logic signed [23:0] xs [3], ys [3];      // positions after the swap
    logic signed [24:0] dxe [3], dye [3], rya [3], rxa [3];
    logic [2:0]  tl;
    logic signed [51:0] ee [3];
    logic [3:0]  ecnt;                       // edge product sequencer
    logic [3:0]  wcnt;                       // compute-phase IN pushes
    logic [3:0]  hcnt;
    logic [1:0]  slot;
    logic        have_slot;

    // A2 -> binary32 (RNE) -> reciprocal
    logic        cv_go, cv1, cv2, cv3;
    logic [50:0] cv_mag;
    logic [5:0]  cv_lz;
    logic [50:0] cv_n;
    logic [7:0]  a2_exp;                     // biased exponent of a2f = float32(A2) * 2^-8
    logic [23:0] a2_m;
    logic        dv_busy, dv_done, dv_one;
    logic [4:0]  dv_i;
    logic [24:0] dv_rem;
    logic [24:0] dv_q;
    logic [31:0] inv;

    function automatic logic [5:0] clz51(input logic [50:0] vv);
        logic [5:0] n;
        n = 6'd51;
        for (int i = 0; i < 51; i++) if (vv[i]) n = 6'(50 - i);
        return n;
    endfunction

    always_ff @(posedge clk) begin
        // ---- A2 conversion: leading zeros; normalize; round ----
        cv1 <= cv_go;
        if (cv_go) cv_lz <= clz51(cv_mag);
        cv2 <= cv1;
        if (cv1) cv_n <= cv_mag << cv_lz;
        cv3 <= cv2;
        if (cv2) begin
            logic [24:0] m;
            logic        g, s;
            m = {1'b0, cv_n[50:27]};
            g = cv_n[26];
            s = |cv_n[25:0];
            m = m + {24'd0, g & (s | cv_n[27])};
            // a2f = float32(A2) * 2^-8: exponent 127 + (50 - lz) - 8
            if (m[24]) begin a2_m <= 24'h800000; a2_exp <= 8'(8'd170 - {2'd0, cv_lz}); end
            else       begin a2_m <= m[23:0];    a2_exp <= 8'(8'd169 - {2'd0, cv_lz}); end
        end
        // ---- reciprocal: 2^48 / M, one quotient bit per clock ----
        dv_done <= 1'b0;
        if (cv_go) inv_valid <= 1'b0;
        if (dv_done) inv_valid <= 1'b1;
        if (cv3) begin
            dv_busy <= 1'b1;
            dv_one  <= (a2_m == 24'h800000);
            dv_rem  <= 25'h1000000 - {1'b0, a2_m};
            dv_q    <= 25'd1;
            dv_i    <= 5'd24;
        end else if (dv_busy) begin
            if (dv_one || dv_i == 5'd0) begin
                logic        g, s, up;
                logic [24:0] qm;
                dv_busy <= 1'b0;
                dv_done <= 1'b1;
                if (dv_one)
                    inv <= {1'b0, 8'(8'd254 - a2_exp), 23'd0};
                else begin
                    g = dv_q[0];
                    s = (dv_rem != 25'd0);
                    qm = {1'b0, dv_q[24:1]};
                    up = g & (s | qm[0]);
                    qm = qm + {24'd0, up};
                    if (qm[24]) inv <= {1'b0, 8'(8'd254 - a2_exp), 23'd0};
                    else        inv <= {1'b0, 8'(8'd253 - a2_exp), qm[22:0]};
                end
            end else begin
                logic [25:0] r2;
                r2 = {dv_rem, 1'b0};
                if (r2 >= {2'b0, a2_m}) begin
                    dv_rem <= 25'(r2 - {2'b0, a2_m});
                    dv_q   <= {dv_q[23:0], 1'b1};
                end else begin
                    dv_rem <= r2[24:0];
                    dv_q   <= {dv_q[23:0], 1'b0};
                end
                dv_i <= dv_i - 5'd1;
            end
        end
        if (rst) begin cv1 <= 1'b0; cv2 <= 1'b0; cv3 <= 1'b0; dv_busy <= 1'b0; dv_done <= 1'b0; inv_valid <= 1'b0; end
    end

    // the next word of the header; with COMPS the slopes before the edges' values
    task automatic header();
        logic [3:0] lines, n;
        lines = VC ? 4'((7'd19 + {6'(fmt), 1'b0}) >> 3) : (flags[0] && flags[1]) ? 4'd6 : (flags[0] || flags[1]) ? 4'd5 : 4'd4;
        n = !VC || hcnt < 4'd2 ? hcnt : hcnt < 4'd5 ? hcnt + 4'd3 : hcnt - 4'd3;
        hdr_we <= 1'b1;
        case (n)
            4'd0: begin hdr_waddr <= {slot, 4'd0};
                // kind 0 a triangle
                hdr_wdata <= {VC ? {1'b0, 6'(fmt), side} : 8'd0, by0, bx0, stidx, 3'd0, tl, !VC && flags[1], !VC && flags[0],
                              lines, 4'd0}; end
            4'd1: begin hdr_waddr <= {slot, 4'd1}; hdr_wdata <= {40'd0, by1, bx1}; end
            4'd2: begin hdr_waddr <= {slot, VC ? 4'd2 : 4'd3}; hdr_wdata <= 64'(ee[0]); end
            4'd3: begin hdr_waddr <= {slot, VC ? 4'd3 : 4'd4}; hdr_wdata <= 64'(ee[1]); end
            4'd4: begin hdr_waddr <= {slot, VC ? 4'd4 : 4'd5}; hdr_wdata <= 64'(ee[2]); end
            4'd5: begin hdr_waddr <= {slot, VC ? 4'd5 : 4'd6}; hdr_wdata <= {32'(dxe[0]), 32'(-dye[0])}; end
            4'd6: begin hdr_waddr <= {slot, VC ? 4'd6 : 4'd7}; hdr_wdata <= {32'(dxe[1]), 32'(-dye[1])}; end
            default: begin hdr_waddr <= {slot, VC ? 4'd7 : 4'd8}; hdr_wdata <= {32'(dxe[2]), 32'(-dye[2])}; end
        endcase
        hcnt <= hcnt + 4'd1;
    endtask

    // DSP: product of the registered operands, alone in its stage (TIMING.md rule 4)
    always_ff @(posedge clk) prod <= ma * mb;

    logic [1:0]  pv;                         // product valid pipeline: [0] operands set, [1] product
    logic [2:0]  pidx [2];

    always_ff @(posedge clk) begin
        wp_v <= 1'b0; wp_h <= wh;
        wp_raw <= 1'b0;
        wp_eoff <= 8'sd0;
        go <= 1'b0;
        slot_take <= 1'b0;
        hdr_we <= 1'b0;
        cv_go <= 1'b0;
        st_tri <= 1'b0;
        st_discard <= 1'b0;
        pv <= {pv[0], 1'b0};
        pidx[1] <= pidx[0];
        case (st)
        // ---------------------------------------------------------- receive
        R_WORD: if (vw_valid && vw_ready) begin
            if (v == 2'd0 && k == '0) begin
                flags <= ctx_flags; fmt <= ctx_fmt; sx0 <= ctx_sx0; sy0 <= ctx_sy0; sx1 <= ctx_sx1; sy1 <= ctx_sy1;
                cull <= ctx_cull; pof <= ctx_pof; pou <= ctx_pou; fbw <= ctx_fbw; fbh <= ctx_fbh;
                stidx <= ctx_state;
                vol <= 1'b0; vinfo <= 11'd0;
            end
            w <= vw_data;
            ef <= 3'd0; er <= 2'd0;
            if (k == '0) x[v] <= vw_data[23:0];
            if (k == KW'(1)) y[v] <= vw_data[23:0];
            if (!VC) st <= R_EMIT;
            else begin                      // a word is one field at most: a word a clock
                wp_v <= k >= KW'(2); wp_raw <= k != KW'(2);
                wp_val <= k == KW'(2) ? {8'd0, vw_data[23:0]} : vw_data;
                wp_idx <= k >= KW'(4) ? IW'({v, 5'(k - KW'(4))}) : fld(v, 4'(k == KW'(2) ? I_Z : I_RHW));
                if (k != '0 && k == nw - KW'(1)) begin
                    k <= '0;
                    if (v == 2'd2) begin v <= 2'd0; st <= C_A0; st_tri <= 1'b1; end else v <= v + 2'd1;
                end else k <= k + KW'(1);
            end
        end
        R_EMIT: begin
            logic [2:0] nf;
            logic       last_word, fmt_now, adv_field;
            fmt_now = (v == 2'd0 && k == '0) ? ctx_fmt[0] : fmt[0];
            nf = nfields(k, fmt[0]);
            adv_field = 1'b1;
            if (ef < nf) begin
                // emit one write for field ef, region `region`
                if (!skip_field) begin
                    wp_v <= 1'b1;
                    if (VC && k >= KW'(4)) begin
                        wp_idx <= IW'({region, 5'(k - KW'(4))}); wp_val <= w; wp_raw <= 1'b1;
                    end else case (k[3:0])
                        4'd2: begin
                            wp_idx <= fld(region, 4'(ef == 3'd0 ? I_Z : I_FOG));
                            wp_val <= (ef == 3'd0) ? {8'd0, w[23:0]} : {24'd0, w[31:24]};
                        end
                        4'd3: begin wp_idx <= fld(region, 4'(I_RHW)); wp_val <= w; wp_raw <= 1'b1; end
                        4'd4: begin
                            wp_idx <= fld(region, 4'(I_R) + {1'b0, ef});
                            wp_val <= {24'd0, w[8*ef[1:0] +: 8]};
                        end
                        4'd5: begin wp_idx <= fld(region, 4'(I_S0)); wp_val <= w; wp_raw <= 1'b1; end
                        4'd6: begin wp_idx <= fld(region, 4'(I_T0)); wp_val <= w; wp_raw <= 1'b1; end
                        4'd7: begin wp_idx <= fld(region, 4'(I_S1)); wp_val <= w; wp_raw <= 1'b1; end
                        default: begin wp_idx <= fld(region, 4'(I_T1)); wp_val <= w; wp_raw <= 1'b1; end
                    endcase
                end
                if (!skip_field && !last_region) begin
                    er <= er + 2'd1;
                    adv_field = 1'b0;
                end else
                    er <= 2'd0;
                if (adv_field) ef <= ef + 3'd1;
            end
            if (ef >= nf || (adv_field && ef + 3'd1 >= nf)) begin
                // word done
                last_word = (k == nw - KW'(1));
                if (last_word) begin
                    k <= '0;
                    if (v == 2'd2) begin v <= 2'd0; st <= C_A0; st_tri <= 1'b1; end
                    else begin v <= v + 2'd1; st <= R_WORD; end
                end else begin
                    k <= k + KW'(1);
                    st <= R_WORD;
                end
            end
        end
        // ---------------------------------------------------------- area, box, cull
        C_A0: begin
            d1x <= 25'(x[1]) - 25'(x[0]); d1y <= 25'(y[1]) - 25'(y[0]);
            d2x <= 25'(x[2]) - 25'(x[0]); d2y <= 25'(y[2]) - 25'(y[0]);
            xmin01 <= (x[1] < x[0]) ? x[1] : x[0]; xmax01 <= (x[1] > x[0]) ? x[1] : x[0];
            ymin01 <= (y[1] < y[0]) ? y[1] : y[0]; ymax01 <= (y[1] > y[0]) ? y[1] : y[0];
            st <= C_A1;
        end
        C_A1: begin
            ma <= 27'(d1x); mb <= 27'(d2y);
            xmin <= (x[2] < xmin01) ? x[2] : xmin01; xmax <= (x[2] > xmax01) ? x[2] : xmax01;
            ymin <= (y[2] < ymin01) ? y[2] : ymin01; ymax <= (y[2] > ymax01) ? y[2] : ymax01;
            st <= C_A2;
        end
        C_A2: begin
            // SPEC §9.3.3: bb_x0 = max(floor(min x / 256), SCISSOR_MIN.x, 0),
            //              bb_x1 = min(ceil((max x + 1) / 256), SCISSOR_MAX.x, FB.width)
            // over three stages (C_A2..C_A4), while the area products complete
            ma <= 27'(d2x); mb <= 27'(d1y);
            lox <= 18'(xmin >>> 8); hix <= 18'((25'(xmax) + 25'sd256) >>> 8);
            loy <= 18'(ymin >>> 8); hiy <= 18'((25'(ymax) + 25'sd256) >>> 8);
            st <= C_A3;
        end
        C_A3: begin
            p0 <= prod;                     // d1x * d2y (operands set two clocks ago)
            lox <= (lox > $signed({2'b0, sx0})) ? lox : $signed({2'b0, sx0});
            loy <= (loy > $signed({2'b0, sy0})) ? loy : $signed({2'b0, sy0});
            hix <= (hix < $signed({2'b0, sx1})) ? hix : $signed({2'b0, sx1});
            hiy <= (hiy < $signed({2'b0, sy1})) ? hiy : $signed({2'b0, sy1});
            st <= C_A4;
        end
        C_A4: begin                         // d2x * d1y appears
            bx0 <= (lox < 0) ? 12'd0 : (lox > 18'sd4095) ? 12'd4095 : 12'(lox);
            by0 <= (loy < 0) ? 12'd0 : (loy > 18'sd4095) ? 12'd4095 : 12'(loy);
            bx1 <= (hix < 0) ? 12'd0 : (hix > $signed({6'b0, fbw})) ? fbw : 12'(hix);
            by1 <= (hiy < 0) ? 12'd0 : (hiy > $signed({6'b0, fbh})) ? fbh : 12'(hiy);
            st <= C_A5;
        end
        C_A5: begin
            logic signed [51:0] d;
            logic gl_ccw, front, cdisc;
            d = 52'(p0) - 52'(prod);
            gl_ccw = d[51];
            front = gl_ccw ^ cull[2];
            cdisc = (cull[1:0] == 2'd3) || (cull[1:0] == 2'd1 && !front) || (cull[1:0] == 2'd2 && front);
            discard <= (d == 52'sd0) || cdisc || (bx1 <= bx0) || (by1 <= by0);
            swapped <= gl_ccw;
            if (VC) side <= front;
            a2 <= gl_ccw ? -d : d;
            if (!h_v) st <= C_EDGE;         // the divider and its result belong to the triangle before
            if (VC) hcnt <= 4'd0;
            ecnt <= 4'd0;
            wcnt <= 4'd0;
        end
        // ---------------------------------------------------------- edges, P/Q, constants
        C_EDGE: begin
            if (discard) begin
                st_discard <= 1'b1;
                st <= R_WORD;               // the half is reused for the next triangle
            end else begin
                case (ecnt)
                4'd0: begin
                    // vertices after the swap; A2 conversion starts
                    xs[0] <= x[0]; ys[0] <= y[0];
                    xs[1] <= swapped ? x[2] : x[1]; ys[1] <= swapped ? y[2] : y[1];
                    xs[2] <= swapped ? x[1] : x[2]; ys[2] <= swapped ? y[1] : y[2];
                    cv_go <= 1'b1; cv_mag <= a2[50:0];
                    inv_written <= 1'b0;
                end
                4'd1: begin
                    // edge e from V_(e+1) to V_(e+2): dx, dy, and the reference-point offsets
                    for (int e = 0; e < 3; e++) begin
                        int a, b;
                        a = (e + 1) % 3; b = (e + 2) % 3;
                        dxe[e] <= 25'(xs[b]) - 25'(xs[a]);
                        dye[e] <= 25'(ys[b]) - 25'(ys[a]);
                        rya[e] <= $signed({13'd0, by0} << 8) - 25'(ys[a]);
                        rxa[e] <= $signed({13'd0, bx0} << 8) - 25'(xs[a]);
                    end
                end
                4'd2: begin
                    for (int e = 0; e < 3; e++)
                        tl[e] <= (dye[e] < 0) || (dye[e] == 0 && dxe[e] > 0);
                end
                default: ;
                endcase
                // six products: dx_e * (R_y - y_a), dy_e * (R_x - x_a)
                if (ecnt >= 4'd2 && ecnt < 4'd8) begin
                    logic [2:0] j;
                    j = 3'(ecnt - 4'd2);
                    ma <= j[0] ? 27'(dye[j[2:1]]) : 27'(dxe[j[2:1]]);
                    mb <= j[0] ? 27'(rxa[j[2:1]]) : 27'(rya[j[2:1]]);
                    pv[0] <= 1'b1;
                    pidx[0] <= j;
                end
                if (ecnt != 4'd15) ecnt <= ecnt + 4'd1;
                // compute-phase IN writes: P, Q per original vertex, then the constants
                if (ecnt >= 4'd1 && wcnt < 4'd10) begin
                    wp_v <= 1'b1;
                    wcnt <= wcnt + 4'd1;
                    case (wcnt)
                        4'd0, 4'd1, 4'd2: begin
                            wp_idx <= fld(2'(wcnt), 4'(I_P));
                            wp_val <= 32'($signed(25'(x[wcnt[1:0]]) - $signed({13'd0, bx0} << 8)));
                            wp_eoff <= -8'sd4;
                        end
                        4'd3, 4'd4, 4'd5: begin
                            logic [1:0] i;
                            i = 2'(wcnt - 4'd3);
                            wp_idx <= fld(i, 4'(I_Q));
                            wp_val <= 32'($signed(25'(y[i]) - $signed({13'd0, by0} << 8)));
                            wp_eoff <= -8'sd4;
                        end
                        4'd6: begin wp_idx <= cst(6'(I_POF)); wp_val <= pof; wp_raw <= 1'b1; end
                        4'd7: begin wp_idx <= cst(6'(I_POU)); wp_val <= pou; wp_raw <= 1'b1; end
                        4'd8: begin wp_idx <= cst(6'(I_ONE)); wp_val <= 32'h3F800000; wp_raw <= 1'b1; end
                        default: begin wp_idx <= cst(6'(I_SIXTEEN)); wp_val <= 32'h41800000; wp_raw <= 1'b1; end
                    endcase
                    // with COMPS: the program takes P and Q of corner 0 only, and for the others the differences to it, after
                    // the swap: Q1 - Q0, Q2 - Q0, P1 - P0, P2 - P0 behind the corners' fields. They are exact
                    if (VC && (wcnt == 4'd1 || wcnt == 4'd2)) begin
                        wp_idx <= fld(2'd3, 4'(wcnt[1:0]) - 4'd1);
                        wp_val <= 32'($signed((wcnt[1] ^ swapped) ? d2y : d1y));
                    end
                    if (VC && (wcnt == 4'd4 || wcnt == 4'd5)) begin
                        wp_idx <= fld(2'd3, 4'(wcnt) - 4'd2);
                        wp_val <= 32'($signed((wcnt[0] ^ swapped) ? d2x : d1x));
                    end
                end
                if (!VC) begin
                    if (ecnt >= 4'd12 && wcnt == 4'd10) st <= C_WAIT;
                end else begin
                    // the header beside the products: the edges' values, the last of which is there at 10, come last
                    if (!have_slot && slot_avail) begin
                        slot_take <= 1'b1; slot <= slot_id; have_slot <= 1'b1;
                    end
                    if (have_slot && ecnt >= 4'd4 && !hcnt[3]) header();
                    if (hcnt[3] && wcnt == 4'd10) begin
                        h_v <= 1'b1; h_swap <= swapped; h_part <= wh; h_slot <= slot; h_n <= 6'(fmt);
                        h_off <= (pof != 32'd0) || (pou != 32'd0);
                        have_slot <= 1'b0; wh <= wh + HW'(1);
                        st <= R_WORD;
                    end
                end
            end
        end
        C_WAIT: begin
            // the reciprocal (below), then the slot
            if (!have_slot && slot_avail) begin
                slot_take <= 1'b1; slot <= slot_id; have_slot <= 1'b1;
            end
            if (inv_written && have_slot) begin
                st <= C_HDR; hcnt <= 4'd0;
            end
        end
        C_HDR: begin
            header();
            if (hcnt == 4'd7) st <= C_GO;
        end
        C_GO: if (!fp_busy && !wp_v && !w1_v && !in_we) begin
            go <= 1'b1;
            go_half <= wh;
            go_variant <= {(pof != 32'd0) || (pou != 32'd0), flags[1], flags[0]};
            go_swap <= swapped;
            go_slot <= slot; go_n <= 6'd0;
            wh <= wh + HW'(1);
            have_slot <= 1'b0;
            st <= R_WORD;
        end
        default: st <= R_WORD;
        endcase
        if (VC ? inv_put : (st == C_WAIT && inv_valid && !inv_written)) begin
            wp_v <= 1'b1; wp_idx <= cst(6'(I_INV)); wp_val <= inv; wp_raw <= 1'b1;
            if (VC) wp_h <= h_part;
            inv_written <= 1'b1;
        end
        // the program reads IN six clocks after `go` at the earliest: what is still on its way there is in time
        if (VC && h_v && inv_written && !fp_busy) begin
            go <= 1'b1; go_half <= h_part; go_variant <= {h_off, 2'd0}; go_swap <= h_swap; go_slot <= h_slot; go_n <= h_n;
            h_v <= 1'b0;
        end
        if (rst) begin
            h_v <= 1'b0;
            st <= R_WORD; v <= 2'd0; k <= '0; wh <= '0; pv <= 2'b00;
            have_slot <= 1'b0; inv_written <= 1'b0;
        end
        // edge values: E_e(R) = dx_e * (R_y - y_a) - dy_e * (R_x - x_a)
        if (pv[1]) begin
            if (!pidx[1][0]) p0 <= prod;
            else ee[pidx[1][2:1]] <= 52'(p0) - 52'(prod);
        end
    end
endmodule
