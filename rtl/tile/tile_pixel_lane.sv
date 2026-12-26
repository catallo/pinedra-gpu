// tile_pixel_lane.sv - One pixel lane of the tile buffer (SPEC §9.10;
// TIMING.md §3.7): the per-sample operations of model/pinedra/tilebuf.py's
// write_pixel for one pixel of up to two samples per clock (four until D29),
// over a bank pair of 1024 pixels x 2 samples (color, depth+stencil): two tiles of 512
// pixels, address bit 9 picks the tile buffer.
//
// Each entry keeps the generation of the tile that wrote it last; an entry
// whose generation is not its buffer's current one reads as that tile's
// start value (the same in every sample). A new tile in a buffer only takes
// a new generation, and nothing is swept. The resolve reads the other buffer
// between pixels: rs_rd takes the read port for a clock (the front skips
// that clock) and the entry appears on dir_color_q two clocks later.
//
// The tests run on the samples in parallel; the blend datapath runs
// once per pixel. A pixel whose written samples hold different stored
// colors while blending or a logic op is enabled is expanded into one blend
// job per written sample (measured on game frames: at most 1.3 % of pixel
// writes); the front of the lane stalls for the extra cycles. The color mask
// is applied per sample when the jobs are merged, so it never forces a split.
//
// Pipeline (TIMING.md rules 4, 5, 6, 8, 9):
//   F   input queue (head register + three waiting, flip-flops), hazard check
//       of the head's pixel against every pixel in flight
//   1   bank address captured by the M10K; coverage modifiers (§9.10.1)
//   1b  bank data register
//   2a  per sample: depth and stencil compares, three candidate stencil
//       results; pairwise equality of the four stored colors
//   2b  per sample: test functions, stencil select and merge, written-sample
//       mask, final depth/stencil; split decision
//   X   expander: one job per pixel, or one per written sample when split
//       (registered busy stalls F..2b)
//   3   blend factors (negated on the subtracted side of the equation), logic op
//   4   per channel one sum of two products src fs + dst fd (a DSP block each)
//   5   rounding constant              6  divide by 255, saturate, select
//   7   merge the job into the pixel per sample with the color mask; write
//       the pixel back with its last job
// With `direct` set and the lane idle, the banks are accessed a pixel at a
// time (tile load, clear, the generations' reset).

