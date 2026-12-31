// SDRAM controller for the Papilio Retrocade: 16-bit W9825G6KH (4 banks x 8K rows x 512 columns, 32 MB),
// replacing open-pocket-gbc's sdram_ctrl, which drives the 32-bit in-package SDRAM of the Tang Nano 20K.
// Same ports as sdram_ctrl (cart port, low priority port) plus a download port for the SD-card loader and
// the save copier. Runs in the Game Boy clk_sys domain (33.75 MHz); the chip clock is clk_sys shifted by
// 180 degrees (clk_sdram_p), so a command launched on a rising edge is sampled half a cycle later.
//
// Every access is a burst of two 16-bit words (mode register: burst length 2, CAS latency 2) with auto
// precharge. One 32-bit word of the low priority port is one burst. Cart (byte) and download (word)
// accesses use the first word of the burst and mask or ignore the second.
//
//   pin cycle p0 ACTIVE   p2 READ/WRITE (A10 = 1)   write data p2, p3   read data captured RD_CAPTURE cycles
//   after the READ command is queued. Next ACTIVE at p6 (reads) or p7 (writes: write recovery).
//
// Address map (byte addresses seen by the cart port; 16-bit word address wa = byte address / 2):
//   bank = wa[23:22], row = wa[21:9], column = wa[8:0]
//   cart ROM 0x000000-0x7FFFFF, cart RAM 0x800000-0x81FFFF, framebuffers 0xC00000 + (lp_addr * 4)
// Port priorities (as sdram_ctrl): 1. cart reads and writes; 2. refresh and the low priority ports, which
// only start while lp_block is low; the core drives lp_block in the cycles just before a cart strobe can occur.
module sdram16 #(
    parameter RD_CAPTURE = 2,      // index of the capture pipeline stage that samples the first word (2: three clk edges after the READ command is queued)
    parameter INIT_WAIT  = 7000,   // >200 us at 33.75 MHz
    parameter REFRESH_INTERVAL = 250, // 7.4 us (8192 rows in 64 ms)
    parameter [23:0] LP_BASE = 24'hC00000   // byte address of lp_addr 0
) (
    input             clk,
    input             resetn,          // hold low until the PLL is locked
    output reg        ready,

    // cart port (byte access)
    input             cart_rd_strobe,  // level; rising edge starts a read
    input             cart_wr_strobe,  // level; rising edge starts a write
    input      [23:0] cart_addr,       // byte address
    input       [7:0] cart_din,
    output reg  [7:0] cart_dout,
    output reg [31:0] dbg_cap,         // RC_DEBUG: byte captured from the SDRAM for cart addresses 0x104, 0x105, 0x106, 0x108

    // low priority port (32-bit word access, address relative to LP_BASE)
    input             lp_block,
    input             lp_req,          // hold until lp_ack
    output reg        lp_ack,          // one cycle: request accepted
    input             lp_we,
    input      [20:0] lp_addr,         // 32-bit word address
    input      [31:0] lp_wdata,
    input       [3:0] lp_be,
    output reg [31:0] lp_rdata,
    output reg        lp_rvalid,       // one cycle: lp_rdata valid for the last read

    // download / save port (16-bit word access at an even byte address), also gated by lp_block
    input             dl_req,          // hold until dl_ack
    output reg        dl_ack,          // one cycle: request accepted
    input             dl_we,
    input      [23:0] dl_addr,         // byte address (bit 0 ignored)
    input      [15:0] dl_wdata,
    input       [1:0] dl_be,
    output reg [15:0] dl_rdata,
    output reg        dl_rvalid,       // one cycle: dl_rdata valid for the last read

    // SDRAM pins
    output            O_sdram_clk,
    output            O_sdram_cke,
    output reg        O_sdram_cs_n,
    output reg        O_sdram_ras_n,
    output reg        O_sdram_cas_n,
    output reg        O_sdram_wen_n,
    output reg  [1:0] O_sdram_dqm,
    output reg [12:0] O_sdram_addr,
    output reg  [1:0] O_sdram_ba,
    inout      [15:0] IO_sdram_dq,

    input             clk_sdram_p      // clk @ 180 degrees
);

assign O_sdram_clk = clk_sdram_p;
assign O_sdram_cke = 1'b1;

localparam CMD_NOP       = 3'b111;
localparam CMD_ACTIVE    = 3'b011;
localparam CMD_READ      = 3'b101;
localparam CMD_WRITE     = 3'b100;
localparam CMD_PRECHARGE = 3'b010;
localparam CMD_REFRESH   = 3'b001;
localparam CMD_LOADMODE  = 3'b000;

// burst length 2, sequential, CAS latency 2, programmed write burst
localparam [12:0] MODE_REG = 13'b000_0_00_010_0_001;

reg [15:0] dq_out;
reg        dq_oe;
assign IO_sdram_dq = dq_oe ? dq_out : 16'bz;

task automatic cmd(input [2:0] c);
    {O_sdram_ras_n, O_sdram_cas_n, O_sdram_wen_n} <= c;
endtask

