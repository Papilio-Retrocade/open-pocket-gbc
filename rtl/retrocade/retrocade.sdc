// Papilio Retrocade, Game Boy: 27 MHz oscillator; clk_sys 33.75 MHz (27 * 5 / 4); HDMI 135 MHz serial (27 * 5), /5 = 27 MHz pixel.
create_clock -name sys_clk -period 37.037 -waveform {0 18.518} [get_ports {sys_clk}]
create_generated_clock -name clk_sys -source [get_ports {sys_clk}] -master_clock sys_clk -multiply_by 5 -divide_by 4 [get_nets {clk_sys}]
create_generated_clock -name hclk5 -source [get_ports {sys_clk}] -master_clock sys_clk -multiply_by 5 -divide_by 1 [get_nets {hclk5}]
create_generated_clock -name hclk -source [get_nets {hclk5}] -master_clock hclk5 -divide_by 5 [get_pins {u_div5/CLKOUT}]
create_clock -name mcu_clk -period 50 -waveform {0 25} [get_ports {mcu_clk}] -add
// the framebuffer line buffers, OSD and audio words cross between clk_sys and the pixel clock by design
set_clock_groups -asynchronous -group [get_clocks {sys_clk clk_sys}] -group [get_clocks {hclk hclk5}] -group [get_clocks {mcu_clk}]
