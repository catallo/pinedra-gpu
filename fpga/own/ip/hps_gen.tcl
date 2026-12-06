# hps_gen.tcl - The HPS component's FPGA-side interfaces, for Intel's qsys-script
# (doc/FRAMEWORK_INTERFACE.md section 13.1). See fpga/own/ip/README.md.
package require -exact qsys 16.1
create_system pnd
set_project_property DEVICE_FAMILY {Cyclone V}
set_project_property DEVICE {5CSEBA6U23I7}
add_instance hps altera_hps
# no AXI bridges, no events
set_instance_parameter_value hps {F2S_Width} {0}
set_instance_parameter_value hps {S2F_Width} {0}
set_instance_parameter_value hps {LWH2F_Enable} {false}
set_instance_parameter_value hps {MPU_EVENTS_Enable} {0}
# the two general-purpose words, the cold reset request, the 100 MHz user clock, the interrupts
set_instance_parameter_value hps {GP_Enable} {1}
set_instance_parameter_value hps {F2SCLK_COLDRST_Enable} {1}
set_instance_parameter_value hps {S2FCLK_USER0CLK_Enable} {1}
set_instance_parameter_value hps {S2FCLK_USER0CLK_FREQ} {100.0}
set_instance_parameter_value hps {F2SINTERRUPT_Enable} {1}
# three memory ports: video 128 bits, the core 64, audio 64
set_instance_parameter_value hps {F2SDRAM_Type} [list {Avalon-MM Bidirectional} {Avalon-MM Bidirectional} {Avalon-MM Bidirectional}]
set_instance_parameter_value hps {F2SDRAM_Width} {128 64 64}
# the HDMI transmitter's I2C, the audio ring's SPI, one UART: routed to the FPGA
set_instance_parameter_value hps {I2C2_PinMuxing} {FPGA}
set_instance_parameter_value hps {I2C2_Mode} {Full}
set_instance_parameter_value hps {SPIM0_PinMuxing} {FPGA}
set_instance_parameter_value hps {SPIM0_Mode} {Full}
set_instance_parameter_value hps {UART1_PinMuxing} {FPGA}
set_instance_parameter_value hps {UART1_Mode} {Full}
foreach i [get_instance_interfaces hps] {
    set c [get_instance_interface_property hps $i CLASS_NAME]
    add_interface $i $c end
    set_interface_property $i EXPORT_OF hps.$i
}
save_system pnd.qsys