// ---------------------------------------------------------------- cart strobes
reg cart_rd_d, cart_wr_d;
reg cart_rd_pend, cart_wr_pend;
reg [23:0] cart_rd_addr, cart_wr_addr;
reg  [7:0] cart_wr_data;

// ---------------------------------------------------------------- refresh timer
reg [8:0] ref_cnt;
reg       ref_pend;

// ---------------------------------------------------------------- sequencer
localparam S_INIT = 0, S_IDLE = 1, S_ACCESS = 2;
reg  [1:0] state;
reg [13:0] init_cnt;
reg  [2:0] cyc;            // cycle within an access
reg        acc_we, acc_ref;
reg        acc_cart, acc_lp, acc_dl;
reg [23:0] acc_wa;         // 16-bit word address of the burst start
reg [31:0] acc_wdata;
reg  [3:0] acc_be;
reg        acc_lane;
reg  [2:0] last_cyc;       // last access cycle before returning to idle

wire [23:0] lp_wa = {2'b00, lp_addr[20:0], 1'b0} + (LP_BASE >> 1);

// read data capture pipeline: bit 0 = first-word capture strobe
reg [RD_CAPTURE+1:0] cap_cart, cap_lp, cap_dl;
reg        cap_lane [0:RD_CAPTURE+1];
reg [15:0] w0;

