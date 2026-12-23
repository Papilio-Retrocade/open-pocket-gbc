// HDMI video generator for the Retrocade port: 160x144 Game Boy picture at 3x on 720x480p, DMG palettes /
// GBC colour correction / LCD grid / scanlines (from open-pocket-gbc's video_out.sv), and FPGA-Companion's
// osd_u8g2 overlay (128x64 pixels, drawn 3x in the middle of the picture) instead of the RISC-V menu layers.
// Runs in the 27 MHz HDMI pixel clock domain. The RISC-V OSD RAM, the debug text and the 720p geometry of the
// original are gone.
module video_out_rc (
    input             clk,          // 27 MHz pixel clock
    input      [10:0] cx,           // from hdmi: current position
    input       [9:0] cy,
    output reg [23:0] rgb,

    // line fetch requests to the clk_sys domain
    output reg        line_req_tgl,
    output reg  [7:0] line_req_no,
    output reg        vs_tgl,

    // line buffer read port (written in clk_sys domain)
    output reg  [7:0] lb_addr,      // {line[0], pair[6:0]}
    input      [31:0] lb_q,

    // Companion OSD (osd_u8g2): coordinates in, enable and colour (BGR555) out
    output reg  [7:0] osd_x,
    output reg  [7:0] osd_y,
    input             osd_enable,
    input      [14:0] osd_color,

    // RC_DEBUG status bits (clk_sys domain, quasi static); all zero in a normal build
    input     [159:0] dbg_bits,
    input             dbg_on,

    // settings (quasi static, from the clk_sys domain)
    input             isGBC,
    input       [2:0] dmg_pal,
    input             gbc_raw,
    input       [1:0] disp_mode,    // 0 sharp, 1 grid, 2 scanlines
    input             osd_dim       // dim the game behind the OSD
);

// ------------------------------------------------------------ settings sync
reg [7:0] set_s1, set_s2;
always @(posedge clk) begin
    set_s1 <= {osd_dim, isGBC, dmg_pal, gbc_raw, disp_mode};
    set_s2 <= set_s1;
end
wire       s_dim   = set_s2[7];
wire       s_gbc   = set_s2[6];
wire [2:0] s_pal   = set_s2[5:3];
wire       s_raw   = set_s2[2];
wire [1:0] s_disp  = set_s2[1:0];

// ------------------------------------------------------------ geometry
localparam LAT = 6;                       // pipeline depth from position to rgb
localparam [10:0] GX0 = 11'd120;          // 3 x 160 = 480 wide, centred in 720
localparam  [9:0] GY0 = 10'd24;           // 3 x 144 = 432 high, centred in 480
localparam  [2:0] SMAX = 3'd2;
localparam [10:0] GW  = 11'd480;
localparam  [9:0] GH  = 10'd432;

// OSD: 128 x 64 pixels at 3x = 384 x 192, centred
localparam [10:0] OX0 = 11'd168;
localparam  [9:0] OY0 = 10'd144;
localparam [10:0] OW  = 11'd384;
localparam  [9:0] OH  = 10'd192;

// horizontal events in the blanking interval, last line of the frame
localparam [10:0] H_ROW  = 11'd730;
localparam [10:0] H_REQ  = 11'd740;
localparam [10:0] H_LINE = 11'd850;
localparam  [9:0] V_LAST = 10'd524;

// position being computed this cycle
wire [10:0] X = cx + LAT;
wire  [9:0] Y = cy;

// ---- per-line state, updated at the start of each line
reg [7:0] gb_row;     // GB line of current HDMI line
reg [2:0] sub_y;
reg       row_vis;
reg [5:0] osd_row;
reg [1:0] osd_suby;
reg       osd_rvis;

// line request logic runs for the *next* line
wire [9:0] Yn = (cy == V_LAST) ? 10'd0 : cy + 1'd1;
reg  [7:0] nrow;      // GB row of next line
reg  [2:0] nsub;

