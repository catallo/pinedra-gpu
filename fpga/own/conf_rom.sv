// conf_rom.sv - The configuration string's ROM
// (doc/FRAMEWORK_INTERFACE.md section 7)
//
// 1024 bytes: the core's name and its OSD lines, ended by a zero byte, which main reads a
// character at a time (ctl_core.sv, command 0x14) and interprets by itself. The content is
// fpga/cfgstr.mif, made by fpga/mkconfstr.py from fpga/confstr/*.txt. It has to stay a memory
// block with that file as its content: fpga/build.sh makes every game's core from one compile
// by putting another string into it (quartus_cdb --update_mif).
//
// The data follows the address by two clocks (the block's address register, its data
// register).

module conf_rom #(
    parameter HEX = "cfgstr.hex"                     // simulation: the same bytes for $readmemh
) (
    input  logic       clk,
    input  logic [9:0] addr,
    output logic [7:0] q
);
`ifdef VERILATOR
    logic [7:0] mem [0:1023];
    logic [7:0] m;
    initial $readmemh(HEX, mem);
    always_ff @(posedge clk) begin
        m <= mem[addr];
        q <= m;
    end
`else
    altsyncram #(
        .operation_mode("ROM"),
        .width_a(8), .widthad_a(10), .numwords_a(1024),
        .init_file("cfgstr.mif"),
        .outdata_reg_a("CLOCK0"),
        .address_aclr_a("NONE"), .outdata_aclr_a("NONE"),
        .clock_enable_input_a("BYPASS"), .clock_enable_output_a("BYPASS"),
        .ram_block_type("M10K"),
        .intended_device_family("Cyclone V"),
        .lpm_type("altsyncram"),
        .lpm_hint("ENABLE_RUNTIME_MOD=NO")
    ) u_mem (
        .clock0(clk),
        .address_a(addr),
        .q_a(q)
    );
`endif
endmodule
