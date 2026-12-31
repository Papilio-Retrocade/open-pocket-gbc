//
// Game Boy interface to the FPGA Companion (ESP32-S3 on the Papilio Retrocade)
//
// Link modules from snescore / NESTang (mcu_spi, hid, osd_u8g2) and NanoApple2 (sd_card with several images),
// all from MiSTeryNano by Till Harbaum (GPL-3.0). The sysctrl is sysctrl_gb.v: core ID 0 and the gzipped menu XML.
// Image index 0 is the cartridge (.gb/.gbc), index 1 the save file (.sav). The cartridge and the save engines of
// the core read and write sectors through the sd_card interface exposed here.
//

module companion_gb (
    input         clk,
    input         resetn,

    // sd card
    output        sd_clk,
    inout         sd_cmd,
    inout [3:0]   sd_dat,

    // FPGA Companion
    input         mcu_din,
    output        mcu_dout,
    input         mcu_clk,
    input         mcu_ss,
    output        mcu_intn,

    // OSD video overlay
    input         osd_clk,
    output        osd_enable,
    input [7:0]   osd_x,
    input [7:0]   osd_y,
    output [14:0] osd_color,
    output        osd_active,

    input [1:0]   buttons,

    output [11:0] joy1_btns,
    output [11:0] joy2_btns,

    // values set by the menu
    output        system_reset,
    output [1:0]  sys_model,
    output        fast_boot,
    output        swap_ab,
    output [1:0]  disp_mode,
    output [2:0]  dmg_pal,
    output        gbc_fix,
    output  [1:0] volume,

    // sd card sector interface for the core
    output [7:0]  image_mounted,     // pulses: image N was mounted (or ejected, size 0)
    output [63:0] image_size,
    input [7:0]   rstart,
    input [7:0]   wstart,
    input [31:0]  rsector,
    output        rbusy,
    output        rdone,
    input [7:0]   inbyte,
    output        outen,
    output [8:0]  outaddr,
    output [7:0]  outbyte
);

wire mcu_clk_i = mcu_clk;

wire       mcu_data_strobe;
wire	   mcu_data_start;
wire [7:0] mcu_data_in;
wire [7:0] mcu_data_out;

wire       mcu_sys_strobe;
wire       mcu_hid_strobe;
wire       mcu_osd_strobe;
wire       mcu_sdc_strobe;

wire [7:0] sys_data_out;
wire [7:0] hid_data_out;
wire [7:0] osd_data_out = 8'h55;  // OSD actually has no data output
wire [7:0] sdc_data_out;

mcu_spi mcu (
  .clk(clk),
  .reset(!resetn),

  // SPI interface to FPGA Companion
  .spi_io_ss (mcu_ss),
  .spi_io_clk(mcu_clk_i),
  .spi_io_din(mcu_din),
  .spi_io_dout(mcu_dout),

  // byte wide data in/out to the submodules
  .mcu_sys_strobe(mcu_sys_strobe),
  .mcu_hid_strobe(mcu_hid_strobe),
  .mcu_osd_strobe(mcu_osd_strobe),
  .mcu_sdc_strobe(mcu_sdc_strobe),
  .mcu_start(mcu_data_start),
  .mcu_dout(mcu_data_out),
  .mcu_sys_din(sys_data_out),
  .mcu_hid_din(hid_data_out),
  .mcu_osd_din(osd_data_out),
  .mcu_sdc_din(sdc_data_out)
);

wire [7:0] int_ack;
wire sdc_iack = int_ack[3];
wire sdc_int;

hid hid (
  .clk(clk),
  .reset(!resetn),

  .data_in_strobe(mcu_hid_strobe),
  .data_in_start(mcu_data_start),
  .data_in(mcu_data_out),
  .data_out(hid_data_out),

  .buttons_order(1'b0),
  .joystick0(joy1_btns),
  .joystick1(joy2_btns)
);

// Companion (v2.2.12 and later) opens the menu itself on a 1 s Select+Start hold or the pad's Xbox/PS button, and
// passes Select and Start to the core: the instant Select+Start shortcut that used to be here would fight with that.

sysctrl_gb sysctrl (
        .clk(clk),
        .reset(!resetn),

        .data_in_strobe(mcu_sys_strobe),
        .data_in_start(mcu_data_start),
        .data_in(mcu_data_out),
        .data_out(sys_data_out),

        .int_out_n(mcu_intn),
        .int_in( { 4'b0000, sdc_int, 3'b000 }),
        .int_ack( int_ack ),

        .system_reset(system_reset),
        .sys_model(sys_model),
        .fast_boot(fast_boot),
        .swap_ab(swap_ab),
        .disp_mode(disp_mode),
        .dmg_pal(dmg_pal),
        .gbc_fix(gbc_fix),
        .volume(volume),

        .buttons( { buttons[1], buttons[0] } )
);

osd_u8g2 osd_u8g2 (
        .clk(clk),
        .reset(!resetn),

        .data_in_strobe(mcu_osd_strobe),
        .data_in_start(mcu_data_start),
        .data_in(mcu_data_out),

        // OSD video overlay
        .osd_clk(osd_clk),
        .osd_enable(osd_enable),
        .osd_x(osd_x),
        .osd_y(osd_y),
        .osd_color(osd_color),
        .osd_active(osd_active)
);

wire [2:0] rsrc;

sd_card #(
    .CLK_DIV(3'd1)                  // 33.75 MHz clock: SD clock 8.4 MHz
) sd_card (
    .rstn(resetn),                  // rstn active-low, 1:working, 0:reset
    .clk(clk),                      // clock

    // SD card signals
    .sdclk(sd_clk),
    .sdcmd(sd_cmd),
    .sddat(sd_dat),

    // mcu interface
    .data_strobe(mcu_sdc_strobe),
    .data_start(mcu_data_start),
    .data_out(sdc_data_out),
    .data_in(mcu_data_out),

    .irq(sdc_int),
    .iack(sdc_iack),

    .image_mounted(image_mounted),
    .image_size(image_size),

    // sector requests of the core
    .rstart(rstart),
    .wstart(wstart),
    .rsector(rsector),
    .rsrc(rsrc),
    .rbusy(rbusy),
    .rdone(rdone),

    .inbyte(inbyte),
    .outen(outen),
    .outaddr(outaddr),
    .outbyte(outbyte)
);

endmodule
