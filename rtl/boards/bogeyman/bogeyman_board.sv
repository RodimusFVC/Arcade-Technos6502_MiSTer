//============================================================================
//  bogeyman_board.sv - Bogey Manor (Technos Japan 1985, Data East designed hardware)
//  Copyright (C) 2026 Rodimus
//
//  Based on MAME technos/bogeyman.cpp (Bryan McPhail, BSD-3-Clause)
//  48 MHz clock: pixel 6 MHz (/8), M6502 1.5 MHz (/32), PSGs 1.5 MHz (/32).
//  Raster 384 x 272, visible 256 x 240 (lines 8-247), 16 IRQs per frame (lines 8, 24 ... 248, each held until the CPU
//  fetches the IRQ vector).
//  Pools: t65_0 main CPU, ay8910_0 / 1 PSGs, RAM blocks 0 (work, port B = hiscore), 1 (sprites, port B = sprite
//  engine), 2 (fg video + colour, port B = video), 3 (bg video + colour, port B = video), 5 (sprite line buffer:
//  port A = engine, port B = display read + clear). rom0 = tile fetch, rom1 = CPU (one slot per CPU cycle) + sprite
//  engine, prom = colour PROMs.
//  Flip: the game's flip bit and CRT Flip both mirror the whole picture about the visible area (x -> 255 - x,
//  y -> 255 - y here, tiles and sprites alike), so the board renders game space and reads it mirrored.
//============================================================================

module bogeyman_board
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,
    output logic        ce_pix,

    input  logic [47:0] in_ports,

    output chip_pool_pkg::t65_i_t       t65_0_i,
    input  chip_pool_pkg::t65_o_t       t65_0_o,
    output chip_pool_pkg::ay8910_i_t    ay8910_0_i,
    input  chip_pool_pkg::ay8910_o_t    ay8910_0_o,
    output chip_pool_pkg::ay8910_i_t    ay8910_1_i,
    input  chip_pool_pkg::ay8910_o_t    ay8910_1_o,

    output logic [17:0] rom0_a,
    input  logic  [7:0] rom0_d,
    output logic [17:0] rom1_a,
    input  logic  [7:0] rom1_d,
    output logic  [8:0] prom_a,
    input  logic  [7:0] prom_d,

    output ram_pool_pkg::pram_i_t [5:0] pr_i,
    input  ram_pool_pkg::pram_o_t [5:0] pr_o,

    input  logic        crt_flip,
    input  logic  [3:0] h_adj,
    input  logic  [3:0] v_adj,

    output logic  [7:0] video_r,
    output logic  [7:0] video_g,
    output logic  [7:0] video_b,
    output logic        video_hs,
    output logic        video_vs,
    output logic        video_hblank,
    output logic        video_vblank,

    output logic signed [15:0] audio,

    input  logic [15:0] hs_address,
    input  logic  [7:0] hs_data_in,
    output logic  [7:0] hs_data_out,
    input  logic        hs_write
);

// index-0 bases of the board's regions (tools/gen_mra.py REGION_OVERRIDE bogeyman)
localparam logic [17:0] CH_BASE = 18'h0C000;   // chars   (0xB000)
localparam logic [17:0] SP_BASE = 18'h17000;   // sprites (0xC000)
localparam logic [17:0] TI_BASE = 18'h23000;   // tiles   (0xF000)

/////////////////////////////  Clock enables  /////////////////////////////

logic [4:0] div;
always_ff @(posedge clk) div <= div + 5'd1;

wire [2:0] ph      = div[2:0];
wire       ce_px   = ph == 3'd7;               // last clk of a pixel: raster counters step
wire       cpu_ce  = div == 5'd31 && !pause;   // M6502 cycle (T65 Enable)
wire       cpu_rom = div == 5'd29;             // rom1 slot for the CPU (data latched at 30)
wire       psg_ce  = div == 5'd15 && !pause;   // PSG clock 1.5 MHz

assign ce_pix = ce_px;

/////////////////////////////  Raster  /////////////////////////////

