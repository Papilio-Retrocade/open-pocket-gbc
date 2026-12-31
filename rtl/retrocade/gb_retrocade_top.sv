// Game Boy / Game Boy Color for the Papilio Retrocade (Tang Primer 20K module GW2A-LV18PG256C8/I7 + ESP32-S3
// FPGA-Companion).
//
// The Game Boy core, the cartridge mappers, the framebuffer and the HDMI output are open-pocket-gbc's (LakoMoor,
// GPL-3.0; MiSTer Gameboy core by Sorgelig, Robert Peip and others). Everything around them is new for the Retrocade:
// pins, PLLs, a 16-bit SDRAM controller, the Companion link with the XML menu, the cartridge feeder from the SD card,
// the save engine, and the Companion OSD overlay. The RISC-V menu CPU, ST7735 LCD, DualShock, GPIO pads, USB-UART
// remote, cartridge reader, speaker, input movies and savestates are not part of this build.
//
// With no cartridge loaded the core is held in reset and a colour test pattern goes through the same framebuffer
// and HDMI path, so the SDRAM, video and HDMI can be checked before any ROM exists.
`include "rc_options.vh"
module gb_retrocade_top (
    input         sys_clk,          // 27 MHz
    input         s0_n,             // Key1, active low: reset

    // HDMI TX
    output        tmds_clk_p,
    output        tmds_clk_n,
    output  [2:0] tmds_d_p,
    output  [2:0] tmds_d_n,

    // MicroSD
    output        sdclk,
    inout         sdcmd,
    inout   [3:0] sddat,

    // FPGA Companion (ESP32-S3)
    input         mcu_din,
    output        mcu_dout,
    input         mcu_clk,
    input         mcu_ss,
    output        mcu_intn,

    // SDRAM, 16 bit W9825G6KH
    output        O_sdram_clk,
    output        O_sdram_cke,
    output        O_sdram_cs_n,
    output        O_sdram_cas_n,
    output        O_sdram_ras_n,
    output        O_sdram_wen_n,
    inout  [15:0] IO_sdram_dq,
    output [12:0] O_sdram_addr,
    output  [1:0] O_sdram_ba,
    output  [1:0] O_sdram_dqm
);

// ================================================================ clocks
wire hclk5, hclk, hdmi_lock;
pll_hdmi_rc u_pll_hdmi (.clock_in(sys_clk), .clock_out(hclk5), .locked(hdmi_lock));       // 135 MHz
CLKDIV #(.DIV_MODE(5)) u_div5 (.CLKOUT(hclk), .HCLKIN(hclk5), .RESETN(hdmi_lock), .CALIB(1'b0));  // 27 MHz

wire clk_sys, clk_sys_p, gb_lock;
pll_gb_rc u_pll_gb (.clock_in(sys_clk), .clk_sys(clk_sys), .clk_sys_p(clk_sys_p), .locked(gb_lock));  // 33.75 MHz

// ================================================================ resets
reg [7:0] por_cnt = 0;
reg       sys_rst = 1;
always @(posedge clk_sys) begin
    if (!gb_lock || !hdmi_lock || !s0_n) por_cnt <= 0;
    else if (por_cnt != 8'hFF) por_cnt <= por_cnt + 1'd1;
    sys_rst <= (por_cnt != 8'hFF);
end
wire sys_resetn = ~sys_rst;

reg [3:0] hrst_cnt = 0;
reg       hdmi_rst = 1;
always @(posedge hclk) begin
    if (!hdmi_lock) hrst_cnt <= 0;
    else if (hrst_cnt != 4'hF) hrst_cnt <= hrst_cnt + 1'd1;
    hdmi_rst <= (hrst_cnt != 4'hF);
end

// ================================================================ Companion link
wire [11:0] joy1, joy2;
wire        menu_reset;
wire  [1:0] sys_model, disp_mode;
wire  [2:0] dmg_pal;
wire        fast_boot, swap_ab, gbc_fix;
wire  [1:0] volume;
wire        osd_en, osd_active;
wire  [14:0] osd_color;
wire  [7:0] osd_x, osd_y;

wire  [7:0] sd_mounted;
wire [63:0] sd_img_size;
wire  [7:0] sd_rstart, sd_wstart;
wire [31:0] sd_rsector;
wire        sd_rbusy, sd_rdone, sd_outen;
wire  [8:0] sd_outaddr;
wire  [7:0] sd_outbyte, sd_inbyte;

companion_gb companion (
    .clk(clk_sys), .resetn(sys_resetn),
    .sd_clk(sdclk), .sd_cmd(sdcmd), .sd_dat(sddat),
    .mcu_din(mcu_din), .mcu_dout(mcu_dout), .mcu_clk(mcu_clk), .mcu_ss(mcu_ss), .mcu_intn(mcu_intn),
    .osd_clk(hclk), .osd_enable(osd_en), .osd_x(osd_x), .osd_y(osd_y), .osd_color(osd_color), .osd_active(osd_active),
    .buttons({1'b0, ~s0_n}),
    .joy1_btns(joy1), .joy2_btns(joy2),
    .system_reset(menu_reset), .sys_model(sys_model), .fast_boot(fast_boot), .swap_ab(swap_ab),
    .disp_mode(disp_mode), .dmg_pal(dmg_pal), .gbc_fix(gbc_fix), .volume(volume),
    .image_mounted(sd_mounted), .image_size(sd_img_size),
    .rstart(sd_rstart), .wstart(sd_wstart), .rsector(sd_rsector), .rbusy(sd_rbusy), .rdone(sd_rdone),
    .inbyte(sd_inbyte), .outen(sd_outen), .outaddr(sd_outaddr), .outbyte(sd_outbyte)
);

// ================================================================ cartridge feeder and save engine
wire        ioctl_wr, loading, feed_done;
wire [24:0] ioctl_addr;
wire [15:0] ioctl_dout;
wire        ioctl_wait, dn_write;
wire        fd_rd;
wire [31:0] fd_sector;

reg  fd_req;                       // pending SDRAM write of a downloaded word
reg  [23:0] fd_addr;
reg  [15:0] fd_data;
wire word_ready = ~ioctl_wait & ~fd_req;

gb_rom_feeder feeder (
    .clk(clk_sys), .resetn(sys_resetn),
    .mounted(sd_mounted[0]), .image_size(sd_img_size[23:0]),
    .sd_rd(fd_rd), .sd_sector(fd_sector), .sd_busy(sd_rbusy), .sd_done(sd_rdone),
    .sd_outen(sd_outen), .sd_outaddr(sd_outaddr), .sd_outdata(sd_outbyte),
    .ioctl_wr(ioctl_wr), .ioctl_addr(ioctl_addr), .ioctl_dout(ioctl_dout),
    .word_ready(word_ready), .loading(loading), .done_ok(feed_done)
);

// a cartridge was loaded completely; cleared when the next load starts
reg rom_present = 0;
always @(posedge clk_sys) begin
    if (sys_rst || loading) rom_present <= 0;
    else if (feed_done) rom_present <= 1;
end

wire        sv_busy, sv_active, sv_rd, sv_wr;
wire [31:0] sv_sector;
wire        sv_dl_req, sv_dl_we;
wire [23:0] sv_dl_addr;
wire [15:0] sv_dl_wdata;
wire  [1:0] sv_dl_be;
wire        has_save, cram_wr_ev;
wire [16:0] cram_addr_ev;

reg osd_active_d, menu_reset_d;
always @(posedge clk_sys) begin osd_active_d <= osd_active; menu_reset_d <= menu_reset; end
wire flush_req = (osd_active & ~osd_active_d) | (menu_reset & ~menu_reset_d);

wire dl_ack, dl_rvalid;
wire [15:0] dl_rdata;

`ifdef RC_NO_SAVE
assign sv_busy=0, sv_active=0, sv_rd=0, sv_wr=0, sv_sector=0, sv_dl_req=0, sv_dl_we=0, sv_dl_addr=0, sv_dl_wdata=0, sv_dl_be=0, sd_inbyte=0;
`else
gb_save save (
    .clk(clk_sys), .resetn(sys_resetn),
    .cart_mounted(sd_mounted[0]), .cart_loaded(feed_done),
    .sav_mounted(sd_mounted[1]), .sav_size(sd_img_size[23:0]),
    .has_save(has_save), .cram_wr(cram_wr_ev), .cram_addr(cram_addr_ev), .flush_req(flush_req),
    .busy(sv_busy), .active(sv_active),
    .sd_rd(sv_rd), .sd_wr(sv_wr), .sd_sector(sv_sector), .sd_busy(sd_rbusy), .sd_done(sd_rdone),
    .sd_outen(sd_outen), .sd_outaddr(sd_outaddr), .sd_outdata(sd_outbyte), .sd_inbyte(sd_inbyte),
    .dl_req(sv_dl_req), .dl_we(sv_dl_we), .dl_addr(sv_dl_addr), .dl_wdata(sv_dl_wdata), .dl_be(sv_dl_be),
    .dl_ack(dl_ack), .dl_rdata(dl_rdata), .dl_rvalid(dl_rvalid)
);
`endif

