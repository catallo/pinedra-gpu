// ddr_arb.sv - Shares the framework's single DDRAM port (TIMING.md §4)
// between the core's masters.
//
// Each master speaks the port's own protocol (Avalon burst: rd or we with
// address and burst count held until not busy; write data beat by beat; read
// data returned later with dout_ready). A granted master drives the port;
// every other master sees busy. The grant moves round-robin to the next
// requesting master after each accepted read command and after the last
// beat of a write burst, so a burst is never split. Read commands from all
// masters may be in flight together: a tag queue remembers which master
// each one belongs to and routes the returning beats in order.
//
// The port is driven from registers: what the grant accepts (a read command
// or a write beat) goes into a two-entry queue whose head drives the port,
// and a master sees busy when the queue is full. Every master also sees busy
// while the tag queue is nearly full: the reads the port has taken plus the
// two in the queue never exceed the tags it holds (without the limit, the
// vertex fetch's 14 reads beside the renderer's overran 16 tags and beats
// went to the wrong master). The masters sit all over
// the die and the port at one place on its edge; this way neither the
// multiplexer of their outputs nor the port's waitrequest is on a path
// between them (doc/TIMING.md §4). Commands reach the port one clock later.

module ddr_arb #(
    parameter int N = 4
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [N-1:0] m_rd,
    input  logic [N-1:0] m_we,
    input  logic [28:0] m_addr [N],
    input  logic [7:0]  m_bcnt [N],
    input  logic [63:0] m_din [N],
    input  logic [7:0]  m_be [N],
    output logic [N-1:0] m_busy,
    output logic [N-1:0] m_dout_ready,
    output logic        ddr_rd,
    output logic        ddr_we,
    output logic [28:0] ddr_addr,
    output logic [7:0]  ddr_burstcnt,
    output logic [63:0] ddr_din,
    output logic [7:0]  ddr_be,
    input  logic        ddr_busy,
    input  logic        ddr_dout_ready
);
    localparam int GW = $clog2(N);
    logic [GW-1:0] g;
    logic          in_burst;
    logic [7:0]    w_left;

    // command queue: q[0] drives the port
    typedef struct packed {
        logic          rd, we;
        logic [GW-1:0] g;
        logic [28:0]   addr;
        logic [7:0]    bcnt, be;
        logic [63:0]   din;
    } cmd_t;
    cmd_t       q [2];
    logic [1:0] qn;
    wire        full = qn[1];

    assign ddr_rd = q[0].rd; assign ddr_we = q[0].we; assign ddr_addr = q[0].addr;
    assign ddr_burstcnt = q[0].bcnt; assign ddr_din = q[0].din; assign ddr_be = q[0].be;
    localparam int TQ = 32;                  // read tags
    logic [$clog2(TQ):0] tq_count;
    wire        tq_near = (tq_count >= ($clog2(TQ)+1)'(TQ - 2));
    always_comb for (int i = 0; i < N; i++) m_busy[i] = (GW'(i) != g) || full || tq_near;

`ifdef VERILATOR
    // a master asks for a read or a write, never both (the port would take one, the tag queue the other)
    always_ff @(posedge clk)
        if (!rst) for (int i = 0; i < N; i++)
            if (m_rd[i] && m_we[i]) begin $display("ddr_arb: master %0d reads and writes at once", i); $fatal; end
`endif
    wire acc_rd = m_rd[g] && !full && !tq_near;
    wire acc_we = m_we[g] && !full && !tq_near;
    wire pop    = (q[0].rd || q[0].we) && !ddr_busy;

    always_ff @(posedge clk) begin
        cmd_t c;
        logic push;
        c.rd = m_rd[g]; c.we = m_we[g]; c.g = g; c.addr = m_addr[g]; c.bcnt = m_bcnt[g]; c.be = m_be[g];
        c.din = m_din[g];
        push = acc_rd || acc_we;                 // never while full, so never with qn == 2
        if (push && (qn == 2'd0 || pop)) q[0] <= c;
        else if (pop && qn == 2'd2)      q[0] <= q[1];
        else if (pop)                    begin q[0].rd <= 1'b0; q[0].we <= 1'b0; end
        if (push && qn == 2'd1 && !pop)  q[1] <= c;
        qn <= qn + 2'(push) - 2'(pop);
        if (rst) begin
            q[0].rd <= 1'b0; q[0].we <= 1'b0; qn <= 2'd0;
        end
    end

    // read tags, written as the port takes a read
    logic        tq_v, tq_pop;
    logic [GW+7:0] tq_dout;
    logic [7:0]  used;
    sync_fifo #(.W(GW + 8), .DEPTH(TQ), .RAMSTYLE("M10K")) u_tags (
        .clk, .rst, .wr(q[0].rd && !ddr_busy), .din({q[0].g, q[0].bcnt}), .pop(tq_pop), .dout(tq_dout), .dvalid(tq_v),
        .count(tq_count));
    assign tq_pop = ddr_dout_ready && (used + 8'd1 == tq_dout[7:0]);
    always_comb for (int i = 0; i < N; i++) m_dout_ready[i] = ddr_dout_ready && (tq_dout[GW+7:8] == GW'(i));

    always_ff @(posedge clk) begin
        logic release_g;
        // write bursts keep the grant
        release_g = 1'b0;
        if (acc_we) begin
            if (!in_burst) begin
                if (m_bcnt[g] == 8'd1) release_g = 1'b1;
                else begin in_burst <= 1'b1; w_left <= m_bcnt[g] - 8'd1; end
            end else begin
                w_left <= w_left - 8'd1;
                if (w_left == 8'd1) begin in_burst <= 1'b0; release_g = 1'b1; end
            end
        end
        if (acc_rd) release_g = 1'b1;
        if (!in_burst && (release_g || !(m_rd[g] || m_we[g]))) begin
            // the next requesting master after g; with none, g keeps the port
            logic found;
            found = 1'b0;
            for (int k = 1; k < N; k++) begin
                // g + k < 2N: one subtract instead of a modulo (which Quartus builds as a divider)
                logic [GW:0] c;
                c = {1'b0, g} + (GW+1)'(k);
                if (c >= (GW+1)'(N)) c = c - (GW+1)'(N);
                if (!found && (m_rd[c[GW-1:0]] || m_we[c[GW-1:0]])) begin
                    g <= c[GW-1:0]; found = 1'b1;
                end
            end
        end
        if (ddr_dout_ready) used <= tq_pop ? 8'd0 : used + 8'd1;
        if (rst) begin
            g <= '0; in_burst <= 1'b0; used <= 8'd0;
        end
    end
endmodule
