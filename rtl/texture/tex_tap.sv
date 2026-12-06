// tex_tap.sv - Texel addresses and weights of one pixel at one level
// (SPEC §9.8.2, §8.2; model/pinedra/texture.py sample_level, wrap, texel_address)
//
// Input: the S32.16 texel coordinates (u, v) of level 0, the level, whether
// the level is filtered bilinearly, and the descriptor: log2 width and
// height, format class (bits per texel), wrap modes and the base address of
// the level (64-byte aligned). Output, 6 clocks later: the four taps'
// line addresses (byte address >> 6) and byte offsets within the line (for
// rows, bpp_class 3, with the row's parity j & 1 in bit 0), and
// the weights fu, fv. Nearest filtering uses tap 0 only.
//
//   u_l = u >> l               (arithmetic, keeps 16 fraction bits)
//   nearest: i = u_l >> 16
//   linear:  i0 = (u_l - 2^15) >> 16, i1 = i0 + 1, fu = ((u_l - 2^15) >> 8) & 0xFF
//   wrap to [0, W_l), W_l = 2^max(0, log2w - l): REPEAT i & (W-1); CLAMP; MIRROR
//   block (bw x bh texels of 64 bytes): 32 bpp 4x4, 16 bpp 8x4, 8 bpp 8x8; 32 bpp in rows 16x1
//   address = base_l + ((j / bh) * (W_p / bw) + i / bw) * 64 + ((j % bh) * bw + i % bw) * bytes
// Stages: 1 level shift, 2 index and weight, 3 neighbour index and masks,
// 4 wrap, 5 block index, 6 base add.

