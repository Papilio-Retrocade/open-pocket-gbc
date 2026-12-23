// Cartridge RAM and the .sav file on image index 1.
//
//  * When a cartridge has been loaded: clear the cartridge RAM in SDRAM (so a game never sees the previous
//    game's saves), then, if a .sav was mounted after this cartridge, copy it into the cartridge RAM. The core
//    is held in reset (busy) meanwhile. Mounting a .sav while a game runs does the same and restarts the game.
//  * While a game runs: every cartridge RAM write marks its 512-byte sector dirty. Two seconds after the last
//    write, and when the OSD opens or Reset is chosen, the dirty sectors are read back from SDRAM and written
//    to the .sav file through sd_card's write path (the way the C64 and Atari ST disk writes work).
//
// The cartridge RAM lives at byte 0x800000 in SDRAM (up to 128 KB = 256 sectors). All of it is on clk_sys.
module gb_save #(
    parameter [31:0] IDLE_CYCLES = 32'd67_500_000   // 2 s at 33.75 MHz
) (
    input             clk,
    input             resetn,

    // events from the SD card interface
    input             cart_mounted,    // pulse: a new cartridge file was mounted (forget the old .sav)
    input             cart_loaded,     // pulse: the cartridge was transferred completely
    input             sav_mounted,     // pulse: a .sav was mounted on index 1 (size 0 = ejected)
    input      [23:0] sav_size,        // size of the .sav file in bytes

    // from the core
    input             has_save,        // battery backed RAM
    input             cram_wr,         // cartridge RAM write strobe
    input      [16:0] cram_addr,
    input             flush_req,       // pulse: OSD opened or Reset chosen

    output            busy,            // holds the core in reset
    output reg        active,          // a transfer with the SD card is running

    // SD card sector interface (index 1)
    output reg        sd_rd,
    output reg        sd_wr,
    output reg [31:0] sd_sector,
    input             sd_busy,
    input             sd_done,
    input             sd_outen,
    input       [8:0] sd_outaddr,
    input       [7:0] sd_outdata,
    output      [7:0] sd_inbyte,       // sector data to write, addressed by sd_outaddr

    // SDRAM download port
    output reg        dl_req,
    output reg        dl_we,
    output reg [23:0] dl_addr,
    output reg [15:0] dl_wdata,
    output reg  [1:0] dl_be,
    input             dl_ack,
    input      [15:0] dl_rdata,
    input             dl_rvalid
);

localparam [23:0] CRAM = 24'h800000;

// ---------------------------------------------------------------- sequencer state (declared first)
localparam [4:0] S_IDLE = 0, S_CLEAR = 1, S_CLEAR_W = 2,
                 S_LD_RD = 3, S_LD_WAIT = 4, S_LD_SETUP = 5, S_LD_WORD = 6, S_LD_WACK = 7,
                 S_FL_FIND = 8, S_FL_CLR = 9, S_FL_RD = 10, S_FL_RACK = 11, S_FL_RVAL = 12, S_FL_WR = 13, S_FL_WAIT = 14;
reg [4:0]  st;
reg [16:0] clr_cnt;
reg  [8:0] sec;                 // sector being loaded
reg  [8:0] fl_sec;
reg  [8:0] word;                // word within the sector (0..256)
reg  [1:0] wcnt;
reg        want_load;           // copy the .sav into the RAM after the clear
reg        busy_r;
reg        clr_all;             // pulse: forget all dirty sectors (after a load)
reg        sel_flush;

