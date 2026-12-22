// port_share.sv - The HPS's third memory port for the texture cache and the sound ring
//
// The port runs on the core's clock. The cache's reads and the sound's go to it in turn (ddr_arb.sv: commands from
// registers, a tag for each read under way). The sound ring lives on the audio clock and has one read of one word under
// way at a time: its request and the answer cross as a bit that turns, with the address and the word standing still
// meanwhile.
//
// A reset of the core (mem_guard.sv, before the port) drops the reads under way, the sound's too. The answer then comes
// without a word (`lost`), and the ring, which is reset at the same time, does not wait for it: no word is given to a
// ring that has been reset since it asked (`live`).
module port_share (
    input  logic        clk, rst,            // the core's clock; the guard's reset of its user
    // ---- the texture cache ----
    input  logic        t_rd,
    input  logic [28:0] t_addr,
    input  logic [7:0]  t_bcnt,
    output logic        t_busy,
    output logic [63:0] t_dout,
    output logic        t_dout_ready,
    // ---- the sound ring ----
    input  logic        sclk, srst,
    input  logic        s_rd,
    input  logic [28:0] s_addr,
    output logic        s_busy,
    output logic [63:0] s_dout,
    output logic        s_dout_ready,
    // ---- the port ----
    output logic        p_rd,
    output logic [28:0] p_addr,
    output logic [7:0]  p_bcnt,
    input  logic        p_busy,
    input  logic [63:0] p_dout,
    input  logic        p_dout_ready
);
    // ---- the audio clock's side ----
    logic        req, live, a1, a2, s_got;
    logic [28:0] req_a;
    logic        ack, lost;                  // of the other side
    logic [63:0] word;
    initial begin req = 1'b0; ack = 1'b0; live = 1'b0; lost = 1'b0; a1 = 1'b0; a2 = 1'b0; s_got = 1'b0; end
    assign s_busy = req != a2 || srst;
    assign s_dout_ready = s_got;
    always_ff @(posedge sclk) begin
        a1 <= ack; a2 <= a1; s_got <= 1'b0;
        if (s_rd && !s_busy) begin req <= !req; req_a <= s_addr; live <= 1'b1; end
        else if (live && req == a2) begin live <= 1'b0; s_got <= !lost; s_dout <= word; end
        if (srst) begin live <= 1'b0; s_got <= 1'b0; end
    end

    // ---- the core clock's side ----
    logic        q1, q2, asked, m_v;
    logic [1:0]  m_rd, m_busy, m_rdy;
    logic [28:0] m_addr [2];
    logic [7:0]  m_bcnt [2], m_be [2];
    logic [63:0] m_din [2];
    assign m_rd = {m_v, t_rd};
    assign m_addr[0] = t_addr; assign m_addr[1] = req_a; assign m_bcnt[0] = t_bcnt; assign m_bcnt[1] = 8'd1;
    assign m_be[0] = '0; assign m_be[1] = '0; assign m_din[0] = '0; assign m_din[1] = '0;
    assign t_busy = m_busy[0]; assign t_dout = p_dout; assign t_dout_ready = m_rdy[0];
    always_ff @(posedge clk) begin
        q1 <= req; q2 <= q1;
        if (!asked && q2 != ack) begin asked <= 1'b1; m_v <= 1'b1; end
        if (m_v && !m_busy[1]) m_v <= 1'b0;
        if (asked && m_rdy[1]) begin asked <= 1'b0; word <= p_dout; lost <= 1'b0; ack <= q2; end
        if (rst) begin asked <= 1'b0; m_v <= 1'b0; lost <= 1'b1; ack <= q2; end
    end
    /* verilator lint_off PINCONNECTEMPTY */
    ddr_arb #(.N(2)) u_arb (.clk, .rst, .m_rd, .m_we(2'b00), .m_addr, .m_bcnt, .m_din, .m_be, .m_busy, .m_dout_ready(m_rdy),
        .ddr_rd(p_rd), .ddr_we(), .ddr_addr(p_addr), .ddr_burstcnt(p_bcnt), .ddr_din(), .ddr_be(), .ddr_busy(p_busy),
        .ddr_dout_ready(p_dout_ready));
    /* verilator lint_on PINCONNECTEMPTY */
endmodule
