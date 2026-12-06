// dc_ram.sv - A memory written on one clock and read on another
//
// The read takes two clocks (doc/TIMING.md, rule 6): the address goes into the memory's
// address register, the word into its output register; both move only where rce is 1.
// Written and read at the same address at once, the word read is not defined.
//
// For Quartus it is Intel's altsyncram, set so that both registers are the memory block's
// own; inferred from an array, the output register was left outside the block (seen in the
// first probe of vid_scale.sv: the path from the block to the logic behind it set the
// clock's limit). Verilator gets the same behaviour written out.

module dc_ram #(
    parameter int AW = 9,
    parameter int DW = 8,
    /* verilator lint_off UNUSEDPARAM */
    parameter int MAXD = 0                           // the blocks' depth Quartus is to use (0: its choice)
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic          wclk,
    input  logic          we,
    input  logic [AW-1:0] wa,
    input  logic [DW-1:0] wd,
    input  logic          rclk,
    input  logic          rce,
    input  logic [AW-1:0] ra,
    output logic [DW-1:0] q
);
`ifdef VERILATOR
    logic [DW-1:0] mem [1 << AW];
    logic [AW-1:0] ra_q;
    always_ff @(posedge wclk) if (we) mem[wa] <= wd;
    always_ff @(posedge rclk) if (rce) begin
        ra_q <= ra;
        q    <= mem[ra_q];
    end
`else
    altsyncram #(
        .operation_mode("DUAL_PORT"),
        .width_a(DW), .widthad_a(AW), .numwords_a(1 << AW),
        .width_b(DW), .widthad_b(AW), .numwords_b(1 << AW),
        .address_reg_b("CLOCK1"), .outdata_reg_b("CLOCK1"),
        .address_aclr_b("NONE"), .outdata_aclr_b("NONE"),
        .clock_enable_input_a("BYPASS"), .clock_enable_input_b("NORMAL"), .clock_enable_output_b("NORMAL"),
        .read_during_write_mode_mixed_ports("DONT_CARE"),
        .ram_block_type("M10K"), .power_up_uninitialized("FALSE"), .maximum_depth(MAXD),
        .intended_device_family("Cyclone V"), .lpm_type("altsyncram")
    ) u_ram (
        .clock0(wclk), .wren_a(we), .address_a(wa), .data_a(wd),
        .clock1(rclk), .clocken1(rce), .address_b(ra), .q_b(q),
        .aclr0(1'b0), .aclr1(1'b0), .addressstall_a(1'b0), .addressstall_b(1'b0),
        .byteena_a(1'b1), .byteena_b(1'b1), .clocken0(1'b1), .clocken2(1'b1), .clocken3(1'b1),
        .data_b({DW{1'b1}}), .eccstatus(), .q_a(), .rden_a(1'b1), .rden_b(1'b1), .wren_b(1'b0));
`endif
endmodule

// lut_ram - A small memory in logic (an MLAB), written on one clock and read without one
//
// The word follows the read address within the clock (no register on the read side); written
// and read at the same address at once, the word read is the old one or the new one. For
// Quartus an array it places in MLABs (no memory block).

module lut_ram #(
    parameter int AW = 6,
    parameter int DW = 10
) (
    input  logic          wclk,
    input  logic          we,
    input  logic [AW-1:0] wa,
    input  logic [DW-1:0] wd,
    input  logic [AW-1:0] ra,
    output logic [DW-1:0] q
);
    (* ramstyle = "MLAB, no_rw_check" *) logic [DW-1:0] mem [1 << AW];
    always_ff @(posedge wclk) if (we) mem[wa] <= wd;
    assign q = mem[ra];
endmodule

// dc_ram_nw - A memory written a wide word at a time on one clock and read a narrow one on another
//
// A written word is 2^RL read words, the first the written word's lowest bits: the read
// address is the written word's address and the read word's number in it. The read takes two
// clocks as in dc_ram (the block's address and output registers, both moved only where rce
// is 1). For Quartus one altsyncram with ports of two widths (a memory block's ports may differ
// by a power of two), so that the choice of a narrow word is the block's, not logic's.

module dc_ram_nw #(
    parameter int AW = 12,                           // the written words' address
    parameter int WW = 8,                            // a written word's width
    parameter int RL = 3,                            // log2 of the read words in it
    parameter int RW = WW >> RL                      // a read word's width
) (
    input  logic             wclk,
    input  logic             we,
    input  logic [AW-1:0]    wa,
    input  logic [WW-1:0]    wd,
    input  logic             rclk,
    input  logic             rce,
    input  logic [AW+RL-1:0] ra,
    output logic [RW-1:0]    q
);
`ifdef VERILATOR
    logic [WW-1:0]    mem [1 << AW];
    logic [AW+RL-1:0] ra_q;
    always_ff @(posedge wclk) if (we) mem[wa] <= wd;
    always_ff @(posedge rclk) if (rce) begin
        ra_q <= ra;
        q    <= mem[ra_q[AW+RL-1:RL]][ra_q[RL-1:0] * RW +: RW];
    end
`else
    altsyncram #(
        .operation_mode("DUAL_PORT"),
        .width_a(WW), .widthad_a(AW), .numwords_a(1 << AW),
        .width_b(RW), .widthad_b(AW + RL), .numwords_b(1 << (AW + RL)),
        .address_reg_b("CLOCK1"), .outdata_reg_b("CLOCK1"),
        .address_aclr_b("NONE"), .outdata_aclr_b("NONE"),
        .clock_enable_input_a("BYPASS"), .clock_enable_input_b("NORMAL"), .clock_enable_output_b("NORMAL"),
        .read_during_write_mode_mixed_ports("DONT_CARE"),
        .ram_block_type("M10K"), .power_up_uninitialized("FALSE"),
        .intended_device_family("Cyclone V"), .lpm_type("altsyncram")
    ) u_ram (
        .clock0(wclk), .wren_a(we), .address_a(wa), .data_a(wd),
        .clock1(rclk), .clocken1(rce), .address_b(ra), .q_b(q),
        .aclr0(1'b0), .aclr1(1'b0), .addressstall_a(1'b0), .addressstall_b(1'b0),
        .byteena_a(1'b1), .byteena_b(1'b1), .clocken0(1'b1), .clocken2(1'b1), .clocken3(1'b1),
        .data_b({RW{1'b1}}), .eccstatus(), .q_a(), .rden_a(1'b1), .rden_b(1'b1), .wren_b(1'b0));
`endif
endmodule
