// Shader registers, uniforms, source modifiers, the four-component ALU and the scalar unit, for two pixels a clock.
// 16 quads x 4 pixels x 16 registers x 4 components of 24 bits, three read ports (one copy each).
// The issuer sends one instruction for a quad for two clocks, one a pixel row. It must not issue an instruction that
// reads a register before that register is written: LAT + 1 clocks after the issue.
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
        K_TEX,                  // dst <- texture `samp` at the result
        K_KILL,                 // discard the pixel if the result's x is not 0
        K_LOOP,                 // repeat up to the matching ENDLOOP, `u` times at most; one level
        K_BRK,                  // the pixel leaves the loop if the result's x is not 0
        K_ENDLOOP,
        K_END                   // the result is the pixel's colour
    } kind_t;
    typedef struct packed {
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
    } insn_t;                   // 73 bits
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
    input  insn_t       insn,
    input  logic [1:0]  mask,           // pixels that write
    // writes of a row from texture and interpolation; taken when ext_ready is high
    input  logic [1:0]  ext_we,         // a bit a pixel
    input  logic [8:0]  ext_a,          // quad, row, register
    input  logic [3:0]  ext_mask,       // components
    input  logic [1:0][95:0] ext_d,
    output logic        ext_ready,
    input  logic        uni_we,
    input  logic [7:0]  uni_a,
    input  logic [95:0] uni_d,
    output logic [1:0][95:0] res        // LAT clocks after the issue
);
    insn_t i1, i2;
    logic [LAT:1] v; logic [LAT:1][8:0] dw; logic [LAT:1][3:0] dm; logic [LAT:1][1:0] dk;
    always_ff @(posedge clk) begin
        i1 <= insn; i2 <= i1;
        v  <= {v[LAT-1:1], wr};
        dw <= {dw[LAT-1:1], {quad, row, insn.dst}}; dm <= {dm[LAT-1:1], insn.wmask}; dk <= {dk[LAT-1:1], mask};
    end
    initial v = '0;
    assign ext_ready = !v[LAT];

    logic [95:0] uq;
    sh_ram #(.AW(8)) uni (.clk, .we(uni_we), .be('1), .wa(uni_a), .ra(insn.u), .wd(uni_d), .rd(uq));

    function automatic logic [95:0] mods(input logic [95:0] v, input src_t s);
        for (int k = 0; k < 4; k++) begin
            logic [23:0] x;
            x = v[24*s.swz[2*k +: 2] +: 24];
            x[23] = (x[23] & ~s.abs_) ^ s.neg;
            mods[24*k +: 24] = x;
        end
    endfunction

    // Derivatives: b = 1 and c = -a give the difference of two pixels. Across a row the operands change places after
    // the registers. Down a column both rows read a from row 1 and c from row 0.
    logic [2:0] op3; logic sat3, dx3; logic [13:3] scl, dot;
    wire d2 = i2.kind == K_SCL && i2.op[2];     // derivatives and the dot product: the lanes multiply and add
    always_ff @(posedge clk) begin
        op3 <= d2 ? 3'd0 : i2.op; sat3 <= i2.sat; dx3 <= d2 && i2.op[1:0] == 2'd0; scl <= {scl[12:3], i2.kind == K_SCL && !i2.op[2]};
        dot <= {dot[12:3], d2 && i2.op[1]};
    end
    wire dy = insn.kind == K_SCL && insn.op == 3'd5;
    logic [1:0][95:0] a3, c3;

    genvar n, k;
    generate for (n = 0; n < 2; n = n + 1) begin : alu
        logic [95:0] ra, rb, rc, b3, vec, al, cl; logic [23:0] sc;
        logic we; logic [11:0] be; logic [8:0] wa; logic [95:0] wd;
        always_comb begin
            logic [3:0] m;
            if (v[LAT]) begin we = dk[LAT][n]; wa = dw[LAT]; wd = res[n]; m = dm[LAT]; end
            else begin we = ext_we[n]; wa = ext_a; wd = ext_d[n]; m = ext_mask; end
            for (int j = 0; j < 12; j++) be[j] = m[j/3];
        end
        sh_ram #(.AW(9)) ma (.clk, .we, .be, .wa, .ra({quad, row | dy, insn.a.r}), .wd, .rd(ra));
        sh_ram #(.AW(9)) mb (.clk, .we, .be, .wa, .ra({quad, row, insn.b.r}), .wd, .rd(rb));
        sh_ram #(.AW(9)) mc (.clk, .we, .be, .wa, .ra({quad, row & ~dy, insn.c.r}), .wd, .rd(rc));
        always_ff @(posedge clk) begin
            a3[n] <= mods(i2.a.uni ? uq : ra, i2.a);
            b3 <= i2.one ? {4{24'h3F0000}} : mods(i2.b.uni ? uq : rb, i2.b);
            c3[n] <= mods(i2.c.uni ? uq : rc, i2.c);
        end
        assign al = dx3 ? a3[1] : a3[n];
        assign cl = dx3 ? c3[0] : c3[n];
        logic [3:0][30:0] prod; logic [41:0] sum;
        f24_dot3 d (.clk, .p(prod[2:0]), .sum);
        for (k = 0; k < 4; k = k + 1) begin : l
            f24_lane f (.clk, .op(op3), .sat(sat3), .a(al[24*k +: 24]), .b(b3[24*k +: 24]), .c(cl[24*k +: 24]),
                        .r(vec[24*k +: 24]), .prod(prod[k]), .dot(k == 0 && dot[10]), .sum);
        end
        sh_scalar s (.clk, .op(op3[1:0]), .sat(sat3), .x(a3[n][23:0]), .r(sc));
        always_ff @(posedge clk) res[n] <= scl[13] ? {4{sc}} : dot[13] ? {4{vec[23:0]}} : vec;
    end endgenerate
endmodule