module tile_pixel_lane #(
    parameter BLEND_MULTSTYLE = "dsp"
) (
    input  logic        clk,
    input  logic        rst,

    // ---- state slot table (one entry per state snapshot in flight) ----
    input  logic        st_wr,
    input  logic [1:0]  st_slot,
    input  logic [31:0] st_depth,          // DEPTH: [0] test, [3:1] func, [4] write
    input  logic [31:0] st_stencil_func,   // [0] en, [3:1] func, [15:8] ref, [23:16] cmask, [31:24] wmask
    input  logic [31:0] st_stencil_op,     // [2:0] sfail, [5:3] dpfail, [8:6] dppass
    input  logic [31:0] st_blend,          // [0] en, [4:1] fs, [8:5] fd, [10:9] eq
    input  logic [31:0] st_blend_alpha,    // [0] alpha has its own: [4:1] fs, [8:5] fd, [10:9] eq (BLEND_ALPHA, D58)
    input  logic [31:0] st_blend_color,    // RGBA, r in the low byte
    input  logic [31:0] st_logic,          // [0] en, [4:1] op
    input  logic [3:0]  st_color_mask,     // r g b a
    input  logic [31:0] st_multisample,    // MULTISAMPLE: [0] a2c, [1] sample coverage, [2] invert, [15:8] value
    input  logic        st_msaa,           // framebuffer has two samples per pixel (D29)

    // ---- pixel operations ----
    input  logic        op_valid,
    output logic        op_ready,          // registered; an operation is taken when op_valid && op_ready
    input  logic [9:0]  op_addr,           // {buffer, row, pixel pair}
    input  logic [31:0] op_color,          // shaded RGBA8, r in the low byte
    input  logic [95:0] op_z,              // sample depths, sample k at [24k +: 24]
    input  logic [3:0]  op_cov,            // covered samples (bit 0 only without MSAA)
    input  logic [1:0]  op_slot,
    output logic        busy,              // operations queued or in flight
    output logic        front_v,           // a pixel at the head of the queue (registered)
    output logic        ret_v,             // an operation has read its slot's state for the last time
    output logic [1:0]  ret_slot,          // ... its slot (one clock after its last job)
    output logic        wb_v,              // a pixel of the pixel path is written this clock ...
    output logic        wb_buf,            // ... into this buffer

    // ---- the two tiles: each buffer's generation and start value ----
    input  logic [9:0]  g_cur [2],
    input  logic [31:0] g_color [2],       // start value of every sample: color
    input  logic [31:0] g_zs [2],          //   {stencil, depth}

    // ---- resolve reads between pixels ----
    input  logic        rs_rd,             // read rs_addr this clock (taken unless hold)
    input  logic [9:0]  rs_addr,
    output logic        hold,              // the front holds this clock (expander busy) ...
    output logic        hold_next,         // ... and the next clock

    // ---- direct access (only with busy == 0 and direct == 1), a pixel at a time ----
    input  logic        direct,
    input  logic        dir_we,
    input  logic        dir_inval,         // the write marks the entry unwritten (generation 0)
    input  logic [9:0]  dir_addr,          // read address
    input  logic [9:0]  dir_waddr,         // write address (dir_we)
    input  logic [127:0] dir_color,        // sample k at [32k +: 32]
    input  logic [127:0] dir_zs,           // sample k: {stencil, depth}
    output logic [127:0] dir_color_q,      // two clocks after dir_addr (or rs_addr), start value applied
    output logic [127:0] dir_zs_q,

    // ---- the banks' writes, for the depth copy (rtl/tile/depth_copy.sv) ----
    output logic        zw_v,
    output logic        zw_px,             // a pixel's write (else the direct path)
    output logic [9:0]  zw_addr,
    output logic [127:0] zw_zs,
    output logic [9:0]  zw_gen
);
    // ------------------------------------------------------------------
    // State slots
    // ------------------------------------------------------------------
    typedef struct packed {
        logic        d_en;  logic [2:0] d_func; logic d_wr;
        logic        s_en;  logic [2:0] s_func; logic [7:0] s_ref; logic [7:0] s_cmask; logic [7:0] s_wmask;
        logic [2:0]  s_sfail, s_dpfail, s_dppass;
        logic        b_en;  logic [3:0] b_fs, b_fd; logic [1:0] b_eq;
        logic [3:0]  b_fsa, b_fda; logic [1:0] b_eqa;     // the alpha channel's: BLEND_ALPHA's or the color's
        logic [31:0] b_const;
        logic        l_en;  logic [3:0] l_op;
        logic [3:0]  cmask;
        logic        a2c, sc, sc_inv; logic [7:0] sc_val; logic msaa;
    } st_t;
    st_t slots [4];

    always_ff @(posedge clk) begin
        if (st_wr) begin
            slots[st_slot].d_en     <= st_depth[0];
            slots[st_slot].d_func   <= st_depth[3:1];
            slots[st_slot].d_wr     <= st_depth[4];
            slots[st_slot].s_en     <= st_stencil_func[0];
            slots[st_slot].s_func   <= st_stencil_func[3:1];
            slots[st_slot].s_ref    <= st_stencil_func[15:8];
            slots[st_slot].s_cmask  <= st_stencil_func[23:16];
            slots[st_slot].s_wmask  <= st_stencil_func[31:24];
            slots[st_slot].s_sfail  <= st_stencil_op[2:0];
            slots[st_slot].s_dpfail <= st_stencil_op[5:3];
            slots[st_slot].s_dppass <= st_stencil_op[8:6];
            slots[st_slot].b_en     <= st_blend[0];
            slots[st_slot].b_fs     <= st_blend[4:1];
            slots[st_slot].b_fd     <= st_blend[8:5];
            slots[st_slot].b_eq     <= st_blend[10:9];
            slots[st_slot].b_fsa    <= st_blend_alpha[0] ? st_blend_alpha[4:1]  : st_blend[4:1];
            slots[st_slot].b_fda    <= st_blend_alpha[0] ? st_blend_alpha[8:5]  : st_blend[8:5];
            slots[st_slot].b_eqa    <= st_blend_alpha[0] ? st_blend_alpha[10:9] : st_blend[10:9];
            slots[st_slot].b_const  <= st_blend_color;
            slots[st_slot].l_en     <= st_logic[0];
            slots[st_slot].l_op     <= st_logic[4:1];
            slots[st_slot].cmask    <= st_color_mask;
            slots[st_slot].a2c      <= st_multisample[0];
            slots[st_slot].sc       <= st_multisample[1];
            slots[st_slot].sc_inv   <= st_multisample[2];
            slots[st_slot].sc_val   <= st_multisample[15:8];
            slots[st_slot].msaa     <= st_msaa;
        end
    end

    // Two samples a pixel (SPEC §9.5.1, D29): the banks keep samples 0 and 1; the formats keep
    // room for four, and samples 2 and 3 read as 0, so nothing of them is left to build
    localparam int SW = 64;
    localparam logic [3:0] MSK = 4'b0011;     // the samples multisampling covers
    localparam logic [127:0] SMASK = ~(128'd0) >> (128 - SW);

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------
    function automatic logic test_fn(input logic [2:0] f, input logic lt, input logic eq);
        case (f)
            3'd0: return 1'b0;
            3'd1: return lt;
            3'd2: return eq;
            3'd3: return lt | eq;
            3'd4: return ~(lt | eq);
            3'd5: return ~eq;
            3'd6: return ~lt;
            default: return 1'b1;
        endcase
    endfunction

    function automatic logic [7:0] stencil_op(input logic [2:0] op, input logic [7:0] old, input logic [7:0] sref);
        case (op)
            3'd0: return old;
            3'd1: return 8'd0;
            3'd2: return sref;
            3'd3: return (old == 8'hFF) ? 8'hFF : old + 8'd1;
            3'd4: return (old == 8'h00) ? 8'h00 : old - 8'd1;
            3'd5: return ~old;
            3'd6: return old + 8'd1;
            default: return old - 8'd1;
        endcase
    endfunction

    // A2C / sample-coverage mask (appendix D, D29) for a UNORM8 value: n = (v + 64) >> 7 samples
    function automatic logic [3:0] cov_mask(input logic [7:0] v, input logic ms);
        logic [8:0] t;
        t = {1'b0, v} + 9'd64;
        if (!ms) return {3'b000, v[7]};
        case (t[8:7])
            2'd0:    return 4'b0000;
            2'd1:    return 4'b0001;
            default: return 4'b0011;
        endcase
    endfunction

    // blend factor for one channel; c: 0..2 rgb, 3 alpha
    function automatic logic [7:0] factor(input logic [3:0] code, input logic [31:0] s, input logic [31:0] d,
                                          input logic [31:0] k, input int c);
        logic [7:0] sc, dc, kc, sa, da, ka;
        sc = s[8*c +: 8]; dc = d[8*c +: 8]; kc = k[8*c +: 8];
        sa = s[31:24];    da = d[31:24];    ka = k[31:24];
        case (code)
            4'd0:  return 8'd0;
            4'd1:  return 8'd255;
            4'd2:  return (c == 3) ? sa : sc;
            4'd3:  return (c == 3) ? ~sa : ~sc;
            4'd4:  return (c == 3) ? da : dc;
            4'd5:  return (c == 3) ? ~da : ~dc;
            4'd6:  return sa;
            4'd7:  return ~sa;
            4'd8:  return da;
            4'd9:  return ~da;
            4'd10: return (c == 3) ? 8'd255 : ((sa < ~da) ? sa : ~da);
            4'd11: return (c == 3) ? ka : kc;
            4'd12: return (c == 3) ? ~ka : ~kc;
            4'd13: return ka;
            default: return ~ka;
        endcase
    endfunction

    function automatic logic [31:0] logic_op(input logic [3:0] op, input logic [31:0] s, input logic [31:0] d);
        case (op)
            4'd0:  return 32'd0;
            4'd1:  return s & d;
            4'd2:  return s & ~d;
            4'd3:  return s;
            4'd4:  return ~s & d;
            4'd5:  return d;
            4'd6:  return s ^ d;
            4'd7:  return s | d;
            4'd8:  return ~(s | d);
            4'd9:  return ~(s ^ d);
            4'd10: return ~d;
            4'd11: return s | ~d;
            4'd12: return ~s;
            4'd13: return ~s | d;
            4'd14: return ~(s & d);
            default: return 32'hFFFF_FFFF;
        endcase
    endfunction

    function automatic logic [3:0] lowest_bit(input logic [3:0] m);
        if (m[0]) return 4'b0001;
        if (m[1]) return 4'b0010;
        if (m[2]) return 4'b0100;
        if (m[3]) return 4'b1000;
        return 4'b0000;
    endfunction

    function automatic logic [31:0] pick(input logic [127:0] v, input logic [3:0] onehot);
        return ({32{onehot[0]}} & v[31:0]) | ({32{onehot[1]}} & v[63:32]) |
               ({32{onehot[2]}} & v[95:64]) | ({32{onehot[3]}} & v[127:96]);
    endfunction

    // ------------------------------------------------------------------
    // Banks: 1024 pixels x 2 samples, registered address, data register;
    // the generations beside them, compared before the data register.
    // ------------------------------------------------------------------
    (* ramstyle = "no_rw_check" *) logic [SW-1:0] cmem [1024];
    (* ramstyle = "no_rw_check" *) logic [SW-1:0] zmem [1024];   // per sample {stencil[7:0], depth[23:0]}
    (* ramstyle = "no_rw_check" *) logic [9:0]   gmem [1024];
    logic [9:0]   rd_addr, wr_addr;
    logic         wr_en, wr_px;
    logic [127:0] wr_color, wr_zs;
    logic [9:0]   wr_gen;
    logic [127:0] ram_color, ram_zs;
    logic [9:0]   ram_gen;
    logic         ram_buf;
    logic [127:0] rd_color, rd_zs;
    logic         rd_valid, rd_buf;        // the entry belongs to its buffer's tile; that buffer
    logic         stall;                   // expander busy: F..2b hold
    always_ff @(posedge clk) begin
        ram_color <= 128'(cmem[rd_addr]);
        ram_zs    <= 128'(zmem[rd_addr]);
        ram_gen   <= gmem[rd_addr];
        ram_buf   <= rd_addr[9];
        if (!stall) begin
            rd_color <= ram_color;
            rd_zs    <= ram_zs;
            rd_valid <= (ram_gen == g_cur[ram_buf]);
            rd_buf   <= ram_buf;
        end
        if (wr_en) begin
            cmem[wr_addr] <= wr_color[SW-1:0];
            zmem[wr_addr] <= wr_zs[SW-1:0];
            gmem[wr_addr] <= wr_gen;
        end
    end
    assign zw_v = wr_en; assign zw_px = wr_px; assign zw_addr = wr_addr; assign zw_zs = wr_zs; assign zw_gen = wr_gen;
    // the entry as the tile sees it
    logic [127:0] cur_color, cur_zs;
    assign cur_color   = (rd_valid ? rd_color : {4{g_color[rd_buf]}}) & SMASK;
    assign cur_zs      = (rd_valid ? rd_zs : {4{g_zs[rd_buf]}}) & SMASK;
    assign dir_color_q = cur_color;
    assign dir_zs_q    = cur_zs;
    assign wb_v        = wr_en && wr_px;
    assign wb_buf      = wr_addr[9];

    // ------------------------------------------------------------------
    // Input queue
    // ------------------------------------------------------------------
    typedef struct packed {
        logic [9:0]  addr;
        logic [31:0] color;
        logic [95:0] z;
        logic [3:0]  cov;
        logic [1:0]  slot;
    } op_t;
    (* ramstyle = "logic" *) op_t qw [3];
    logic [1:0] qn;
    op_t  head;
    logic head_v;

    // ------------------------------------------------------------------
    // Pipeline registers
    // ------------------------------------------------------------------
    // stages 1, 1b (front, stalled together with F..2b)
    logic        v1, v1b;
    logic [9:0]  a1, a1b;
    logic [31:0] c1, c1b;
    logic [95:0] z1, z1b;
    logic [3:0]  cov1, cov1b;
    logic [1:0]  s1, s1b;
    // stage 2a
    logic        v2a;
    logic [9:0]  a2a;
    logic [31:0] c2a;
    logic [95:0] z2a;
    logic [3:0]  cov2a;
    logic [1:0]  s2a;
    logic [127:0] dst2a, zs2a;
    logic [3:0]  zlt2a, zeq2a, slt2a, seq2a;
    logic [31:0] csf2a, cdf2a, cdp2a;          // candidate stencils, sample k at [8k +: 8]
    logic [5:0]  deq2a;                        // color equality 01 02 03 12 13 23
    // stage 2b
    logic        v2b;
    logic [9:0]  a2b;
    logic [31:0] c2b;
    logic [1:0]  s2b;
    logic [127:0] dst2b, zsf2b;
    logic [3:0]  wm2b;                          // samples whose color is written
    logic        split2b;
    // expander
    logic        xbusy;
    logic [3:0]  xrem;                          // samples still to emit
    logic [9:0]  xa;
    logic [31:0] xc;
    logic [1:0]  xs;
    logic [127:0] xdst, xzsf;
    // jobs: stages X(out), 3, 4, 5, 6
    typedef struct packed {
        logic        v;
        logic        first, last;
        logic [9:0]  addr;
        logic [1:0]  slot;
        logic [31:0] src;
        logic [31:0] jdst;
        logic [3:0]  jmask;
        logic [127:0] dst;
        logic [127:0] zsf;
    } job_t;
    job_t jx, j3, j4, j5, j6;
    logic signed [8:0] fs3 [4], fd3 [4];      // factors with the equation's sign
    logic [31:0] lres3, lres4, lres5;
    (* multstyle = BLEND_MULTSTYLE *) logic signed [17:0] p4 [4];   // |p| <= 2 * 255^2
    logic signed [18:0] u5 [4];
    logic [31:0] sel6;
    // merge
    logic [127:0] acc;
    st_t st2a, st2b, stx, st3, st5, st6, st7;

    // ------------------------------------------------------------------
    // Hazard: the head's pixel must not be anywhere in flight
    // ------------------------------------------------------------------
    logic hazard;
    always_comb begin
        hazard = (v1  && a1  == head.addr) || (v1b && a1b == head.addr) ||
                 (v2a && a2a == head.addr) || (v2b && a2b == head.addr) ||
                 (xbusy && xa == head.addr) ||
                 (jx.v && jx.addr == head.addr) || (j3.v && j3.addr == head.addr) ||
                 (j4.v && j4.addr == head.addr) || (j5.v && j5.addr == head.addr) ||
                 (j6.v && j6.addr == head.addr) || (wr_en && wr_addr == head.addr);
    end
    wire advance = head_v && !hazard && !direct && !stall && !rs_rd;
    wire accept  = op_valid && op_ready;

    assign front_v = head_v;
    assign busy = head_v || v1 || v1b || v2a || v2b || xbusy || jx.v || j3.v || j4.v || j5.v || j6.v || wr_en;

    always_ff @(posedge clk) begin
        op_t        nq [3];
        op_t        nh, nw;
        logic [1:0] n;
        logic       nhv;
        nq = qw; n = qn; nh = head; nhv = head_v;
        nw.addr = op_addr; nw.color = op_color; nw.z = op_z; nw.cov = op_cov; nw.slot = op_slot;
        if (advance) nhv = 1'b0;
        if (!nhv && n != 2'd0) begin
            nh = nq[0]; nhv = 1'b1;
            nq[0] = nq[1]; nq[1] = nq[2];
            n = n - 2'd1;
        end
        if (accept) begin
            if (!nhv) begin
                nh = nw; nhv = 1'b1;
            end else begin
                nq[n] = nw;
                n = n + 2'd1;
            end
        end
        qw <= nq; qn <= n; head <= nh; head_v <= nhv;
        op_ready <= (n <= 2'd2) && !direct;
        if (rst) begin
            qn <= 2'd0; head_v <= 1'b0; op_ready <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Front: stages 1, 1b, 2a, 2b (hold while the expander is busy)
    // ------------------------------------------------------------------
    // during a stall the M10K keeps reading stage 1's pixel so its output holds; a resolve read
    // takes a clock in which no pixel advances
    assign rd_addr = direct ? dir_addr : (stall ? a1 : (rs_rd ? rs_addr : head.addr));

    always_ff @(posedge clk) begin
        if (!stall) begin
            // ---- 1: coverage modifiers (§9.10.1) ----
            begin
                st_t st;
                logic [3:0] cv, m;
                st = slots[head.slot];
                cv = head.cov & (st.msaa ? MSK : 4'b0001);
                if (st.a2c) cv = cv & cov_mask(head.color[31:24], st.msaa);
                if (st.sc) begin
                    m = cov_mask(st.sc_val, st.msaa);
                    if (st.sc_inv) m = ~m & (st.msaa ? MSK : 4'b0001);
                    cv = cv & m;
                end
                v1 <= advance; a1 <= head.addr; c1 <= head.color; z1 <= head.z; cov1 <= cv; s1 <= head.slot;
            end
            // ---- 1b ----
            v1b <= v1; a1b <= a1; c1b <= c1; z1b <= z1; cov1b <= cov1; s1b <= s1;
            st2a <= slots[s1];              // aligned with 1b, used by 2a
            // ---- 2a: compares, candidates, color equality ----
            for (int k = 0; k < 4; k++) begin
                logic [7:0]  so, a, b;
                logic [23:0] zo;
                so = cur_zs[32*k + 24 +: 8];
                zo = cur_zs[32*k +: 24];
                a = so & st2a.s_cmask;
                b = st2a.s_ref & st2a.s_cmask;
                slt2a[k] <= a < b;
                seq2a[k] <= a == b;
                zlt2a[k] <= z1b[24*k +: 24] < zo;
                zeq2a[k] <= z1b[24*k +: 24] == zo;
                csf2a[8*k +: 8] <= stencil_op(st2a.s_sfail,  so, st2a.s_ref);
                cdf2a[8*k +: 8] <= stencil_op(st2a.s_dpfail, so, st2a.s_ref);
                cdp2a[8*k +: 8] <= stencil_op(st2a.s_dppass, so, st2a.s_ref);
            end
            deq2a <= {cur_color[95:64] == cur_color[127:96], cur_color[63:32] == cur_color[127:96],
                      cur_color[63:32] == cur_color[95:64],  cur_color[31:0]  == cur_color[127:96],
                      cur_color[31:0]  == cur_color[95:64],  cur_color[31:0]  == cur_color[63:32]};
            v2a <= v1b; a2a <= a1b; c2a <= c1b; z2a <= z1b; cov2a <= cov1b; s2a <= s1b;
            dst2a <= cur_color; zs2a <= cur_zs;
            st2b <= st2a;
            // ---- 2b: test functions, stencil merge, write masks, split ----
            begin
                logic [3:0] sp, dp, wm;
                logic       differ;
                for (int k = 0; k < 4; k++) begin
                    logic [7:0] so, cand, sn;
                    logic       zw;
                    so = zs2a[32*k + 24 +: 8];
                    sp[k] = !st2b.s_en || test_fn(st2b.s_func, slt2a[k], seq2a[k]);
                    dp[k] = !st2b.d_en || test_fn(st2b.d_func, zlt2a[k], zeq2a[k]);
                    cand  = !sp[k] ? csf2a[8*k +: 8] : (!dp[k] ? cdf2a[8*k +: 8] : cdp2a[8*k +: 8]);
                    sn    = (cov2a[k] && st2b.s_en) ? ((so & ~st2b.s_wmask) | (cand & st2b.s_wmask)) : so;
                    wm[k] = cov2a[k] && sp[k] && dp[k];
                    zw    = wm[k] && st2b.d_en && st2b.d_wr;
                    zsf2b[32*k +: 32] <= {sn, zw ? z2a[24*k +: 24] : zs2a[32*k +: 24]};
                end
                // written samples with different stored colors (pairs 01 02 03 12 13 23)
                differ = (wm[0] && wm[1] && !deq2a[0]) || (wm[0] && wm[2] && !deq2a[1]) ||
                         (wm[0] && wm[3] && !deq2a[2]) || (wm[1] && wm[2] && !deq2a[3]) ||
                         (wm[1] && wm[3] && !deq2a[4]) || (wm[2] && wm[3] && !deq2a[5]);
                wm2b    <= wm;
                split2b <= differ && (st2b.b_en || st2b.l_en);
            end
            v2b <= v2a; a2b <= a2a; c2b <= c2a; s2b <= s2a; dst2b <= dst2a;
        end
        if (rst) begin
            v1 <= 1'b0; v1b <= 1'b0; v2a <= 1'b0; v2b <= 1'b0;
        end
    end


    // ------------------------------------------------------------------
    // Expander
    // ------------------------------------------------------------------
    assign stall     = xbusy;
    assign hold      = xbusy;
    assign hold_next = xbusy ? (xrem != lowest_bit(xrem)) : (v2b && split2b);

    always_ff @(posedge clk) begin
        if (xbusy) begin
            // next job of the split pixel held in x*
            logic [3:0] b;
            b = lowest_bit(xrem);
            jx.v <= 1'b1; jx.first <= 1'b0; jx.last <= (xrem == b);
            jx.addr <= xa; jx.slot <= xs; jx.src <= xc; jx.jdst <= pick(xdst, b); jx.jmask <= b;
            jx.dst <= xdst; jx.zsf <= xzsf;
            stx <= slots[xs];
            xrem <= xrem & ~b;
            xbusy <= (xrem != b);
        end else begin
            logic [3:0] b;
            b = lowest_bit(wm2b);
            jx.v <= v2b; jx.first <= 1'b1;
            jx.addr <= a2b; jx.slot <= s2b; jx.src <= c2b; jx.dst <= dst2b; jx.zsf <= zsf2b;
            jx.jdst <= (b == 4'b0000) ? dst2b[31:0] : pick(dst2b, b);
            stx <= slots[s2b];
            if (v2b && split2b) begin
                jx.jmask <= b; jx.last <= 1'b0;
                xa <= a2b; xs <= s2b; xc <= c2b; xdst <= dst2b; xzsf <= zsf2b;
                xrem <= wm2b & ~b;
                xbusy <= 1'b1;
            end else begin
                jx.jmask <= wm2b; jx.last <= 1'b1;
            end
        end
        if (rst) begin
            xbusy <= 1'b0; xrem <= 4'd0; jx.v <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Blend datapath on jobs: 3, 4, 5, 6
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        // ---- 3: factors, logic op ----
        j3 <= jx; st3 <= stx;
        ret_v <= jx.v && jx.last; ret_slot <= jx.slot;
        // ADD: src fs + dst fd, SUBTRACT: src fs - dst fd, REVERSE_SUBTRACT: dst fd - src fs
        for (int c = 0; c < 4; c++) begin
            logic signed [8:0] fs, fd;
            logic [1:0]        eq;                 // alpha (c = 3) with its own factors and equation
            fs = $signed({1'b0, factor(c == 3 ? stx.b_fsa : stx.b_fs, jx.src, jx.jdst, stx.b_const, c)});
            fd = $signed({1'b0, factor(c == 3 ? stx.b_fda : stx.b_fd, jx.src, jx.jdst, stx.b_const, c)});
            eq = c == 3 ? stx.b_eqa : stx.b_eq;
            fs3[c] <= eq[1] ? -fs : fs;
            fd3[c] <= (eq == 2'd1) ? -fd : fd;
        end
        lres3 <= logic_op(stx.l_op, jx.src, jx.jdst);
        // ---- 4: products ----
        j4 <= j3; lres4 <= lres3;
        for (int c = 0; c < 4; c++)
            p4[c] <= $signed({1'b0, j3.src[8*c +: 8]}) * fs3[c] + $signed({1'b0, j3.jdst[8*c +: 8]}) * fd3[c];
        st5 <= st3;
        // ---- 5: equation plus the rounding constant ----
        j5 <= j4; lres5 <= lres4;
        for (int c = 0; c < 4; c++) u5[c] <= 19'(p4[c]) + 19'sd128;
        st6 <= st5;
        // ---- 6: RNE(t/255), saturate, select ----
        begin
            logic [31:0] bres;
            for (int c = 0; c < 4; c++) begin
                logic [17:0] u;
                logic [18:0] qq;
                u  = u5[c][17:0];
                qq = {1'b0, u} + {9'd0, u[17:8]} + {17'd0, u[17:16]};
                if (u5[c] < 19'sd128)        bres[8*c +: 8] = 8'd0;
                else if (qq[18:8] > 11'd255) bres[8*c +: 8] = 8'd255;
                else                         bres[8*c +: 8] = qq[15:8];
            end
            sel6 <= st6.l_en ? lres5 : (st6.b_en ? bres : j5.src);
        end
        j6 <= j5; st7 <= st6;
        if (rst) begin
            j3.v <= 1'b0; j4.v <= 1'b0; j5.v <= 1'b0; j6.v <= 1'b0; ret_v <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // 7: merge per sample with the color mask; write the pixel with its last job
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (direct) begin
            wr_en    <= dir_we;
            wr_px    <= 1'b0;
            wr_addr  <= dir_waddr;
            wr_color <= dir_color;
            wr_zs    <= dir_zs;
            wr_gen   <= dir_inval ? 10'd0 : g_cur[dir_waddr[9]];
        end else begin
            logic [127:0] base, m;
            base = j6.first ? j6.dst : acc;
            m = base;
            for (int k = 0; k < 4; k++)
                if (j6.jmask[k])
                    for (int c = 0; c < 4; c++)
                        m[32*k + 8*c +: 8] = st7.cmask[c] ? sel6[8*c +: 8] : j6.dst[32*k + 8*c +: 8];
            acc      <= m;
            wr_en    <= j6.v && j6.last;
            wr_px    <= 1'b1;
            wr_gen   <= g_cur[j6.addr[9]];
            wr_addr  <= j6.addr;
            wr_color <= m;
            wr_zs    <= j6.zsf;
        end
        if (rst) begin
            wr_en <= 1'b0;
        end
    end
endmodule
