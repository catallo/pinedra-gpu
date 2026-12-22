// hps_ports.sv - The HPS as the FPGA sees it (doc/FRAMEWORK_INTERFACE.md section 13.1)
//
// Around Intel's generated block (fpga/own/ip/pnd_hps_fpga_interfaces.sv: the general-purpose
// words, the user clock, the resets, the three memory ports, the interrupts, and the I2C,
// SPI and UART that are routed into the FPGA). The instance below has to be called
// fpga_interfaces: Intel's constraints (fpga/own/ip/intel.sdc) find it by that name.
//
// The UART is not used: its receive line is held idle (1), its other inputs as they are today
// (CTS, DSR and carrier detect at 0).

module hps_ports (
    output logic         user_clk,                   // 100 MHz from the HPS's PLL
    output logic         h2f_rst_n,                  // the HPS is in reset (low)
    input  logic         cold_rst_n,                 // ask the HPS for a cold reset (low)

    input  logic [31:0]  gp_in,
    output logic [31:0]  gp_out,

    // port 0: video, 128 bits, addresses in words of 16 bytes
    input  logic         m0_clk,
    input  logic         m0_rd,
    input  logic [27:0]  m0_addr,
    input  logic [7:0]   m0_bcnt,
    output logic         m0_busy,
    output logic [127:0] m0_dout,
    output logic         m0_dout_ready,
    // port 1: the core, 64 bits, addresses in words of 8 bytes
    input  logic         m1_clk,
    input  logic         m1_rd, m1_we,
    input  logic [28:0]  m1_addr,
    input  logic [7:0]   m1_bcnt,
    input  logic [63:0]  m1_din,
    input  logic [7:0]   m1_be,
    output logic         m1_busy,
    output logic [63:0]  m1_dout,
    output logic         m1_dout_ready,
    // port 2: sound, 64 bits
    input  logic         m2_clk,
    input  logic         m2_rd,
    input  logic [28:0]  m2_addr,
    input  logic [7:0]   m2_bcnt,
    output logic         m2_busy,
    output logic [63:0]  m2_dout,
    output logic         m2_dout_ready,

    input  logic [1:0]   irq,                        // lines 0 and 1

    output logic         spi_clk, spi_mosi, spi_ss_n,
    input  logic         spi_miso,

    output logic         i2c_scl_low, i2c_sda_low,   // 1 pulls the line low
    input  logic         i2c_scl, i2c_sda
);
    pnd_hps_fpga_interfaces fpga_interfaces (
        .h2f_rst_n, .f2h_cold_rst_req_n(cold_rst_n), .h2f_user0_clk(user_clk),
        .h2f_gp_in(gp_in), .h2f_gp_out(gp_out),

        .f2h_sdram0_clk(m0_clk), .f2h_sdram0_ADDRESS(m0_addr), .f2h_sdram0_BURSTCOUNT(m0_bcnt),
        .f2h_sdram0_WAITREQUEST(m0_busy), .f2h_sdram0_READDATA(m0_dout), .f2h_sdram0_READDATAVALID(m0_dout_ready),
        .f2h_sdram0_READ(m0_rd), .f2h_sdram0_WRITEDATA(128'd0), .f2h_sdram0_BYTEENABLE(16'd0), .f2h_sdram0_WRITE(1'b0),

        .f2h_sdram1_clk(m1_clk), .f2h_sdram1_ADDRESS(m1_addr), .f2h_sdram1_BURSTCOUNT(m1_bcnt),
        .f2h_sdram1_WAITREQUEST(m1_busy), .f2h_sdram1_READDATA(m1_dout), .f2h_sdram1_READDATAVALID(m1_dout_ready),
        .f2h_sdram1_READ(m1_rd), .f2h_sdram1_WRITEDATA(m1_din), .f2h_sdram1_BYTEENABLE(m1_be), .f2h_sdram1_WRITE(m1_we),

        .f2h_sdram2_clk(m2_clk), .f2h_sdram2_ADDRESS(m2_addr), .f2h_sdram2_BURSTCOUNT(m2_bcnt),
        .f2h_sdram2_WAITREQUEST(m2_busy), .f2h_sdram2_READDATA(m2_dout), .f2h_sdram2_READDATAVALID(m2_dout_ready),
        .f2h_sdram2_READ(m2_rd), .f2h_sdram2_WRITEDATA(64'd0), .f2h_sdram2_BYTEENABLE(8'd0), .f2h_sdram2_WRITE(1'b0),

        .f2h_irq_p0({30'd0, irq}), .f2h_irq_p1(32'd0),

        .spim0_txd(spi_mosi), .spim0_rxd(spi_miso), .spim0_ss_in_n(1'b1), .spim0_ssi_oe_n(),
        .spim0_ss_0_n(spi_ss_n), .spim0_ss_1_n(), .spim0_ss_2_n(), .spim0_ss_3_n(), .spim0_sclk_out(spi_clk),

        .uart1_cts(1'b0), .uart1_dsr(1'b0), .uart1_dcd(1'b0), .uart1_ri(1'b1),
        .uart1_dtr(), .uart1_rts(), .uart1_out1_n(), .uart1_out2_n(), .uart1_rxd(1'b1), .uart1_txd(),

        .i2c_emac0_scl(i2c_scl), .i2c_emac0_out_clk(i2c_scl_low), .i2c_emac0_out_data(i2c_sda_low), .i2c_emac0_sda(i2c_sda)
    );
endmodule
