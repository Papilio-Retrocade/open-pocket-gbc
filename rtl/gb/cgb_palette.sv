// CGB background and object palettes. The snapshot engine borrows the CPU
// port while the core is paused. Scanout keeps its independent lookup port.
module cgb_palette (
    input             clk,
    input             clear,
    input       [6:0] cpu_addr,
    input       [7:0] cpu_data,
    input             cpu_write,
    output      [7:0] cpu_q,
    input       [5:0] pixel_addr,
    output     [14:0] pixel_q,
    input             snapshot_active,
    input       [6:0] snapshot_addr,
    input       [7:0] snapshot_data,
    input             snapshot_write,
    output reg  [7:0] snapshot_q
);
    // Retrocade port change: Gowin's RAM inference fails ("Not find source pin") on the two asynchronous read
    // ports of these arrays, so the 128 palette bytes are kept in flat registers instead (1024 flip-flops).
    reg [511:0] lo_f = 0, hi_f = 0;
    reg [63:0] valid_lo = 0, valid_hi = 0;
    wire [6:0] addr = snapshot_active ? snapshot_addr : cpu_addr;
    wire [7:0] data = snapshot_active ? snapshot_data : cpu_data;
    wire write = !clear && (snapshot_active ? snapshot_write : cpu_write);
    wire [5:0] word_addr = addr[6:1];
    wire [7:0] read_lo = valid_lo[word_addr] ? lo_f[{word_addr, 3'b000} +: 8] : 8'd0;
    wire [7:0] read_hi = valid_hi[word_addr] ? hi_f[{word_addr, 3'b000} +: 8] : 8'd0;

    always @(posedge clk) begin
        if (clear) begin
            valid_lo <= 0;
            valid_hi <= 0;
        end else if (write) begin
            if (addr[0]) begin
                valid_hi[word_addr] <= 1;
                hi_f[{word_addr, 3'b000} +: 8] <= data;
            end else begin
                valid_lo[word_addr] <= 1;
                lo_f[{word_addr, 3'b000} +: 8] <= data;
            end
        end
        snapshot_q <= cpu_q;
    end

    // Invalidate the stored bytes on cold reset without clearing the LUT RAM.
    // The CPU read port is registered (one clk later) to keep the read data off the asynchronous bus path.
    wire [7:0] cpu_q_c = clear ? 8'd0 : addr[0] ? read_hi : read_lo;
    reg  [7:0] cpu_q_r;
    always @(posedge clk) cpu_q_r <= cpu_q_c;
    assign cpu_q = cpu_q_r;
    assign pixel_q = {valid_hi[pixel_addr] && !clear ? hi_f[{pixel_addr, 3'b000} +: 7] : 7'd0,
                      valid_lo[pixel_addr] && !clear ? lo_f[{pixel_addr, 3'b000} +: 8] : 8'd0};
endmodule
