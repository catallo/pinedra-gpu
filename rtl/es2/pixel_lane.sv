// What happens to a pixel after its program, for one of the tile buffer's two lanes (SPEC_ES2 §6): stencil and depth
// test, blending, colour mask. Bit-exact with write_pixel() in model/pinedra/es2/tilebuf.py. A pixel a clock.
//
// The profile's counterpart of rtl/tile/tile_pixel_lane.sv, with the same queue, hazard check, generations and direct
// port. There is one sample a pixel and no logic op, so no pixel is ever split and the lane never holds. New are a
// stencil state for back faces and factors of its own for alpha.
//
// The banks hold NB tiles of 512 pixels, the address from bit 9 on picks the buffer. An entry whose generation is not its
// buffer's current one reads as that tile's start value. Each buffer has blocks of its own, so the resolve of one tile and
// the pixels of the next read at the same time: a tile resolves only when no pixel of it is left. With rs_rd the entry
// at rs_addr is on dir_color_q and dir_zs_q two clocks later.
//
//   F   queue (head and three more), hazard check of the head's pixel against every pixel in flight
//   1   bank address      1b  bank data     2a  depth and stencil compares, the three possible stencil values
//   2b  test results, new depth and stencil, is the colour written
//   3   blend factors, with the equation's sign     4  src fs + dst fd     5  + 128     6  / 255, limits, select
//   7   colour mask, write
module pixel_lane #(
    parameter BLEND_MULTSTYLE = "dsp",
    parameter int NB = 2, BW = $clog2(NB)   // tile buffers, bits of their number
) (
    input  logic        clk, rst,
    // ---- state slots ----
    input  logic        st_wr,
    input  logic [1:0]  st_slot,
    input  logic [31:0] st_depth,
    input  logic [31:0] st_stencil_func [2],    // back, front
    input  logic [31:0] st_stencil_op [2],
    input  logic [31:0] st_blend, st_blend_alpha, st_blend_color,
    input  logic [3:0]  st_color_mask,
    // ---- pixels ----
    input  logic        op_valid,
    output logic        op_ready,               // registered
    input  logic [BW+8:0] op_addr,                // {buffer, row, pixel pair}
    input  logic [31:0] op_color,               // r in the low byte
    input  logic [23:0] op_z,
    input  logic        op_front,
    input  logic [1:0]  op_slot,
    output logic        busy,
    output logic        ret_v,                  // a pixel has read its slot's state for the last time
    output logic [1:0]  ret_slot,
    output logic        wb_v,                   // a pixel is written this clock
    output logic [BW-1:0] wb_buf,               // into this buffer
    // ---- each buffer's generation and start value ----
    input  logic [9:0]  g_cur [NB],
    input  logic [31:0] g_color [NB], g_zs [NB],  // zs: {stencil, depth}
    // ---- resolve reads, of a buffer without pixels ----
    input  logic        rs_rd,
    input  logic [BW+8:0] rs_addr,
    // ---- direct access, only with direct and not busy ----
    input  logic        direct,
    input  logic        dir_we,
    input  logic        dir_keep,               // the write leaves the colour alone
    input  logic        dir_inval,              // the write marks the entry unwritten
    input  logic [BW+8:0] dir_addr, dir_waddr,
    input  logic [31:0] dir_color, dir_zs,
    output logic [31:0] dir_color_q, dir_zs_q,  // two clocks after dir_addr or rs_addr
    // ---- the banks' writes, for depth_copy.sv ----
    output logic        zw_v, zw_px,
    output logic [BW+8:0] zw_addr,
    output logic [9:0]  zw_gen,
    output logic [31:0] zw_zs
);
    // ---- state slots ----
    typedef struct packed {
        logic en; logic [2:0] func; logic [7:0] sref, cmask, wmask; logic [2:0] sfail, dpfail, dppass;
    } stencil_t;
    typedef struct packed { logic [3:0] fs, fd; logic [1:0] eq; } blend_t;
    typedef struct packed {
        logic d_en; logic [2:0] d_func; logic d_wr;
        logic b_en; blend_t rgb, alpha; logic [31:0] b_const;
        logic [3:0] cmask;
    } st_t;
    st_t      slots [4];
    stencil_t sten [8];                         // {slot, front}
    always_ff @(posedge clk) if (st_wr) begin
        slots[st_slot].d_en    <= st_depth[0];
        slots[st_slot].d_func  <= st_depth[3:1];
        slots[st_slot].d_wr    <= st_depth[4];
        slots[st_slot].b_en    <= st_blend[0];
        slots[st_slot].rgb     <= {st_blend[4:1], st_blend[8:5], st_blend[10:9]};
        slots[st_slot].alpha   <= st_blend_alpha[0] ? {st_blend_alpha[4:1], st_blend_alpha[8:5], st_blend_alpha[10:9]}
                                                    : {st_blend[4:1], st_blend[8:5], st_blend[10:9]};
        slots[st_slot].b_const <= st_blend_color;
        slots[st_slot].cmask   <= st_color_mask;
        for (int f = 0; f < 2; f++)
            sten[{st_slot, f[0]}] <= {st_stencil_func[f][0], st_stencil_func[f][3:1], st_stencil_func[f][15:8], st_stencil_func[f][23:16],
                                      st_stencil_func[f][31:24], st_stencil_op[f][2:0], st_stencil_op[f][5:3], st_stencil_op[f][8:6]};
    end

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
    // a channel's factor; sc, dc, kc: the channel of source, target and constant, sa, da, ka: their alpha
    function automatic logic [7:0] factor(input logic [3:0] code, input logic alpha, input logic [7:0] sc, dc, kc, sa, da, ka);
        case (code)
            4'd0:  return 8'd0;
            4'd1:  return 8'd255;
            4'd2:  return sc;
            4'd3:  return ~sc;
            4'd4:  return dc;
            4'd5:  return ~dc;
            4'd6:  return sa;
            4'd7:  return ~sa;
            4'd8:  return da;
            4'd9:  return ~da;
            4'd10: return alpha ? 8'd255 : (sa < ~da) ? sa : ~da;
            4'd11: return kc;
            4'd12: return ~kc;
            4'd13: return ka;
            default: return ~ka;
        endcase
    endfunction

    // round((t - 128) / 255), limited to 0 and 255
    function automatic logic [7:0] div255(input logic signed [18:0] t);
        logic [18:0] q;
        q = {1'b0, t[17:0]} + {9'd0, t[17:8]} + {17'd0, t[17:16]};
        return t < 19'sd128 ? 8'd0 : q[18:8] > 11'd255 ? 8'd255 : q[15:8];
    endfunction

    typedef struct packed { logic [BW+8:0] addr; logic [31:0] color; logic [23:0] z; logic front; logic [1:0] slot; } op_t;
    op_t        head;                        // the queue's first

    // ---- banks ----
    logic [BW+8:0] wr_addr;
    logic [9:0]  wr_gen;
    logic        wr_en, wr_c, wr_px, rd_valid, rs_valid;
    logic [BW-1:0] ram_buf, rd_buf, rs_b1, rs_buf;
    logic [31:0] wr_color, wr_zs, ram_color [NB], ram_zs [NB], rd_color, rd_zs, cur_color, cur_zs, rs_color, rs_zs;
    logic [NB-1:0] ram_ok;
    wire  [BW+8:0] rs_a = direct ? dir_addr : rs_addr;
    genvar b;
    generate for (b = 0; b < NB; b = b + 1) begin : bank
        (* ramstyle = "M10K, no_rw_check" *) logic [31:0] cmem [512];
        (* ramstyle = "M10K, no_rw_check" *) logic [31:0] zmem [512];
        (* ramstyle = "M10K, no_rw_check" *) logic [9:0]  gmem [512];
        logic [9:0] gen;
        wire  [8:0] ra = (direct || rs_rd) && rs_a[BW+8:9] == b[BW-1:0] ? rs_a[8:0] : head.addr[8:0];
        wire        we = wr_en && wr_addr[BW+8:9] == b[BW-1:0];
        always_ff @(posedge clk) begin
            ram_color[b] <= cmem[ra]; ram_zs[b] <= zmem[ra]; gen <= gmem[ra];
            if (we && wr_c) cmem[wr_addr[8:0]] <= wr_color;
            if (we) begin zmem[wr_addr[8:0]] <= wr_zs; gmem[wr_addr[8:0]] <= wr_gen; end
        end
        assign ram_ok[b] = gen == g_cur[b];
    end endgenerate
    always_ff @(posedge clk) begin
        ram_buf <= head.addr[BW+8:9]; rs_b1 <= rs_a[BW+8:9];
        rd_color <= ram_color[ram_buf]; rd_zs <= ram_zs[ram_buf]; rd_valid <= ram_ok[ram_buf]; rd_buf <= ram_buf;
        rs_color <= ram_color[rs_b1];   rs_zs <= ram_zs[rs_b1];   rs_valid <= ram_ok[rs_b1];   rs_buf <= rs_b1;
    end
    assign cur_color = rd_valid ? rd_color : g_color[rd_buf];
    assign cur_zs    = rd_valid ? rd_zs : g_zs[rd_buf];
    assign dir_color_q = rs_valid ? rs_color : g_color[rs_buf];
    assign dir_zs_q    = rs_valid ? rs_zs : g_zs[rs_buf];
    assign zw_v = wr_en; assign zw_px = wr_px; assign zw_addr = wr_addr; assign zw_zs = wr_zs; assign zw_gen = wr_gen;
    assign wb_v = wr_en && wr_px; assign wb_buf = wr_addr[BW+8:9];

    // ---- queue ----
    (* ramstyle = "logic" *) op_t qw [3];
    logic [1:0] qn;
    logic       head_v, hazard;
    logic       v1, v1b, v2a, v2b, v3, v4, v5, v6;
    op_t        p1, p1b, p2a;                   // the pixel, up to the tests
    logic [BW+8:0] a2b, a3, a4, a5, a6;            // its address, its slot and the rest behind them
    logic [1:0] s2b;
    always_comb
        hazard = (v1  && p1.addr  == head.addr) || (v1b && p1b.addr == head.addr) || (v2a && p2a.addr == head.addr) ||
                 (v2b && a2b == head.addr) || (v3 && a3 == head.addr) || (v4 && a4 == head.addr) || (v5 && a5 == head.addr) ||
                 (v6 && a6 == head.addr) || (wr_en && wr_addr == head.addr);
    wire advance = head_v && !hazard && !direct;
`ifdef VERILATOR
    always @(posedge clk) if (!rst && rs_rd && advance && rs_addr[BW+8:9] == head.addr[BW+8:9]) begin $display("pixel_lane: a pixel in the tile that resolves"); $fatal; end
`endif
    assign busy = head_v || v1 || v1b || v2a || v2b || v3 || v4 || v5 || v6 || wr_en;
    op_t        nq [3];                         // the queue, the head and their count a clock later
    op_t        nh, nw;
    logic [1:0] n;
    logic       nhv;
    always_comb begin
        nq = qw; n = qn; nh = head; nhv = head_v && !advance;
        nw = {op_addr, op_color, op_z, op_front, op_slot};
        if (!nhv && n != 2'd0) begin
            nh = nq[0]; nhv = 1'b1;
            nq[0] = nq[1]; nq[1] = nq[2];
            n = n - 2'd1;
        end
        if (op_valid && op_ready) begin
            if (!nhv) begin nh = nw; nhv = 1'b1; end
            else begin nq[n] = nw; n = n + 2'd1; end
        end
    end
    always_ff @(posedge clk) begin
        qw <= nq; qn <= n; head <= nh; head_v <= nhv;
        op_ready <= n <= 2'd2 && !direct;
        if (rst) begin qn <= 2'd0; head_v <= 1'b0; op_ready <= 1'b0; end
    end

    // ---- tests ----
    stencil_t   sn2a, sn2b;
    st_t        st2b, st3, st5, st6, st7;       // the slot's state, read a stage ahead
    logic       zlt, zeq, slt, seq, wm2b;
    logic [7:0] csf, cdf, cdp;
    logic [31:0] dst2a, zs2a, c2b, dst2b, zs2b;
    wire        sp = !sn2b.en || test_fn(sn2b.func, slt, seq);
    wire        dp = !st2b.d_en || test_fn(st2b.d_func, zlt, zeq);
    wire  [7:0] snew = !sp ? csf : dp ? cdp : cdf;
    always_ff @(posedge clk) begin
        v1 <= advance; p1 <= head;
        v1b <= v1; p1b <= p1; sn2a <= sten[{p1.slot, p1.front}];
        // 2a
        v2a <= v1b; p2a <= p1b; dst2a <= cur_color; zs2a <= cur_zs;
        slt <= (cur_zs[31:24] & sn2a.cmask) < (sn2a.sref & sn2a.cmask);
        seq <= (cur_zs[31:24] & sn2a.cmask) == (sn2a.sref & sn2a.cmask);
        zlt <= p1b.z < cur_zs[23:0];
        zeq <= p1b.z == cur_zs[23:0];
        csf <= stencil_op(sn2a.sfail, cur_zs[31:24], sn2a.sref);
        cdf <= stencil_op(sn2a.dpfail, cur_zs[31:24], sn2a.sref);
        cdp <= stencil_op(sn2a.dppass, cur_zs[31:24], sn2a.sref);
        sn2b <= sn2a; st2b <= slots[p1b.slot];
        // 2b
        zs2b[31:24] <= sn2b.en ? (zs2a[31:24] & ~sn2b.wmask) | (snew & sn2b.wmask) : zs2a[31:24];
        zs2b[23:0]  <= sp && dp && st2b.d_en && st2b.d_wr ? p2a.z : zs2a[23:0];
        wm2b <= sp && dp;
        v2b <= v2a; a2b <= p2a.addr; s2b <= p2a.slot; c2b <= p2a.color; dst2b <= dst2a;
        st3 <= slots[p2a.slot];
        if (rst) begin v1 <= 1'b0; v1b <= 1'b0; v2a <= 1'b0; v2b <= 1'b0; end
    end

    // ---- blending ----
    logic signed [8:0] fs3 [4], fd3 [4];        // factors with the equation's sign
    (* multstyle = BLEND_MULTSTYLE *) logic signed [17:0] p4 [4];
    logic signed [18:0] u5 [4];
    logic [31:0] c3, c4, c5, d3, d4, d5, d6, z3, z4, z5, z6, sel6, mm5;
    logic        w3, w4, w5;
    blend_t            bl [4], bl6 [4], bl7 [4];   // a channel's factors and equation, at stages 3, 5 and 6
    logic signed [8:0] fs [4], fd [4];
    logic [31:0]       res;
    always_comb for (int c = 0; c < 4; c++) begin
        bl[c] = c == 3 ? st3.alpha : st3.rgb;
        fs[c] = $signed({1'b0, factor(bl[c].fs, c == 3, c2b[8*c +: 8], dst2b[8*c +: 8], st3.b_const[8*c +: 8], c2b[31:24], dst2b[31:24], st3.b_const[31:24])});
        fd[c] = $signed({1'b0, factor(bl[c].fd, c == 3, c2b[8*c +: 8], dst2b[8*c +: 8], st3.b_const[8*c +: 8], c2b[31:24], dst2b[31:24], st3.b_const[31:24])});
        res[8*c +: 8] = div255(u5[c]);
        bl6[c] = c == 3 ? st6.alpha : st6.rgb;
        bl7[c] = c == 3 ? st7.alpha : st7.rgb;
    end
    always_ff @(posedge clk) begin
        // 3: ADD src fs + dst fd, SUBTRACT src fs - dst fd, REVERSE_SUBTRACT dst fd - src fs
        v3 <= v2b; a3 <= a2b; c3 <= c2b; d3 <= dst2b; z3 <= zs2b; w3 <= wm2b;
        ret_v <= v2b; ret_slot <= s2b;
        for (int c = 0; c < 4; c++) begin
            fs3[c] <= bl[c].eq[1] ? -fs[c] : fs[c];
            fd3[c] <= bl[c].eq == 2'd1 ? -fd[c] : fd[c];
        end
        st5 <= st3;
        // 4
        v4 <= v3; a4 <= a3; c4 <= c3; d4 <= d3; z4 <= z3; w4 <= w3;
        for (int c = 0; c < 4; c++) p4[c] <= $signed({1'b0, c3[8*c +: 8]}) * fs3[c] + $signed({1'b0, d3[8*c +: 8]}) * fd3[c];
        st6 <= st5;
        // 5
        v5 <= v4; a5 <= a4; c5 <= c4; d5 <= d4; z5 <= z4; w5 <= w4;
        for (int c = 0; c < 4; c++) u5[c] <= 19'(p4[c]) + 19'sd128;
        // equation 3: MIN or MAX of source and target, by the source factor's low bit
        for (int c = 0; c < 4; c++) mm5[8*c +: 8] <= (c4[8*c +: 8] < d4[8*c +: 8]) != bl6[c].fs[0] ? c4[8*c +: 8] : d4[8*c +: 8];
        st7 <= st6;
        // 6: round(t / 255), 0 to 255
        v6 <= v5; a6 <= a5; d6 <= d5; z6 <= z5;
        for (int c = 0; c < 4; c++) sel6[8*c +: 8] <= !(w5 && st7.cmask[c]) ? d5[8*c +: 8] : st7.b_en ? (bl7[c].eq == 2'd3 ? mm5[8*c +: 8] : res[8*c +: 8]) : c5[8*c +: 8];
        // 7
        wr_en <= direct ? dir_we : v6;
        wr_px <= !direct;
        wr_c  <= !(direct && dir_keep);
        wr_addr <= direct ? dir_waddr : a6;
        wr_color <= direct ? dir_color : sel6;
        wr_zs <= direct ? dir_zs : z6;
        wr_gen <= !direct ? g_cur[a6[BW+8:9]] : dir_inval ? 10'd0 : g_cur[dir_waddr[BW+8:9]];
        if (rst) begin v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0; v6 <= 1'b0; wr_en <= 1'b0; ret_v <= 1'b0; end
    end
endmodule
