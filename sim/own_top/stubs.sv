// stubs.sv - Intel's blocks as far as a simulator needs them to read the top level
// (fpga/own/ip/README.md has the real ones)

module core_pll_u (input logic refclk, input logic rst, output logic outclk_0, output logic outclk_1, output logic outclk_2,
                   output logic locked);
    initial begin outclk_0 = 0; outclk_1 = 0; outclk_2 = 1; locked = 0; #200 locked = 1; end
    always #5 outclk_0 = ~outclk_0;
    always @(posedge outclk_0) if (cnt == 1) begin cnt <= 0; outclk_1 <= ~outclk_1; end else cnt <= cnt + 1;
    always #2.5 outclk_2 = ~outclk_2;               // 200 MHz, rising at 5, 10, 15 ns...: on each rise of outclk_0
    int cnt = 0;
    wire unused = &{1'b0, refclk, rst};
endmodule

module audio_pll_u (input wire refclk, input wire rst, output wire outclk_0, output wire locked);
    logic c = 0, l = 0;
    always #20.345 c = ~c;
    initial #300 l = 1;
    assign outclk_0 = c;
    assign locked = l;
    wire unused = &{1'b0, refclk, rst};
endmodule

// the pixel clock: 148.5 MHz until a start is written to the block beside it, then half_ps
module hdmi_pll_u (input wire refclk, input wire rst, output wire outclk_0, output wire locked,
                   input wire [63:0] reconfig_to_pll, output wire [63:0] reconfig_from_pll);
    logic c = 0, l = 0;
    real  half = 3.367;
    always #(half) c = ~c;
    always @(posedge refclk) l <= !rst && !reconfig_to_pll[0];
    assign outclk_0 = c;
    assign locked = l;
    assign reconfig_from_pll = 64'd0;
endmodule


module pll_cfg (
    output wire        mgmt_avalon_slave_waitrequest,
    input  wire        mgmt_avalon_slave_read,
    input  wire        mgmt_avalon_slave_write,
    output wire [31:0] mgmt_avalon_slave_readdata,
    input  wire [5:0]  mgmt_avalon_slave_address,
    input  wire [31:0] mgmt_avalon_slave_writedata,
    input  wire        mgmt_clk_clk,
    input  wire        mgmt_reset_reset,
    input  wire [63:0] reconfig_from_pll_reconfig_from_pll,
    output wire [63:0] reconfig_to_pll_reconfig_to_pll);
    int busy = 0, n_writes = 0, n_starts = 0;
    logic [5:0]  first_addr = '1;                    // the first write it got
    logic [31:0] first_data = '1;
    always @(posedge mgmt_clk_clk) begin
        if (mgmt_reset_reset) busy <= 0;
        else if (busy != 0) busy <= busy - 1;
        else if (mgmt_avalon_slave_write) begin
            n_writes <= n_writes + 1;
            if (n_writes == 0) begin first_addr <= mgmt_avalon_slave_address; first_data <= mgmt_avalon_slave_writedata; end
            if (mgmt_avalon_slave_address == 6'd2) begin busy <= 500; n_starts <= n_starts + 1; end
        end
    end
    assign mgmt_avalon_slave_waitrequest = busy != 0 || mgmt_reset_reset;
    assign mgmt_avalon_slave_readdata = 32'd0;
    assign reconfig_to_pll_reconfig_to_pll = {63'd0, busy != 0};
    wire unused = &{1'b0, mgmt_avalon_slave_read, reconfig_from_pll_reconfig_from_pll};
endmodule

module clk_sel_u (input wire [1:0] clkselect, input wire ena, input wire inclk0x, input wire inclk1x,
                  input wire inclk2x, input wire inclk3x, output wire outclk);
    wire unused = ena;
    assign outclk = clkselect == 2'd0 ? inclk0x : clkselect == 2'd1 ? inclk1x : clkselect == 2'd2 ? inclk2x : inclk3x;
endmodule

// The HPS: its 100 MHz clock, the word the bench writes as main (gp), a memory behind each
// port. Port 0 reads a picture that depends on the address; port 1 is a memory; port 2 reads 0.
module pnd_hps_fpga_interfaces (
    output wire         h2f_rst_n,
    input  wire         f2h_cold_rst_req_n,
    output wire         h2f_user0_clk,
    input  wire [31:0]  h2f_gp_in,
    output wire [31:0]  h2f_gp_out,
    input  wire [27:0]  f2h_sdram0_ADDRESS,
    input  wire [7:0]   f2h_sdram0_BURSTCOUNT,
    output wire         f2h_sdram0_WAITREQUEST,
    output wire [127:0] f2h_sdram0_READDATA,
    output wire         f2h_sdram0_READDATAVALID,
    input  wire         f2h_sdram0_READ,
    input  wire [127:0] f2h_sdram0_WRITEDATA,
    input  wire [15:0]  f2h_sdram0_BYTEENABLE,
    input  wire         f2h_sdram0_WRITE,
    input  wire         f2h_sdram0_clk,
    input  wire [28:0]  f2h_sdram1_ADDRESS,
    input  wire [7:0]   f2h_sdram1_BURSTCOUNT,
    output wire         f2h_sdram1_WAITREQUEST,
    output wire [63:0]  f2h_sdram1_READDATA,
    output wire         f2h_sdram1_READDATAVALID,
    input  wire         f2h_sdram1_READ,
    input  wire [63:0]  f2h_sdram1_WRITEDATA,
    input  wire [7:0]   f2h_sdram1_BYTEENABLE,
    input  wire         f2h_sdram1_WRITE,
    input  wire         f2h_sdram1_clk,
    input  wire [28:0]  f2h_sdram2_ADDRESS,
    input  wire [7:0]   f2h_sdram2_BURSTCOUNT,
    output wire         f2h_sdram2_WAITREQUEST,
    output wire [63:0]  f2h_sdram2_READDATA,
    output wire         f2h_sdram2_READDATAVALID,
    input  wire         f2h_sdram2_READ,
    input  wire [63:0]  f2h_sdram2_WRITEDATA,
    input  wire [7:0]   f2h_sdram2_BYTEENABLE,
    input  wire         f2h_sdram2_WRITE,
    input  wire         f2h_sdram2_clk,
    input  wire [31:0]  f2h_irq_p0,
    input  wire [31:0]  f2h_irq_p1,
    output wire         spim0_txd,
    input  wire         spim0_rxd,
    input  wire         spim0_ss_in_n,
    output wire         spim0_ssi_oe_n,
    output wire         spim0_ss_0_n,
    output wire         spim0_ss_1_n,
    output wire         spim0_ss_2_n,
    output wire         spim0_ss_3_n,
    output wire         spim0_sclk_out,
    input  wire         uart1_cts,
    input  wire         uart1_dsr,
    input  wire         uart1_dcd,
    input  wire         uart1_ri,
    output wire         uart1_dtr,
    output wire         uart1_rts,
    output wire         uart1_out1_n,
    output wire         uart1_out2_n,
    input  wire         uart1_rxd,
    output wire         uart1_txd,
    input  wire         i2c_emac0_scl,
    output wire         i2c_emac0_out_clk,
    output wire         i2c_emac0_out_data,
    input  wire         i2c_emac0_sda
);
    logic        uclk = 0;
    always #5.01 uclk = ~uclk;
    assign h2f_user0_clk = uclk;
    logic        rst_n = 1;
    assign h2f_rst_n = rst_n;
    logic [31:0] gp = 32'd0;                         // main's word: the bench writes it
    assign h2f_gp_out = gp;

    function automatic logic [31:0] picture(input longint unsigned byte_addr);
        longint unsigned h = (byte_addr >> 2) * 64'h9E3779B97F4A7C15;
        h ^= h >> 29; h *= 64'hBF58476D1CE4E5B9; h ^= h >> 32;
        return h[31:0];
    endfunction

    // port 0
    longint unsigned q0 [$];
    int     lat0 [$];
    int     t0 = 0;
    longint n_rd0 = 0;
    logic         v0 = 0;
    logic [127:0] d0 = 0;
    assign f2h_sdram0_WAITREQUEST = 1'b0;
    assign f2h_sdram0_READDATAVALID = v0;
    assign f2h_sdram0_READDATA = d0;
    always @(posedge f2h_sdram0_clk) begin
        t0 <= t0 + 1;
        if (f2h_sdram0_READ) begin
            n_rd0++;
            for (int i = 0; i < int'(f2h_sdram0_BURSTCOUNT); i++) begin
                q0.push_back((longint'(f2h_sdram0_ADDRESS) + longint'(i)) * 16);
                lat0.push_back(t0 + 8);
            end
        end
        v0 <= 0;
        if (q0.size() != 0 && lat0[0] <= t0) begin
            longint unsigned a = q0.pop_front();
            void'(lat0.pop_front());
            v0 <= 1;
            d0 <= {picture(a + 12), picture(a + 8), picture(a + 4), picture(a)};
        end
    end

    // port 1
    logic [63:0] mem1 [longint unsigned];
    longint unsigned q1 [$];
    longint unsigned wa1 = 0;
    int     wl1 = 0;
    longint n_rd1 = 0, n_wr1 = 0;
    logic        v1 = 0;
    logic [63:0] d1 = 0;
    assign f2h_sdram1_WAITREQUEST = 1'b0;
    assign f2h_sdram1_READDATAVALID = v1;
    assign f2h_sdram1_READDATA = d1;
    always @(posedge f2h_sdram1_clk) begin
        if (f2h_sdram1_READ) begin
            n_rd1++;
            for (int i = 0; i < int'(f2h_sdram1_BURSTCOUNT); i++) q1.push_back(longint'(f2h_sdram1_ADDRESS) + longint'(i));
        end
        if (f2h_sdram1_WRITE) begin
            n_wr1++;
            if (wl1 == 0) begin wa1 = longint'(f2h_sdram1_ADDRESS); wl1 = int'(f2h_sdram1_BURSTCOUNT); end
            begin
                logic [63:0] w = mem1.exists(wa1) ? mem1[wa1] : 64'd0;
                for (int b = 0; b < 8; b++) if (f2h_sdram1_BYTEENABLE[b]) w[b*8 +: 8] = f2h_sdram1_WRITEDATA[b*8 +: 8];
                mem1[wa1] = w;
            end
            wa1++; wl1--;
        end
        v1 <= 0;
        if (q1.size() != 0) begin
            longint unsigned a = q1.pop_front();
            v1 <= 1;
            d1 <= mem1.exists(a) ? mem1[a] : 64'd0;
        end
    end

    // port 2
    logic v2 = 0;
    longint n_rd2 = 0;
    assign f2h_sdram2_WAITREQUEST = 1'b0;
    assign f2h_sdram2_READDATAVALID = v2;
    assign f2h_sdram2_READDATA = 64'd0;
    always @(posedge f2h_sdram2_clk) begin
        v2 <= f2h_sdram2_READ;
        if (f2h_sdram2_READ) n_rd2++;
    end

    assign {spim0_txd, spim0_ssi_oe_n, spim0_ss_1_n, spim0_ss_2_n, spim0_ss_3_n, spim0_sclk_out} = 6'b011110;
    assign spim0_ss_0_n = 1'b1;
    assign {uart1_dtr, uart1_rts, uart1_out1_n, uart1_out2_n, uart1_txd} = 5'b11111;
    assign {i2c_emac0_out_clk, i2c_emac0_out_data} = 2'b00;
endmodule