assign sd_rstart  = {6'd0, sv_rd, fd_rd};
assign sd_wstart  = {6'd0, sv_wr, 1'b0};
assign sd_rsector = sv_active ? sv_sector : fd_sector;

// downloaded words: write them to the SDRAM when cart_top says dn_write
reg dn_write_d;
always @(posedge clk_sys) begin
    dn_write_d <= dn_write;
    if (sys_rst) fd_req <= 0;
    else begin
        if (dn_write & ~dn_write_d) begin
            fd_req  <= 1;
            fd_addr <= ioctl_addr[23:0];
            fd_data <= ioctl_dout;
        end
        if (dl_ack && loading) fd_req <= 0;
    end
end

wire        dl_req_m  = loading ? fd_req : sv_dl_req;
wire        dl_we_m   = loading ? 1'b1   : sv_dl_we;
wire [23:0] dl_addr_m = loading ? fd_addr : sv_dl_addr;
wire [15:0] dl_wdata_m = loading ? fd_data : sv_dl_wdata;
wire  [1:0] dl_be_m   = loading ? 2'b11  : sv_dl_be;

// ================================================================ Game Boy
wire core_rst = menu_reset | sv_busy | ~rom_present | loading;
wire sdram_ready;
wire gb_reset = sys_rst | ~sdram_ready | core_rst;

wire ce, ce_n, ce_2x, paused;
ce_gen u_ce (
    .clk_sys(clk_sys), .pause(osd_active & ~gb_reset), .fast(1'b0), .slow(1'b0),
    .ce(ce), .ce_n(ce_n), .ce_2x(ce_2x), .paused(paused)
);

wire isGBC_game;
reg  isGBC = 0;
always @(posedge clk_sys) if (gb_reset) isGBC <= (sys_model == 2'd1) | ((sys_model == 2'd0) & isGBC_game);

