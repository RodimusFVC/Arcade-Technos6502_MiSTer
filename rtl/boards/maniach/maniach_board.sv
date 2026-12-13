//============================================================================
//  maniach_board.sv - Mania Challenge (Technos Japan 1986)
//  Copyright (C) 2026 Rodimus
//
//  Based on MAME technos/matmania.cpp (Brad Oliver, BSD-3-Clause)
//  Based on MAME taito/taito68705.cpp (Vas Crabb, BSD-3-Clause)
//  48 MHz clock: pixel 6 MHz (/8), main M6502 1.5 MHz (/32), sound MC6809E 1.5 MHz (E / Q falling edges at clk 31 /
//  23 of 32), YM3526 3 MHz (/16), MC68705P5 MCU 3 MHz oscillator (/16).
//  Raster 384 x 272, visible 256 x 240 (lines 8-247). Main IRQ at the start of vblank (line 248), held until the CPU
//  fetches the IRQ vector. Sound: IRQ = sound latch full, FIRQ = YM3526 /IRQ.
//  MCU interface: main 3040 write = host latch + host flag (MCU /INT), 3040 read = MCU latch (clears the MCU flag),
//  3041 read = flags (bit 0 = MCU flag clear, bit 1 = host flag clear). MCU PA = host latch while PB1 is low (wired
//  AND with its open-drain PA), PB1 rising clears the host flag, PB2 low sets the MCU flag and its falling edge
//  latches PA; PC0 = host flag, PC1 = MCU flag clear.
//  Pools: t65_0 main CPU, m6809_0 sound CPU, ym3526_0, mc68705p3_0 MCU, RAM blocks 0 (work 0000-07FF incl. sprites
//  0780-07DF; port B = sprite engine, hiscore while it reads / writes), 2 (front chars: video 1000-13FF, colour 1400-17FF;
//  port B = video), 3 (background pages: video 2000-21FF / colour 2200-23FF, video 2400-25FF / colour 2600-27FF;
//  port B = video), 4 (sound RAM 0000-0FFF), 5 (sprite line buffer). rom0 = char + tile fetch, rom1 = main CPU + sound
//  CPU (one slot each per CPU cycle), prom = char / tile colours (B at +64), DDR3 row port = sprite graphics (index-0
//  0x40000, planes 0x1C000 apart, plane 0 = pen bit 2).
//  Layers, back to front: background (one of two 256 x 512 pages, 16 x 16 tiles, scrolled vertically), 24 sprites,
//  front chars (32 x 32, pen 0 clear). CRT Flip mirrors the whole picture about the visible area.
//============================================================================

module maniach_board
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,
    output logic        ce_pix,

    input  logic [47:0] in_ports,

    output chip_pool_pkg::t65_i_t       t65_0_i,
    input  chip_pool_pkg::t65_o_t       t65_0_o,
    output chip_pool_pkg::m6809_i_t    m6809_0_i,
    input  chip_pool_pkg::m6809_o_t    m6809_0_o,
    output chip_pool_pkg::ym3526_i_t    ym3526_0_i,
    input  chip_pool_pkg::ym3526_o_t    ym3526_0_o,
    output chip_pool_pkg::mc68705p3_i_t mc68705p3_0_i,
    input  chip_pool_pkg::mc68705p3_o_t mc68705p3_0_o,

    output logic [17:0] rom0_a,
    input  logic  [7:0] rom0_d,
    output logic [17:0] rom1_a,
    input  logic  [7:0] rom1_d,
    output logic  [8:0] prom_a,
    input  logic  [7:0] prom_d,

    output logic        ddr_row_req,
    output logic [24:0] ddr_row_addr,
    input  logic [63:0] ddr_row_q,
    input  logic        ddr_row_rdy,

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

