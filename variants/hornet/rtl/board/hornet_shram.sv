// SPDX-License-Identifier: GPL-3.0-or-later
//
// The shared RAM between the host (the PPC's side) and the SHARC: two banks of 16K words
// (konppc.cpp). The host has one bank, the SHARC the other; `bank` says which is the host's.
//
// The SHARC's port is a request held until its acknowledge, the data with the acknowledge, and is
// all hornet_board knows of the storage: the answer may take any number of clocks. Here it is block
// RAM and answers on the second clock. X's reads (x_*, sharc2_core SH_FAST) have no handshake: they
// take the port, the request waits, and the word is there the clock after.
//
// The host's port has no handshake: a write or a read a clock, the read's data the clock after.

module hornet_shram (
    input  logic        clk,
    input  logic        bank,           // the host's bank (its writes carry their own, h_addr[14])
    input  logic [14:0] h_addr,         // {bank, word}
    input  logic [3:0]  h_we,           // h_we[3] = bits 31:24
    input  logic [31:0] h_wdata,
    output logic [31:0] h_rdata,

    input  logic        clk_s,          // the SHARC's clock
    input  logic        rst_s,
    input  logic        ce_s,
    input  logic        s_req,
    input  logic        s_we,
    input  logic [14:0] s_addr,         // a halfword in its bank: odd the low half, even the high
    input  logic [15:0] s_wdata,
    output logic        s_ack,
    output logic [15:0] s_rdata,
    input  logic        x_rd,
    input  logic [14:0] x_addr,
    output logic [15:0] x_rdata
);

logic        bank_s;
logic [31:0] q;
hornet_sync u_bank (.clk(clk_s), .d(bank), .q(bank_s));

wire s_we_now /*verilator public_flat_rd*/ = ce_s && s_req && s_we && !s_ack && !x_rd;
// a clock without ce_s reads the last address again: x_rdata holds
logic [14:0] b_a, b_q;
assign b_a = !ce_s ? b_q : x_rd ? x_addr : s_addr;
always_ff @(posedge clk_s) b_q <= b_a;
hornet_dpram2 #(.AW(15), .DW(32)) u_ram (
    .clk_a(clk), .clk_b(clk_s),
    .a_addr(h_addr), .a_be(h_we), .a_wdata(h_wdata), .a_rdata(h_rdata),
    .b_addr({!bank_s, b_a[14:1]}), .b_be(!s_we_now ? 4'b0000 : s_addr[0] ? 4'b0011 : 4'b1100),
    .b_wdata({s_wdata, s_wdata}), .b_rdata(q)
);

always_ff @(posedge clk_s)
    if (rst_s) s_ack <= 1'b0;
    else if (ce_s) s_ack <= s_req && !s_ack && !x_rd;
assign x_rdata = b_q[0] ? q[15:0] : q[31:16];
assign s_rdata = x_rdata;

endmodule