module tex_tap (
    input  logic        clk,
    input  logic        valid_in,
    input  logic signed [47:0] u, v,
    input  logic [3:0]  level,
    input  logic        linear,
    input  logic [3:0]  log2w, log2h,
    input  logic [1:0]  bpp_class,        // 0: 32 bpp, 1: 16 bpp, 2: 8 bpp, 3: 32 bpp in rows
    input  logic [1:0]  wrap_s, wrap_t,
    input  logic [25:0] base,             // byte address >> 6 of the level (the caller selects it)
    output logic        valid_out,
    output logic [25:0] line [4],         // taps 00, 10, 01, 11
    output logic [5:0]  offset [4],
    output logic [7:0]  fu, fv
);
    typedef struct packed {
        logic [3:0] level;
        logic       linear;
        logic [3:0] lw, lh;              // log2 of the level's size
        logic [1:0] bpp;
        logic [1:0] ws, wt;
        logic [25:0] base;
    } cfg_t;
    cfg_t c1, c2, c3, c4, c5;
    logic v1_, v2_, v3_, v4_, v5_;

    logic signed [47:0] ul1, vl1;
    logic signed [32:0] i0_2, j0_2;
    logic [7:0]  fu2, fv2, fu3, fv3, fu4, fv4, fu5, fv5;
    logic signed [32:0] i0_3, i1_3, j0_3, j1_3;
    logic [11:0] mw3, mh3;               // W_l - 1, H_l - 1
    logic [11:0] iw4 [2], jw4 [2];       // wrapped indices
    logic [25:0] blk5 [4];               // block index per tap
    logic [5:0]  off5 [4];

    function automatic logic [11:0] wrap(input logic [1:0] mode, input logic signed [32:0] i, input logic [11:0] mask);
        logic [11:0] j;
        logic [12:0] mask2;
        logic [12:0] k;
        case (mode)
            2'd0: return i[11:0] & mask;
            2'd1: return i[32] ? 12'd0 : (i[31:0] > 32'(mask)) ? mask : i[11:0];
            default: begin
                mask2 = {mask, 1'b1};                 // 2W - 1
                k = i[12:0] & mask2;
                j = (k > {1'b0, mask}) ? 12'(mask2 - k) : k[11:0];
                return j;
            end
        endcase
    endfunction

    always_ff @(posedge clk) begin
        // 1: shift to the level
        ul1 <= u >>> level; vl1 <= v >>> level;
        c1.level  <= level;
        c1.linear <= linear;
        c1.lw     <= (log2w > level) ? log2w - level : 4'd0;
        c1.lh     <= (log2h > level) ? log2h - level : 4'd0;
        c1.bpp    <= bpp_class;
        c1.ws     <= wrap_s;
        c1.wt     <= wrap_t;
        c1.base   <= base;
        v1_ <= valid_in;
        // 2: integer index and weight
        begin
            logic signed [48:0] ub, vb;
            ub = c1.linear ? (49'(ul1) - 49'sd32768) : 49'(ul1);
            vb = c1.linear ? (49'(vl1) - 49'sd32768) : 49'(vl1);
            i0_2 <= ub[48:16]; j0_2 <= vb[48:16];
            fu2 <= c1.linear ? ub[15:8] : 8'd0;
            fv2 <= c1.linear ? vb[15:8] : 8'd0;
        end
        c2 <= c1; v2_ <= v1_;
        // 3: neighbours and masks
        i0_3 <= i0_2; i1_3 <= i0_2 + 33'sd1; j0_3 <= j0_2; j1_3 <= j0_2 + 33'sd1;
        mw3 <= 12'((13'd1 << c2.lw) - 13'd1); mh3 <= 12'((13'd1 << c2.lh) - 13'd1);
        fu3 <= fu2; fv3 <= fv2; c3 <= c2; v3_ <= v2_;
        // 4: wrap
        iw4[0] <= wrap(c3.ws, i0_3, mw3); iw4[1] <= wrap(c3.ws, i1_3, mw3);
        jw4[0] <= wrap(c3.wt, j0_3, mh3); jw4[1] <= wrap(c3.wt, j1_3, mh3);
        fu4 <= fu3; fv4 <= fv3; c4 <= c3; v4_ <= v3_;
        // 5: block index and byte offset within the block
        for (int t = 0; t < 4; t++) begin
            logic [11:0] i, j;
            logic [3:0]  lbpr;               // log2 of blocks per row = max(0, lw - log2 bw)
            logic [25:0] bx, by;
            i = iw4[t & 1]; j = jw4[t >> 1];
            case (c4.bpp)
                2'd0: begin                                      // 4 x 4, 4 bytes
                    lbpr = (c4.lw > 4'd2) ? c4.lw - 4'd2 : 4'd0;
                    bx = 26'(i >> 2); by = 26'(j >> 2);
                    off5[t] <= {j[1:0], i[1:0], 2'b00};
                end
                2'd1: begin                                      // 8 x 4, 2 bytes
                    lbpr = (c4.lw > 4'd3) ? c4.lw - 4'd3 : 4'd0;
                    bx = 26'(i >> 3); by = 26'(j >> 2);
                    off5[t] <= {j[1:0], i[2:0], 1'b0};
                end
                2'd3: begin                                      // 16 x 1, 4 bytes: rows (a framebuffer)
                    lbpr = (c4.lw > 4'd4) ? c4.lw - 4'd4 : 4'd0;
                    bx = 26'(i >> 4); by = 26'(j);
                    // the byte offset's low bits are 0 at 32 bpp: bit 0 carries the row's parity
                    // for the cache's banks (tex_cache.sv), which the line's address does not show
                    off5[t] <= {i[3:0], 1'b0, j[0]};
                end
                default: begin                                   // 8 x 8, 1 byte
                    lbpr = (c4.lw > 4'd3) ? c4.lw - 4'd3 : 4'd0;
                    bx = 26'(i >> 3); by = 26'(j >> 3);
                    off5[t] <= {j[2:0], i[2:0]};
                end
            endcase
            blk5[t] <= (by << lbpr) + bx;
        end
        fu5 <= fu4; fv5 <= fv4; c5 <= c4; v5_ <= v4_;
        // 6: base
        for (int t = 0; t < 4; t++) begin
            line[t]   <= c5.base + blk5[t];
            offset[t] <= off5[t];
        end
        fu <= fu5; fv <= fv5; valid_out <= v5_;
    end
endmodule
