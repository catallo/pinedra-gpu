# ip_gen.tcl - Intel's blocks beside the HPS component, for qsys-script: one system each
package require -exact qsys 16.1
proc one {name comp params} {
    create_system $name
    set_project_property DEVICE_FAMILY {Cyclone V}
    set_project_property DEVICE {5CSEBA6U23I7}
    add_instance u $comp
    foreach {p v} $params { set_instance_parameter_value u $p $v }
    foreach i [get_instance_interfaces u] {
        add_interface $i [get_instance_interface_property u $i CLASS_NAME] end
        set_interface_property $i EXPORT_OF u.$i
    }
    save_system $name.qsys
}
# the core's clocks: an integer PLL from 50 MHz, 100 MHz for the core, a quarter of it, 25 MHz,
# for its analog video, and twice it, 200 MHz, the core's clk_2x (doc/FRAMEWORK_INTERFACE.md
# section 22); all three without a phase shift, so that they stay edge on edge
one core_pll altera_pll {
    gui_device_speed_grade 7  gui_pll_mode {Integer-N PLL}  gui_reference_clock_frequency 50.0
    gui_number_of_clocks 3  gui_output_clock_frequency0 100.0  gui_output_clock_frequency1 25.0
    gui_output_clock_frequency2 200.0
    gui_phase_shift0 0  gui_phase_shift1 0  gui_phase_shift2 0
    gui_duty_cycle0 50  gui_duty_cycle1 50  gui_duty_cycle2 50
    gui_use_locked 1  gui_operation_mode direct
}
# the HDMI pixel clock: a fractional PLL from 50 MHz, 148.5 MHz to begin with, reconfigurable
one hdmi_pll altera_pll {
    gui_device_speed_grade 7  gui_pll_mode {Fractional-N PLL}  gui_reference_clock_frequency 50.0
    gui_number_of_clocks 1  gui_output_clock_frequency0 148.5  gui_en_reconf 1  gui_use_locked 1
    gui_operation_mode direct
}
# its reconfiguration block (waitrequest mode is chosen by its mode register's reset value)
one pll_cfg altera_pll_reconfig {}
# the audio clock: 24.576 MHz from 50 MHz
one audio_pll altera_pll {
    gui_device_speed_grade 7  gui_pll_mode {Fractional-N PLL}  gui_reference_clock_frequency 50.0
    gui_number_of_clocks 1  gui_output_clock_frequency0 24.576  gui_use_locked 1
    gui_operation_mode direct
}
# a clock multiplexer that changes over without a glitch: four inputs, of which 2 and 3 take PLL
# clocks; with its enable (registered on the falling edge), without which the generated block's
# own gating at a change-over is left out by Quartus
one clk_sel altclkctrl {
    NUMBER_OF_CLOCKS 4  USE_GLITCH_FREE_SWITCH_OVER_IMPLEMENTATION 1  GUI_USE_ENA 1  ENA_REGISTER_MODE 1
}
