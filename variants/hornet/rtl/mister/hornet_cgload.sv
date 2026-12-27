// SPDX-License-Identifier: GPL-3.0-or-later
//
// The CG ROM's words (arm_host's target 5) to hornet_sdram's download port: word w at byte
// 0x2800000 + 4w (port B regions 2-5), its high halfword first.

module hornet_cgload (
    input  logic        clk,
    input  logic        reset,
    input  logic        valid,
    output logic        ready,
    input  logic [21:0] addr,
    input  logic [31:0] data,
    output logic        d_we,
    output logic [25:0] d_addr,         // halfword address
    output logic [15:0] d_din,
    input  logic        d_ready
);

logic [15:0] lo;
logic        lo_v;
assign ready = !d_we && !lo_v;
always_ff @(posedge clk) begin
    if (d_we && d_ready) begin
        d_we <= lo_v; lo_v <= 1'b0;
        d_addr[0] <= 1'b1; d_din <= lo;
    end
    if (valid && ready) begin
        d_we <= 1'b1; lo_v <= 1'b1;
        d_addr <= 26'h140_0000 + {3'd0, addr, 1'b0}; d_din <= data[31:16]; lo <= data[15:0];
    end
    if (reset) begin d_we <= 1'b0; lo_v <= 1'b0; end
end

endmodule