// index-0 bases of the board's regions (tools/gen_mra.py REGION_OVERRIDE maniach)
localparam logic [17:0] SND_BASE = 18'h0C000;  // sound CPU 4000-FFFF
localparam logic [17:0] CH_BASE  = 18'h18000;  // chars (0x6000: planes 0x2000 apart)
localparam logic [17:0] TI_BASE  = 18'h1E000;  // tiles (0x18000: planes 0x8000 apart)
localparam logic [24:0] SP_DDR   = 25'h40000;  // sprites in DDR3 (0x54000: planes 0x1C000 apart)

/////////////////////////////  Clock enables  /////////////////////////////

logic [4:0] div;
always_ff @(posedge clk) div <= div + 5'd1;


wire [2:0] ph      = div[2:0];
wire       ce_px   = ph == 3'd7;               // last clk of a pixel: raster counters step
wire       cpu_ce  = div == 5'd31 && !pause;   // main M6502 cycle
wire       cpu_rom = div == 5'd29;             // rom1 slot for the main CPU (data latched at 30)
wire       snd_ce  = div == 5'd31 && !pause;   // sound MC6809E: E falls (bus cycle ends)
wire       snd_q   = div == 5'd23 && !pause;   // sound MC6809E: Q falls
// sound MC6809E E / Q levels: each falls on its enable above, rises 16 clk before (Q at 7, E at 15); pause holds them
logic snd_e_r = 1'b0, snd_q_r = 1'b0;
wire  snd_e_lv = snd_ce ? 1'b0 : (div == 5'd15 && !pause) ? 1'b1 : snd_e_r;
wire  snd_q_lv = snd_q  ? 1'b0 : (div == 5'd7  && !pause) ? 1'b1 : snd_q_r;
always_ff @(posedge clk) begin snd_e_r <= snd_e_lv; snd_q_r <= snd_q_lv; end
wire       snd_rom = div == 5'd27;             // rom1 slot for the sound CPU (data latched at 28)
wire       ym_ce   = div[3:0] == 4'd7 && !pause; // YM3526 clock 3 MHz
wire       mcu_ce  = div[3:0] == 4'd11 && !pause; // MCU oscillator 3 MHz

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

wire line_end  = ce_px && hc == 9'd383;        // the next raster line starts next clk
wire vbl_start = line_end && vc == 9'd247;

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] a   = t65_0_o.a;
wire  [7:0] do_ = t65_0_o.dout;
wire        rd  = t65_0_o.rw;
wire        cpu_we = cpu_ce && !rd;

wire sel_ram  = a[15:11] == 5'b00000;          // 0000-07FF (0780-07DF sprites)
wire sel_fg   = a[15:11] == 5'b00010;          // 1000-17FF
wire sel_bg   = a[15:11] == 5'b00100;          // 2000-27FF
wire sel_pal  = a >= 16'h3050 && a <= 16'h307F;
wire sel_rom  = a[15:14] != 2'b00;             // 4000-FFFF

logic [7:0] palram [0:47];
logic [7:0] cpu_rom_q;
logic       irq, page, latch_full, host_flag, mcu_flag, latch_drv;
logic [7:0] host_latch, mcu_latch, pb_q, pbd_q;
logic [7:0] scroll, snd_latch;

wire [7:0] in0  = in_ports[7:0];
wire [7:0] in1  = in_ports[15:8];
wire [7:0] dsw1 = {~vblank, in_ports[22:16]};  // bit 7 = vblank, active low
wire [7:0] dsw2 = in_ports[31:24];

