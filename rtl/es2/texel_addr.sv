// The four texels of one pixel at one level: addresses and weights (SPEC §8.2, §9.8.2; SPEC_ES2 §5).
// Bit-exact with taps() and fetch() in model/pinedra/es2/texture.py.
//
// What differs from rtl/texture/tex_tap.sv: 43-bit coordinates, sides up to 4,096 that need not be powers of two
// (so a row of blocks is found by a product, two a pixel), and the addition for a nearest filter.
// Outputs as tex_tap's: line = byte address >> 6, offset = the byte in the line, for texels (0,0), (1,0), (0,1),
// (1,1); for rows (bpp_class 3) bit 0 of the offset is the parity of the texel's row. A nearest filter uses the first.
// The caller gives the base of the level (and of the cube map's face), and CLAMP for a cube map.
// 9 clocks from valid_in to valid_out. Not stallable.
module texel_addr (
    input  logic        clk,
    input  logic        valid_in,
    input  logic signed [42:0] u, v,
    input  logic [3:0]  level,
    input  logic        linear,
    input  logic [11:0] wm1, hm1,               // width - 1, height - 1 of level 0
    input  logic [1:0]  bpp_class,              // 0: 32 bpp, 1: 16 bpp, 2: 8 bpp, 3: 32 bpp in rows
    input  logic [1:0]  wrap_s, wrap_t,
    input  logic [25:0] base,
    output logic        valid_out,
    output logic [25:0] line [4],
    output logic [5:0]  offset [4],
    output logic [7:0]  fu, fv
);
    typedef struct packed { logic [1:0] bpp, ws, wt; logic [11:0] mw, mh; logic lin; logic [25:0] base; } cfg_t;

    function automatic logic [11:0] wrap(input logic [1:0] mode, input logic signed [27:0] i, input logic [11:0] m);
        logic [12:0] k;
        k = i[12:0] & {m, 1'b1};
        case (mode)
            2'd0:    return i[11:0] & m;
            2'd1:    return i[27] ? 12'd0 : (i[26:0] > 27'(m)) ? m : i[11:0];
            default: return (k > {1'b0, m}) ? 12'({m, 1'b1} - k) : k[11:0];
        endcase
    endfunction

    cfg_t c1, c2, c3, c4, c5, c6;
    logic [25:0] base7, base8;
    logic [7:0] val;
    logic signed [43:0] u1, v1, u2, v2; logic [3:0] lev1;
    logic signed [27:0] i3, j3, i4 [2], j4 [2];
    logic [7:0] fr [3:8][2];
    logic [11:0] i5 [2], j5 [2];
    logic [9:0] bx6 [2], bx7 [2]; logic [11:0] by6 [2]; logic [10:0] row6;
    logic [5:0] off6 [4], off7 [4], off8 [4];
    logic [19:0] p7 [2], blk8 [4];
    logic signed [43:0] ub, vb;
    assign ub = c2.lin ? u2 - 44'sd32768 : u2;
    assign vb = c2.lin ? v2 - 44'sd32768 : v2;

    always_ff @(posedge clk) begin
        val <= {val[6:0], valid_in}; valid_out <= val[7];
        // 1: half a side for a nearest filter; the level's sides. A side that is no power of two has level 0 only
        u1 <= 44'(u) + (linear ? 44'sd0 : $signed({32'd0, 12'(({1'b0, wm1} + 13'd1) >> 1)}));
        v1 <= 44'(v) + (linear ? 44'sd0 : $signed({32'd0, 12'(({1'b0, hm1} + 13'd1) >> 1)}));
        lev1 <= level;
        c1 <= {bpp_class, wrap_s, wrap_t, 12'(wm1 >> level), 12'(hm1 >> level), linear, base};       // in cfg_t's order
        // 2: to the level
        u2 <= u1 >>> lev1; v2 <= v1 >>> lev1; c2 <= c1;
        // 3, 4: index and weight, next index
        i3 <= ub[43:16]; j3 <= vb[43:16];
        fr[3][0] <= c2.lin ? ub[15:8] : 8'd0; fr[3][1] <= c2.lin ? vb[15:8] : 8'd0;
        c3 <= c2;
        i4[0] <= i3; i4[1] <= i3 + 28'sd1; j4[0] <= j3; j4[1] <= j3 + 28'sd1; c4 <= c3;
        // 5: wrap
        for (int k = 0; k < 2; k++) begin
            i5[k] <= wrap(c4.ws, i4[k], c4.mw); j5[k] <= wrap(c4.wt, j4[k], c4.mh);
        end
        c5 <= c4;
        // 6: the block, the blocks in a row, the byte in the block
        for (int k = 0; k < 2; k++) case (c5.bpp)
            2'd0:    begin bx6[k] <= i5[k][11:2];         by6[k] <= 12'(j5[k][11:2]); end
            2'd1:    begin bx6[k] <= 10'(i5[k][11:3]);    by6[k] <= 12'(j5[k][11:2]); end
            2'd2:    begin bx6[k] <= 10'(i5[k][11:3]);    by6[k] <= 12'(j5[k][11:3]); end
            default: begin bx6[k] <= 10'(i5[k][11:4]);    by6[k] <= j5[k]; end
        endcase
        case (c5.bpp)
            2'd0:       row6 <= 11'(c5.mw[11:2]) + 11'd1;
            2'd1, 2'd2: row6 <= 11'(c5.mw[11:3]) + 11'd1;
            default:    row6 <= 11'(c5.mw[11:4]) + 11'd1;
        endcase
        for (int k = 0; k < 4; k++) case (c5.bpp)
            2'd0:    off6[k] <= {j5[k >> 1][1:0], i5[k & 1][1:0], 2'b00};
            2'd1:    off6[k] <= {j5[k >> 1][1:0], i5[k & 1][2:0], 1'b0};
            2'd2:    off6[k] <= {j5[k >> 1][2:0], i5[k & 1][2:0]};
            default: off6[k] <= {i5[k & 1][3:0], 1'b0, j5[k >> 1][0]};
        endcase
        c6 <= c5;
        // 7, 8, 9: row times blocks in a row, plus the block, plus the base
        for (int k = 0; k < 2; k++) begin p7[k] <= 20'(by6[k] * row6); bx7[k] <= bx6[k]; end
        off7 <= off6; base7 <= c6.base;
        for (int k = 0; k < 4; k++) blk8[k] <= p7[k >> 1] + 20'(bx7[k & 1]);
        off8 <= off7; base8 <= base7;
        for (int k = 0; k < 4; k++) line[k] <= base8 + 26'(blk8[k]);
        offset <= off8;
        for (int k = 4; k <= 8; k++) fr[k] <= fr[k-1];
        fu <= fr[8][0]; fv <= fr[8][1];
    end
endmodule
