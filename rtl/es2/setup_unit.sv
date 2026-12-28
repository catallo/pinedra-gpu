// Triangle setup of the profile (SPEC_ES2 §4): takes the place of rtl/setup/setup_unit.sv in a build with ES2. The
// front end is the same setup_int; the planes come from setup_prog. A record is 128 words long in its slot:
//
//   word 0 header, 1 box and 2..7 edges: header memory   8, 9 Z, 10, 11 1/w, 12.. two a component: planes
//   A plane is {C2, C1} and {0, the component's exponent [39:32], C0}: binary32, coef_fix.sv makes them fixed point.
//
// Words past the last plane are not written here; the binner sends zeros.
module setup_unit #(parameter UCODE = "setup_prog.hex") (
    input  logic        clk, rst,
    input  logic        vw_valid,
    output logic        vw_ready,
    input  logic [31:0] vw_data,
    input  logic [2:0]  ctx_flags,
    input  logic [5:0]  ctx_fmt,            // components of the varyings
    input  logic [15:0] ctx_sx0, ctx_sy0, ctx_sx1, ctx_sy1,
    input  logic [2:0]  ctx_cull,
    input  logic [31:0] ctx_pof, ctx_pou,
    input  logic [11:0] ctx_fbw, ctx_fbh,
    input  logic [15:0] ctx_state,
    output logic        rec_valid,
    output logic [1:0]  rec_slot,
    input  logic        rec_release,
    input  logic [8:0]  rd_addr,            // {slot, word}
    output logic [63:0] rd_data,            // three clocks after rd_addr
    output logic        idle,
    output logic        st_tri, st_discard
);
    logic in_we, go, go_swap, fp_busy, fp_done, slot_take, hdr_we, pl_we, int_idle; logic [8:0] in_waddr; logic [1:0] go_half;
    logic [31:0] in_wdata; logic [2:0] go_variant; logic [1:0] go_slot; logic [5:0] go_n, hdr_waddr;
    logic [63:0] hdr_wdata; logic [31:0] pl_val; logic [7:0] pl_exp; logic [1:0] pl_j; logic [8:0] pl_waddr;
    // ring of slots: taken by the front end, complete in order, released by the binner
    logic [2:0] p_alloc, p_done, p_rel;
    wire  [2:0] in_use = p_alloc - p_rel;

    setup_int #(.COMPS(32)) u_int (
        .clk, .rst, .vw_valid, .vw_ready, .vw_data, .ctx_flags, .ctx_fmt, .ctx_sx0, .ctx_sy0, .ctx_sx1, .ctx_sy1,
        .ctx_cull, .ctx_pof, .ctx_pou, .ctx_fbw, .ctx_fbh, .ctx_state, .in_we, .in_waddr, .in_wdata,
        .go, .go_half, .go_variant, .go_swap, .go_slot, .go_n, .fp_busy, .slot_avail(in_use < 3'd4), .slot_id(p_alloc[1:0]),
        .slot_take, .hdr_we, .hdr_waddr, .hdr_wdata, .st_tri, .st_discard, .idle(int_idle));
    setup_prog #(.UCODE(UCODE)) u_fp (
        .clk, .rst, .in_we, .in_waddr, .in_wdata, .go, .go_half, .go_offset(go_variant[2]), .go_swap, .go_slot, .go_n,
        .busy(fp_busy), .done(fp_done), .rec_we(pl_we), .rec_waddr(pl_waddr), .rec_j(pl_j), .rec_val(pl_val), .rec_exp(pl_exp));

    always_ff @(posedge clk) begin
        if (slot_take)   p_alloc <= p_alloc + 3'd1;
        if (fp_done)     p_done  <= p_done + 3'd1;
        if (rec_release) p_rel   <= p_rel + 3'd1;
        if (rst) begin p_alloc <= 3'd0; p_done <= 3'd0; p_rel <= 3'd0; end
        idle <= int_idle && !fp_busy && !go && p_alloc == p_rel;
    end
    assign rec_valid = p_done != p_rel;
    assign rec_slot  = p_rel[1:0];

    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] plane_lo [512];
    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] plane_hi [512];
    (* ramstyle = "M10K, no_rw_check" *) logic [63:0] hdr_mem [64];
    logic [31:0] l0, l1, u0, u1; logic [63:0] h0, h1; logic w1, w2;
    always_ff @(posedge clk) begin
        if (pl_we && pl_j != 2'd2) plane_lo[pl_waddr] <= pl_val;
        l0 <= plane_lo[rd_addr]; l1 <= l0;
    end
    always_ff @(posedge clk) begin
        if (pl_we && pl_j != 2'd1) plane_hi[pl_waddr] <= pl_j == 2'd0 ? {24'd0, pl_exp} : pl_val;
        u0 <= plane_hi[rd_addr]; u1 <= u0;
    end
    always_ff @(posedge clk) begin
        if (hdr_we) hdr_mem[hdr_waddr] <= hdr_wdata;
        h0 <= hdr_mem[{rd_addr[8:7], rd_addr[3:0]}]; h1 <= h0;
    end
    always_ff @(posedge clk) begin
        w1 <= rd_addr[6:3] != 4'd0; w2 <= w1;
        rd_data <= w2 ? {u1, l1} : h1;
    end
endmodule