logic [7:0] cpu_di;
always_comb begin
    cpu_di = 8'h00;
    if (sel_rom)                  cpu_di = cpu_rom_q;
    else if (sel_ram)             cpu_di = pr_o[0].a_q;
    else if (sel_fg)              cpu_di = pr_o[2].a_q;
    else if (sel_bg)              cpu_di = pr_o[3].a_q;
    else if (a == 16'h3000)       cpu_di = in0;
    else if (a == 16'h3010)       cpu_di = in1;
    else if (a == 16'h3020)       cpu_di = dsw2;
    else if (a == 16'h3030)       cpu_di = dsw1;
    else if (a == 16'h3040)       cpu_di = mcu_latch;
    else if (a == 16'h3041)       cpu_di = {6'd0, ~host_flag, ~mcu_flag};
end

always_comb begin
    t65_0_i.res_n  = ~reset;
    t65_0_i.enable = cpu_ce;
    t65_0_i.rdy    = 1'b1;
    t65_0_i.irq_n  = ~irq;
    t65_0_i.nmi_n  = 1'b1;
    t65_0_i.di     = cpu_di;
end

// IRQ: set at the start of vblank; cleared when the CPU fetches the IRQ vector (HOLD_LINE acknowledge)
always_ff @(posedge clk) begin
    if (reset) irq <= 1'b0;
    else begin
        if (cpu_ce && rd && a == 16'hFFFE) irq <= 1'b0;
        if (vbl_start) irq <= 1'b1;
    end
end

// 3000 page select (bit 0), 3010 sound latch, 3020 bg scroll, 3050-307F palette RAM (R 3050-305F, G 3060-306F,
// B 3070-307F, low nibble)
always_ff @(posedge clk) begin
    if (reset) begin
        page   <= 1'b0;
        scroll <= 8'h00;
    end else if (cpu_we) begin
        if (sel_pal)          palram[6'(a - 16'h3050)] <= do_;
        if (a == 16'h3000)    page   <= do_[0];
        if (a == 16'h3020)    scroll <= do_;
    end
end

/////////////////////////////  MCU interface  /////////////////////////////

// MCU port B event: a change of the PB latch under DDR, or of the DDR (the port write that reaches the interface)
wire [7:0] mpb    = mc68705p3_0_o.pb_out;
wire [7:0] mpbd   = mc68705p3_0_o.pb_ddr;
wire       pb_ev = mpbd != pbd_q || ((mpb ^ pb_q) & mpbd) != 8'd0;
wire [7:0] pa_v  = mc68705p3_0_o.pa_out & (latch_drv ? host_latch : 8'hFF);   // PA as the host latch sees it

always_ff @(posedge clk) begin
    if (reset) begin
        host_flag  <= 1'b0;
        mcu_flag   <= 1'b0;
        latch_drv  <= 1'b0;
        host_latch <= 8'hFF;
        mcu_latch  <= 8'hFF;
        pb_q       <= 8'hFF;
        pbd_q      <= 8'h00;
    end else begin
        if (cpu_we && a == 16'h3040) begin
            host_latch <= do_;
            host_flag  <= 1'b1;
        end
        if (cpu_ce && rd && a == 16'h3040) mcu_flag <= 1'b0;
        if (pb_ev) begin
            pbd_q <= mpbd;
            pb_q  <= mpb;
            if (mpb[1]) begin
                latch_drv <= 1'b0;
                if (!pb_q[1]) host_flag <= 1'b0;
            end else
                latch_drv <= 1'b1;
            if (!mpb[2]) begin
                mcu_flag <= 1'b1;
                if (pb_q[2]) mcu_latch <= pa_v;
            end
        end
    end
end

always_comb begin
    mc68705p3_0_i.reset    = reset;
    mc68705p3_0_i.ce_4m    = mcu_ce;
    mc68705p3_0_i.irq_n    = ~host_flag;
    mc68705p3_0_i.pa_in    = latch_drv ? host_latch : 8'hFF;
    mc68705p3_0_i.pb_in    = 8'hFF;
    mc68705p3_0_i.pc_in    = {6'b111111, ~mcu_flag, host_flag};   // P3: bits 3:0 (upper bits unused)
    mc68705p3_0_i.rom_wr   = 1'b0;
    mc68705p3_0_i.rom_addr = 12'd0;
    mc68705p3_0_i.rom_data = 8'd0;
    mc68705p3_0_i.pd_in    = 8'hFF;              // R3-only fields of the pool type: tied (P3)
    mc68705p3_0_i.an_in    = 32'hFFFFFFFF;
end

/////////////////////////////  Sound CPU  /////////////////////////////

wire [15:0] sa   = m6809_0_o.a;
wire  [7:0] sdo  = m6809_0_o.dout;
wire        srd  = m6809_0_o.rw;
wire        snd_we = snd_ce && !srd;

wire s_sel_ram = sa[15:12] == 4'h0;            // 0000-0FFF
wire s_sel_rom = sa[15:14] != 2'b00;           // 4000-FFFF

logic [7:0] snd_rom_q;
always_ff @(posedge clk) if (div == 5'd28) snd_rom_q <= rom1_d;
always_ff @(posedge clk) if (div == 5'd30) cpu_rom_q <= rom1_d;

always_comb rom1_a = snd_rom ? SND_BASE + {2'd0, sa - 16'h4000} : {2'd0, a - 16'h4000};

logic [7:0] snd_di;
always_comb begin
    snd_di = 8'h00;
    if (s_sel_rom)            snd_di = snd_rom_q;
    else if (s_sel_ram)       snd_di = pr_o[4].a_q;
    else if (sa == 16'h2004)  snd_di = snd_latch;
end

logic [7:0] dac;

always_comb begin
    m6809_0_i.reset_n = ~reset;
    m6809_0_i.halt_n  = 1'b1;
    m6809_0_i.cen4    = 1'b0;
    m6809_0_i.e       = snd_e_lv;
    m6809_0_i.q       = snd_q_lv;
    m6809_0_i.mrdy    = 1'b1;
    m6809_0_i.dmabreq_n = 1'b1;
    m6809_0_i.tsc     = 1'b0;
    m6809_0_i.irq_n   = ~latch_full;
    m6809_0_i.firq_n  = ym3526_0_o.irq_n;
    m6809_0_i.nmi_n   = 1'b1;
    m6809_0_i.d       = snd_di;
end

// sound latch: written by the main CPU at 3010 (sound IRQ), read by the sound CPU at 2004 (clears it); 2002 DAC
always_ff @(posedge clk) begin
    if (reset) begin
        latch_full <= 1'b0;
        snd_latch  <= 8'h00;
        dac        <= 8'h00;
    end else begin
        if (cpu_we && a == 16'h3010) begin
            snd_latch  <= do_;
            latch_full <= 1'b1;
        end
        if (snd_ce && srd && sa == 16'h2004) latch_full <= 1'b0;
        if (snd_we && sa == 16'h2002) dac <= sdo;
    end
end

/////////////////////////////  YM3526 + DAC  /////////////////////////////

// sound CPU 2000 = address, 2001 = data: a write = a 2 clk /CS + /WR strobe with A0 / D held
logic [1:0] ym_cnt;
logic       ym_a0;
logic [7:0] ym_din;
always_ff @(posedge clk) begin
    if (reset) ym_cnt <= 2'd0;
    else if (snd_we && sa[15:1] == 15'h1000) begin
        ym_cnt <= 2'd2;
        ym_a0  <= sa[0];
        ym_din <= sdo;
    end else if (ym_cnt != 2'd0) ym_cnt <= ym_cnt - 2'd1;
end

always_comb begin
    ym3526_0_i.rst  = reset;
    ym3526_0_i.ce   = ym_ce;
    ym3526_0_i.cs_n = ym_cnt == 2'd0;
    ym3526_0_i.we_n = ym_cnt == 2'd0;
    ym3526_0_i.rd_n = 1'b1;
    ym3526_0_i.a0   = ym_a0;
    ym3526_0_i.din  = ym_din;
    ym3526_0_i.ic_n = 1'b1;
    ym3526_0_i.opl2 = 1'b0;                     // YM3526 (TYPE 0 ignores it)
end

// YM3526 at 1.0, 8-bit DAC (-1 .. +1) at 0.40, one speaker
logic signed [15:0] ym_snd;
always_ff @(posedge clk) if (ym3526_0_o.sample_ce) ym_snd <= ym3526_0_o.snd;
wire signed [20:0] dac_v   = (($signed({13'd0, dac}) - 21'sd128) * 21'sd1638) >>> 4;
wire signed [20:0] snd_sum = $signed({{5{ym_snd[15]}}, ym_snd}) + dac_v;
always_ff @(posedge clk)
    audio <= (snd_sum > 21'sd32767) ? 16'sd32767 : (snd_sum < -21'sd32768) ? -16'sd32768 : snd_sum[15:0];

/////////////////////////////  Background + front chars (per pixel, 8 clk)  /////////////////////////////

wire       flp = crt_flip;
wire [7:0] gx  = hc[7:0] ^ {8{flp}};
wire [7:0] gy  = vc[7:0] ^ {8{flp}};

// background page: 16 columns x 32 rows of 16 x 16 tiles, column-major from the right: offs = (15 - col) * 32 + row;
// tiles in rows 16-31 are flipped vertically. Screen row y shows page row y + scroll.
wire [8:0] by     = {1'b0, gy} + {1'b0, scroll};
wire [8:0] bg_off = {~gx[7:4], by[8:4]};
// front chars: offs = (31 - col) * 32 + row
wire [9:0] fg_off = {~gx[7:3], gy[7:3]};

logic [7:0] fgv, bgv;                          // video bytes (ph1)
logic [7:0] s_fgv, s_fga, s_bgv, s_bga;        // entries (ph2)
logic [2:0] s_fx, s_fy;
logic [3:0] s_bx, s_by;
logic       s_bflip, s_vis;
logic [7:0] fg_2, fg_1, fg_0, bg_2, bg_1, bg_0; // planes: fg ph4-ph6, bg ph7, ph0', ph1'
logic [7:0] spr_px;                            // line buffer entry (ph7)

always_ff @(posedge clk) begin
    if (ph == 3'd1) begin
        fgv <= pr_o[2].b_q;
        bgv <= pr_o[3].b_q;
    end
    if (ph == 3'd2) begin
        s_fgv   <= fgv;
        s_fga   <= pr_o[2].b_q;
        s_bgv   <= bgv;
        s_bga   <= pr_o[3].b_q;
        s_fx    <= gx[2:0];
        s_fy    <= gy[2:0];
        s_bx    <= gx[3:0];
        s_by    <= by[3:0];
        s_bflip <= by[8];
        s_vis   <= h_vis && v_vis;
    end
    if (ph == 3'd4) fg_2 <= rom0_d;
    if (ph == 3'd5) fg_1 <= rom0_d;
    if (ph == 3'd6) fg_0 <= rom0_d;
    if (ph == 3'd7) begin
        bg_2   <= rom0_d;
        spr_px <= pr_o[5].b_q;
    end
    if (ph == 3'd0) bg_1 <= rom0_d;
    if (ph == 3'd1) bg_0 <= rom0_d;
end

// chars: code = video + 256 * (colour & 7), modulo 1024; 8 bytes per char, bit 7 = x 0; planes +0x4000 / +0x2000 / +0
wire [9:0]  fg_code = {s_fga[1:0], s_fgv};
wire [15:0] fg_ad   = {3'd0, fg_code, s_fy};
// tiles: code = video + 256 * (colour & 3); 32 bytes per tile, x 0-7 at +16, bit 7 = x 0; planes +0x10000 / +0x8000 / +0
wire [3:0]  bg_row  = s_bflip ? 4'd15 - s_by : s_by;
wire [16:0] bg_ad   = {2'd0, s_bga[1:0], s_bgv, 5'd0} + {13'd0, bg_row} + (s_bx[3] ? 17'd0 : 17'd16);

always_comb begin
    case (ph)
        3'd3:    rom0_a = CH_BASE + {2'd0, fg_ad} + 18'h04000;
        3'd4:    rom0_a = CH_BASE + {2'd0, fg_ad} + 18'h02000;
        3'd5:    rom0_a = CH_BASE + {2'd0, fg_ad};
        3'd6:    rom0_a = TI_BASE + {1'b0, bg_ad} + 18'h10000;
        3'd7:    rom0_a = TI_BASE + {1'b0, bg_ad} + 18'h08000;
        3'd0:    rom0_a = TI_BASE + {1'b0, bg_ad};
        default: rom0_a = 18'd0;
    endcase
end

// pens of the pixel, chosen in ph2 of the next pixel (its bg plane 0 arrives in ph1')
logic [2:0] k_fg, k_bg;
logic [1:0] k_fgcol, k_bgcol;
always_ff @(posedge clk) if (ph == 3'd7) begin
    k_fg    <= 3'd7 - s_fx;
    k_bg    <= 3'd7 - s_bx[2:0];
    k_fgcol <= s_fga[5:4];
    k_bgcol <= s_bga[5:4];
end

wire [2:0] fg_pen = {fg_2[k_fg], fg_1[k_fg], fg_0[k_fg]};
wire [2:0] bg_pen = {bg_2[k_bg], bg_1[k_bg], bg_0[k_bg]};

// colour: front char (pen != 0) PROM col * 8 + pen, sprite (pen != 0) palette RAM col * 8 + pen, else background
// PROM 32 + col * 8 + pen
logic       c_ram, c_vis;
logic [5:0] c_idx;
logic [3:0] c_pal;
always_ff @(posedge clk) if (ph == 3'd2) begin
    c_vis <= s_vis;
    if (fg_pen != 3'd0) begin
        c_ram <= 1'b0;
        c_idx <= {1'b0, k_fgcol, fg_pen};
    end else if (spr_px[2:0] != 3'd0) begin
        c_ram <= 1'b1;
        c_pal <= spr_px[3:0];
    end else begin
        c_ram <= 1'b0;
        c_idx <= {1'b1, k_bgcol, bg_pen};
    end
end

always_comb begin
    case (ph)
        3'd3:    prom_a = {3'd0, c_idx};             // R bits 0-3, G bits 4-7
        3'd4:    prom_a = {3'd1, c_idx};             // B bits 0-3 at +64
        default: prom_a = 9'd0;
    endcase
end

logic [7:0] prg, pb;
always_ff @(posedge clk) begin
    if (ph == 3'd4) prg <= prom_d;
    if (ph == 3'd5) pb  <= prom_d;
end

function automatic [7:0] w4(input logic [3:0] v);
    w4 = (v[0] ? 8'h0E : 8'h00) + (v[1] ? 8'h1F : 8'h00) + (v[2] ? 8'h43 : 8'h00) + (v[3] ? 8'h8F : 8'h00);
endfunction

always_ff @(posedge clk) if (ph == 3'd6) begin
    if (!c_vis) begin
        video_r <= 8'd0;
        video_g <= 8'd0;
        video_b <= 8'd0;
    end else if (c_ram) begin
        video_r <= w4(palram[{2'd0, c_pal}][3:0]);
        video_g <= w4(palram[6'd16 + {2'd0, c_pal}][3:0]);
        video_b <= w4(palram[6'd32 + {2'd0, c_pal}][3:0]);
    end else begin
        video_r <= w4(prg[3:0]);
        video_g <= w4(prg[7:4]);
        video_b <= w4(pb[3:0]);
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
// Sprite RAM 0780-07DF: 24 entries of 4 bytes, later entries on top, pen 0 transparent; byte 0 bit 0 enable, bit 1
// flip y, bit 2 flip x, bit 3 colour, bits 7-4 code bits 11-8; byte 1 code, byte 2 y (top = (240 - y) & 0xFF),
// byte 3 x (left = 239 - x). Code modulo the 3584 sprites. Graphics: 6 DDR3 row reads per sprite line (3 planes x
// 2 halves), the byte of the row inside each 8-byte word.
typedef enum logic [2:0] { SP_IDLE, SP_A0, SP_A1, SP_A2, SP_A3, SP_EV, SP_FETCH, SP_DRAW } sp_t;
sp_t        sp;
logic [4:0] offs;
logic [7:0] s_attr, s_code, s_y;
logic [7:0] ln;
logic       wr_half;
logic [11:0] s_cd;
logic [3:0] s_row;
logic [7:0] s_x;
logic [2:0] f_n, f_got;                           // row reads issued / answered for this sprite
logic [3:0] f_drop;                               // answers still due from a sprite cut off by the line end
logic [7:0] gb [0:5];                             // L P2 P1 P0, R P2 P1 P0
logic [3:0] d_i;

wire        line_start = line_end;
wire  [8:0] nxt_vc     = (vc == 9'd271) ? 9'd0 : vc + 9'd1;
wire  [8:0] prep_vc    = (nxt_vc == 9'd271) ? 9'd0 : nxt_vc + 9'd1;
wire        prep_vis   = prep_vc >= 9'd8 && prep_vc < 9'd248;

// the sprite list did not finish before the line it prepares started (graphics fetch too slow)
wire        spr_late   = line_start && sp != SP_IDLE;

wire  [7:0] sy_c  = 8'd240 - s_y;
wire  [7:0] row_a = ln - sy_c;
wire        hit_a = s_attr[0] && ln >= sy_c && row_a < 8'd16;

wire [11:0] cd_raw = {s_attr[7:4], s_code};
wire [11:0] cd_mod = (cd_raw >= 12'd3584) ? cd_raw - 12'd3584 : cd_raw;

logic [1:0] sp_byte;
always_comb begin
    case (sp)
        SP_A1:   sp_byte = 2'd1;
        SP_A2:   sp_byte = 2'd2;
        SP_A3:   sp_byte = 2'd3;
        default: sp_byte = 2'd0;
    endcase
end

// row read n: L half (x 0-7) at +16, R half at +0; planes P2 +0, P1 +0x1C000, P0 +0x38000
wire  [3:0] f_row  = s_attr[1] ? 4'd15 - s_row : s_row;
wire [24:0] f_base = SP_DDR + {8'd0, s_cd, 5'd0} + {21'd0, f_row};
logic [24:0] f_ad;
always_comb begin
    case (f_n)
        3'd0:    f_ad = f_base + 25'h00010;
        3'd1:    f_ad = f_base + 25'h1C010;
        3'd2:    f_ad = f_base + 25'h38010;
        3'd3:    f_ad = f_base;
        3'd4:    f_ad = f_base + 25'h1C000;
        default: f_ad = f_base + 25'h38000;
    endcase
end

// at most 8 reads outstanding (ddr_rom ROW_INFL), counting answers still due from a cut-off sprite
wire  [3:0] f_out = f_drop + 4'(f_n - f_got);
assign ddr_row_req  = sp == SP_FETCH && f_n < 3'd6 && !line_start && f_out < 4'd8;
assign ddr_row_addr = f_ad;

// draw: pixel d_i shows sprite column (flip x ? 15 - d_i : d_i), bit 7 = column 0 of each half
wire [3:0] d_c   = s_attr[2] ? 4'd15 - d_i : d_i;
wire [2:0] d_bit = 3'd7 - d_c[2:0];
wire [2:0] d_pen = d_c[3] ? {gb[3][d_bit], gb[4][d_bit], gb[5][d_bit]} : {gb[0][d_bit], gb[1][d_bit], gb[2][d_bit]};
wire signed [9:0] d_x = 10'sd239 - $signed({2'b00, s_x}) + $signed({6'd0, d_i});
wire        d_in  = d_x >= 10'sd0 && d_x < 10'sd256;

wire        ans      = ddr_row_rdy && f_drop == 4'd0;
wire        rdy_drop = ddr_row_rdy && f_drop != 4'd0;
wire  [7:0] ans_b  = ddr_row_q[{f_row[2:0], 3'b000} +: 8];

always_ff @(posedge clk) begin
    if (ans) gb[f_got] <= ans_b;

    if (reset) begin
        sp     <= SP_IDLE;
        f_drop <= 4'd0;
    end else if (line_start) begin
        sp      <= prep_vis ? SP_A0 : SP_IDLE;
        offs    <= 5'd0;
        ln      <= prep_vc[7:0] ^ {8{flp}};
        wr_half <= prep_vc[0];
        // answers of a cut-off sprite still on their way are dropped
        f_drop  <= f_drop - 4'(rdy_drop) + ((sp == SP_FETCH) ? 4'(f_n - f_got) - 4'(ans) : 4'd0);
    end else begin
        if (rdy_drop) f_drop <= f_drop - 4'd1;
        case (sp)
            SP_A0: sp <= SP_A1;
            SP_A1: begin s_attr <= pr_o[0].b_q; sp <= SP_A2; end
            SP_A2: begin s_code <= pr_o[0].b_q; sp <= SP_A3; end
            SP_A3: begin s_y    <= pr_o[0].b_q; sp <= SP_EV; end
            SP_EV: begin
                s_x <= pr_o[0].b_q;
                if (hit_a) begin
                    s_cd  <= cd_mod;
                    s_row <= row_a[3:0];
                    f_n   <= 3'd0;
                    f_got <= 3'd0;
                    sp    <= SP_FETCH;
                end else begin
                    offs <= offs + 5'd1;
                    sp   <= (offs == 5'd23) ? SP_IDLE : SP_A0;
                end
            end
            SP_FETCH: begin
                if (ddr_row_req) f_n <= f_n + 3'd1;
                if (ans) f_got <= f_got + 3'd1;
                if (ans && f_got == 3'd5) begin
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
    // block 0: work RAM 0000-07FF (sprites 0780-07DF); port B = sprite engine, hiscore while it reads / writes
    pr_i[0].a_addr = {5'd0, a[10:0]};
    pr_i[0].a_d    = do_;
    pr_i[0].a_we   = cpu_we && sel_ram;
    pr_i[0].b_addr = hs_access ? hs_address : {5'd0, 4'hF, offs, sp_byte};   // 0780 + 4 * offs + byte
    pr_i[0].b_d    = hs_data_in;
    pr_i[0].b_we   = hs_access && hs_write;

    pr_i[1] = '0;

    // block 2: front chars, video 1000-13FF -> 000-3FF, colour 1400-17FF -> 400-7FF; port B = video
    pr_i[2].a_addr = {5'd0, a[10:0]};
    pr_i[2].a_d    = do_;
    pr_i[2].a_we   = cpu_we && sel_fg;
    pr_i[2].b_addr = {5'd0, ph == 3'd1, fg_off};
    pr_i[2].b_d    = 8'd0;
    pr_i[2].b_we   = 1'b0;

    // block 3: background pages, page p video at p * 0x400, colour at p * 0x400 + 0x200; port B = video
    pr_i[3].a_addr = {5'd0, a[10:0]};
    pr_i[3].a_d    = do_;
    pr_i[3].a_we   = cpu_we && sel_bg;
    pr_i[3].b_addr = {5'd0, page, ph == 3'd1, bg_off};
    pr_i[3].b_d    = 8'd0;
    pr_i[3].b_we   = 1'b0;

    // block 4: sound RAM 0000-0FFF
    pr_i[4].a_addr = {4'd0, sa[11:0]};
    pr_i[4].a_d    = sdo;
    pr_i[4].a_we   = snd_we && s_sel_ram;
    pr_i[4].b_addr = 16'd0;
    pr_i[4].b_d    = 8'd0;
    pr_i[4].b_we   = 1'b0;

    // block 5: sprite line buffer; port A = engine (opaque pixels only), port B = display read + clear
    pr_i[5].a_addr = {7'd0, wr_half, d_x[7:0]};
    pr_i[5].a_d    = {4'd0, s_attr[3], d_pen};
    pr_i[5].a_we   = sp == SP_DRAW && d_in && d_pen != 3'd0;
    pr_i[5].b_addr = {7'd0, vc[0], gx};
    pr_i[5].b_d    = 8'd0;
    pr_i[5].b_we   = ph == 3'd7 && h_vis && v_vis;
end

assign hs_data_out = pr_o[0].b_q;

endmodule