// pads: both pads play player 1. Companion (v2.2.12 and later) sends, through hid.v: A -> joy[8], B -> joy[0],
// X -> joy[9], Y -> joy[1], View/Select -> joy[2], Menu/Start -> joy[3], D-pad right, left, down, up -> joy[7:4].
// Game Boy A and B follow the position on the Nintendo layout (A east, B south), so the Xbox B button is Game Boy A
// and the Xbox A button is Game Boy B; Y and X give the same buttons a second time. "Swap A/B" in the menu turns
// it round.
reg isGBC_q = 0;
always @(posedge clk_sys) isGBC_q <= isGBC;
wire [11:0] pad = joy1 | joy2;
wire a_btn = pad[0] | pad[1];      // Xbox B, Y
wire b_btn = pad[8] | pad[9];      // Xbox A, X
wire a_s   = swap_ab ? b_btn : a_btn;
wire b_s   = swap_ab ? a_btn : b_btn;
wire [7:0] live_joy = osd_active ? 8'd0 : {pad[5], pad[4], pad[6], pad[7], pad[3], pad[2], b_s, a_s};
wire  [1:0] joy_p54;
wire  [3:0] joy_dir     = ~live_joy[7:4] | {4{joy_p54[0]}};
wire  [3:0] joy_buttons = ~live_joy[3:0] | {4{joy_p54[1]}};
wire  [3:0] joy_din = joy_dir & joy_buttons;

wire [14:0] ext_bus_addr;
wire        ext_bus_a15, cart_rd, cart_wr, cart_oe, nCS, sdram_rd;
wire  [7:0] cart_do, cart_di;
wire [15:0] audio_l, audio_r;
wire        lcd_clkena, lcd_on, lcd_vsync;
wire [14:0] lcd_data;
wire  [1:0] lcd_data_gb, lcd_mode;
wire        speed, DMA_on;
wire  [7:0] cart_ram_size;
wire [63:0] ss_ext_din, ss_ext_dout;
wire  [9:0] ss_ext_adr;
wire        ss_ext_wren, ss_ext_rst;
wire  [3:0] audio_channels;
wire [22:0] mbc_addr;
wire        is_cram_addr, cram_rd, cram_wr;
wire [16:0] cram_addr;
wire  [7:0] sdram_cart_dout;
wire [31:0] dbg_cap;

`ifndef RC_NO_CORE
`ifdef RC_NO_GB
assign ext_bus_addr=0, ext_bus_a15=0, cart_rd=0, cart_wr=0, cart_di=0, nCS=1, sdram_rd=1, audio_l=0, audio_r=0, audio_channels=0,
       lcd_clkena=0, lcd_data=0, lcd_data_gb=0, lcd_mode=0, lcd_on=0, lcd_vsync=0, joy_p54=0, speed=0, DMA_on=0, ss_ext_din=0, ss_ext_adr=0, ss_ext_wren=0, ss_ext_rst=0;
