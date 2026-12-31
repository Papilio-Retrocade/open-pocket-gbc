// Cartridge feeder: reads the whole mounted cartridge file from the SD card, 512 bytes at a time, and plays it
// into the MiSTer download interface (ioctl_wr / ioctl_addr / ioctl_dout, 16-bit words) that cart_top expects,
// so cart_top parses the header and the top writes the words into SDRAM, as on MiSTer. A word is only offered
// when word_ready says the previous one has reached the SDRAM. After the NES port's nes_rom_feeder.v.
module gb_rom_feeder (
    input             clk,
    input             resetn,

    // cartridge file on image index 0
    input             mounted,       // one clock pulse: a file was mounted (size 0 = ejected)
    input      [23:0] image_size,

    // SD card sector interface
    output reg        sd_rd,
    output reg [31:0] sd_sector,
    input             sd_busy,
    input             sd_done,
    input             sd_outen,
    input       [8:0] sd_outaddr,
    input       [7:0] sd_outdata,

    // MiSTer ioctl download
    output reg        ioctl_wr,      // one clock pulse per 16-bit word
    output reg [24:0] ioctl_addr,    // byte address of the word
    output reg [15:0] ioctl_dout,   // held stable from ioctl_wr until the next word is offered
    input             word_ready,    // the previous word has been stored (ioctl_wait low and the SDRAM write done)
    output reg        loading,       // high during the whole transfer; low after the last word was stored
    output reg        done_ok        // pulse when the file was transferred completely
);

localparam [2:0] S_IDLE = 3'd0, S_READ = 3'd1, S_SETUP = 3'd2, S_OFFER = 3'd3, S_GAP = 3'd4, S_FIN = 3'd5;
reg [2:0] state;

// one sector, written by the SD card at its own speed, drained as 16-bit words
reg [7:0] sb_even [0:255];
reg [7:0] sb_odd  [0:255];
always @(posedge clk) if (sd_outen && !sd_outaddr[0]) sb_even[sd_outaddr[8:1]] <= sd_outdata;
always @(posedge clk) if (sd_outen &&  sd_outaddr[0]) sb_odd [sd_outaddr[8:1]] <= sd_outdata;
reg [7:0] drain_addr;
reg [7:0] q_even, q_odd;
always @(posedge clk) begin
    q_even <= sb_even[drain_addr];
    q_odd  <= sb_odd[drain_addr];
end
wire [15:0] drain_word = {q_odd, q_even};

reg [23:0] bytes_left;      // bytes of the file not yet handed over
reg [7:0]  words_in_sec;    // words of this sector not yet handed over, minus one
reg [1:0]  wait_cnt;
reg        pend;
reg [23:0] pend_size;
reg [24:0] base;            // byte address of the sector being drained

always @(posedge clk) begin
    ioctl_wr <= 1'b0;
    done_ok  <= 1'b0;
    if (!resetn) begin
        state   <= S_IDLE;
        sd_rd   <= 1'b0;
        loading <= 1'b0;
        pend    <= 1'b0;
    end else begin
        if (sd_busy) sd_rd <= 1'b0;

        case (state)
        S_IDLE: ;

        // wait for the sector from the SD card
        S_READ:
            if (sd_done) begin
                drain_addr <= 8'd0;
                // words in this sector, minus one (an odd last byte still takes a word)
                words_in_sec <= (bytes_left > 24'd512) ? 8'd255 : (bytes_left[8:1] + bytes_left[0] - 8'd1);
                wait_cnt <= 2'd0;
                state <= S_SETUP;
            end

        // the sector buffer has a one clock read latency
        S_SETUP: begin
            wait_cnt <= wait_cnt + 2'd1;
            if (wait_cnt == 2'd2) state <= S_OFFER;
        end

        // offer the word once the other side is ready for it
        S_OFFER:
            if (word_ready) begin
                ioctl_wr   <= 1'b1;
                ioctl_addr <= base + {16'd0, drain_addr, 1'b0};
                // cart_top raises dn_write on a CPU clock enable, up to 8 clk_sys cycles after ioctl_wr, and the top
                // captures ioctl_dout then: the word must not change when the sector buffer steps on
                ioctl_dout <= drain_word;
                bytes_left <= (bytes_left > 24'd2) ? bytes_left - 24'd2 : 24'd0;
                wait_cnt   <= 2'd0;
                state      <= S_GAP;
            end

        // give the request time to show up in word_ready, then step on
        S_GAP: begin
            wait_cnt <= wait_cnt + 2'd1;
            if (wait_cnt == 2'd2) begin
                if (words_in_sec != 8'd0) begin
                    words_in_sec <= words_in_sec - 8'd1;
                    drain_addr   <= drain_addr + 8'd1;
                    wait_cnt     <= 2'd0;
                    state        <= S_SETUP;
                end else if (bytes_left != 24'd0) begin
                    sd_sector <= sd_sector + 32'd1;
                    base      <= base + 25'd512;
                    sd_rd     <= 1'b1;
                    state     <= S_READ;
                end else
                    state <= S_FIN;
            end
        end

        // the last word must be in the SDRAM before the core is let go
        S_FIN:
            if (word_ready) begin
                loading <= 1'b0;
                done_ok <= 1'b1;
                state   <= S_IDLE;
            end

        default: state <= S_IDLE;
        endcase

        // A cartridge was selected. An eject is reported as a mount with size 0: ignore it. A mount that arrives
        // while a file is still being transferred is remembered and started once the transfer has finished.
        if (mounted && image_size != 24'd0) begin
            pend      <= 1'b1;
            pend_size <= image_size;
        end
        if (pend && state == S_IDLE && !loading && !sd_rd && !sd_busy) begin
            pend       <= 1'b0;
            bytes_left <= pend_size;
            sd_sector  <= 32'd0;
            base       <= 25'd0;
            sd_rd      <= 1'b1;
            loading    <= 1'b1;
            state      <= S_READ;
        end
    end
end

endmodule
