//============================================================================
//  dogfgt_board.sv - Acrobatic Dog-Fight (Technos Japan 1984)
//  Copyright (C) 2026 Rodimus
//
//  Based on MAME technos/dogfgt.cpp (Nicola Salmoria, BSD-3-Clause)
//  48 MHz clock: pixel 6 MHz (/8), main and sub M6502 1.5 MHz (/32, same phase), PSGs (YM2149) 1.5 MHz (/32).
//  Raster 384 x 272, visible 256 x 240 (lines 8-247), 16 main IRQs per frame (lines 8, 24 ... 248, each held until
//  the CPU fetches the IRQ vector). Sub CPU IRQ: set by a main write to 1810 with bit 2, cleared by a sub write to 4000.
//  Pools: t65_0 main CPU, t65_1 sub CPU, ay8910_0 / 1 PSGs, RAM blocks 0 (shared 0000-07FF: port A main, port B sub
//  CPU 2000-27FF, or hiscore while it reads / writes), 1 (sprites 0F80-0FDF, port B = sprite engine), 2 (bg video + colour,
//  port B = video), 3 (sub work RAM 0000-07FF), 4 (bitmap: 3 planes x 8K, port A = CPU window 2000-3FFF through the
//  plane select, port B = video), 5 (sprite line buffer: port A = engine, port B = display read + clear).
//  rom0 = tile fetch, rom1 = main CPU + sub CPU (one slot each per CPU cycle) + sprite engine, prom = tile / bitmap
//  colours (64 entries).
//  Layers, back to front: bg tilemap (512 x 512, 16 x 16 tiles, scrolled), 24 sprites, 3-plane bitmap (pen 0 clear).
//  Flip (control bit 7 ^ DSW3 bit 0) and CRT Flip mirror the whole picture about the visible area (x -> 255 - x,
//  y -> 255 - y), so the board renders game space and reads it mirrored.
//============================================================================

module dogfgt_board
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,
    output logic        ce_pix,

    input  logic [47:0] in_ports,

    output chip_pool_pkg::t65_i_t       t65_0_i,
    input  chip_pool_pkg::t65_o_t       t65_0_o,
    output chip_pool_pkg::t65_i_t       t65_1_i,
    input  chip_pool_pkg::t65_o_t       t65_1_o,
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
    input  logic        hs_write,
    input  logic        hs_access       // hiscore module reading / writing (CPUs paused): it owns block 0 port B
);

// index-0 bases of the board's regions (tools/gen_mra.py REGION_OVERRIDE dogfgt)
localparam logic [17:0] SUB_BASE = 18'h08000;  // sub CPU 8000-FFFF
localparam logic [17:0] TI_BASE  = 18'h10000;  // tiles   (0x6000: planes 0x2000 apart)
localparam logic [17:0] SP_BASE  = 18'h16000;  // sprites (0x12000: planes 0x6000 apart)

/////////////////////////////  Clock enables  /////////////////////////////

logic [4:0] div;
always_ff @(posedge clk) div <= div + 5'd1;

wire [2:0] ph      = div[2:0];
wire       ce_px   = ph == 3'd7;               // last clk of a pixel: raster counters step
wire       cpu_ce  = div == 5'd31 && !pause;   // M6502 cycle, both CPUs (T65 Enable)
wire       cpu_rom = div == 5'd29;             // rom1 slot for the main CPU (data latched at 30)
wire       sub_rom = div == 5'd27;             // rom1 slot for the sub CPU (data latched at 28)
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
wire vblank = !v_vis;

wire [8:0] hs_at = 9'd304 + {{5{h_adj[3]}}, h_adj};
wire [8:0] vs_at = 9'd258 + {{5{v_adj[3]}}, v_adj};

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] a   = t65_0_o.a;
wire  [7:0] do_ = t65_0_o.dout;
wire        rd  = t65_0_o.rw;
wire        cpu_we = cpu_ce && !rd;

wire sel_ram  = a[15:11] == 5'b00000;          // 0000-07FF shared
wire sel_spr  = a >= 16'h0F80 && a <= 16'h0FDF;
wire sel_bg   = a[15:11] == 5'b00010;          // 1000-17FF video (1000-13FF) + colour (1400-17FF)
wire sel_pal  = a[15:4]  == 12'h187;           // 1870-187F
wire sel_bm   = a[15:13] == 3'b001;            // 2000-3FFF bitmap window
wire sel_rom  = a[15];                         // 8000-FFFF

