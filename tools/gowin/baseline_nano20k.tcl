# Baseline: the unchanged open-pocket-gbc design for the Tang Nano 20K, built with Gowin IDE (gw_sh)
# instead of yosys/nextpnr. T80 (GBse) and gbc_snd are read as the original VHDL, not the GHDL netlists.
# Usage, from the repo root:  gw_sh tools/gowin/baseline_nano20k.tcl
set_device GW2AR-LV18QN88C8/I7 -device_version C

foreach f {
  rtl/board/pll_gb.v rtl/board/pll_hdmi480.v
  rtl/gb_port/gb_stubs.v rtl/gb_port/gb_rams.sv
  rtl/gb/gb.v rtl/gb/video.v rtl/gb/cgb_palette.sv rtl/gb/sprites.v rtl/gb/sprites_extra.v
  rtl/gb/sprites_extra_store.v rtl/gb/timer.v rtl/gb/hdma.v rtl/gb/link.v rtl/gb/cart.v
  rtl/gb/mappers/mappers.v rtl/gb/mappers/mbc1.v rtl/gb/mappers/mbc2.v rtl/gb/mappers/mbc3.v
  rtl/gb/mappers/mbc5.v rtl/gb/mappers/mbc6.v rtl/gb/mappers/mbc7.v rtl/gb/mappers/mmm01.v
  rtl/gb/mappers/huc1.v rtl/gb/mappers/huc3.v rtl/gb/mappers/gb_camera.v rtl/gb/mappers/tama.v
  rtl/gb/mappers/rocket.sv rtl/gb/mappers/sachen.v rtl/gb/mappers/megaduck.v rtl/gb/mappers/misc.v
  rtl/io/dualshock_controller.v rtl/io/uart_pad.sv
  rtl/hdmi/audio_clock_regeneration_packet.sv rtl/hdmi/audio_info_frame.sv
  rtl/hdmi/audio_sample_packet.sv rtl/hdmi/auxiliary_video_information_info_frame.sv
  rtl/hdmi/hdmi.sv rtl/hdmi/packet_assembler.sv rtl/hdmi/packet_picker.sv rtl/hdmi/serializer.sv
  rtl/hdmi/source_product_description_info_frame.sv rtl/hdmi/tmds_channel.sv
  rtl/sys/ce_gen.sv rtl/sys/input_movie.sv rtl/sys/sdram_ctrl.sv rtl/sys/state_sdram.sv
  rtl/sys/state_cram.sv rtl/sys/fb_writer.sv rtl/sys/memsys.sv rtl/rv/femtorv32_quark.v
  rtl/sys/spi_byte.sv rtl/sys/spi_port.sv rtl/sys/scr_engine.sv rtl/sys/iosys.sv rtl/sys/audio_out.sv
  rtl/video/gb_color.sv rtl/video/lcd_st7735.sv rtl/video/video_out.sv rtl/top/gbc_top.sv
} { add_file -type verilog $f }

# original VHDL (order matters: packages first)
foreach f {
  rtl/gb/bus_savestates.vhd rtl/gb/reg_savestates.vhd
  rtl/gb/T80/T80_Pack.vhd rtl/gb/T80/T80_ALU.vhd rtl/gb/T80/T80_MCode.vhd rtl/gb/T80/T80_Reg.vhd
  rtl/gb/T80/T80.vhd rtl/gb/T80/GBse.vhd rtl/gb/gbc_snd.vhd
} { add_file -type vhdl $f }

add_file -type cst tools/gowin/baseline_nano20k.cst
add_file -type sdc tools/gowin/baseline_nano20k.sdc

set_option -output_base_name gbc_baseline
set_option -synthesis_tool gowinsynthesis
set_option -top_module gbc_top
set_option -verilog_std sysv2017
set_option -vhdl_std vhd2008
set_option -include_path {rtl/gb rtl/sys}
set_option -rw_check_on_ram 1
set_option -use_mspi_as_gpio 1
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
set_option -use_i2c_as_gpio 1
set_option -use_cpu_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -place_option 2
run all
