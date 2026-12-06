// delay_ram.sv - A fixed delay of D clocks for W bits, in a RAM block
// instead of D x W flip-flops (Quartus replaces shift registers with RAM only
// by its own heuristics; this is explicit).
//
// The value presented in clock t appears at dout in clock t + D. The RAM is a
// ring of 32 entries written every clock; the read address runs D - 2 behind
// the write address and the read takes two clocks (address register, output
// register), so D >= 3 never reads the entry written in the same clock.

module delay_ram #(
    parameter int W = 64,
    parameter int D = 8                     // 3 .. 31
) (
    input  logic         clk,
    input  logic [W-1:0] din,
    output logic [W-1:0] dout
);
    (* ramstyle = "M10K" *) logic [W-1:0] mem [32];
    logic [4:0]   wp;
    logic [W-1:0] q0;
    initial wp = 5'd0;
    always_ff @(posedge clk) begin
        mem[wp] <= din;
        wp <= wp + 5'd1;
        q0 <= mem[5'(wp - 5'(D - 2))];
        dout <= q0;
    end
endmodule