`else
gb u_gb (
    .reset(gb_reset),
    .clk_sys(clk_sys), .ce(ce), .ce_n(ce_n), .ce_2x(ce_2x),
    .joystick(8'd0),
`ifdef RC_C_GBC
    .isGBC(1'b0),
`elsif RC_C_GBC1
    .isGBC(1'b1),
`elsif RC_GBC_Q
    .isGBC(isGBC_q),
`else
    .isGBC(isGBC),
`endif .real_cgb_boot(1'b0), .isSGB(1'b0), .extra_spr_en(1'b0),
    .ext_bus_addr(ext_bus_addr), .ext_bus_a15(ext_bus_a15),
    .cart_rd(cart_rd), .cart_wr(cart_wr), .cart_do(cart_do), .cart_di(cart_di), .cart_oe(cart_oe),
    .nCS(nCS), .PHI(), .sdram_rd(sdram_rd),
    .cgb_boot_download(1'b0), .dmg_boot_download(1'b0), .sgb_boot_download(1'b0),
    .ioctl_wr(1'b0), .ioctl_addr(25'd0), .ioctl_dout(16'd0),
    .boot_gba_en(1'b0),
`ifdef RC_C_FAST
    .fast_boot_en(1'b0),
`else
    .fast_boot_en(fast_boot),
`endif
    .audio_l(audio_l), .audio_r(audio_r), .audio_channels(audio_channels), .audio_no_pops(1'b0),
    .megaduck(1'b0),
    .lcd_clkena(lcd_clkena), .lcd_data(lcd_data), .lcd_data_gb(lcd_data_gb),
    .lcd_mode(lcd_mode), .lcd_on(lcd_on), .lcd_vsync(lcd_vsync),
    .joy_p54(joy_p54),
`ifdef RC_C_JOY
    .joy_din(4'hF),
`else
    .joy_din(joy_din),
`endif
    .speed(speed), .DMA_on(DMA_on),
    .gg_reset(1'b0), .gg_en(1'b0), .gg_code(129'd0), .gg_available(),
    .sc_int_clock2(), .serial_clk_in(1'b1), .serial_clk_out(), .serial_data_in(1'b1), .serial_data_out(),
    .increaseSSHeaderCount(1'b0), .cart_ram_size(cart_ram_size),
    .save_state(1'b0), .load_state(1'b0), .savestate_number(2'd0),
    .sleep_savestate(), .savestate_ovr(),
    .SaveStateExt_load(),
    .SaveStateExt_Din(ss_ext_din), .SaveStateExt_Adr(ss_ext_adr), .SaveStateExt_wren(ss_ext_wren),
    .SaveStateExt_rst(ss_ext_rst), .SaveStateExt_Dout(ss_ext_dout),
    .Savestate_CRAMAddr(), .Savestate_CRAMRdEn(), .Savestate_CRAMRWrEn(), .Savestate_CRAMWriteData(),
    .Savestate_CRAMReadData(16'd0), .savestate_sdram_busy(1'b0),
    .SAVE_out_Din(), .SAVE_out_Dout(64'd0), .SAVE_out_Adr(), .SAVE_out_rnw(), .SAVE_out_ena(),
    .SAVE_out_be(), .SAVE_out_done(1'b0),
    .rewind_on(1'b0), .rewind_active(1'b0)
);
`endif

reg ce_32k;
reg [9:0] ce_32k_div;
always @(posedge clk_sys) begin
    ce_32k_div <= ce_32k_div + 1'b1;
    ce_32k <= !ce_32k_div;
end

`ifdef RC_NO_CART
assign mbc_addr=0, is_cram_addr=0, cram_rd=0, cram_wr=0, cram_addr=0, dn_write=0, ioctl_wait=0, has_save=0, isGBC_game=0, cart_do=0, cart_oe=0, ss_ext_dout=0;
`else
cart_top u_cart (
    .reset(gb_reset),
    .clk_sys(clk_sys), .ce_cpu(ce), .ce_cpu2x(ce_2x), .speed(speed),
    .megaduck(1'b0), .duck_md0_mode(1'b0), .mapper_sel(3'd0),
    .cart_addr(ext_bus_addr), .cart_a15(ext_bus_a15), .cart_rd(cart_rd), .cart_wr(cart_wr),
    .cart_do(cart_do), .cart_di(cart_di), .cart_oe(cart_oe),
    .nCS(nCS),
    .mbc_addr(mbc_addr),
    .dn_write(dn_write), .cart_ready(),
    .is_cram_addr(is_cram_addr), .cram_rd(cram_rd), .cram_wr(cram_wr), .cram_bram_wr(), .cram_addr(cram_addr),
    .cart_download(loading),
    .ram_mask_file(), .ram_size(cart_ram_size), .has_save(has_save), .bram_save(),
    .isGBC_game(isGBC_game), .isSGB_game(),
    .ioctl_download(loading), .ioctl_wr(ioctl_wr), .ioctl_addr(ioctl_addr), .ioctl_dout(ioctl_dout), .ioctl_wait(ioctl_wait),
    .bk_wr(1'b0), .bk_rtc_wr(1'b0), .bk_addr(17'd0), .bk_data(16'd0), .bk_q(), .img_size(64'd0),
    .rom_di(sdram_cart_dout),
    .joystick_analog_0(16'd0),
    .ce_32k(ce_32k), .RTC_time(33'd0), .RTC_timestampOut(), .RTC_savedtimeOut(), .RTC_inuse(),
    .SaveStateExt_Din(ss_ext_din), .SaveStateExt_Adr(ss_ext_adr), .SaveStateExt_wren(ss_ext_wren),
    .SaveStateExt_rst(ss_ext_rst), .SaveStateExt_Dout(ss_ext_dout),
    .savestate_load(1'b0), .savestate_ovr(1'b0),
    .Savestate_CRAMAddr(20'd0), .Savestate_CRAMRWrEn(1'b0), .Savestate_CRAMWriteData(16'd0), .Savestate_CRAM_Q(),
    .rumbling()
);
`endif
`else
// no core: only the SDRAM, the Companion link and the video path (HDMI test build)
assign sdram_rd = 1'b1; assign dn_write = 1'b0; assign ioctl_wait = 1'b0; assign has_save = 1'b0;
assign lcd_clkena = 0; assign lcd_on = 0; assign lcd_vsync = 0; assign lcd_data = 0; assign lcd_mode = 0;
assign audio_l = 0; assign audio_r = 0; assign isGBC_game = 0; assign cram_wr = 0; assign is_cram_addr = 0;
assign mbc_addr = 0; assign cram_addr = 0; assign speed = 0; assign cart_di = 0;
`endif

assign cram_wr_ev   = cram_wr & ~gb_reset;
assign cram_addr_ev = cram_addr;

// ================================================================ SDRAM
wire        lp_req, lp_ack, lp_we, lp_rvalid;
wire [20:0] lp_addr;
wire [31:0] lp_wdata, lp_rdata;
wire  [3:0] lp_be;
wire        gb_running = ~gb_reset & ~paused;

`ifdef RC_RDCAP
sdram16 #(.RD_CAPTURE(`RC_RDCAP)) u_sdram (
`else
sdram16 u_sdram (
`endif
    .clk(clk_sys), .resetn(~sys_rst), .ready(sdram_ready),
    .cart_rd_strobe(sdram_rd & ~gb_reset), .cart_wr_strobe(cram_wr & ~gb_reset),
    .cart_addr(is_cram_addr ? (24'h800000 | {7'd0, cram_addr}) : {1'b0, mbc_addr}),
    .cart_din(cart_di), .cart_dout(sdram_cart_dout), .dbg_cap(dbg_cap),
    .lp_block(gb_running & ~sdram_rd),
    .lp_req(lp_req), .lp_ack(lp_ack), .lp_we(lp_we), .lp_addr(lp_addr),
    .lp_wdata(lp_wdata), .lp_be(lp_be), .lp_rdata(lp_rdata), .lp_rvalid(lp_rvalid),
    .dl_req(dl_req_m), .dl_ack(dl_ack), .dl_we(dl_we_m), .dl_addr(dl_addr_m), .dl_wdata(dl_wdata_m), .dl_be(dl_be_m),
    .dl_rdata(dl_rdata), .dl_rvalid(dl_rvalid),
    .O_sdram_clk(O_sdram_clk), .O_sdram_cke(O_sdram_cke), .O_sdram_cs_n(O_sdram_cs_n),
    .O_sdram_ras_n(O_sdram_ras_n), .O_sdram_cas_n(O_sdram_cas_n), .O_sdram_wen_n(O_sdram_wen_n),
    .O_sdram_dqm(O_sdram_dqm), .O_sdram_addr(O_sdram_addr), .O_sdram_ba(O_sdram_ba),
    .IO_sdram_dq(IO_sdram_dq), .clk_sdram_p(clk_sys_p)
);

// ================================================================ test pattern (no cartridge) or core picture
// 160 x 144 colour bars, grey ramp, 1-pixel columns and a white border, on the Game Boy LCD timing (456 x 154 ce).
reg [8:0] pt_x = 0, pt_y = 0;
always @(posedge clk_sys) if (ce) begin
    if (pt_x == 9'd455) begin pt_x <= 0; pt_y <= (pt_y == 9'd153) ? 9'd0 : pt_y + 1'd1; end
    else pt_x <= pt_x + 1'd1;
end
wire [8:0] pt_row = pt_y - 9'd1;                               // 0..143 on the visible lines
wire       pt_vis = (pt_y >= 9'd1) && (pt_y <= 9'd144);
wire [7:0] pt_xx  = pt_x[7:0];
wire [2:0] pt_bar = pt_xx < 8'd20 ? 3'd0 : pt_xx < 8'd40 ? 3'd1 : pt_xx < 8'd60 ? 3'd2 : pt_xx < 8'd80 ? 3'd3 :
                    pt_xx < 8'd100 ? 3'd4 : pt_xx < 8'd120 ? 3'd5 : pt_xx < 8'd140 ? 3'd6 : 3'd7;
wire [4:0] pt_grey = (({8'd0, pt_xx} * 16'd51) >> 8);
reg [14:0] pt_pix;
always @* begin
    if (pt_xx == 8'd0 || pt_xx == 8'd159 || pt_row == 9'd0 || pt_row == 9'd143) pt_pix = 15'h7FFF;
    else if (pt_row < 9'd96) begin
        case (pt_bar)           // {B, G, R}
            3'd0: pt_pix = {5'd31, 5'd31, 5'd31};
            3'd1: pt_pix = {5'd0,  5'd31, 5'd31};
            3'd2: pt_pix = {5'd31, 5'd31, 5'd0};
            3'd3: pt_pix = {5'd0,  5'd31, 5'd0};
            3'd4: pt_pix = {5'd31, 5'd0,  5'd31};
            3'd5: pt_pix = {5'd0,  5'd0,  5'd31};
            3'd6: pt_pix = {5'd31, 5'd0,  5'd0};
            default: pt_pix = 15'd0;
        endcase
    end
    else if (pt_row < 9'd128) pt_pix = {pt_grey, pt_grey, pt_grey};
    else pt_pix = pt_xx[0] ? 15'h7FFF : 15'd0;
end
wire pt_clkena = (pt_x < 9'd160) && pt_vis;
wire pt_vsync  = (pt_y == 9'd0);
wire [1:0] pt_mode = (pt_vis) ? 2'd0 : 2'd1;

`ifdef RC_GB_NOLCD
wire pat = 1'b1;
`else
wire pat = ~rom_present;
`endif
wire        f_clkena = pat ? pt_clkena : lcd_clkena;
wire [14:0] f_data   = pat ? pt_pix    : lcd_data;
wire  [1:0] f_mode   = pat ? pt_mode   : lcd_mode;
wire        f_on     = pat ? 1'b1      : lcd_on;
wire        f_vsync  = pat ? pt_vsync  : lcd_vsync;
wire        f_gbc    = pat ? 1'b1      : isGBC;
wire        fb_reset = sys_rst | ~sdram_ready | (rom_present & gb_reset);


// ================================================================ bring-up status boxes (RC_DEBUG)
// Six rows of eight boxes in the top left corner of the HDMI picture (green = 1, red = 0), the same idea as
// RETROCADE_DEBUG in the SNES port. "seen" boxes are sticky: rows 0-1 clear on a power-on reset, rows 2-5 each time
// the core leaves reset.
//  row 0 live:    gb_lock, hdmi_lock, sdram_ready, cart mounted, rom_present, core running, ce ticking, OSD closed
//  row 1 loading: loading seen, ioctl_wr seen, dn_write seen, feed_done seen, dl_ack seen, ROM word != 0 seen, != FF seen, no PANIC (reserved)
//  row 2 core:    cart_rd seen, nCS low seen, cart_wr seen, ROM bank > 1 seen, joypad polled seen, DMA seen, cart_do != 0 seen, cart_do != FF seen
//  row 3 lcd:     lcd_on seen, lcd_on live, lcd_clkena seen, lcd_vsync seen, lcd_data != white seen, lcd_data == black seen, mode 3 seen, mode 2 seen
//  row 4:         frame counter (lcd_vsync edges since the core left reset), bit 7 .. 0 left to right = bit 0 .. 7
//  row 5:         ext_bus_addr[14:7] each seen set (how far the CPU reached into the cartridge)
//  row 6: ROM byte read at $0143 (libbet: 80), row 7: at $014D (E4), row 8: at $0104 (CE)
//  row 9: last cart fetch address [7:0], row 10: {a15, address [14:8]}, row 11: last fetch data
//  row 12: cart fetch counter [19:12] (live), row 13: isGBC, speed, cram addr, save busy
`ifdef RC_DEBUG
localparam DBG_ON = 1'b1;
reg ce_seen = 0;
reg [127:0] dbg_q = 128'd0;
reg [19:0] dbg_rdcnt = 0;
reg [14:0] dbg_lastaddr = 0;
reg  [7:0] dbg_lastdata = 0;
reg        dbg_vs_d = 0;
reg [7:0]  dbg_frames = 0;
reg [3:0]  dbg_ceclk = 0;
always @(posedge clk_sys) begin
    dbg_vs_d <= lcd_vsync;
    if (sys_rst) begin
        dbg_q[15:8] <= 8'd0;
    end else begin
        if (loading)           dbg_q[8]  <= 1'b1;
        if (ioctl_wr)          dbg_q[9]  <= 1'b1;
        if (dn_write)          dbg_q[10] <= 1'b1;
        if (feed_done)         dbg_q[11] <= 1'b1;
        if (dl_ack)            dbg_q[12] <= 1'b1;
        if (dl_ack && loading && fd_data != 16'h0000) dbg_q[13] <= 1'b1;
        if (dl_ack && loading && fd_data != 16'hFFFF) dbg_q[14] <= 1'b1;
    end
    // live row 0
    dbg_q[0] <= gb_lock;
    dbg_q[1] <= hdmi_lock;
    dbg_q[2] <= sdram_ready;
    dbg_q[3] <= sd_mounted[0];
    dbg_q[4] <= rom_present;
    dbg_q[5] <= ~gb_reset;
    dbg_q[6] <= ce_seen;
    dbg_q[7] <= ~osd_active;
    if (gb_reset) begin
        dbg_q[47:16] <= 32'd0;
        dbg_q[127:48] <= 80'd0;
        dbg_frames <= 8'd0;
        dbg_rdcnt <= 20'd0;
    end else begin
        if (cart_rd)                                   dbg_q[16] <= 1'b1;
        if (~nCS)                                      dbg_q[17] <= 1'b1;
        if (cart_wr)                                   dbg_q[18] <= 1'b1;
        if (mbc_addr[22:14] > 9'd1)                    dbg_q[19] <= 1'b1;
        if (joy_p54 != 2'b11)                          dbg_q[20] <= 1'b1;
        if (DMA_on)                                    dbg_q[21] <= 1'b1;
        if (cart_rd && cart_do != 8'h00)               dbg_q[22] <= 1'b1;
        if (cart_rd && cart_do != 8'hFF)               dbg_q[23] <= 1'b1;
        if (lcd_on)                                    dbg_q[24] <= 1'b1;
        dbg_q[25] <= lcd_on;
        if (lcd_clkena)                                dbg_q[26] <= 1'b1;
        if (lcd_vsync)                                 dbg_q[27] <= 1'b1;
        if (lcd_clkena && lcd_data != 15'h7FFF)        dbg_q[28] <= 1'b1;
        if (lcd_clkena && lcd_data == 15'h0000)        dbg_q[29] <= 1'b1;
        if (lcd_mode == 2'd3)                          dbg_q[30] <= 1'b1;
        if (lcd_mode == 2'd2)                          dbg_q[31] <= 1'b1;
        if (cart_rd) begin
            dbg_rdcnt <= dbg_rdcnt + 1'd1;
            if (ext_bus_addr == 15'h0143 && !ext_bus_a15) dbg_q[55:48] <= cart_do;
            if (ext_bus_addr == 15'h0104 && !ext_bus_a15) dbg_q[63:56] <= cart_do;
            if (ce && ext_bus_addr == 15'h0104 && !ext_bus_a15) dbg_q[71:64] <= cart_do;
            if (ce && ext_bus_addr == 15'h0105 && !ext_bus_a15) dbg_q[79:72] <= cart_do;
            if (ce && ext_bus_addr == 15'h0106 && !ext_bus_a15) dbg_q[87:80] <= cart_do;
            dbg_lastaddr <= ext_bus_addr;
            dbg_lastdata <= cart_do;
        end
        dbg_q[95:88]   <= dbg_lastaddr[7:0];
        dbg_q[103:96]  <= {ext_bus_a15, dbg_lastaddr[14:8]};
        dbg_q[111:104] <= dbg_lastdata;
        dbg_q[119:112] <= dbg_rdcnt[19:12];
        dbg_q[120]     <= isGBC;
        dbg_q[121]     <= speed;
        dbg_q[122]     <= is_cram_addr;
        dbg_q[123]     <= sv_busy;
        if (lcd_vsync & ~dbg_vs_d) dbg_frames <= dbg_frames + 1'd1;
        dbg_q[39:32] <= dbg_frames;
        dbg_q[47:40] <= dbg_q[47:40] | ext_bus_addr[14:7];
    end
end
always @(posedge clk_sys) begin
    if (ce) dbg_ceclk <= dbg_ceclk + 1'd1;
    ce_seen <= dbg_ceclk[3];
end
wire [159:0] dbg_bits = {dbg_cap, dbg_q};
`else
localparam DBG_ON = 1'b0;
wire [159:0] dbg_bits = 160'd0;
`endif

// ================================================================ framebuffer
wire        vs_tgl, line_req_tgl;
wire  [7:0] line_req_no;
reg   [2:0] vs_sync;
always @(posedge clk_sys) vs_sync <= {vs_sync[1:0], vs_tgl};
wire vs_event = vs_sync[2] ^ vs_sync[1];

wire  [1:0] rd_buf;
wire        wq_empty, wq_pop;
wire [20:0] wq_addr;
wire [31:0] wq_data;
wire  [5:0] wq_level;

fb_writer #(.FB_BASE_W(21'd0)) u_fbw (
    .clk(clk_sys), .reset(fb_reset), .ce(ce), .isGBC(f_gbc),
    .lcd_clkena(f_clkena), .lcd_data(f_data), .lcd_mode(f_mode), .lcd_on(f_on), .lcd_vsync(f_vsync),
    .vs_event(vs_event), .rd_buf(rd_buf), .newest(),
    .wq_empty(wq_empty), .wq_addr(wq_addr), .wq_data(wq_data), .wq_level(wq_level), .wq_pop(wq_pop), .fb_en(1'b1),
    .px_we(), .px_first(), .px_data()
);

wire  [7:0] lb_raddr;
wire [31:0] lb_q;
memsys #(.FB_BASE_W(21'd0)) u_mem (
    .clk(clk_sys), .reset(sys_rst),
    .lp_req(lp_req), .lp_ack(lp_ack), .lp_we(lp_we), .lp_addr(lp_addr), .lp_wdata(lp_wdata),
    .lp_be(lp_be), .lp_rdata(lp_rdata), .lp_rvalid(lp_rvalid),
    .wq_empty(wq_empty), .wq_addr(wq_addr), .wq_data(wq_data), .wq_level(wq_level), .wq_pop(wq_pop),
    .rv_req(1'b0), .rv_we(1'b0), .rv_addr(21'd0), .rv_wdata(32'd0), .rv_be(4'd0), .rv_ack(), .rv_rvalid(),
    .line_req_tgl(line_req_tgl), .line_req_no(line_req_no), .rd_buf(rd_buf),
    .vclk(hclk), .lb_raddr(lb_raddr), .lb_q(lb_q)
);

// ================================================================ audio
wire        clk_audio;
wire [15:0] aud_l_raw, aud_r_raw;
audio_out u_audio (
    .clk(clk_sys), .ce(ce), .mute(gb_reset | paused),
    .in_l(audio_l), .in_r(audio_r), .stereo(2'd0), .volume(3'd4),
    .clk_audio(clk_audio), .out_l(aud_l_raw), .out_r(aud_r_raw), .smp(), .mono8()
);

// The Game Boy's output is quiet next to other cores: a menu gain (x1 .. x8) with clipping instead of wrap-around.
function automatic [15:0] boost(input [15:0] v, input [1:0] g);
    reg signed [18:0] w;
    begin
        w = $signed(v) <<< g;
        boost = (w > 19'sd32767) ? 16'sh7FFF : (w < -19'sd32768) ? 16'sh8000 : w[15:0];
    end
endfunction
wire [15:0] aud_l = boost(aud_l_raw, volume);
wire [15:0] aud_r = boost(aud_r_raw, volume);

// HDMI audio clock in the pixel domain (27 MHz / 562 = 48 kHz). Samples cross from clk_sys: accept a value
// only after it was stable for two clocks.
localparam [10:0] AUD_HALF = 11'd280;
reg [10:0] aud_div = 0;
reg        clk_audio_p = 0;
always @(posedge hclk) begin
    if (aud_div == AUD_HALF) begin aud_div <= 0; clk_audio_p <= ~clk_audio_p; end
    else aud_div <= aud_div + 1'd1;
end
reg [31:0] aud_s1, aud_s2, aud_hold;
always @(posedge hclk) begin
    aud_s1 <= {aud_l, aud_r};
    aud_s2 <= aud_s1;
    if (aud_s1 == aud_s2) aud_hold <= aud_s2;
end
reg [31:0] aud_a;
always @(posedge clk_audio_p) aud_a <= aud_hold;
logic [15:0] audio_word [1:0];
assign audio_word[0] = aud_a[31:16];
assign audio_word[1] = aud_a[15:0];

// ================================================================ video
wire  [9:0] cx_h, cy;
wire [23:0] rgb;
video_out_rc u_video (
    .clk(hclk), .cx({1'b0, cx_h}), .cy(cy), .rgb(rgb),
    .line_req_tgl(line_req_tgl), .line_req_no(line_req_no), .vs_tgl(vs_tgl),
    .lb_addr(lb_raddr), .lb_q(lb_q),
    .osd_x(osd_x), .osd_y(osd_y), .osd_enable(osd_en), .osd_color(osd_color),
    .dbg_bits(dbg_bits), .dbg_on(DBG_ON), .isGBC(f_gbc), .dmg_pal(dmg_pal), .gbc_raw(~gbc_fix), .disp_mode(disp_mode), .osd_dim(osd_active)
);

wire [2:0] tmds;
wire       tmds_clock;
hdmi #(
    .VIDEO_ID_CODE(2), .DVI_OUTPUT(0), .VIDEO_REFRESH_RATE(59.94),
    .AUDIO_RATE(48000), .AUDIO_BIT_WIDTH(16),
    .VENDOR_NAME({"OpenGBC", 8'd0}), .PRODUCT_DESCRIPTION({"Retrocade", 56'd0})
) u_hdmi (
    .clk_pixel_x5(hclk5), .clk_pixel(hclk), .clk_audio(clk_audio_p), .reset(hdmi_rst),
    .rgb(rgb), .audio_sample_word(audio_word),
    .tmds(tmds), .tmds_clock(tmds_clock),
    .cx(cx_h), .cy(cy),
    .frame_width(), .frame_height(), .screen_width(), .screen_height()
);

// Gowin pseudo-differential output buffers (LVCMOS33D pairs on the Tang Primer 20K module)
ELVDS_OBUF u_obuf [3:0] (.I({tmds_clock, tmds}), .O({tmds_clk_p, tmds_d_p}), .OB({tmds_clk_n, tmds_d_n}));

endmodule