logic [8:0] hc, vc;
always_ff @(posedge clk) begin
    if (ce_px) begin
        if (hc == 9'd383) begin
            hc <= 9'd0;
            vc <= (vc == 9'd271) ? 9'd0 : vc + 9'd1;
        end else begin
            hc <= hc + 9'd1;
        end
    end
end

wire h_vis  = hc < 9'd256;
wire v_vis  = vc >= 9'd8 && vc < 9'd248;
wire vblank = !v_vis;                          // P2 bit 7: vblank = outside the visible area

wire [8:0] hs_at = 9'd304 + {{5{h_adj[3]}}, h_adj};
wire [8:0] vs_at = 9'd258 + {{5{v_adj[3]}}, v_adj};

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] a  = t65_0_o.a;
wire  [7:0] do_ = t65_0_o.dout;
wire        rd = t65_0_o.rw;
wire        cpu_we = cpu_ce && !rd;

wire sel_ram  = a < 16'h1800;
wire sel_fg   = a[15:11] == 5'b00011;          // 1800-1FFF video (1800-1BFF) + colour (1C00-1FFF)
wire sel_bg   = a[15:9]  == 7'b0010000;        // 2000-21FF video (2000-20FF) + colour (2100-21FF)
wire sel_spr  = a[15:10] == 6'b001010;         // 2800-2BFF
wire sel_pal  = a[15:4]  == 12'h300;           // 3000-300F
wire sel_io   = a[15:2]  == 14'h0E00;          // 3800-3803
wire sel_rom  = a[15:14] != 2'b00;             // 4000-FFFF

logic [7:0] palram [0:15];
logic [7:0] cpu_rom_q;
logic       flip, irq, colbank;
logic [7:0] psg_latch, last_ctl;

always_ff @(posedge clk) if (div == 5'd30) cpu_rom_q <= rom1_d;

wire [7:0] p1   = in_ports[7:0];
wire [7:0] p2   = {vblank, in_ports[14:8]};
wire [7:0] dsw1 = in_ports[23:16];
wire [7:0] dsw2 = in_ports[31:24];

logic [7:0] cpu_di;
always_comb begin
    cpu_di = 8'h00;
    if (sel_rom)      cpu_di = cpu_rom_q;
    else if (sel_ram) cpu_di = pr_o[0].a_q;
    else if (sel_fg)  cpu_di = pr_o[2].a_q;
    else if (sel_bg)  cpu_di = pr_o[3].a_q;
    else if (sel_spr) cpu_di = pr_o[1].a_q;
    else if (sel_pal) cpu_di = palram[a[3:0]];
    else if (sel_io) begin
        case (a[1:0])
            2'd0: cpu_di = p1;
            2'd1: cpu_di = p2;
            2'd2: cpu_di = dsw1;
            2'd3: cpu_di = dsw2;
        endcase
    end
end

always_comb begin
    t65_0_i.res_n  = ~reset;
    t65_0_i.enable = cpu_ce;
    t65_0_i.rdy    = 1'b1;
    t65_0_i.irq_n  = ~irq;
    t65_0_i.nmi_n  = 1'b1;
    t65_0_i.di     = cpu_di;
end

// IRQ: set at the start of lines 8, 24 ... 248; cleared when the CPU fetches the IRQ vector (HOLD_LINE acknowledge)
always_ff @(posedge clk) begin
    if (reset) irq <= 1'b0;
    else begin
        if (cpu_ce && rd && a == 16'hFFFE) irq <= 1'b0;
        if (ce_px && hc == 9'd383 && vc != 9'd271 && (vc + 9'd1) < 9'd256 && (vc[3:0] + 4'd1) == 4'h8) irq <= 1'b1;
    end
end

// palette RAM, control (flip + PSG bus), PSG data latch
logic [1:0] ay_op  [0:1];   // bit 1 = pending, bit 0 = data (1) / address (0)
// control bit 4 / 6 of the previous write = the PSG's BC1: 1 = latch address, 0 = write data
always_ff @(posedge clk) begin
    ay_op[0][1] <= 1'b0;
    ay_op[1][1] <= 1'b0;
    if (reset) begin
        flip      <= 1'b0;
        psg_latch <= 8'h00;
        last_ctl  <= 8'h00;
    end else if (cpu_we) begin
        if (sel_pal) palram[a[3:0]] <= do_;
        if (sel_io && a[1:0] == 2'd1) psg_latch <= do_;
        if (sel_io && a[1:0] == 2'd0) begin
            flip     <= ~do_[0];
            last_ctl <= do_;
            if (last_ctl[5] && !do_[5]) ay_op[0] <= {1'b1, ~last_ctl[4]};
            if (last_ctl[7] && !do_[7]) ay_op[1] <= {1'b1, ~last_ctl[6]};
        end
    end
end

/////////////////////////////  PSGs  /////////////////////////////

// a bus access = 2 clk of the write / latch code with din = the data latch, then inactive (bdir bc2 bc1 = 010)
logic [1:0] ay_cnt  [0:1];
logic       ay_data [0:1];
always_ff @(posedge clk) begin
    for (int i = 0; i < 2; i++) begin
        if (reset) ay_cnt[i] <= 2'd0;
        else if (ay_op[i][1]) begin
            ay_cnt[i]  <= 2'd2;
            ay_data[i] <= ay_op[i][0];
        end else if (ay_cnt[i] != 2'd0) ay_cnt[i] <= ay_cnt[i] - 2'd1;
    end
end

always_comb begin
    ay8910_0_i.rst    = reset;
    ay8910_0_i.ce     = psg_ce;
    ay8910_0_i.sel    = 1'b1;
    ay8910_0_i.bdir   = ay_cnt[0] != 2'd0;
    ay8910_0_i.bc2    = 1'b1;
    ay8910_0_i.bc1    = ay_cnt[0] != 2'd0 && !ay_data[0];
    ay8910_0_i.din    = psg_latch;
    ay8910_0_i.ioa_in = 8'hFF;
    ay8910_0_i.iob_in = 8'hFF;
    ay8910_0_i.ym     = 1'b1;

    ay8910_1_i.rst    = reset;
    ay8910_1_i.ce     = psg_ce;
    ay8910_1_i.sel    = 1'b1;
    ay8910_1_i.bdir   = ay_cnt[1] != 2'd0;
    ay8910_1_i.bc2    = 1'b1;
    ay8910_1_i.bc1    = ay_cnt[1] != 2'd0 && !ay_data[1];
    ay8910_1_i.din    = psg_latch;
    ay8910_1_i.ioa_in = 8'hFF;
    ay8910_1_i.iob_in = 8'hFF;
    ay8910_1_i.ym     = 1'b1;
end

// PSG #0 port A bit 0 = fg colour bank
always_ff @(posedge clk) begin
    if (reset) colbank <= 1'b0;
    else if (ay8910_0_o.ioa_wr) colbank <= ay8910_0_o.ioa_out[0];
end

// both PSGs (3 channels each) into one speaker at 0.30
wire signed [18:0] psg_sum = $signed({ay8910_0_o.mix[17], ay8910_0_o.mix}) + $signed({ay8910_1_o.mix[17], ay8910_1_o.mix});
wire signed [26:0] psg_mul = psg_sum * $signed(9'sd77);
wire signed [18:0] psg_out = psg_mul[26:8];
always_ff @(posedge clk)
    audio <= (psg_out > 19'sd32767) ? 16'sd32767 : (psg_out < -19'sd32768) ? -16'sd32768 : psg_out[15:0];

/////////////////////////////  Tile layers (per pixel, 8 clk)  /////////////////////////////

wire       flp = flip ^ crt_flip;
wire [7:0] gx  = hc[7:0] ^ {8{flp}};
wire [7:0] gy  = vc[7:0] ^ {8{flp}};

wire [9:0] fg_idx = {gy[7:3], gx[7:3]};
wire [7:0] bg_idx = {gy[7:4], gx[7:4]};

logic [7:0] fgv, bgv;                          // video bytes (ph1)
logic [3:0] s_gx;                              // pixel's gx[3:0] (ph2)
logic [2:0] s_gy;
logic [3:0] s_bgy;
logic [7:0] s_fgv, s_bgv, s_fga, s_bga;        // tile entries (ph2)
logic [7:0] fg_a, fg_b, bg_a, bg_b;            // gfx bytes (ph4 .. ph7)
logic [7:0] spr_px;                            // line buffer entry (ph7)
logic       s_vis;

always_ff @(posedge clk) begin
    if (ph == 3'd1) begin
        fgv <= pr_o[2].b_q;
        bgv <= pr_o[3].b_q;
    end
    if (ph == 3'd2) begin
        s_fgv <= fgv;
        s_bgv <= bgv;
        s_fga <= pr_o[2].b_q;
        s_bga <= pr_o[3].b_q;
        s_gx  <= gx[3:0];
        s_gy  <= gy[2:0];
        s_bgy <= gy[3:0];
        s_vis <= h_vis && v_vis;
    end
    if (ph == 3'd4) fg_a <= rom0_d;
    if (ph == 3'd5) fg_b <= rom0_d;
    if (ph == 3'd6) bg_a <= rom0_d;
    if (ph == 3'd7) begin
        bg_b   <= rom0_d;
        spr_px <= pr_o[5].b_q;
    end
end

// fg: tile = video | (colour & 3) << 8; tile / 0x200 picks charlayout1 / 2; 3 planes, 8 bytes per char
wire  [9:0] fg_tile  = {s_fga[1:0], s_fgv};
wire        fg_lay2  = fg_tile[9];
wire [15:0] fg_off   = {4'd0, fg_tile[8:0], s_gy} + (s_gx[2] ? 16'h0000 : 16'h2000);
wire [15:0] fg_off_a = fg_off + (fg_lay2 ? 16'h1000 : 16'h0000);     // P1 high nibble, P2 low nibble
wire [15:0] fg_off_b = fg_off + 16'h8000;                            // P0: layout1 low nibble, layout2 high nibble

// bg: ((colour & 1) << 8 | video) / 0x80 picks tiles1a / 1b at 0x0000 / 0x4000; 32 bytes per tile
wire  [1:0] bg_bank  = {s_bga[0], s_bgv[7]};
wire        bg_lay2  = bg_bank[0];
wire [15:0] bg_off   = {4'd0, s_bgv[6:0], 5'd0} + {13'd0, s_bgy[2:0]} + (s_bgy[3] ? 16'd16 : 16'd0) +
                       (s_gx[3] ? 16'd8 : 16'd0) + (s_gx[2] ? 16'h0000 : 16'h2000) + (bg_bank[1] ? 16'h4000 : 16'h0000);
wire [15:0] bg_off_a = bg_off + (bg_lay2 ? 16'h1000 : 16'h0000);
wire [15:0] bg_off_b = bg_off + 16'h8000;

always_comb begin
    case (ph)
        3'd3:    rom0_a = CH_BASE + {2'd0, fg_off_a};
        3'd4:    rom0_a = CH_BASE + {2'd0, fg_off_b};
        3'd5:    rom0_a = TI_BASE + {2'd0, bg_off_a};
        3'd6:    rom0_a = TI_BASE + {2'd0, bg_off_b};
        default: rom0_a = 18'd0;
    endcase
end

// pens (ph0 of the next pixel: the bytes above still hold this pixel)
logic [1:0] k_fg, k_bg;
logic       c_fglay2, c_bglay2, c_colbank;
logic [2:0] c_bgcol;
always_ff @(posedge clk) if (ph == 3'd7) begin
    k_fg      <= s_gx[1:0];
    k_bg      <= s_gx[1:0];
    c_fglay2  <= fg_lay2;
    c_bglay2  <= bg_lay2;
    c_bgcol   <= s_bga[3:1];
    c_colbank <= colbank;
end

wire [2:0] fg_pen = {c_fglay2 ? fg_b[4 + k_fg] : fg_b[k_fg], fg_a[4 + k_fg], fg_a[k_fg]};
wire [2:0] bg_pen = {c_bglay2 ? bg_b[4 + k_bg] : bg_b[k_bg], bg_a[4 + k_bg], bg_a[k_bg]};

// source: 0 = PROM entry (fg / bg), 1 = palette RAM (sprite)
logic       c_ram, c_vis;
logic [7:0] c_idx;
logic [3:0] c_pal;
always_ff @(posedge clk) if (ph == 3'd0) begin
    c_vis <= s_vis;
    if (fg_pen != 3'd0) begin
        c_ram <= 1'b0;
        c_idx <= {4'd0, c_colbank, fg_pen};           // colours 16 + colbank * 8 + pen = PROM entry colbank * 8 + pen
    end else if (spr_px[2:0] != 3'd0) begin
        c_ram <= 1'b1;
        c_pal <= spr_px[3:0];                         // colours 0-15 = palette RAM (colour * 8 + pen)
    end else begin
        c_ram <= 1'b0;
        c_idx <= {1'b1, 1'b0, c_bgcol, bg_pen};       // colours 144 + colour * 8 + pen = PROM entry 128 + ...
    end
end

always_comb begin
    case (ph)
        3'd1:    prom_a = {1'b0, c_idx};
        3'd2:    prom_a = {1'b1, c_idx};
        default: prom_a = 9'd0;
    endcase
end

logic [7:0] plo, phi;
always_ff @(posedge clk) begin
    if (ph == 3'd2) plo <= prom_d;
    if (ph == 3'd3) phi <= prom_d;
end

function automatic [7:0] w3(input logic b0, input logic b1, input logic b2);
    w3 = (b0 ? 8'h21 : 8'h00) + (b1 ? 8'h47 : 8'h00) + (b2 ? 8'h97 : 8'h00);
endfunction

function automatic [7:0] x3(input logic [2:0] v);
    x3 = {v, v, v[2:1]};
endfunction

wire [7:0] pr_raw = ~palram[c_pal];                  // BGR_233_inverted: R bits 2-0, G 5-3, B 7-6

always_ff @(posedge clk) if (ph == 3'd4) begin
    if (!c_vis) begin
        video_r <= 8'd0;
        video_g <= 8'd0;
        video_b <= 8'd0;
    end else if (c_ram) begin
        video_r <= x3(pr_raw[2:0]);
        video_g <= x3(pr_raw[5:3]);
        video_b <= {4{pr_raw[7:6]}};
    end else begin
        video_r <= w3(plo[0], plo[1], plo[2]);
        video_g <= w3(plo[3], phi[0], phi[1]);
        video_b <= w3(1'b0, phi[2], phi[3]);
    end
end

// blanking / sync one pixel behind the counters (the pixel above is output one pixel late)
always_ff @(posedge clk) if (ce_px) begin
    video_hblank <= !h_vis;
    video_vblank <= !v_vis;
    video_hs     <= hc >= hs_at && hc < hs_at + 9'd32;
    video_vs     <= vc >= vs_at && vc < vs_at + 9'd3;
end

/////////////////////////////  Sprites  /////////////////////////////

// Line engine: during raster line vc it draws game line ((vc + 1) ^ flip) into line buffer half ~vc[0]; the display
// reads half vc[0] and clears each pixel after reading it. Only lines that are displayed are prepared.
// Sprite RAM: 256 entries of 4 bytes, later entries on top, pen 0 transparent; attr bit 0 enable, bit 1 flip y,
// bit 2 = 0 flip x, bit 3 colour, bit 4 double height (code above, code + 1 below), bit 6 code bit 8.
typedef enum logic [2:0] { SP_IDLE, SP_A0, SP_A1, SP_A2, SP_A3, SP_EV, SP_FETCH, SP_DRAW } sp_t;
sp_t        sp;
logic [7:0] offs;
logic [7:0] s_attr, s_code, s_y;
logic [7:0] ln;                                   // game line being prepared
logic       wr_half;
logic [8:0] s_cd;                                 // code of the part that hits
logic [3:0] s_row;
logic [7:0] s_x;
logic       s_fx, s_col;
logic [2:0] f_n;                                  // fetches issued
logic       f_pend;
logic [2:0] f_pidx;
logic [7:0] gb [0:5];                             // L P0 P1 P2, R P0 P1 P2
logic [3:0] d_i;

wire        line_start = ce_px && hc == 9'd383;   // raster line vc + 1 starts next clk
wire  [8:0] nxt_vc     = (vc == 9'd271) ? 9'd0 : vc + 9'd1;
wire  [8:0] prep_vc    = (nxt_vc == 9'd271) ? 9'd0 : nxt_vc + 9'd1;  // the line the engine prepares during nxt_vc
wire        prep_vis   = prep_vc >= 9'd8 && prep_vc < 9'd248;

wire  [7:0] sy_c   = 8'd240 - s_y;
wire signed [9:0] ytop_a = s_attr[4] ? ($signed({2'b00, sy_c}) - 10'sd16) : $signed({2'b00, sy_c});
wire signed [9:0] row_a  = $signed({2'b00, ln}) - ytop_a;
wire signed [9:0] row_b  = $signed({2'b00, ln}) - $signed({2'b00, sy_c});
wire        hit_a  = s_attr[0] && row_a >= 10'sd0 && row_a < 10'sd16;
wire        hit_b  = s_attr[0] && s_attr[4] && row_b >= 10'sd0 && row_b < 10'sd16;

logic [1:0] sp_byte;
always_comb begin
    case (sp)
        SP_A1:   sp_byte = 2'd1;
        SP_A2:   sp_byte = 2'd2;
        SP_A3:   sp_byte = 2'd3;
        default: sp_byte = 2'd0;
    endcase
end

// sprite gfx address of fetch n: L half (x 0-7) at +16, R half at +0; planes P0 +0x8000, P1 +0x4000, P2 +0
wire  [3:0] f_row  = s_attr[1] ? 4'd15 - s_row : s_row;
wire [15:0] f_base = {2'd0, s_cd, 5'd0} + {12'd0, f_row};
logic [15:0] f_off;
always_comb begin
    case (f_n)
        3'd0:    f_off = f_base + 16'h8010;
        3'd1:    f_off = f_base + 16'h4010;
        3'd2:    f_off = f_base + 16'h0010;
        3'd3:    f_off = f_base + 16'h8000;
        3'd4:    f_off = f_base + 16'h4000;
        default: f_off = f_base;
    endcase
end

wire f_issue = sp == SP_FETCH && f_n < 3'd6 && !cpu_rom;

always_comb rom1_a = cpu_rom ? {2'd0, a - 16'h4000} : SP_BASE + {2'd0, f_off};

// draw: screen pixel d_i shows sprite column (flip x ? 15 - d_i : d_i)
wire [3:0] d_c   = s_fx ? 4'd15 - d_i : d_i;
wire [2:0] d_bit = 3'd7 - d_c[2:0];
wire [2:0] d_pen = d_c[3] ? {gb[3][d_bit], gb[4][d_bit], gb[5][d_bit]} : {gb[0][d_bit], gb[1][d_bit], gb[2][d_bit]};
wire [8:0] d_x   = {1'b0, s_x} + {5'd0, d_i};


always_ff @(posedge clk) begin
    f_pend <= f_issue;
    f_pidx <= f_n;
    if (f_pend) gb[f_pidx] <= rom1_d;

    if (reset) sp <= SP_IDLE;
    else if (line_start) begin
        sp      <= prep_vis ? SP_A0 : SP_IDLE;
        offs    <= 8'd0;
        ln      <= prep_vc[7:0] ^ {8{flp}};
        wr_half <= prep_vc[0];
    end else begin
        case (sp)
            SP_A0: sp <= SP_A1;
            SP_A1: begin s_attr <= pr_o[1].b_q; sp <= SP_A2; end
            SP_A2: begin s_code <= pr_o[1].b_q; sp <= SP_A3; end
            SP_A3: begin s_y    <= pr_o[1].b_q; sp <= SP_EV; end
            SP_EV: begin
                s_x   <= pr_o[1].b_q;
                s_fx  <= ~s_attr[2];
                s_col <= s_attr[3];
                if (hit_a) begin
                    s_cd  <= {s_attr[6], s_code};
                    s_row <= row_a[3:0];
                    f_n   <= 3'd0;
                    sp    <= SP_FETCH;
                end else if (hit_b) begin
                    s_cd  <= {s_attr[6], s_code} + 9'd1;
                    s_row <= row_b[3:0];
                    f_n   <= 3'd0;
                    sp    <= SP_FETCH;
                end else begin
                    offs <= offs + 8'd1;
                    sp   <= (offs == 8'd255) ? SP_IDLE : SP_A0;
                end
            end
            SP_FETCH: begin
                if (f_issue) f_n <= f_n + 3'd1;
                if (f_n == 3'd6 && !f_pend) begin
                    d_i <= 4'd0;
                    sp  <= SP_DRAW;
                end
            end
            SP_DRAW: begin
                d_i <= d_i + 4'd1;
                if (d_i == 4'd15) begin
                    offs <= offs + 8'd1;
                    sp   <= (offs == 8'd255) ? SP_IDLE : SP_A0;
                end
            end
            default: ;
        endcase
    end
end


/////////////////////////////  RAM pool ports  /////////////////////////////

always_comb begin
    // block 0: work RAM 0000-17FF; port B = hiscore
    pr_i[0].a_addr = {3'd0, a[12:0]};
    pr_i[0].a_d    = do_;
    pr_i[0].a_we   = cpu_we && sel_ram;
    pr_i[0].b_addr = hs_address;
    pr_i[0].b_d    = hs_data_in;
    pr_i[0].b_we   = hs_write;

    // block 1: sprite RAM 2800-2BFF; port B = sprite engine
    pr_i[1].a_addr = {6'd0, a[9:0]};
    pr_i[1].a_d    = do_;
    pr_i[1].a_we   = cpu_we && sel_spr;
    pr_i[1].b_addr = {6'd0, offs, sp_byte};
    pr_i[1].b_d    = 8'd0;
    pr_i[1].b_we   = 1'b0;

    // block 2: fg video 1800-1BFF -> 000-3FF, colour 1C00-1FFF -> 400-7FF; port B = video
    pr_i[2].a_addr = {5'd0, a[10:0]};
    pr_i[2].a_d    = do_;
    pr_i[2].a_we   = cpu_we && sel_fg;
    pr_i[2].b_addr = {5'd0, ph == 3'd1, fg_idx};
    pr_i[2].b_d    = 8'd0;
    pr_i[2].b_we   = 1'b0;

    // block 3: bg video 2000-20FF -> 000-0FF, colour 2100-21FF -> 100-1FF; port B = video
    pr_i[3].a_addr = {7'd0, a[8:0]};
    pr_i[3].a_d    = do_;
    pr_i[3].a_we   = cpu_we && sel_bg;
    pr_i[3].b_addr = {7'd0, ph == 3'd1, bg_idx};
    pr_i[3].b_d    = 8'd0;
    pr_i[3].b_we   = 1'b0;

    // block 4: unused
    pr_i[4] = '0;

    // block 5: sprite line buffer; port A = engine (opaque pixels only), port B = display: read this line's half at
    // the (mirrored) game x, clear it after the read
    pr_i[5].a_addr = {7'd0, wr_half, d_x[7:0]};
    pr_i[5].a_d    = {4'd0, s_col, d_pen};
    pr_i[5].a_we   = sp == SP_DRAW && !d_x[8] && d_pen != 3'd0;
    pr_i[5].b_addr = {7'd0, vc[0], gx};
    pr_i[5].b_d    = 8'd0;
    pr_i[5].b_we   = ph == 3'd7 && h_vis && v_vis;
end

assign hs_data_out = pr_o[0].b_q;

endmodule
