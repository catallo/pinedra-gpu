// tile_lane.sv - One lane of the tile buffer: the per-sample operations of
// SPEC §9.10.3 to §9.10.7 over one bank pair (color, depth+stencil) of 512
// samples (a 32 x 32 tile at four samples per pixel spread over eight lanes).
//
// A sample operation is (address, source color, source depth, state slot).
// The lane reads the stored sample, applies the stencil test, the depth
// test, blending or the logic op and the color mask exactly as
// model/pinedra/tilebuf.py's write_pixel does for one covered sample, and
// writes the sample back. One operation per clock; the read-modify-write
// loop is nine stages long, so an operation whose address is still in
// flight waits at the head of the input FIFO until the earlier one has
// been written (rare: the same sample touched twice within nine clocks
// means two triangles overlapping one pixel back to back).
//
// Pipeline (TIMING.md rules 4, 5, 6, 8):
//   F   four-entry input FIFO, registered ready, hazard check of the head
//       against the addresses in flight
//   1   bank address (captured by the M10K input register)
//   1b  bank data register (rule 6: nothing is computed from a RAM output
//       in the cycle it appears; the first build did and failed at 104 MHz)
//   2a  depth and stencil compares, the three candidate stencil results
//   2b  test functions, stencil op select and write-mask merge
//   3   blend factors (15-way select), logic op
//   4   eight 8x8 products in ALMs (alone)
//   5   sum or difference of the terms, plus the rounding constant
//   6   divide by 255 (three-term identity), saturate, select, color mask
//   7   write back
// State (the registers of §7.3 that §9.10 reads) lives in a four-entry
// slot table; a sample carries its slot number, and each stage's fields
// are looked up one stage early into registers, so records with different
// state can follow each other without draining the pipeline.
// With `direct` set and the lane idle, the banks are accessed directly
// (tile load, clear and resolve).