always @(posedge clk) begin
    if (cx == H_ROW) begin
        if (Yn == GY0) begin
            nrow <= 0; nsub <= 0;
        end else if (nsub == SMAX) begin
            nrow <= nrow + 1'd1; nsub <= 0;
        end else
            nsub <= nsub + 1'd1;
    end
    if (cx == H_REQ) begin
        // request GB line k+1 at the first sub-line of GB line k, line 0 three lines early
        if (Yn >= GY0 && Yn < GY0 + GH && nsub == 0 && nrow < 8'd143) begin
            line_req_no  <= nrow + 1'd1;
            line_req_tgl <= ~line_req_tgl;
        end
        if (Yn == GY0 - 10'd3) begin
            line_req_no  <= 8'd0;
            line_req_tgl <= ~line_req_tgl;
        end
        if (Yn == GY0 - 10'd10)
            vs_tgl <= ~vs_tgl;
    end
    if (cx == H_LINE) begin
        gb_row  <= nrow;
        sub_y   <= nsub;
        row_vis <= (Yn >= GY0) && (Yn < GY0 + GH);
        if (Yn == OY0) begin
            osd_row <= 0; osd_suby <= 0;
        end else if (osd_suby == 2'd2) begin
            osd_row <= osd_row + 1'd1; osd_suby <= 0;
        end else
            osd_suby <= osd_suby + 1'd1;
        osd_rvis <= (Yn >= OY0) && (Yn < OY0 + OH);
    end
end

// ---- per-pixel counters (stage 1)
reg [7:0] gb_col;
reg [2:0] sub_x;
reg       col_vis;
reg [6:0] osd_col;
reg [1:0] osd_subx;
reg       osd_cvis;
reg       osd_new;        // osd_x changed on this clock: osd_u8g2's data for it is valid only now

always @(posedge clk) begin
    if (X == GX0) begin
        gb_col <= 0; sub_x <= 0; col_vis <= 1;
    end else begin
        if (X == GX0 + GW) col_vis <= 0;
        if (sub_x == SMAX) begin sub_x <= 0; gb_col <= gb_col + 1'd1; end
        else sub_x <= sub_x + 1'd1;
    end
    osd_new <= 0;
    if (X == OX0) begin
        osd_col <= 0; osd_subx <= 0; osd_cvis <= 1; osd_new <= 1;
    end else begin
        if (X == OX0 + OW) osd_cvis <= 0;
        if (osd_subx == 2'd2) begin osd_col <= osd_col + 1'd1; osd_subx <= 0; osd_new <= 1; end
        else osd_subx <= osd_subx + 1'd1;
    end
    // osd_u8g2 wants x = 64..191 and y = 64..127 inside its box
    osd_x <= (osd_cvis & osd_rvis) ? 8'd64 + {1'b0, osd_col} : 8'd63;   // 63: the byte for x = 64 is fetched one pixel ahead
    osd_y <= 8'd64 + {2'b00, osd_row};
end

// the OSD value for a new osd_x is valid in the clock after osd_x changed (osd_new delayed by one)
reg osd_new_d, ovl_on;
reg [14:0] ovl_col;
always @(posedge clk) begin
    osd_new_d <= osd_new;
    if (osd_new_d) begin
        ovl_on  <= osd_enable;
        ovl_col <= osd_color;
    end
end

// stage 2: memory addresses
reg vis2, edge2, scan2;
reg sel_hi2;
always @(posedge clk) begin
    lb_addr  <= {gb_row[0], gb_col[7:1]};
    sel_hi2  <= gb_col[0];
    vis2     <= col_vis & row_vis;
    edge2    <= (sub_x == SMAX) | (sub_y == SMAX);
    scan2    <= (sub_y == SMAX);
end

// stage 2d: align companions with the registered line buffer output
reg vis2d, edge2d, scan2d, sel_hi2d;
always @(posedge clk) begin
    vis2d    <= vis2;
    edge2d   <= edge2;
    scan2d   <= scan2;
    sel_hi2d <= sel_hi2;
end

// stage 3: memory data available
reg vis3, edge3, scan3;
reg [14:0] pix3;
reg ovl_on3;
reg [14:0] ovl_col3;
always @(posedge clk) begin
    pix3   <= sel_hi2d ? lb_q[30:16] : lb_q[14:0];
    vis3   <= vis2d;
    edge3  <= edge2d;
    scan3  <= scan2d;
    ovl_on3  <= ovl_on;
    ovl_col3 <= ovl_col;
end

// stage 4: colour
wire [23:0] game_rgb;
gb_color u_color (.pix(pix3), .gbc(s_gbc), .pal(s_pal), .custom_palette(60'd0), .raw(s_raw), .rgb(game_rgb));

reg vis4, edge4, scan4;
reg [23:0] game4;
reg ovl_on4;
reg [14:0] ovl_col4;
always @(posedge clk) begin
    vis4  <= vis3;
    edge4 <= edge3;
    scan4 <= scan3;
    game4 <= game_rgb;
    ovl_on4  <= ovl_on3;
    ovl_col4 <= ovl_col3;
end

// stage 5: display mode, OSD compose
function automatic [23:0] scale34(input [23:0] c);   // x0.75
    scale34 = {c[23:16] - c[23:18], c[15:8] - c[15:10], c[7:0] - c[7:2]};
endfunction
function automatic [23:0] half(input [23:0] c);
    half = {1'b0, c[23:17], 1'b0, c[15:9], 1'b0, c[7:1]};
endfunction
function automatic [23:0] dim(input [23:0] c);       // x0.375
    dim = {2'b0, c[23:18], 2'b0, c[15:10], 2'b0, c[7:2]} + {3'b0, c[23:19], 3'b0, c[15:11], 3'b0, c[7:3]};
endfunction

localparam [23:0] BORDER = 24'h000000;

reg [23:0] g5c;
always @* begin
    if (!vis4) g5c = BORDER;
    else case (s_disp)
        2'd1:    g5c = !edge4 ? game4 : scale34(game4);     // LCD grid
        2'd2:    g5c = !scan4 ? game4 : half(game4);        // scanlines
        default: g5c = game4;
    endcase
end

// BGR555 overlay colour to RGB888
wire [23:0] ovl_rgb = {ovl_col4[4:0], 3'b0, ovl_col4[9:5], 3'b0, ovl_col4[14:10], 3'b0};

// RC_DEBUG status boxes: 14 rows x 8 boxes of 20 x 16 pixels at (4,4), pitch 24 x 20; green = 1, red = 0
reg [159:0] dbg_s1, dbg_s2;
always @(posedge clk) begin dbg_s1 <= dbg_bits; dbg_s2 <= dbg_s1; end
wire [10:0] dbg_xo  = cx - 11'd4;
wire  [9:0] dbg_yo  = cy - 10'd4;
wire  [2:0] dbg_col = 3'(dbg_xo / 11'd24);
wire  [4:0] dbg_rw  = 5'(dbg_yo / 10'd20);
wire        dbg_in  = (cx >= 11'd4) && (cx < 11'd196) && (dbg_xo % 11'd24) < 11'd20 &&
                      (cy >= 10'd4) && (cy < 10'd404) && (dbg_yo % 10'd20) < 10'd16 && dbg_rw < 4'd20;
wire  [7:0] dbg_ix  = {dbg_rw, 3'b000} + {5'b00000, dbg_col};
wire        dbg_val = dbg_s2[dbg_ix];

always @(posedge clk) begin
    if (dbg_on && dbg_in) rgb <= dbg_val ? 24'h00C800 : 24'hC80000;
    else if (ovl_on4) rgb <= ovl_rgb;
    else if (s_dim) rgb <= dim(g5c);
    else            rgb <= g5c;
end

endmodule