// ---------------------------------------------------------------- sector buffer (two 256 x 8 halves)
reg [7:0] sb_even [0:255];
reg [7:0] sb_odd  [0:255];
reg       sb_we_even, sb_we_odd;      // port B: from the SDRAM (flush)
reg [7:0] sb_waddr;
reg [7:0] sb_wdata_even, sb_wdata_odd;
reg [7:0] sb_raddr;                   // drain address (load)
reg [7:0] q_even, q_odd;
wire      rd_odd = sd_outaddr[0];
reg       rd_odd_q;
reg [7:0] wq_even, wq_odd;
always @(posedge clk) begin
    // writes: SD card read data (load) or the SDRAM words (flush)
    if (sd_outen && !sd_outaddr[0]) sb_even[sd_outaddr[8:1]] <= sd_outdata;
    else if (sb_we_even)            sb_even[sb_waddr] <= sb_wdata_even;
    if (sd_outen &&  sd_outaddr[0]) sb_odd[sd_outaddr[8:1]]  <= sd_outdata;
    else if (sb_we_odd)             sb_odd[sb_waddr] <= sb_wdata_odd;
    // read: the drain port (load) and the SD card write data (flush)
    q_even  <= sb_even[sel_flush ? sd_outaddr[8:1] : sb_raddr];
    q_odd   <= sb_odd [sel_flush ? sd_outaddr[8:1] : sb_raddr];
    rd_odd_q <= rd_odd;
end
assign sd_inbyte = rd_odd_q ? q_odd : q_even;

// ---------------------------------------------------------------- bookkeeping
reg [255:0] dirty;
reg  [8:0]  sav_sectors;            // sectors in the .sav (0..256)
reg         sav_valid;              // a .sav was mounted after the current cartridge
reg         game_on;                // a cartridge was loaded
reg  [31:0] idle_cnt;
reg         idle_hit;
reg         flush_pend;

wire dirty_any = |dirty;