module tile_lane #(
    // blend products: "logic" (ALMs, default) or "dsp" (one DSP block per product:
    // eight per lane, more than the budget allows for all eight lanes)
    parameter BLEND_MULTSTYLE = "logic"
) (
    input  logic        clk,
    input  logic        rst,

    // ---- state slot table ----
    input  logic        st_wr,
    input  logic [1:0]  st_slot,
    input  logic [31:0] st_depth,          // DEPTH: [0] test, [3:1] func, [4] write
    input  logic [31:0] st_stencil_func,   // [0] en, [3:1] func, [15:8] ref, [23:16] cmask, [31:24] wmask
    input  logic [31:0] st_stencil_op,     // [2:0] sfail, [5:3] dpfail, [8:6] dppass
    input  logic [31:0] st_blend,          // [0] en, [4:1] fs, [8:5] fd, [10:9] eq
    input  logic [31:0] st_blend_color,    // RGBA, r in the low byte
    input  logic [31:0] st_logic,          // [0] en, [4:1] op
    input  logic [3:0]  st_color_mask,     // r g b a

    // ---- sample operations ----
    input  logic        op_valid,
    output logic        op_ready,          // registered; an operation is taken when op_valid && op_ready
    input  logic [8:0]  op_addr,
    input  logic [31:0] op_color,          // RGBA8, r in the low byte
    input  logic [23:0] op_z,
    input  logic [1:0]  op_slot,
    output logic        busy,              // operations queued or in flight

    // ---- direct access (only with busy == 0 and direct == 1) ----
    input  logic        direct,
    input  logic        dir_we,
    input  logic [8:0]  dir_addr,
    input  logic [31:0] dir_color,
    input  logic [23:0] dir_depth,
    input  logic [7:0]  dir_stencil,
    output logic [31:0] dir_color_q,       // two clocks after dir_addr
    output logic [23:0] dir_depth_q,
    output logic [7:0]  dir_stencil_q
);
    // ------------------------------------------------------------------
    // State slots
    // ------------------------------------------------------------------
    typedef struct packed {
        logic        d_en;  logic [2:0] d_func; logic d_wr;
        logic        s_en;  logic [2:0] s_func; logic [7:0] s_ref; logic [7:0] s_cmask; logic [7:0] s_wmask;
        logic [2:0]  s_sfail, s_dpfail, s_dppass;
        logic        b_en;  logic [3:0] b_fs, b_fd; logic [1:0] b_eq;
        logic [31:0] b_const;
        logic        l_en;  logic [3:0] l_op;
        logic [3:0]  cmask;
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
            slots[st_slot].b_const  <= st_blend_color;
            slots[st_slot].l_en     <= st_logic[0];
            slots[st_slot].l_op     <= st_logic[4:1];
            slots[st_slot].cmask    <= st_color_mask;
        end
    end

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

    // ------------------------------------------------------------------
    // Banks: M10K with registered address and a data register after it.
    // A read and a write of the same address never meet at one edge (the
    // hazard check below), so read-during-write behaviour is irrelevant.
    // ------------------------------------------------------------------
    (* ramstyle = "no_rw_check" *) logic [31:0] cmem [512];
    (* ramstyle = "no_rw_check" *) logic [31:0] zmem [512];   // {stencil[7:0], depth[23:0]}
    logic [8:0]  rd_addr, wr_addr;
    logic        wr_en;
    logic [31:0] wr_color, wr_zs;
    logic [31:0] ram_color, ram_zs;       // RAM outputs
    logic [31:0] rd_color, rd_zs;         // data registers
    always_ff @(posedge clk) begin
        ram_color <= cmem[rd_addr];
        ram_zs    <= zmem[rd_addr];
        rd_color  <= ram_color;
        rd_zs     <= ram_zs;
        if (wr_en) begin
            cmem[wr_addr] <= wr_color;
            zmem[wr_addr] <= wr_zs;
        end
    end
    assign dir_color_q   = rd_color;
    assign dir_depth_q   = rd_zs[23:0];
    assign dir_stencil_q = rd_zs[31:24];

    // ------------------------------------------------------------------
    // Input queue: a head register (checked for hazards, drives the bank
    // address) and three waiting entries in a shift queue, all flip-flops.
    // (A four-entry array with a combinational read was inferred as an M10K
    // with address-stall logic and limited the lane to 112 MHz.)
    // ------------------------------------------------------------------
    typedef struct packed {
        logic [8:0]  addr;
        logic [31:0] color;
        logic [23:0] z;
        logic [1:0]  slot;
    } op_t;
    (* ramstyle = "logic" *) op_t q [3];   // q[0] is the oldest waiting entry
    logic [1:0] qn;                        // entries waiting
    op_t  head;
    logic head_v;

    // per-stage registers
    typedef struct packed {
        logic        v;
        logic [8:0]  addr;
        logic [31:0] color;     // source
        logic [23:0] z;         // source depth
        logic [1:0]  slot;
        logic [31:0] dst;       // stored color
        logic [23:0] dold;      // stored depth
        logic [7:0]  sten;      // stencil to write (or the old one)
        logic        pass;      // color may be written
        logic        zwr;       // depth is written
        logic        swr;       // stencil is written
    } pipe_t;
    pipe_t p1, p1b, p2a, p2b, p3, p4, p5, p6;

    // stage 2a results
    logic        z_lt2a, z_eq2a, s_lt2a, s_eq2a;
    logic [7:0]  sold2a, cand_sfail2a, cand_dpfail2a, cand_dppass2a;
    // stage 3..6 data
    logic [31:0] lres3, lres4, lres5;
    logic [7:0]  fs3 [4], fd3 [4];
    (* multstyle = BLEND_MULTSTYLE *) logic [15:0] sp4 [4];
    (* multstyle = BLEND_MULTSTYLE *) logic [15:0] dp4 [4];
    logic signed [18:0] u5 [4];             // sp ± dp + 128
    logic [31:0] res6;

    // state fields, looked up one stage early
    st_t st2a, st2b, st3, st5, st6;

    logic hazard;
    always_comb begin
        hazard = (p1.v  && p1.addr  == head.addr) || (p1b.v && p1b.addr == head.addr) ||
                 (p2a.v && p2a.addr == head.addr) || (p2b.v && p2b.addr == head.addr) ||
                 (p3.v  && p3.addr  == head.addr) || (p4.v  && p4.addr  == head.addr) ||
                 (p5.v  && p5.addr  == head.addr) || (p6.v  && p6.addr  == head.addr) ||
                 (wr_en && wr_addr == head.addr);
    end
    wire advance = head_v && !hazard && !direct;
    wire accept  = op_valid && op_ready;

    assign busy = head_v || p1.v || p1b.v || p2a.v || p2b.v || p3.v || p4.v || p5.v || p6.v || wr_en;

    always_ff @(posedge clk) begin
        op_t        nq [3];
        op_t        nh, nw;
        logic [1:0] n;
        logic       nhv;
        nq = q; n = qn; nh = head; nhv = head_v;
        nw.addr = op_addr; nw.color = op_color; nw.z = op_z; nw.slot = op_slot;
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
        q <= nq; qn <= n; head <= nh; head_v <= nhv;
        // ready is registered: with ready high, one more entry may arrive next cycle
        op_ready <= (n <= 2'd2) && !direct;
        if (rst) begin
            qn <= 2'd0; head_v <= 1'b0; op_ready <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Stages
    // ------------------------------------------------------------------
    assign rd_addr = direct ? dir_addr : head.addr;

    always_ff @(posedge clk) begin
        // ---- 1: the bank address is captured by the M10K ----
        p1.v     <= advance;
        p1.addr  <= head.addr;
        p1.color <= head.color;
        p1.z     <= head.z;
        p1.slot  <= head.slot;
        p1.dst   <= '0; p1.dold <= '0; p1.sten <= '0; p1.pass <= 1'b0; p1.zwr <= 1'b0; p1.swr <= 1'b0;
        // ---- 1b: bank data lands in rd_* together with p1b ----
        p1b  <= p1;
        st2a <= slots[p1.slot];         // aligned with p1b, used by stage 2a
        // ---- 2a: compares and stencil candidates ----
        begin
            logic [7:0] s_old, a, b;
            s_old = rd_zs[31:24];
            a = s_old & st2a.s_cmask;
            b = st2a.s_ref & st2a.s_cmask;
            s_lt2a <= a < b;            s_eq2a <= a == b;
            z_lt2a <= p1b.z < rd_zs[23:0];  z_eq2a <= p1b.z == rd_zs[23:0];
            sold2a <= s_old;
            cand_sfail2a  <= stencil_op(st2a.s_sfail,  s_old, st2a.s_ref);
            cand_dpfail2a <= stencil_op(st2a.s_dpfail, s_old, st2a.s_ref);
            cand_dppass2a <= stencil_op(st2a.s_dppass, s_old, st2a.s_ref);
            p2a      <= p1b;
            p2a.dst  <= rd_color;
            p2a.dold <= rd_zs[23:0];
        end
        st2b <= st2a;
        // ---- 2b: test functions, op select, write-mask merge ----
        begin
            logic s_pass, d_pass;
            logic [7:0] cand;
            s_pass = !st2b.s_en || test_fn(st2b.s_func, s_lt2a, s_eq2a);
            d_pass = !st2b.d_en || test_fn(st2b.d_func, z_lt2a, z_eq2a);
            cand   = !s_pass ? cand_sfail2a : (!d_pass ? cand_dpfail2a : cand_dppass2a);
            p2b      <= p2a;
            p2b.sten <= st2b.s_en ? ((sold2a & ~st2b.s_wmask) | (cand & st2b.s_wmask)) : sold2a;
            p2b.pass <= s_pass && d_pass;
            p2b.zwr  <= s_pass && d_pass && st2b.d_en && st2b.d_wr;
            p2b.swr  <= st2b.s_en;
        end
        st3 <= slots[p2a.slot];         // aligned with p2b, used by stage 3
        // ---- 3: blend factors, logic op ----
        p3 <= p2b;
        for (int c = 0; c < 4; c++) begin
            fs3[c] <= factor(st3.b_fs, p2b.color, p2b.dst, st3.b_const, c);
            fd3[c] <= factor(st3.b_fd, p2b.color, p2b.dst, st3.b_const, c);
        end
        lres3 <= logic_op(st3.l_op, p2b.color, p2b.dst);
        // ---- 4: products (alone) ----
        p4 <= p3; lres4 <= lres3;
        for (int c = 0; c < 4; c++) begin
            sp4[c] <= p3.color[8*c +: 8] * fs3[c];
            dp4[c] <= p3.dst[8*c +: 8] * fd3[c];
        end
        st5 <= slots[p3.slot];          // aligned with p4, used by stage 5
        // ---- 5: equation plus the rounding constant ----
        p5 <= p4; lres5 <= lres4;
        for (int c = 0; c < 4; c++) begin
            case (st5.b_eq)
                2'd0:    u5[c] <= $signed({3'b000, sp4[c]}) + $signed({3'b000, dp4[c]}) + 19'sd128;
                2'd1:    u5[c] <= $signed({3'b000, sp4[c]}) - $signed({3'b000, dp4[c]}) + 19'sd128;
                default: u5[c] <= $signed({3'b000, dp4[c]}) - $signed({3'b000, sp4[c]}) + 19'sd128;
            endcase
        end
        st6 <= slots[p4.slot];          // aligned with p5, used by stage 6
        // ---- 6: RNE(t/255) = (u + (u >> 8) + (u >> 16)) >> 8, saturate, select, color mask ----
        begin
            logic [31:0] bres, sel;
            for (int c = 0; c < 4; c++) begin
                logic [17:0] u;
                logic [18:0] qq;
                u = u5[c][17:0];
                qq = {1'b0, u} + {9'd0, u[17:8]} + {17'd0, u[17:16]};
                if (u5[c] < 19'sd128)        bres[8*c +: 8] = 8'd0;      // t < 0
                else if (qq[18:8] > 11'd255) bres[8*c +: 8] = 8'd255;
                else                         bres[8*c +: 8] = qq[15:8];
            end
            sel = st6.l_en ? lres5 : (st6.b_en ? bres : p5.color);
            for (int c = 0; c < 4; c++)
                res6[8*c +: 8] <= st6.cmask[c] ? sel[8*c +: 8] : p5.dst[8*c +: 8];
            p6 <= p5;
        end
        // ---- 7: write back ----
        if (direct) begin
            wr_en    <= dir_we;
            wr_addr  <= dir_addr;
            wr_color <= dir_color;
            wr_zs    <= {dir_stencil, dir_depth};
        end else begin
            wr_en    <= p6.v && (p6.pass || p6.zwr || p6.swr);
            wr_addr  <= p6.addr;
            wr_color <= p6.pass ? res6 : p6.dst;
            wr_zs    <= {p6.sten, p6.zwr ? p6.z : p6.dold};
        end
    end
endmodule