logic [7:0] palram [0:15];
logic [7:0] cpu_rom_q;
logic [7:0] ctl, scroll0, scroll1, scroll2, scroll3, plane, psg_latch, last_snd;
logic       irq, sub_irq;

always_ff @(posedge clk) if (div == 5'd30) cpu_rom_q <= rom1_d;

wire [7:0] p1   = in_ports[7:0];
wire [7:0] p2   = in_ports[15:8];
wire [7:0] dsw1 = in_ports[23:16];
wire [7:0] dsw2 = {~vblank, in_ports[30:24]};  // bit 7 = vblank, active low
wire [7:0] dsw3 = in_ports[39:32];

wire bm_ok = plane <= 8'd2;

logic [7:0] cpu_di;
always_comb begin
    cpu_di = 8'h00;
    if (sel_rom)                cpu_di = cpu_rom_q;
    else if (sel_ram)           cpu_di = pr_o[0].a_q;
    else if (sel_bm && bm_ok)   cpu_di = pr_o[4].a_q;
    else if (a == 16'h1800)     cpu_di = p1;
    else if (a == 16'h1810)     cpu_di = p2;
    else if (a == 16'h1820)     cpu_di = dsw1;
    else if (a == 16'h1830)     cpu_di = dsw2;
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

// registers: control 1800, sub IRQ 1810, scroll 1820-1823, plane 1824, PSG data latch 1830, sound control 1840,
// palette 1870-187F. Sound control bit 4 / 6 of the previous write = the PSG's BC1 (1 = latch address, 0 = write
// data), the falling edge of bit 5 / 7 (BDIR) performs the access.
logic [1:0] ay_op  [0:1];   // bit 1 = pending, bit 0 = data (1) / address (0)
always_ff @(posedge clk) begin
    ay_op[0][1] <= 1'b0;
    ay_op[1][1] <= 1'b0;
    if (reset) begin
        ctl       <= 8'h00;
        scroll0   <= 8'h00;
        scroll1   <= 8'h00;
        scroll2   <= 8'h00;
        scroll3   <= 8'h00;
        plane     <= 8'h00;
        psg_latch <= 8'h00;
        last_snd  <= 8'h00;
    end else if (cpu_we) begin
        if (sel_pal) palram[a[3:0]] <= do_;
        case (a)
            16'h1800: ctl       <= do_;
            16'h1820: scroll0   <= do_;
            16'h1821: scroll1   <= do_;
            16'h1822: scroll2   <= do_;
            16'h1823: scroll3   <= do_;
            16'h1824: plane     <= do_;
            16'h1830: psg_latch <= do_;
            16'h1840: begin
                last_snd <= do_;
                if (last_snd[5] && !do_[5]) ay_op[0] <= {1'b1, ~last_snd[4]};
                if (last_snd[7] && !do_[7]) ay_op[1] <= {1'b1, ~last_snd[6]};
            end
            default: ;
        endcase
    end
end

wire       flip     = ctl[7] ^ ~dsw3[0];
wire [1:0] pixcolor = {ctl[0], ctl[1]};

/////////////////////////////  Sub CPU  /////////////////////////////

wire [15:0] sa   = t65_1_o.a;
wire  [7:0] sdo  = t65_1_o.dout;
wire        srd  = t65_1_o.rw;
wire        sub_we = cpu_ce && !srd;

wire s_sel_ram = sa[15:11] == 5'b00000;        // 0000-07FF work
wire s_sel_shr = sa[15:11] == 5'b00100;        // 2000-27FF shared
wire s_sel_rom = sa[15];                       // 8000-FFFF

logic [7:0] sub_rom_q;
always_ff @(posedge clk) if (div == 5'd28) sub_rom_q <= rom1_d;

logic [7:0] sub_di;
always_comb begin
    sub_di = 8'h00;
    if (s_sel_rom)      sub_di = sub_rom_q;
    else if (s_sel_ram) sub_di = pr_o[3].a_q;
    else if (s_sel_shr) sub_di = pr_o[0].b_q;
end

always_comb begin
    t65_1_i.res_n  = ~reset;
    t65_1_i.enable = cpu_ce;
    t65_1_i.rdy    = 1'b1;
    t65_1_i.irq_n  = ~sub_irq;
    t65_1_i.nmi_n  = 1'b1;
    t65_1_i.di     = sub_di;
end

always_ff @(posedge clk) begin
    if (reset) sub_irq <= 1'b0;
    else begin
        if (cpu_we && a == 16'h1810 && do_[2]) sub_irq <= 1'b1;
        if (sub_we && sa == 16'h4000)           sub_irq <= 1'b0;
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

// both PSGs (3 channels each) into one speaker at 0.30
wire signed [18:0] psg_sum = $signed({ay8910_0_o.mix[17], ay8910_0_o.mix}) + $signed({ay8910_1_o.mix[17], ay8910_1_o.mix});
wire signed [26:0] psg_mul = psg_sum * $signed(9'sd77);
wire signed [18:0] psg_out = psg_mul[26:8];
always_ff @(posedge clk)
    audio <= (psg_out > 19'sd32767) ? 16'sd32767 : (psg_out < -19'sd32768) ? -16'sd32768 : psg_out[15:0];

/////////////////////////////  Bg tilemap + bitmap (per pixel, 8 clk)  /////////////////////////////

wire       flp = flip ^ crt_flip;
wire [7:0] gx  = hc[7:0] ^ {8{flp}};
wire [7:0] gy  = vc[7:0] ^ {8{flp}};

// bg scroll: x = scroll0 + 256 * scroll1 + 256, y = scroll2 + 256 * scroll3 (512 x 512 map)
wire [8:0] tx = {1'b0, gx} + {~scroll1[0], scroll0};
wire [8:0] ty = {1'b0, gy} + {scroll3[0], scroll2};
wire [9:0] bg_idx = {ty[8:4], tx[8:4]};

logic [7:0] bgv;                               // video byte (ph1)
logic [7:0] s_bgv, s_bga;                      // tile entry (ph2)
logic [3:0] s_tx, s_ty;
logic [2:0] s_bk;                              // bitmap bit (gx[2:0])
logic       s_vis;
logic [7:0] bg_0, bg_1, bg_2;                  // tile planes (ph4 .. ph6)
logic [7:0] bm_0, bm_1, bm_2;                  // bitmap planes (ph1 .. ph3)
logic [7:0] spr_px;                            // line buffer entry (ph7)

always_ff @(posedge clk) begin
    if (ph == 3'd1) begin
        bgv  <= pr_o[2].b_q;
        bm_0 <= pr_o[4].b_q;
    end
    if (ph == 3'd2) begin
        s_bgv <= bgv;
        s_bga <= pr_o[2].b_q;
        s_tx  <= tx[3:0];
        s_ty  <= ty[3:0];
        s_bk  <= gx[2:0];
        s_vis <= h_vis && v_vis;
        bm_1  <= pr_o[4].b_q;
    end
    if (ph == 3'd3) bm_2 <= pr_o[4].b_q;
    if (ph == 3'd4) bg_0 <= rom0_d;
    if (ph == 3'd5) bg_1 <= rom0_d;
    if (ph == 3'd6) bg_2 <= rom0_d;
    if (ph == 3'd7) spr_px <= pr_o[5].b_q;
end

// tile gfx: 32 bytes per tile, row r at +r, x 0-7 at +16, x 8-15 at +0, bit = x & 7; pen bit 2 / 1 / 0 = planes at
// +0x4000 / +0x2000 / +0
wire [15:0] ti_off = {3'd0, s_bgv, 5'd0} + {12'd0, s_ty} + (s_tx[3] ? 16'd0 : 16'd16);

always_comb begin
    case (ph)
        3'd3:    rom0_a = TI_BASE + {2'd0, ti_off} + 18'h04000;
        3'd4:    rom0_a = TI_BASE + {2'd0, ti_off} + 18'h02000;
        3'd5:    rom0_a = TI_BASE + {2'd0, ti_off};
        default: rom0_a = 18'd0;
    endcase
end

// pens (ph0 of the next pixel: the bytes above still hold this pixel)
logic [2:0] k_bg, k_bm;
logic [1:0] c_bgcol, c_pixcolor;
always_ff @(posedge clk) if (ph == 3'd7) begin
    k_bg       <= s_tx[2:0];
    k_bm       <= s_bk;
    c_bgcol    <= s_bga[1:0];
    c_pixcolor <= pixcolor;
end

wire [2:0] bg_pen = {bg_0[k_bg], bg_1[k_bg], bg_2[k_bg]};
wire [2:0] bm_pen = {bm_2[k_bm], bm_1[k_bm], bm_0[k_bm]};

// source: PROM entry (bitmap 32 + pixcolor * 8 + pen, bg colour * 8 + pen) or palette RAM (sprite colour * 8 + pen)
logic       c_ram, c_vis;
logic [5:0] c_idx;
logic [3:0] c_pal;
always_ff @(posedge clk) if (ph == 3'd0) begin
    c_vis <= s_vis;
    if (bm_pen != 3'd0) begin
        c_ram <= 1'b0;
        c_idx <= {1'b1, c_pixcolor, bm_pen};
    end else if (spr_px[2:0] != 3'd0) begin
        c_ram <= 1'b1;
        c_pal <= spr_px[3:0];
    end else begin
        c_ram <= 1'b0;
        c_idx <= {1'b0, c_bgcol, bg_pen};
    end
end

assign prom_a = {3'd0, c_idx};

logic [7:0] pv;
always_ff @(posedge clk) if (ph == 3'd2) pv <= prom_d;

function automatic [7:0] w3(input logic b0, input logic b1, input logic b2);
    w3 = (b0 ? 8'h21 : 8'h00) + (b1 ? 8'h47 : 8'h00) + (b2 ? 8'h97 : 8'h00);
endfunction

function automatic [7:0] x3(input logic [2:0] v);
    x3 = {v, v, v[2:1]};
endfunction

wire [7:0] pr_raw = palram[c_pal];                   // BGR_233: R bits 2-0, G 5-3, B 7-6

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
        video_r <= w3(pv[0], pv[1], pv[2]);
        video_g <= w3(pv[3], pv[4], pv[5]);
        video_b <= w3(1'b0, pv[6], pv[7]);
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
// Sprite RAM: 24 entries of 4 bytes, later entries on top, pen 0 transparent; byte 0 bit 0 enable, bit 1 flip y,
// bit 2 flip x, bit 3 colour, bits 5-4 code bits 9-8; byte 1 code, byte 2 y (top = 241 - y), byte 3 x.
typedef enum logic [2:0] { SP_IDLE, SP_A0, SP_A1, SP_A2, SP_A3, SP_EV, SP_FETCH, SP_DRAW } sp_t;
sp_t        sp;
logic [4:0] offs;
logic [7:0] s_attr, s_code, s_y;
logic [7:0] ln;                                   // game line being prepared
logic       wr_half;
logic [9:0] s_cd;
logic [3:0] s_row;
logic [7:0] s_x;
logic       s_fx, s_col;
logic [2:0] f_n;                                  // fetches issued
logic       f_pend;
logic [2:0] f_pidx;
logic [7:0] gb [0:5];                             // L P2 P1 P0, R P2 P1 P0
logic [3:0] d_i;

wire        line_start = ce_px && hc == 9'd383;   // raster line vc + 1 starts next clk
wire  [8:0] nxt_vc     = (vc == 9'd271) ? 9'd0 : vc + 9'd1;
wire  [8:0] prep_vc    = (nxt_vc == 9'd271) ? 9'd0 : nxt_vc + 9'd1;  // the line the engine prepares during nxt_vc
wire        prep_vis   = prep_vc >= 9'd8 && prep_vc < 9'd248;

wire  [7:0] sy_c  = 8'd241 - s_y;
wire signed [9:0] row_a = $signed({2'b00, ln}) - $signed({2'b00, sy_c});
wire        hit_a = s_attr[0] && row_a >= 10'sd0 && row_a < 10'sd16;

// code modulo the 768 sprites in the region
wire  [9:0] cd_raw = {s_attr[5:4], s_code};
wire  [9:0] cd_mod = (cd_raw >= 10'd768) ? cd_raw - 10'd768 : cd_raw;

logic [1:0] sp_byte;
always_comb begin
    case (sp)
        SP_A1:   sp_byte = 2'd1;
        SP_A2:   sp_byte = 2'd2;
        SP_A3:   sp_byte = 2'd3;
        default: sp_byte = 2'd0;
    endcase
end

// sprite gfx address of fetch n: L half (x 0-7) at +0, R half at +16; planes P2 +0xC000, P1 +0x6000, P0 +0
wire  [3:0] f_row  = s_attr[1] ? 4'd15 - s_row : s_row;
wire [16:0] f_base = {2'd0, s_cd, 5'd0} + {13'd0, f_row};
logic [16:0] f_off;
always_comb begin
    case (f_n)
        3'd0:    f_off = f_base + 17'h0C000;
        3'd1:    f_off = f_base + 17'h06000;
        3'd2:    f_off = f_base;
        3'd3:    f_off = f_base + 17'h0C010;
        3'd4:    f_off = f_base + 17'h06010;
        default: f_off = f_base + 17'h00010;
    endcase
end

wire f_issue = sp == SP_FETCH && f_n < 3'd6 && !cpu_rom && !sub_rom;

always_comb begin
    if (cpu_rom)      rom1_a = {3'd0, a[14:0]};
    else if (sub_rom) rom1_a = SUB_BASE + {3'd0, sa[14:0]};
    else              rom1_a = SP_BASE + {1'b0, f_off};
end

// draw: screen pixel d_i shows sprite column (flip x ? 15 - d_i : d_i), bit = column & 7
wire [3:0] d_c   = s_fx ? 4'd15 - d_i : d_i;
wire [2:0] d_bit = d_c[2:0];
wire [2:0] d_pen = d_c[3] ? {gb[3][d_bit], gb[4][d_bit], gb[5][d_bit]} : {gb[0][d_bit], gb[1][d_bit], gb[2][d_bit]};
wire [8:0] d_x   = {1'b0, s_x} + {5'd0, d_i};

always_ff @(posedge clk) begin
    f_pend <= f_issue;
    f_pidx <= f_n;
    if (f_pend) gb[f_pidx] <= rom1_d;

    if (reset) sp <= SP_IDLE;
    else if (line_start) begin
        sp      <= prep_vis ? SP_A0 : SP_IDLE;
        offs    <= 5'd0;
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
                s_fx  <= s_attr[2];
                s_col <= s_attr[3];
                if (hit_a) begin
                    s_cd  <= cd_mod;
                    s_row <= row_a[3:0];
                    f_n   <= 3'd0;
                    sp    <= SP_FETCH;
                end else begin
                    offs <= offs + 5'd1;
                    sp   <= (offs == 5'd23) ? SP_IDLE : SP_A0;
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
                    offs <= offs + 5'd1;
                    sp   <= (offs == 5'd23) ? SP_IDLE : SP_A0;
                end
            end
            default: ;
        endcase
    end
end

/////////////////////////////  RAM pool ports  /////////////////////////////

always_comb begin
    // block 0: shared RAM, main 0000-07FF; port B = sub CPU 2000-27FF, hiscore while it reads / writes
    pr_i[0].a_addr = {5'd0, a[10:0]};
    pr_i[0].a_d    = do_;
    pr_i[0].a_we   = cpu_we && sel_ram;
    pr_i[0].b_addr = hs_access ? hs_address : {5'd0, sa[10:0]};
    pr_i[0].b_d    = hs_access ? hs_data_in : sdo;
    pr_i[0].b_we   = hs_access ? hs_write   : (sub_we && s_sel_shr);

    // block 1: sprite RAM 0F80-0FDF -> 00-5F; port B = sprite engine
    pr_i[1].a_addr = {9'd0, a[6:0]};
    pr_i[1].a_d    = do_;
    pr_i[1].a_we   = cpu_we && sel_spr;
    pr_i[1].b_addr = {9'd0, offs, sp_byte};
    pr_i[1].b_d    = 8'd0;
    pr_i[1].b_we   = 1'b0;

    // block 2: bg video 1000-13FF -> 000-3FF, colour 1400-17FF -> 400-7FF; port B = video
    pr_i[2].a_addr = {5'd0, a[10:0]};
    pr_i[2].a_d    = do_;
    pr_i[2].a_we   = cpu_we && sel_bg;
    pr_i[2].b_addr = {5'd0, ph == 3'd1, bg_idx};
    pr_i[2].b_d    = 8'd0;
    pr_i[2].b_we   = 1'b0;

    // block 3: sub CPU work RAM 0000-07FF; port B unused
    pr_i[3].a_addr = {5'd0, sa[10:0]};
    pr_i[3].a_d    = sdo;
    pr_i[3].a_we   = sub_we && s_sel_ram;
    pr_i[3].b_addr = 16'd0;
    pr_i[3].b_d    = 8'd0;
    pr_i[3].b_we   = 1'b0;

    // block 4: bitmap, plane p at p * 0x2000, byte (x / 8) * 256 + y, bit x & 7; port A = CPU window (plane select),
    // port B = video: planes 0 / 1 / 2 in ph0 / ph1 / ph2
    pr_i[4].a_addr = {1'b0, plane[1:0], a[12:0]};
    pr_i[4].a_d    = do_;
    pr_i[4].a_we   = cpu_we && sel_bm && bm_ok;
    pr_i[4].b_addr = {1'b0, ph[1:0], gx[7:3], gy};
    pr_i[4].b_d    = 8'd0;
    pr_i[4].b_we   = 1'b0;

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
