/*
    sysctrl_gb.v

    System control interface from/via the FPGA-Companion for the Game Boy core. Based on the sysctrl.v of
    snescore / NESTang (MiSTle, from MiSTeryNano by Till Harbaum, GPL-3.0). Changes for the Game Boy:
    core ID 0 and the menu XML (gb.xml, gzip, command 8) served from a ROM, as in NanoApple2, and the
    values the menu sets (command 4):
      R  reset (1) / run (0)        T  model: 0 auto, 1 Game Boy Color, 2 Game Boy
      F  fast boot                  W  swap A/B
      D  display: 0 sharp, 1 LCD grid, 2 scanlines
      P  DMG palette 0..5           C  GBC colours: 1 LCD corrected, 0 raw
*/

module sysctrl_gb (
  input		    clk,
  input		    reset,

  input		    data_in_strobe,
  input		    data_in_start,
  input [7:0]	    data_in,
  output reg [7:0]  data_out,

  // interrupt interface
  output	    int_out_n,
  input [7:0]	    int_in,
  output reg [7:0]  int_ack,

  // values set by the menu
  output reg	    system_reset,
  output reg [1:0]  sys_model,
  output reg	    fast_boot,
  output reg	    swap_ab,
  output reg [1:0]  disp_mode,
  output reg [2:0]  dmg_pal,
  output reg	    gbc_fix,
  output reg [1:0]  volume,      // audio gain: 0 = x1, 1 = x2, 2 = x4, 3 = x8

  input [1:0]	    buttons    // reset button of the board and the OSD combo
);

reg [3:0] state;
reg [7:0] command;
reg [7:0] id;

reg coldboot = 1'b1;
reg sys_int = 1'b1;

// registers to report button interrupts
reg [1:0] buttonsD, buttonsD2;
reg	  buttons_irq_enable;

// the system control interrupt or any other interrupt (sdc, ...) pulls the interrupt line to the MCU low
assign int_out_n = (int_in != 8'h00 || sys_int)?1'b0:1'b1;

// the menu XML, gzipped:  python tools/retrocade/mkxml.py rtl/retrocade/gb.xml rtl/retrocade/gb_xml.hex
reg [11:0] menu_rom_addr;
reg [7:0]  menu_rom_data;
reg [7:0]  gb_xml[2048];
initial $readmemh("rtl/retrocade/gb_xml.hex", gb_xml);
always @(posedge clk)
  menu_rom_data <= gb_xml[menu_rom_addr[10:0]];

always @(posedge clk) begin
   if(reset) begin
      state <= 4'd0;
      system_reset <= 1'b0;
      sys_model <= 2'd0;
      fast_boot <= 1'b0;
      swap_ab <= 1'b0;
      disp_mode <= 2'd0;
      dmg_pal <= 3'd1;
      gbc_fix <= 1'b1;
      volume <= 2'd2;

      buttons_irq_enable <= 1'b1;  // allow buttons irq
      int_ack <= 8'h00;
      coldboot <= 1'b1;      // reset is actually the power-on-reset
      sys_int <= 1'b1;       // coldboot interrupt
   end
   else
   begin
      //  bring button state into local clock domain
      buttonsD <= buttons;
      buttonsD2 <= buttonsD;

      int_ack <= 8'h00;

      // iack bit 0 acknowledges the coldboot notification
      if(int_ack[0]) sys_int <= 1'b0;

      // monitor buttons for changes and raise interrupt
      if(buttons_irq_enable) begin
        if(buttonsD2 != buttonsD) begin
            sys_int <= 1'b1;
            buttons_irq_enable <= 1'b0;
        end
      end

      if(data_in_strobe) begin
        if(data_in_start) begin
            state <= 4'd0;
            command <= data_in;
	    menu_rom_addr <= 12'h000;
            data_out <= 8'h00;
        end else begin
            if(state != 4'd15) state <= state + 4'd1;

            // CMD 0: status data
            if(command == 8'd0) begin
                if(state == 4'd0) data_out <= 8'h5c;   // \ magic marker to identify a valid
                if(state == 4'd1) data_out <= 8'h42;   // / FPGA core
                if(state == 4'd2) data_out <= 8'h00;   // core ID 0: the menu comes from the core (command 8)
            end

            // CMD 3: return button state
            if(command == 8'd3) begin
               data_out <= { 6'b000000, buttons };
	       // re-enable interrupt once state has been read
               buttons_irq_enable <= 1'b1;
            end

            // CMD 4: config values (set by the user via the OSD)
            if(command == 8'd4) begin
               // second byte can be any character which identifies the variable to set
               if(state == 4'd0) id <= data_in;

               if(state == 4'd1) begin
                  if(id == "R") system_reset <= data_in[0];
                  if(id == "T") sys_model <= data_in[1:0];
                  if(id == "F") fast_boot <= data_in[0];
                  if(id == "W") swap_ab <= data_in[0];
                  if(id == "D") disp_mode <= data_in[1:0];
                  if(id == "P") dmg_pal <= data_in[2:0];
                  if(id == "C") gbc_fix <= data_in[0];
                  if(id == "V") volume <= data_in[1:0];
               end
            end

            // CMD 5: interrupt control
            if(command == 8'd5) begin
                // second byte acknowleges the interrupts
                if(state == 4'd0) int_ack <= data_in;

	        // interrupt[0] notifies the MCU of a FPGA cold boot
                data_out <= { int_in[7:1], sys_int };
            end

            // CMD 6: read system interrupt source
            if(command == 8'd6) begin
                // bit[0]: coldboot flag, bit[2]: buttons state change has been detected
                data_out <= { 5'b0000, !buttons_irq_enable, 1'b0, coldboot };
                // reading the interrupt source acknowledges the coldboot notification
                if(state == 4'd0) coldboot <= 1'b0;
            end

            // CMD 8: read (menu) config
            if(command == 8'd8) begin
	       data_out <= menu_rom_data;
	       menu_rom_addr <= menu_rom_addr + 12'd1;
	    end
         end
      end
   end
end

endmodule