always @(posedge clk) begin
    if (!resetn) begin
        state        <= S_INIT;
        init_cnt     <= 0;
        ready        <= 0;
        O_sdram_cs_n <= 1;
        cmd(CMD_NOP);
        O_sdram_dqm  <= 2'b11;
        O_sdram_addr <= 0;
        O_sdram_ba   <= 0;
        dq_oe        <= 0;
        cart_rd_pend <= 0;
        cart_wr_pend <= 0;
        cart_rd_d    <= 1;
        cart_wr_d    <= 1;
        ref_cnt      <= 0;
        ref_pend     <= 0;
        lp_ack       <= 0;
        dl_ack       <= 0;
        cap_cart     <= 0;
        cap_lp       <= 0;
        cap_dl       <= 0;
    end else begin
        cmd(CMD_NOP);
        dq_oe  <= 0;
        lp_ack <= 0;
        dl_ack <= 0;

        // strobe edge detection; latch the address at the edge
        cart_rd_d <= cart_rd_strobe;
        cart_wr_d <= cart_wr_strobe;
        if (cart_rd_strobe & ~cart_rd_d) begin
            cart_rd_pend <= 1;
            cart_rd_addr <= cart_addr;
        end
        if (cart_wr_strobe & ~cart_wr_d) begin
            cart_wr_pend <= 1;
            cart_wr_addr <= cart_addr;
            cart_wr_data <= cart_din;
        end

        if (ref_cnt == REFRESH_INTERVAL - 1) begin
            ref_cnt  <= 0;
            ref_pend <= 1;
        end else
            ref_cnt <= ref_cnt + 1'd1;

        case (state)
        S_INIT: begin
            init_cnt     <= init_cnt + 1'd1;
            O_sdram_cs_n <= 0;
            case (init_cnt)
                INIT_WAIT:      begin cmd(CMD_PRECHARGE); O_sdram_addr <= 13'b0_0100_0000_0000; end
                INIT_WAIT + 4,
                INIT_WAIT + 12,
                INIT_WAIT + 20,
                INIT_WAIT + 28,
                INIT_WAIT + 36,
                INIT_WAIT + 44,
                INIT_WAIT + 52,
                INIT_WAIT + 60: cmd(CMD_REFRESH);
                INIT_WAIT + 68: begin cmd(CMD_LOADMODE); O_sdram_addr <= MODE_REG; O_sdram_ba <= 0; end
                INIT_WAIT + 72: begin state <= S_IDLE; ready <= 1; O_sdram_dqm <= 2'b00; end
                default: ;
            endcase
        end

        S_IDLE: begin
            acc_cart <= 0;
            acc_lp   <= 0;
            acc_dl   <= 0;
            acc_ref  <= 0;
            acc_we   <= 0;
            cyc      <= 0;
            if (cart_rd_pend | (cart_rd_strobe & ~cart_rd_d)) begin
                // read (also covers a strobe arriving this very cycle)
                logic [23:0] a;
                a = cart_rd_pend ? cart_rd_addr : cart_addr;
                cart_rd_pend <= 0;
                acc_cart  <= 1;
                acc_wa    <= {1'b0, a[23:1]};
                acc_lane  <= a[0];
                last_cyc  <= 3'd5;
                state     <= S_ACCESS;
                cmd(CMD_ACTIVE);
                O_sdram_ba   <= {1'b0, a[23]};
                O_sdram_addr <= a[22:10];
            end else if (cart_wr_pend) begin
                cart_wr_pend <= 0;
                acc_cart  <= 1;
                acc_we    <= 1;
                acc_wa    <= {1'b0, cart_wr_addr[23:1]};
                acc_wdata <= {4{cart_wr_data}};
                acc_be    <= cart_wr_addr[0] ? 4'b0010 : 4'b0001;   // byte lane of the first word; second word masked
                last_cyc  <= 3'd6;
                state     <= S_ACCESS;
                cmd(CMD_ACTIVE);
                O_sdram_ba   <= {1'b0, cart_wr_addr[23]};
                O_sdram_addr <= cart_wr_addr[22:10];
            end else if (ref_pend & ~lp_block) begin
                ref_pend <= 0;
                acc_ref  <= 1;
                last_cyc <= 3'd3;
                state    <= S_ACCESS;
                cmd(CMD_REFRESH);
            end else if (lp_req & ~lp_block) begin
                lp_ack    <= 1;
                acc_lp    <= 1;
                acc_we    <= lp_we;
                acc_wa    <= lp_wa;
                acc_wdata <= lp_wdata;
                acc_be    <= lp_be;
                last_cyc  <= lp_we ? 3'd6 : 3'd5;
                state     <= S_ACCESS;
                cmd(CMD_ACTIVE);
                O_sdram_ba   <= lp_wa[23:22];
                O_sdram_addr <= lp_wa[21:9];
            end else if (dl_req & ~lp_block) begin
                dl_ack    <= 1;
                acc_dl    <= 1;
                acc_we    <= dl_we;
                acc_wa    <= {1'b0, dl_addr[23:1]};
                acc_wdata <= {dl_wdata, dl_wdata};
                acc_be    <= {2'b00, dl_be};
                last_cyc  <= dl_we ? 3'd6 : 3'd5;
                state     <= S_ACCESS;
                cmd(CMD_ACTIVE);
                O_sdram_ba   <= {1'b0, dl_addr[23]};
                O_sdram_addr <= dl_addr[22:10];
            end
        end

        S_ACCESS: begin
            cyc <= cyc + 1'd1;
            if (cyc == 3'd1 && !acc_ref) begin
                // column command with auto precharge
                O_sdram_addr <= {2'b00, 1'b1, 1'b0, acc_wa[8:0]};      // A10 = 1
                if (acc_we) begin
                    cmd(CMD_WRITE);
                    dq_out      <= acc_wdata[15:0];
                    dq_oe       <= 1;
                    O_sdram_dqm <= ~acc_be[1:0];
                end else begin
                    cmd(CMD_READ);
                    O_sdram_dqm <= 2'b00;
                end
            end else if (cyc == 3'd2 && !acc_ref && acc_we) begin
                // second beat of the write burst
                dq_out      <= acc_wdata[31:16];
                dq_oe       <= 1;
                O_sdram_dqm <= acc_cart ? 2'b11 : acc_dl ? 2'b11 : ~acc_be[3:2];
            end else
                O_sdram_dqm <= 2'b00;
            if (cyc == last_cyc - 3'd1) state <= S_IDLE;
        end
        default: state <= S_INIT;
        endcase

        // capture pipeline (stage 0 is loaded in the cycle the READ command is queued)
        cap_cart <= {cap_cart[RD_CAPTURE:0], (state == S_ACCESS && cyc == 3'd1 && !acc_ref && !acc_we && acc_cart)};
        cap_lp   <= {cap_lp[RD_CAPTURE:0],   (state == S_ACCESS && cyc == 3'd1 && !acc_ref && !acc_we && acc_lp)};
        cap_dl   <= {cap_dl[RD_CAPTURE:0],   (state == S_ACCESS && cyc == 3'd1 && !acc_ref && !acc_we && acc_dl)};
        cap_lane[0] <= acc_lane;
        for (int i = 1; i <= RD_CAPTURE + 1; i++) cap_lane[i] <= cap_lane[i-1];
    end
end

// read data capture
always @(posedge clk) begin
    lp_rvalid <= 0;
    dl_rvalid <= 0;
    if (cap_cart[RD_CAPTURE]) begin
        cart_dout <= cap_lane[RD_CAPTURE] ? IO_sdram_dq[15:8] : IO_sdram_dq[7:0];
        case ({acc_wa[22:0], cap_lane[RD_CAPTURE]})
            24'h000104: dbg_cap[7:0]   <= cap_lane[RD_CAPTURE] ? IO_sdram_dq[15:8] : IO_sdram_dq[7:0];
            24'h000105: dbg_cap[15:8]  <= cap_lane[RD_CAPTURE] ? IO_sdram_dq[15:8] : IO_sdram_dq[7:0];
            24'h000106: dbg_cap[23:16] <= cap_lane[RD_CAPTURE] ? IO_sdram_dq[15:8] : IO_sdram_dq[7:0];
            24'h000108: dbg_cap[31:24] <= cap_lane[RD_CAPTURE] ? IO_sdram_dq[15:8] : IO_sdram_dq[7:0];
            default: ;
        endcase
    end
    if (cap_lp[RD_CAPTURE])
        w0 <= IO_sdram_dq;
    if (cap_lp[RD_CAPTURE+1]) begin
        lp_rdata  <= {IO_sdram_dq, w0};
        lp_rvalid <= 1;
    end
    if (cap_dl[RD_CAPTURE]) begin
        dl_rdata  <= IO_sdram_dq;
        dl_rvalid <= 1;
    end
end

endmodule
