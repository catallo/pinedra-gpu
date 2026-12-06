// setup_rf_port.sv - one read port of the setup unit's register files
// (rtl/setup/setup_ucode.py documents the banks and the timing)
//
// Every read port has its own copy of each bank it reads (M10K, one write
// port each, written identically in all copies). The source operand is
// given in the issue cycle t: the M10K samples the address at the end of t,
// its output register holds the word in t + 2, and the bank select lands in
// the operand register, valid in t + 3. `neg` flips the sign (the adder's
// subtract). IN reads swap the vertex 1 and vertex 2 regions when the
// triangle was reordered (SPEC §9.3.1).

module setup_rf_port #(
    parameter bit HAS_A = 1                  // the auxiliary unit's port reads only IN and M
) (
    input  logic        clk,
    input  logic        in_we,
    input  logic [6:0]  in_waddr,
    input  logic [31:0] in_wdata,
    input  logic        m_we,
    input  logic [5:0]  m_waddr,
    input  logic [31:0] m_wdata,
    input  logic        a_we,
    input  logic [5:0]  a_waddr,
    input  logic [31:0] a_wdata,
    input  logic [7:0]  src,                 // {bank, index}, issue cycle
    input  logic        neg,                 // issue cycle
    input  logic        cur_half,
    input  logic        cur_swap,
    output logic [31:0] q                    // issue + 3
);
    (* ramstyle = "M10K" *) logic [31:0] mem_in [128];
    (* ramstyle = "M10K" *) logic [31:0] mem_m  [64];
    logic [31:0] qi0, qi1, qm0, qm1, qa1;
    logic [1:0]  b1, b2;
    logic        n1, n2;

    wire [5:0] idx  = src[5:0];
    wire       vreg = (idx[5:4] == 2'b01) || (idx[5:4] == 2'b10);
    wire [5:0] ridx = (cur_swap && vreg) ? {~idx[5:4], idx[3:0]} : idx;

    always_ff @(posedge clk) begin
        if (in_we) mem_in[in_waddr] <= in_wdata;
        qi0 <= mem_in[{cur_half, ridx}];
        qi1 <= qi0;
    end
    always_ff @(posedge clk) begin
        if (m_we) mem_m[m_waddr] <= m_wdata;
        qm0 <= mem_m[idx];
        qm1 <= qm0;
    end
    generate if (HAS_A) begin : g_a
        (* ramstyle = "M10K" *) logic [31:0] mem_a [64];
        logic [31:0] qa0;
        always_ff @(posedge clk) begin
            if (a_we) mem_a[a_waddr] <= a_wdata;
            qa0 <= mem_a[idx];
            qa1 <= qa0;
        end
    end else begin : g_no_a
        assign qa1 = 32'd0;
    end endgenerate

    always_ff @(posedge clk) begin
        b1 <= src[7:6]; b2 <= b1;
        n1 <= neg;      n2 <= n1;
        case (b2)
            2'd0:    q <= {qi1[31] ^ n2, qi1[30:0]};
            2'd1:    q <= {qm1[31] ^ n2, qm1[30:0]};
            default: q <= {qa1[31] ^ n2, qa1[30:0]};
        endcase
    end
endmodule
