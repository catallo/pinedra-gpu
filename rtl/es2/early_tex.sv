// Texels fetched before the program (SPEC_ES2 §3.4). Between quad_inputs, the shader core and the texture unit.
//
// The state names varyings in EARLY whose texel the program finds in a register: the varying's own, or one behind the
// inputs, and then the varying stays. quad_inputs puts such a row into its queue like any other and says so here at the
// same time (`rq`). The request goes out while the row is still in the queue; at the queue's end the row waits for its
// texels. So no quad holds a context of the core meanwhile, and the program has no TEX for it. The core takes a row and its
// texels together, and writes the texels a clock later (sh_core.sv).
//
// The core's own requests go first, whole quads at a time: its contexts wait for them. A bit for each quad in the unit says
// whose it is, as texels come back in the order of the requests. Nothing here can overflow: quad_inputs has at most ROWS
// rows issued and not yet taken.
module early_tex #(parameter int ROWS = 256) (
    input  logic        clk, rst,
    // ---- quad_inputs: a row whose texels are wanted, on its way into the queue ----
    input  logic        rq_v, rq_row,
    input  logic [1:0]  rq_slot,
    input  logic [2:0]  rq_samp,
    input  logic [1:0][71:0] rq_c,
    // ---- quad_inputs: the queue's end ----
    input  logic        b_v,
    output logic        b_rdy,
    input  logic        b_tex, b_row, b_last,
    input  logic [3:0]  b_reg, b_treg, b_cov,
    input  logic [1:0]  b_slot,
    input  logic [1:0][95:0] b_d,
    // ---- the core's inputs ----
    output logic        in_v,
    input  logic        in_rdy,
    output logic        in_row, in_last,
    output logic [3:0]  in_reg, in_cov,
    output logic [1:0]  in_slot,
    output logic [1:0][95:0] in_d,
    output logic        in_tex,                 // with the row come texels for its register in_treg
    output logic [3:0]  in_treg,
    output logic [1:0][95:0] in_td,
    // ---- the core's requests; its texels are cr_d ----
    input  logic        cq_v, cq_row, cq_bias,
    output logic        cq_rdy,
    input  logic [1:0]  cq_slot,
    input  logic [2:0]  cq_samp,
    input  logic [1:0][95:0] cq_c,
    output logic        cr_v,
    output logic [1:0][95:0] cr_d,
    // ---- the texture unit ----
    output logic        tq_v, tq_row, tq_bias,
    input  logic        tq_rdy,
    output logic [1:0]  tq_slot,
    output logic [2:0]  tq_samp,
    output logic [1:0][95:0] tq_c,
    input  logic        tr_v,
    input  logic [1:0][31:0] tr_rgba
);
    // ---- requests ----
    logic e_v, e_row; logic [1:0] e_slot; logic [2:0] e_samp; logic [1:0][71:0] e_c;
    logic lock, who, sel;                       // within a quad, of whom; 1: from here
    assign sel = lock ? who : !cq_v;
    wire   go = tq_v && tq_rdy;
    assign tq_v = sel ? e_v : cq_v;
    assign tq_row = sel ? e_row : cq_row; assign tq_bias = !sel && cq_bias;
    assign tq_slot = sel ? e_slot : cq_slot; assign tq_samp = sel ? e_samp : cq_samp;
    assign tq_c[0] = sel ? {24'd0, e_c[0]} : cq_c[0]; assign tq_c[1] = sel ? {24'd0, e_c[1]} : cq_c[1];
    assign cq_rdy = tq_rdy && !sel;
    sync_fifo #(.W(150), .DEPTH(ROWS)) u_rq (.clk, .rst, .wr(rq_v), .din({rq_row, rq_slot, rq_samp, rq_c}), .pop(go && sel),
        .dout({e_row, e_slot, e_samp, e_c}), .dvalid(e_v), .count());
    always_ff @(posedge clk) begin
        if (go) begin lock <= !tq_row; who <= sel; end
        if (rst) lock <= 1'b0;
    end

    // ---- texels: whose ----
    logic mine, r_row;
    sync_fifo #(.W(1), .DEPTH(256)) u_who (.clk, .rst, .wr(go && !tq_row), .din(sel), .pop(tr_v && r_row), .dout(mine), .dvalid(), .count());
    always_ff @(posedge clk) r_row <= !rst && (r_row ^ tr_v);
    // as registers of the core, for both
    logic x_wr, x_v, x_pop; logic [1:0][95:0] x_f;
    genvar n, k;
    generate for (n = 0; n < 2; n = n + 1) begin : g_f
        for (k = 0; k < 4; k = k + 1) begin : c
            u8_to_f24 u (.u(tr_rgba[n][8*k +: 8]), .f(x_f[n][24*k +: 24]));
        end
    end endgenerate
    always_ff @(posedge clk) begin
        x_wr <= tr_v && mine && !rst; cr_v <= tr_v && !mine && !rst; cr_d <= x_f;
    end
    sync_fifo #(.W(192), .DEPTH(ROWS)) u_tx (.clk, .rst, .wr(x_wr), .din(cr_d), .pop(x_pop), .dout(in_td), .dvalid(x_v), .count());

    // ---- rows on to the core, those with texels when these are here ----
    logic i_v;
    assign in_v = i_v && (!in_tex || x_v);
    assign x_pop = in_v && in_rdy && in_tex;
    assign b_rdy = !i_v || (in_v && in_rdy);
    always_ff @(posedge clk) begin
        if (b_rdy) begin
            i_v <= b_v;
            {in_row, in_last, in_reg, in_cov, in_slot, in_tex, in_treg} <= {b_row, b_last, b_reg, b_cov, b_slot, b_tex, b_treg};
            in_d <= b_d;
        end
        if (rst) i_v <= 1'b0;
    end
endmodule
