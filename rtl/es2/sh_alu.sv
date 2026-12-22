// Shader registers, uniforms, source modifiers, the four-component ALU and the scalar unit, for two pixels a clock.
// 16 quads x 4 pixels x 16 registers x 4 components of 24 bits, three read ports (one copy each).
// The issuer sends an instruction for a quad for two clocks, one a pixel row, or, if it is narrow, for one: then lanes 0
// and 1 work for row 0 and lanes 2 and 3 for row 1. Of x and z a narrow instruction writes one, or both with the same
// operands, and of y and w; or it is a fraction, or an END whose r, g and b are one (wmask 9: x is all three, w is a).
// For that each row has its registers in memory blocks of its own.
// An instruction that reads a register must come after that register is written: LAT + 2 clocks after the issue.
package sh_pkg;
    localparam int LAT = 14;        // issue to result
    typedef struct packed {
        logic       uni;        // uniform instead of a register
        logic [3:0] r;
        logic [7:0] swz;        // two bits per component, x lowest
        logic       neg, abs_;
    } src_t;                    // 15 bits
    typedef enum logic [2:0] {
        K_ALU,                  // op: see f24_lane
        K_SCL,                  // op 0 to 3: see sh_scalar; works on a.x, every component gets the result
                                // op 4, 5: a*b+c with a of the right (lower) pixel and c of the left (upper) one
                                // op 6: the dot product of a.xyz and b.xyz, every component gets the result
                                // op 7: a.x*b.x+c.x less its floor, every component gets the result
        K_TEX,                  // dst <- texture `samp` at the result
        K_KILL,                 // discard the pixel if the result's x is not 0
        K_LOOP,                 // repeat up to the matching ENDLOOP, `u` times at most; one level
        K_BRK,                  // the pixel leaves the loop if the result's x is not 0
        K_ENDLOOP,
        K_END                   // the result is the pixel's colour
    } kind_t;
    typedef struct packed {
        logic       nn;         // the instructions that can come after this one are narrow
        logic       bias;       // TEX: the result's w is added to the level of detail
        kind_t      kind;
        logic       one;        // b is 1.0, so that an addition leaves the uniform free
        logic [2:0] samp;
        logic [2:0] op;
        logic       sat;
        logic [3:0] dst;
        logic [3:0] wmask;
        logic [7:0] u;          // the one uniform this instruction may read, from the program's first
        src_t       c, b, a;
    } insn_t;                   // 74 bits
endpackage

// one write port, one read port, a write enable per byte
module sh_ram #(parameter int AW = 10) (
    input  logic            clk,
    input  logic            we,
    input  logic [11:0]     be,
    input  logic [AW-1:0]   wa, ra,
    input  logic [11:0][7:0] wd,
    output logic [95:0]     rd
);
`ifdef VERILATOR
    logic [11:0][7:0] mem [0:(1<<AW)-1];
    logic [95:0] q;
    always_ff @(posedge clk) for (int i = 0; i < 12; i++) if (we && be[i]) mem[wa][i] <= wd[i];
    always_ff @(posedge clk) begin q <= mem[ra]; rd <= q; end
`else
    // Intel's block by name: Quartus 17 infers memory from the code above too, but with 8 M10K instead of 6 at AW = 9
    altsyncram #(
        .operation_mode("DUAL_PORT"), .ram_block_type("M10K"), .intended_device_family("Cyclone V"),
        .width_a(96), .widthad_a(AW), .numwords_a(1 << AW), .width_byteena_a(12), .byte_size(8),
        .width_b(96), .widthad_b(AW), .numwords_b(1 << AW),
        .address_reg_b("CLOCK0"), .outdata_reg_b("CLOCK0"), .read_during_write_mode_mixed_ports("DONT_CARE")
    ) ram (.clock0(clk), .wren_a(we), .byteena_a(be), .address_a(wa), .data_a(wd), .address_b(ra), .q_b(rd));
