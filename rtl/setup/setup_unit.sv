// setup_unit.sv - triangle setup (SPEC §9.3): integer front end, binary32
// program unit and the record buffer the binner reads (doc/CORE.md §3.2)
//
// Records pass through a ring of four slots. The integer front end takes a
// slot when a triangle survives culling and writes header words 0, 1
// (integer part) and 3..8 into the header memory; setup_fp writes words 1
// and 2 (exponents) and the plane words 9.. into the plane memory. Slots
// complete in order; the binner reads the oldest complete slot through
// `rd_addr` / `rd_data` (three clocks) and releases it.
//
//   word 0, 3..8: header memory   word 1: header | plane   word 2, 9..: plane
//
// Words past the last plane are not written here; the binner sends zeros.

module setup_unit #(
    parameter UCODE = "setup_ucode.hex"
) (
    input  logic        clk,
    input  logic        rst,
    // vertex words and the draw context (setup_int)
    input  logic        vw_valid,
    output logic        vw_ready,
    input  logic [31:0] vw_data,
    input  logic [2:0]  ctx_flags,
    input  logic        ctx_fmt,
    input  logic [15:0] ctx_sx0, ctx_sy0, ctx_sx1, ctx_sy1,
    input  logic [2:0]  ctx_cull,
    input  logic [31:0] ctx_pof, ctx_pou,
    input  logic [11:0] ctx_fbw, ctx_fbh,
    input  logic [15:0] ctx_state,
    // completed records
    output logic        rec_valid,
    output logic [1:0]  rec_slot,
    input  logic        rec_release,
    input  logic [7:0]  rd_addr,             // {slot, word}
    output logic [63:0] rd_data,             // three clocks after rd_addr
    // nothing in flight: no partial triangle, no program, no unread record
    output logic        idle,
    output logic        st_tri,
    output logic        st_discard
);
    logic        in_we, go, go_half, go_swap, fp_busy, fp_done;
    logic [6:0]  in_waddr;
    logic [31:0] in_wdata;
    logic [2:0]  go_variant;
    logic [1:0]  go_slot, done_slot;
    logic        slot_take, hdr_we, pl_we;
    logic [5:0]  hdr_waddr;
    logic [63:0] hdr_wdata, pl_wdata;
    logic [7:0]  pl_waddr;
    logic        int_idle;

    // slot ring: allocate (front end), complete (setup_fp, in order), release (binner)
    logic [2:0] p_alloc, p_done, p_rel;
    wire  [2:0] in_use = p_alloc - p_rel;

    setup_int u_int (
        .clk, .rst, .vw_valid, .vw_ready, .vw_data, .ctx_flags, .ctx_fmt, .ctx_sx0, .ctx_sy0, .ctx_sx1,
        .ctx_sy1, .ctx_cull, .ctx_pof, .ctx_pou, .ctx_fbw, .ctx_fbh, .ctx_state,
        .in_we, .in_waddr, .in_wdata, .go, .go_half, .go_variant, .go_swap, .go_slot, .go_n(), .fp_busy,
        .slot_avail(in_use < 3'd4), .slot_id(p_alloc[1:0]), .slot_take,
        .hdr_we, .hdr_waddr, .hdr_wdata, .st_tri, .st_discard, .idle(int_idle));

    setup_fp #(.UCODE(UCODE)) u_fp (
        .clk, .rst, .in_we, .in_waddr, .in_wdata, .go, .go_half, .go_variant, .go_swap, .go_slot,
        .busy(fp_busy), .done(fp_done), .done_slot, .rec_we(pl_we), .rec_waddr(pl_waddr), .rec_wdata(pl_wdata));

    always_ff @(posedge clk) begin
        if (rst) begin
            p_alloc <= 3'd0; p_done <= 3'd0; p_rel <= 3'd0;
        end else begin
            if (slot_take)   p_alloc <= p_alloc + 3'd1;
            if (fp_done)     p_done  <= p_done + 3'd1;
            if (rec_release) p_rel   <= p_rel + 3'd1;
        end
    end
    assign rec_valid = (p_done != p_rel);
    assign rec_slot  = p_rel[1:0];
    always_ff @(posedge clk) idle <= int_idle && !fp_busy && !go && (p_alloc == p_rel);

    // record memories
    (* ramstyle = "M10K" *) logic [63:0] plane_mem [256];
    (* ramstyle = "M10K" *) logic [63:0] hdr_mem [64];
    logic [63:0] pq0, pq1, hq0, hq1;
    logic [5:0]  w1, w2;
    always_ff @(posedge clk) begin
        if (pl_we) plane_mem[pl_waddr] <= pl_wdata;
        pq0 <= plane_mem[rd_addr];
        pq1 <= pq0;
    end
    always_ff @(posedge clk) begin
        if (hdr_we) hdr_mem[hdr_waddr] <= hdr_wdata;
        hq0 <= hdr_mem[{rd_addr[7:6], rd_addr[3:0]}];
        hq1 <= hq0;
    end
    always_ff @(posedge clk) begin
        w1 <= rd_addr[5:0];
        w2 <= w1;
        if (w2 == 6'd1)                         rd_data <= hq1 | pq1;
        else if (w2 == 6'd2 || w2 >= 6'd9)      rd_data <= pq1;
        else                                    rd_data <= hq1;
    end
endmodule