// sectors in a file: size / 512 rounded up, at most 256 (128 KB)
wire [8:0] sav_sectors_new = (sav_size[23:9] >= 15'd256) ? 9'd256 : (sav_size[23:9] + (|sav_size[8:0])) ;

always @(posedge clk) begin
    if (!resetn) begin
        dirty <= 0; sav_valid <= 0; sav_sectors <= 0; game_on <= 0; idle_cnt <= 0; idle_hit <= 0; flush_pend <= 0;
    end else begin
        if (cart_mounted) begin sav_valid <= 0; game_on <= 0; end
        if (sav_mounted && sav_size != 24'd0) begin
            sav_valid   <= 1;
            sav_sectors <= sav_sectors_new;
        end
        if (sav_mounted && sav_size == 24'd0) sav_valid <= 0;
        if (cart_loaded) game_on <= 1;
        if (flush_req) flush_pend <= 1;

        if (cram_wr && game_on && has_save && sav_valid) begin
            if ({1'b0, cram_addr[16:9]} < sav_sectors) dirty[cram_addr[16:9]] <= 1;
            idle_cnt <= 0;
            idle_hit <= 0;
        end else if (dirty_any && !idle_hit) begin
            if (idle_cnt == IDLE_CYCLES) idle_hit <= 1; else idle_cnt <= idle_cnt + 1'd1;
        end

        // flush bookkeeping
        if (st == S_FL_CLR) dirty[fl_sec[7:0]] <= 0;
        if (clr_all) dirty <= 0;
        if (st == S_IDLE && !dirty_any) begin idle_hit <= 0; flush_pend <= 0; end
    end
end

// ---------------------------------------------------------------- sequencer
assign busy = busy_r;

always @(posedge clk) begin
    sb_we_even <= 0; sb_we_odd <= 0; clr_all <= 0;
    if (!resetn) begin
        st <= S_IDLE; busy_r <= 0; active <= 0; dl_req <= 0; sd_rd <= 0; sd_wr <= 0; sel_flush <= 0; want_load <= 0;
    end else begin
        if (dl_ack) dl_req <= 0;
        if (sd_busy) begin sd_rd <= 0; sd_wr <= 0; end

        case (st)
        S_IDLE: begin
            active <= 0;
            sel_flush <= 1;
            if (cart_loaded) begin
                busy_r <= 1; want_load <= sav_valid; clr_cnt <= 0; st <= S_CLEAR;
            end else if (sav_mounted && sav_size != 24'd0 && game_on) begin
                busy_r <= 1; want_load <= 1; clr_cnt <= 0; st <= S_CLEAR;
            end else if (game_on && has_save && sav_valid && dirty_any && (idle_hit || flush_pend)) begin
                active <= 1; fl_sec <= 0; st <= S_FL_FIND;
            end
        end

        // ---- clear the whole cartridge RAM (64 K words)
        S_CLEAR: begin
            active <= 1;
            dl_req <= 1; dl_we <= 1; dl_addr <= CRAM + {clr_cnt[15:0], 1'b0}; dl_wdata <= 16'd0; dl_be <= 2'b11;
            st <= S_CLEAR_W;
        end
        S_CLEAR_W:
            if (dl_ack) begin
                clr_cnt <= clr_cnt + 1'd1;
                if (clr_cnt[15:0] == 16'hFFFF) begin
                    sec <= 0;
                    if (want_load) begin sel_flush <= 0; st <= S_LD_RD; end
                    else begin busy_r <= 0; st <= S_IDLE; end
                end else
                    st <= S_CLEAR;
            end

        // ---- copy the .sav into the cartridge RAM, sector by sector
        S_LD_RD:
            if (sec >= sav_sectors) begin
                clr_all <= 1;
                busy_r <= 0; st <= S_IDLE;
            end else begin
                sd_sector <= {23'd0, sec}; sd_rd <= 1; st <= S_LD_WAIT;
            end
        S_LD_WAIT:
            if (sd_done) begin sb_raddr <= 0; word <= 0; wcnt <= 0; st <= S_LD_SETUP; end
        S_LD_SETUP: begin
            wcnt <= wcnt + 1'd1;
            if (wcnt == 2'd2) st <= S_LD_WORD;
        end
        S_LD_WORD: begin
            dl_req <= 1; dl_we <= 1; dl_addr <= CRAM + {sec[7:0], word[7:0], 1'b0}; dl_wdata <= {q_odd, q_even}; dl_be <= 2'b11;
            st <= S_LD_WACK;
        end
        S_LD_WACK:
            if (dl_ack) begin
                if (word[7:0] == 8'd255) begin sec <= sec + 1'd1; st <= S_LD_RD; end
                else begin word <= word + 1'd1; sb_raddr <= sb_raddr + 1'd1; wcnt <= 0; st <= S_LD_SETUP; end
            end

        // ---- write dirty sectors back
        S_FL_FIND: begin
            if (fl_sec >= 9'd256) st <= S_IDLE;
            else if (dirty[fl_sec[7:0]]) begin word <= 0; st <= S_FL_CLR; end
            else fl_sec <= fl_sec + 1'd1;
        end
        S_FL_CLR: st <= S_FL_RD;                         // dirty bit cleared by the block above
        S_FL_RD: begin
            dl_req <= 1; dl_we <= 0; dl_addr <= CRAM + {fl_sec[7:0], word[7:0], 1'b0}; dl_be <= 2'b11;
            st <= S_FL_RACK;
        end
        S_FL_RACK: if (dl_ack) st <= S_FL_RVAL;
        S_FL_RVAL:
            if (dl_rvalid) begin
                sb_waddr <= word[7:0]; sb_wdata_even <= dl_rdata[7:0]; sb_wdata_odd <= dl_rdata[15:8];
                sb_we_even <= 1; sb_we_odd <= 1;
                if (word[7:0] == 8'd255) begin st <= S_FL_WR; end
                else begin word <= word + 1'd1; st <= S_FL_RD; end
            end
        S_FL_WR: begin
            sd_sector <= {23'd0, fl_sec}; sd_wr <= 1; st <= S_FL_WAIT;
        end
        S_FL_WAIT:
            if (sd_done) begin fl_sec <= fl_sec + 1'd1; st <= S_FL_FIND; end

        default: st <= S_IDLE;
        endcase
    end
end

endmodule
