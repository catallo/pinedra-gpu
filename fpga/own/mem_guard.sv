// mem_guard.sv - Between a user of one of the HPS's memory ports and the port
// (doc/FRAMEWORK_INTERFACE.md section 13.1, "Reset and the ports")
//
// A memory port that is left in the middle of a burst stops answering until power is cut. A
// user that is reset does just that: it forgets the write burst it was in and the read data
// it was waiting for. So the user's reset goes through here. When `stop` asks for it, this
// stage
//
//   - cuts the user off at once: no read and no write of its reaches the port any more;
//   - finishes a write burst that is under way by itself, with the burst's own address and
//     length and no byte enabled, so that nothing more is written to memory;
//   - waits until every read beat still owed has come, and drops it;
//
// and holds u_rst, the user's reset, from `stop` until all of that is done and `stop` has
// been gone for HOLD clocks. A user released from its reset finds a port with nothing under
// way. (HOLD: a user's reset may reach it some clocks after u_rst, through flip-flops; it must
// have arrived before the port is open again, or the user, not yet reset, begins a burst
// that its reset then breaks off. HOLD is to be more than those clocks.)
//
// As long as nothing is asked the stage is wires and one multiplexer: commands pass in the
// clock they are given, and busy and the read data are not touched at all (a user cut off
// may see them, in the clocks until its own reset has arrived: what it makes of them is
// lost with it). It counts as it watches: the beats a write burst still has to bring, the
// read beats owed.
//
// The port is an Avalon-MM one: a read is its address and length, taken in the clock in which
// busy (waitrequest) is 0; a write burst is as many such beats as its length says, the first
// with the address and the length; read data comes later, a beat wherever p_dout_ready is 1.
//
// `rst` is for the time the clock cannot be trusted (the PLL not locked): nothing can be
// under way then, and u_rst is held.

module mem_guard #(
    parameter int AW = 29,
    parameter int DW = 64,
    parameter int HOLD = 16
) (
    input  logic            clk,
    input  logic            rst,
    input  logic            stop,                    // the wish to reset the user
    output logic            u_rst,                   // the user's reset

    input  logic            u_rd, u_we,
    input  logic [AW-1:0]   u_addr,
    input  logic [7:0]      u_bcnt,
    input  logic [DW-1:0]   u_din,
    input  logic [DW/8-1:0] u_be,
    output logic            u_busy,
    output logic [DW-1:0]   u_dout,
    output logic            u_dout_ready,

    output logic            p_rd, p_we,
    output logic [AW-1:0]   p_addr,
    output logic [7:0]      p_bcnt,
    output logic [DW-1:0]   p_din,
    output logic [DW/8-1:0] p_be,
    input  logic            p_busy,
    input  logic [DW-1:0]   p_dout,
    input  logic            p_dout_ready
);
    logic          cut;                              // the user is cut off (u_rst is this)
    logic [7:0]    wleft;                            // beats the write burst under way still needs
    logic [15:0]   rleft;                            // read beats owed
    logic [AW-1:0] w_addr;                           // the burst's own address and length
    logic [7:0]    w_bcnt;
    localparam int HB = $clog2(HOLD + 1);
    logic [HB-1:0] hold;                             // clocks the user stays cut off after `stop`

    initial begin cut = 1'b1; wleft = 8'd0; rleft = 16'd0; hold = HB'(HOLD); end

    wire w_open = wleft != 8'd0;

    assign p_rd   = u_rd & ~cut;
    assign p_we   = cut ? w_open : u_we;
    assign p_addr = cut ? w_addr : u_addr;
    assign p_bcnt = cut ? w_bcnt : u_bcnt;
    assign p_be   = cut ? '0 : u_be;
    assign p_din  = u_din;
    assign u_busy = p_busy;
    assign u_dout = p_dout;
    assign u_dout_ready = p_dout_ready;
    assign u_rst  = cut;

    wire w_take = p_we & ~p_busy;                    // a write beat is taken
    wire r_take = p_rd & ~p_busy;                    // a read is taken

    always_ff @(posedge clk) begin
        if (w_take) begin
            if (!w_open) begin
                wleft  <= (p_bcnt == 8'd0) ? 8'd0 : p_bcnt - 8'd1;
                w_addr <= p_addr;
                w_bcnt <= p_bcnt;
            end else
                wleft <= wleft - 8'd1;
        end
        rleft <= rleft + (r_take ? {8'd0, p_bcnt} : 16'd0) - (p_dout_ready ? 16'd1 : 16'd0);

        if (stop) begin
            cut  <= 1'b1;
            hold <= HB'(HOLD);
        end else if (hold != '0)
            hold <= hold - 1'b1;
        else if (!w_open && rleft == 16'd0 && !p_dout_ready)
            cut <= 1'b0;

        if (rst) begin
            cut   <= 1'b1;
            hold  <= HB'(HOLD);
            wleft <= 8'd0;
            rleft <= 16'd0;
        end
    end
endmodule