`endif
endmodule

module sh_alu import sh_pkg::*; (
    input  logic        clk,
    input  logic        wr,             // the instruction writes its register
    input  logic [3:0]  quad,
    input  logic        row,
    input  logic        nar,            // both rows at once
    input  insn_t       insn,
    input  logic [3:0]  mask,           // pixels that write, row 1's above row 0's
    // writes from texture and interpolation, for each row; taken when its ext_ready is high
    input  logic [1:0][1:0] ext_we,     // a bit a pixel
    input  logic [1:0][7:0] ext_a,      // quad, register
    input  logic [1:0][3:0] ext_mask,   // components
    input  logic [1:0][1:0][95:0] ext_d,
    output logic [1:0]  ext_ready,
    input  logic        uni_we,
    input  logic [7:0]  uni_a,
    input  logic [95:0] uni_d,
    output logic [1:0][95:0] res        // LAT clocks after the issue
);
    insn_t i1, i2;
    logic [LAT:1] v, dn; logic [LAT:1][8:0] dw; logic [LAT:1][3:0] dm, dk;
    logic n1, n2; logic [1:0] ar, br, cr;       // the row that lanes 0 and 1, 2 and 3 read
    // Derivatives: b = 1 and c = -a give the difference of two pixels. Across a row the operands change places after
    // the registers. Down a column both rows read a from row 1 and c from row 0.
    wire dy = i1.kind == K_SCL && i1.op == 3'd5;
    logic row1;
    function automatic logic [7:0] two(input logic [7:0] s, input logic [3:0] m, input logic f);
        logic [1:0] p, q;                       // of a narrow instruction: x or z, y or w
        p = (f || m[0]) ? s[1:0] : s[5:4]; q = f ? s[1:0] : m[1] ? s[3:2] : s[7:6];
        return {q, p, q, p};
    endfunction
    always_ff @(posedge clk) begin
        i1 <= insn; n1 <= nar; row1 <= row;
        i2 <= i1; n2 <= n1;
        if (n1) begin
            i2.a.swz <= two(i1.a.swz, i1.wmask, i1.kind == K_SCL); i2.b.swz <= two(i1.b.swz, i1.wmask, i1.kind == K_SCL);
            i2.c.swz <= two(i1.c.swz, i1.wmask, i1.kind == K_SCL);
        end
        ar <= n1 ? 2'b10 : {2{row1 | dy}}; br <= n1 ? 2'b10 : {2{row1}}; cr <= n1 ? 2'b10 : {2{row1 & ~dy}};
        v  <= {v[LAT-1:1], wr}; dn <= {dn[LAT-1:1], nar};
        dw <= {dw[LAT-1:1], {quad, row, insn.dst}}; dm <= {dm[LAT-1:1], insn.wmask}; dk <= {dk[LAT-1:1], mask};
    end
    initial v = '0;
    assign ext_ready = ~({2{v[LAT]}} & (dn[LAT] ? 2'b11 : dw[LAT][4] ? 2'b10 : 2'b01));

    logic [95:0] uq;
    sh_ram #(.AW(8)) uni (.clk, .we(uni_we), .be('1), .wa(uni_a), .ra(insn.u), .wd(uni_d), .rd(uq));

    // a pixel's operand: first the register's row or the uniform, for lanes 0 and 1 and for 2 and 3, then the swizzle. In
    // this order a bit takes a LUT of five inputs and one of six
    function automatic logic [95:0] mods(input logic [1:0][95:0] w, input src_t s);
        for (int k = 0; k < 4; k++) begin
            logic [23:0] x;
            x = w[k/2][24*s.swz[2*k +: 2] +: 24];
            x[23] = (x[23] & ~s.abs_) ^ s.neg;
            mods[24*k +: 24] = x;
        end
    endfunction

    logic [2:0] op3; logic sat3, dx3; logic [13:3] scl, dot, frc;
    wire d2 = i2.kind == K_SCL && i2.op[2];     // derivatives, the dot product, the fraction: the lanes multiply and add
    always_ff @(posedge clk) begin
        op3 <= d2 ? 3'd0 : i2.op; sat3 <= i2.sat; dx3 <= d2 && i2.op[1:0] == 2'd0; scl <= {scl[12:3], i2.kind == K_SCL && !i2.op[2]};
        dot <= {dot[12:3], d2 && i2.op[1:0] == 2'd2}; frc <= {frc[12:3], d2 && i2.op[1:0] == 2'd3};
    end
    logic [1:0][95:0] a3, c3;
    logic all13, z13;                           // the dot product or a fraction; a narrow fraction
    always_ff @(posedge clk) begin all13 <= dot[12] || frc[12]; z13 <= frc[12] && dn[12]; end

    genvar n, k, w;
    generate for (n = 0; n < 2; n = n + 1) begin : alu
        logic [1:0][95:0] ra, rb, rc; logic [95:0] b3, vec, al, cl; logic [23:0] sc;
        for (w = 0; w < 2; w = w + 1) begin : rows
            logic we, own; logic [11:0] be; logic [7:0] wa; logic [95:0] wd;
            assign own = !ext_ready[w];
            always_comb begin
                logic [3:0] m; logic [95:0] t;
                t = res[n];
                if (dn[LAT]) t = {2{res[n][48*w +: 48]}};
                if (own) begin we = dk[LAT][2*w + n]; wa = {dw[LAT][8:5], dw[LAT][3:0]}; wd = t; m = dm[LAT]; end
                else begin we = ext_we[w][n]; wa = ext_a[w]; wd = ext_d[w][n]; m = ext_mask[w]; end
                for (int j = 0; j < 12; j++) be[j] = m[j/3];
            end
            sh_ram #(.AW(8)) ma (.clk, .we, .be, .wa, .ra({quad, insn.a.r}), .wd, .rd(ra[w]));
            sh_ram #(.AW(8)) mb (.clk, .we, .be, .wa, .ra({quad, insn.b.r}), .wd, .rd(rb[w]));
            sh_ram #(.AW(8)) mc (.clk, .we, .be, .wa, .ra({quad, insn.c.r}), .wd, .rd(rc[w]));
        end
        (* keep *) wire [1:0][95:0] wa_, wb_, wc_;
        for (w = 0; w < 2; w = w + 1) begin : pick
            assign wa_[w] = i2.a.uni ? uq : ra[ar[w]];
            assign wb_[w] = i2.b.uni ? uq : rb[br[w]];
            assign wc_[w] = i2.c.uni ? uq : rc[cr[w]];
        end
        always_ff @(posedge clk) begin
            a3[n] <= mods(wa_, i2.a);
            b3 <= mods(wb_, i2.b);
            if (i2.one) b3 <= {4{24'h3F0000}};
            c3[n] <= mods(wc_, i2.c);
        end
        assign al = dx3 ? a3[1] : a3[n];
        assign cl = dx3 ? c3[0] : c3[n];
        logic [3:0][30:0] prod; logic [41:0] sum;
        f24_dot3 d (.clk, .p(prod[2:0]), .sum);
        for (k = 0; k < 4; k = k + 1) begin : l
            f24_lane #(.FRAC(k == 0 || k == 2)) f (.clk, .op(op3), .sat(sat3), .frac(frc[9]), .a(al[24*k +: 24]), .b(b3[24*k +: 24]),
                        .c(cl[24*k +: 24]), .r(vec[24*k +: 24]), .prod(prod[k]), .dot(k == 0 && dot[10]), .sum);
        end
        sh_scalar s (.clk, .op(op3[1:0]), .sat(sat3), .x(a3[n][23:0]), .r(sc));
        // x of the result, or z of a narrow fraction, for the components that do not have their own
        always_ff @(posedge clk) begin
            res[n][23:0]  <= scl[13] ? sc : vec[23:0];
            res[n][47:24] <= scl[13] ? sc : all13 ? vec[23:0] : vec[47:24];
            res[n][71:48] <= scl[13] ? sc : (all13 && !z13) ? vec[23:0] : vec[71:48];
            res[n][95:72] <= scl[13] ? sc : z13 ? vec[71:48] : all13 ? vec[23:0] : vec[95:72];
        end
    end endgenerate
endmodule
