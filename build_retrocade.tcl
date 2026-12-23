# Game Boy / Game Boy Color for the Papilio Retrocade (Tang Primer 20K module GW2A-LV18PG256C8/I7, ESP32-S3 FPGA-Companion)
# Usage, from the repo root:  gw_sh build_retrocade.tcl            (full core)
#                             RC_NO_CORE=1 gw_sh build_retrocade.tcl  (HDMI test pattern only, no Game Boy core)
set_device GW2A-LV18PG256C8/I7 -device_version C

foreach f {
  rtl/retrocade/gb_retrocade_top.sv
  rtl/gb_port/gb_stubs.v rtl/gb_port/gb_rams.sv
  rtl/gb/gb.v rtl/gb/video.v rtl/gb/cgb_palette.sv rtl/gb/sprites.v rtl/gb/sprites_extra.v
  rtl/gb/sprites_extra_store.v rtl/gb/timer.v rtl/gb/hdma.v rtl/gb/link.v rtl/gb/cart.v
  rtl/gb/mappers/mappers.v rtl/gb/mappers/mbc1.v rtl/gb/mappers/mbc2.v rtl/gb/mappers/mbc3.v
  rtl/gb/mappers/mbc5.v rtl/gb/mappers/mbc6.v rtl/gb/mappers/mbc7.v rtl/gb/mappers/mmm01.v
  rtl/gb/mappers/huc1.v rtl/gb/mappers/huc3.v rtl/gb/mappers/gb_camera.v rtl/gb/mappers/tama.v
  rtl/gb/mappers/rocket.sv rtl/gb/mappers/sachen.v rtl/gb/mappers/megaduck.v rtl/gb/mappers/misc.v
  rtl/hdmi/audio_clock_regeneration_packet.sv rtl/hdmi/audio_info_frame.sv
  rtl/hdmi/audio_sample_packet.sv rtl/hdmi/auxiliary_video_information_info_frame.sv
  rtl/hdmi/hdmi.sv rtl/hdmi/packet_assembler.sv rtl/hdmi/packet_picker.sv rtl/hdmi/serializer.sv
  rtl/hdmi/source_product_description_info_frame.sv rtl/hdmi/tmds_channel.sv
  rtl/sys/ce_gen.sv rtl/sys/fb_writer.sv rtl/sys/memsys.sv rtl/sys/audio_out.sv
  rtl/video/gb_color.sv
  rtl/retrocade/sdram16.sv rtl/retrocade/video_out_rc.sv
  rtl/retrocade/pll_hdmi_rc.v
  rtl/retrocade/companion_gb.v rtl/retrocade/gb_rom_feeder.sv rtl/retrocade/gb_save.sv
  rtl/retrocade/companion/mcu_spi.v rtl/retrocade/companion/sysctrl_gb.v rtl/retrocade/companion/hid.v
  rtl/retrocade/companion/osd_u8g2.v rtl/retrocade/companion/sd_card.v rtl/retrocade/companion/sd_rw.v
  rtl/retrocade/companion/sdcmd_ctrl.v rtl/retrocade/companion/sector_dpram.v
} { add_file -type verilog $f }

# clk_sys PLL; SDRAM_PHASE=<0..337, step 22.5> overrides the 180 degree SDRAM clock phase (PSDA_SEL = steps of 22.5 degrees)
if {[info exists ::env(SDRAM_PHASE)]} {
  set step [expr {int($::env(SDRAM_PHASE) / 22.5)}]
  set fh [open rtl/retrocade/pll_gb_rc.v r]; set pll [read $fh]; close $fh
  set code [string cat [expr {($step>>3)&1}] [expr {($step>>2)&1}] [expr {($step>>1)&1}] [expr {$step&1}]]
  set pll [string map [list {.PSDA_SEL("1011")} ".PSDA_SEL(\"$code\")"] $pll]
  file mkdir impl
  set fh [open impl/pll_gb_rc_phase.v w]; puts $fh $pll; close $fh
  add_file -type verilog impl/pll_gb_rc_phase.v
} else {
  add_file -type verilog rtl/retrocade/pll_gb_rc.v
}

# T80 (GBse) and gbc_snd: GHDL-generated Verilog netlists (RC_GHDL=1) or the original VHDL (order matters: packages first)
if {[info exists ::env(RC_GHDL)]} {
  foreach f {rtl/gen/GBse.v rtl/gen/gbc_snd.v} { add_file -type verilog $f }
} else {
  foreach f {
    rtl/gb/bus_savestates.vhd rtl/gb/reg_savestates.vhd
    rtl/gb/T80/T80_Pack.vhd rtl/gb/T80/T80_ALU.vhd rtl/gb/T80/T80_MCode.vhd rtl/gb/T80/T80_Reg.vhd
    rtl/gb/T80/T80.vhd rtl/gb/T80/GBse.vhd rtl/gb/gbc_snd.vhd
  } { add_file -type vhdl $f }
}

add_file -type cst rtl/retrocade/retrocade.cst
add_file -type sdc rtl/retrocade/retrocade.sdc

# build options go through a generated include file (gw_sh has no define option)

set fh [open rtl/retrocade/rc_options.vh w]
if {[info exists ::env(RC_NO_CORE)]} {
  puts $fh "`define RC_NO_CORE"
  set_option -output_base_name gb_retrocade_pattern
} else {
  puts $fh "// full core"
  if {[info exists ::env(RC_REAL_ID)]} { puts $fh "`define RC_REAL_ID $::env(RC_REAL_ID)" } else { puts $fh "`define RC_REAL_ID 0" }
  foreach v {RC_NO_GB RC_NO_CART RC_GB_NOLCD RC_C_GBC RC_C_FAST RC_C_JOY RC_GBC_Q RC_C_GBC1 RC_STUB_PAL RC_STUB_VRAM1 RC_STUB_WRAM RC_STUB_BOOT RC_PAL_NOCPU RC_PAL_NOPIX RC_STUBRAM_ALL RC_STUB_VRAM0 RC_STUB_OAM RC_VA_A RC_VA_B RC_VA_C RC_NOEXTRA RC_VW_A RC_VW_B RC_VA_CPU RC_VD_CPU RC_VV0 RC_DEBUG} { if {[info exists ::env($v)]} { puts $fh "`define $v" } }
  if {[info exists ::env(RC_NO_SAVE)]} { puts $fh "`define RC_NO_SAVE" }
  if {[info exists ::env(RC_RDCAP)]} { puts $fh "`define RC_RDCAP $::env(RC_RDCAP)" }
  set_option -output_base_name gb_retrocade
}
close $fh
set_option -synthesis_tool gowinsynthesis
set_option -top_module gb_retrocade_top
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
set_option -show_all_warn 1
set_option -print_all_synthesis_warning 1
if {[info exists ::env(RC_SYN_ONLY)]} { run syn } else { run all }
