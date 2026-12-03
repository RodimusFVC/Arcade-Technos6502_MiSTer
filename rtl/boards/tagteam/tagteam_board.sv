//============================================================================
//  tagteam_board.sv - The Big Pro Wrestling! / Tag Team Wrestling (Technos Japan 1983)
//  Copyright (C) 2026 Rodimus
//
//  Based on MAME technos/tagteam.cpp (Steve Ellenoff, Brad Oliver, BSD-3-Clause)
//  Based on MAME video/resnet.cpp (Couriersud, BSD-3-Clause)
//  Based on MAME lib/util/palette.cpp (Aaron Giles, BSD-3-Clause)
//  48 MHz clock: pixel 6 MHz (/8), main M6502 1.5 MHz (/32), sound M6502 1 MHz (/48), PSGs (AY-3-8910) 1.5 MHz.
//  Raster 384 x 272, visible 256 x 240 (lines 8-247). One timer at lines 8, 24 ... 248: main IRQ (held until a write
//  to 2003) and, when the sound NMI mask is set, a sound CPU NMI. Main NMI while a coin input is active.
//  Pools: t65_0 main CPU, t65_1 sound CPU, ay8910_0 / 1 PSGs, RAM blocks 0 (work 0000-07FF, port B = hiscore),
//  2 (video 4800-4BFF + colour 4C00-4FFF, also at 4000-47FF with x / y swapped; port B = tile video in pixel phases
//  0-1, sprite engine in phases 2-6), 4 (sound RAM 0000-03FF), 5 (sprite line buffer). rom0 = tile fetch + sound
//  CPU (one slot per sound cycle in pixel phase 7), rom1 = main CPU (one slot per CPU cycle) + sprite engine,
//  prom = palette PROM (read by the palette builder only).
//  Palette: 32 colours, built after reset from the PROM through the resistor network and the luminance normalisation.
//  Sprites: 8 in video RAM 00-1F (attribute, code, y, x) with a wrap-around part (code at 20-3F) 256 lines lower.
//  Flip (2000 bit 0) and CRT Flip mirror the whole picture about the visible area (x -> 255 - x, y -> 255 - y).
//============================================================================

module tagteam_board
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
    input  logic        hs_write
);

// index-0 bases of the board's regions (tools/gen_mra.py REGION_OVERRIDE tagteam)
localparam logic [17:0] SND_BASE = 18'h08000;  // sound CPU 4000-FFFF
localparam logic [17:0] GFX_BASE = 18'h14000;  // gfx (0x12000: planes 0x6000 apart, chars and sprites)

/////////////////////////////  Clock enables  /////////////////////////////

logic [4:0] div;
always_ff @(posedge clk) div <= div + 5'd1;

logic [5:0] sdiv;                              // sound CPU cycle, 48 clk
always_ff @(posedge clk) sdiv <= (sdiv == 6'd47) ? 6'd0 : sdiv + 6'd1;

wire [2:0] ph      = div[2:0];
wire       ce_px   = ph == 3'd7;               // last clk of a pixel: raster counters step
wire       cpu_ce  = div == 5'd31 && !pause;   // main M6502 cycle
wire       cpu_rom = div == 5'd29;             // rom1 slot for the main CPU (data latched at 30)
wire       snd_ce  = sdiv == 6'd47 && !pause;  // sound M6502 cycle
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

// timer at the start of lines 8, 24 ... 248
wire tick = ce_px && hc == 9'd383 && vc != 9'd271 && (vc + 9'd1) < 9'd256 && (vc[3:0] + 4'd1) == 4'h8;

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] a   = t65_0_o.a;
wire  [7:0] do_ = t65_0_o.dout;
wire        rd  = t65_0_o.rw;
wire        cpu_we = cpu_ce && !rd;

wire sel_ram  = a[15:11] == 5'b00000;          // 0000-07FF
wire sel_io   = a[15:2]  == 14'h0800;          // 2000-2003
wire sel_vidm = a[15:11] == 5'b01000;          // 4000-47FF video / colour, x and y swapped
wire sel_vid  = a[15:11] == 5'b01001;          // 4800-4FFF video / colour
wire sel_rom  = a[15];

logic [7:0] cpu_rom_q;
logic       irq, flip, pbank, latch_full;
logic [7:0] snd_latch;

always_ff @(posedge clk) if (div == 5'd30) cpu_rom_q <= rom1_d;

wire [7:0] p1   = in_ports[7:0];
wire [7:0] p2   = in_ports[15:8];
wire [7:0] dsw1 = {~vblank, in_ports[22:16]};  // bit 7 = vblank, active low
wire [7:0] dsw2 = in_ports[31:24];

// block 2 address of a CPU video access: 4800-4FFF direct, 4000-47FF with the 32 x 32 coordinates swapped
wire [10:0] vid_ca = sel_vidm ? {a[10], a[4:0], a[9:5]} : a[10:0];

logic [7:0] cpu_di;
always_comb begin
    cpu_di = 8'h00;
    if (sel_rom)                 cpu_di = cpu_rom_q;
    else if (sel_ram)            cpu_di = pr_o[0].a_q;
    else if (sel_vid || sel_vidm) cpu_di = pr_o[2].a_q;
    else if (sel_io) begin
        case (a[1:0])
            2'd0: cpu_di = p2;
            2'd1: cpu_di = p1;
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
    t65_0_i.nmi_n  = p1[6] & p1[7];
    t65_0_i.di     = cpu_di;
end

// 2000 flip (bit 0), 2001 palette bank (bit 7), 2002 sound latch, 2003 IRQ clear
always_ff @(posedge clk) begin
    if (reset) begin
        irq   <= 1'b0;
        flip  <= 1'b0;
        pbank <= 1'b0;
    end else begin
        if (tick) irq <= 1'b1;
        if (cpu_we && sel_io) begin
            case (a[1:0])
                2'd0: flip  <= do_[0];
                2'd1: pbank <= do_[7];
                2'd3: irq   <= 1'b0;
                default: ;
            endcase
        end
    end
end

/////////////////////////////  Sound CPU  /////////////////////////////

wire [15:0] sa   = t65_1_o.a;
wire  [7:0] sdo  = t65_1_o.dout;
wire        srd  = t65_1_o.rw;
wire        snd_we = snd_ce && !srd;

wire s_sel_ram = sa[15:10] == 6'b000000;       // 0000-03FF
wire s_sel_io  = sa[15:3]  == 13'h0400;        // 2000-2007
wire s_sel_rom = sa[15:14] != 2'b00;           // 4000-FFFF

// ROM slot: the first pixel phase 7 in sound clk 38-45 (always one), data the clk after
logic       s_got, s_req;
logic [7:0] snd_rom_q;
wire        s_issue = sdiv >= 6'd38 && sdiv <= 6'd45 && ph == 3'd7 && !s_got;
always_ff @(posedge clk) begin
    s_req <= s_issue;
    if (s_req) snd_rom_q <= rom0_d;
    if (sdiv == 6'd47)  s_got <= 1'b0;
    else if (s_issue)   s_got <= 1'b1;
end

logic [7:0] snd_di;
always_comb begin
    snd_di = 8'h00;
    if (s_sel_rom)                         snd_di = snd_rom_q;
    else if (s_sel_ram)                    snd_di = pr_o[4].a_q;
    else if (s_sel_io && sa[2:0] == 3'd7)  snd_di = snd_latch;
end

logic       snd_nmi_mask;
logic [5:0] snd_nmi_cnt;                       // NMI pulse: low for one sound cycle
logic [7:0] dac;

always_comb begin
    t65_1_i.res_n  = ~reset;
    t65_1_i.enable = snd_ce;
    t65_1_i.rdy    = 1'b1;
    t65_1_i.irq_n  = ~latch_full;
    t65_1_i.nmi_n  = snd_nmi_cnt == 6'd0;
    t65_1_i.di     = snd_di;
end

// sound latch: written by the main CPU at 2002 (sound IRQ), read by the sound CPU at 2007 (clears it)
always_ff @(posedge clk) begin
    if (reset) begin
        latch_full   <= 1'b0;
        snd_latch    <= 8'h00;
        snd_nmi_mask <= 1'b0;
        snd_nmi_cnt  <= 6'd0;
        dac          <= 8'h00;
    end else begin
        if (cpu_we && sel_io && a[1:0] == 2'd2) begin
            snd_latch  <= do_;
            latch_full <= 1'b1;
        end
        if (snd_ce && srd && s_sel_io && sa[2:0] == 3'd7) latch_full <= 1'b0;
        if (snd_we && s_sel_io && sa[2:0] == 3'd4) dac <= sdo;
        if (snd_we && s_sel_io && sa[2:0] == 3'd5) snd_nmi_mask <= sdo[0];
        if (tick && snd_nmi_mask)       snd_nmi_cnt <= 6'd48;
        else if (snd_nmi_cnt != 6'd0)   snd_nmi_cnt <= snd_nmi_cnt - 6'd1;
    end
end

/////////////////////////////  PSGs + DAC  /////////////////////////////

// sound CPU 2000 / 2002 = PSG 1 / 2 data, 2001 / 2003 = address; a bus access = 2 clk with din = the CPU's data
logic [1:0] ay_cnt  [0:1];
logic       ay_data [0:1];
logic [7:0] ay_din;
always_ff @(posedge clk) begin
    for (int i = 0; i < 2; i++) begin
        if (reset) ay_cnt[i] <= 2'd0;
        else if (snd_we && s_sel_io && sa[2] == 1'b0 && sa[1] == i[0]) begin
            ay_cnt[i]  <= 2'd2;
            ay_data[i] <= ~sa[0];
        end else if (ay_cnt[i] != 2'd0) ay_cnt[i] <= ay_cnt[i] - 2'd1;
    end
    if (snd_we && s_sel_io && sa[2] == 1'b0) ay_din <= sdo;
end

always_comb begin
    ay8910_0_i.rst    = reset;
    ay8910_0_i.ce     = psg_ce;
    ay8910_0_i.sel    = 1'b1;
    ay8910_0_i.bdir   = ay_cnt[0] != 2'd0;
    ay8910_0_i.bc2    = 1'b1;
    ay8910_0_i.bc1    = ay_cnt[0] != 2'd0 && !ay_data[0];
    ay8910_0_i.din    = ay_din;
    ay8910_0_i.ioa_in = 8'hFF;
    ay8910_0_i.iob_in = 8'hFF;
    ay8910_0_i.ym     = 1'b0;

    ay8910_1_i.rst    = reset;
    ay8910_1_i.ce     = psg_ce;
    ay8910_1_i.sel    = 1'b1;
    ay8910_1_i.bdir   = ay_cnt[1] != 2'd0;
    ay8910_1_i.bc2    = 1'b1;
    ay8910_1_i.bc1    = ay_cnt[1] != 2'd0 && !ay_data[1];
    ay8910_1_i.din    = ay_din;
    ay8910_1_i.ioa_in = 8'hFF;
    ay8910_1_i.iob_in = 8'hFF;
    ay8910_1_i.ym     = 1'b0;
end

// both PSGs and the 8-bit DAC (-1 .. +1) into one speaker at 0.25 each
wire signed [18:0] psg_sum = $signed({ay8910_0_o.mix[17], ay8910_0_o.mix}) + $signed({ay8910_1_o.mix[17], ay8910_1_o.mix});
wire signed [19:0] dac_v   = ($signed({12'd0, dac}) - 20'sd128) * 20'sd64;
wire signed [19:0] snd_sum = $signed({{3{psg_sum[18]}}, psg_sum[18:2]}) + dac_v;
always_ff @(posedge clk)
    audio <= (snd_sum > 20'sd32767) ? 16'sd32767 : (snd_sum < -20'sd32768) ? -16'sd32768 : snd_sum[15:0];

/////////////////////////////  Palette builder  /////////////////////////////

// Per PROM entry: R bits 2-0, G 5-3, B 7-6 through 4.7k / 3.3k / 1.5k (B 3.3k / 1.5k) from TTL outputs, then a
// luminance normalisation over the 32 entries: y = 299 r + 587 g + 114 b stretched to 0-255 with the chroma kept.
function automatic [7:0] lrg(input logic [2:0] k);
    case (k)
        3'd0: lrg = 8'd2;   3'd1: lrg = 8'd38;  3'd2: lrg = 8'd54;  3'd3: lrg = 8'd90;
        3'd4: lrg = 8'd114; 3'd5: lrg = 8'd151; 3'd6: lrg = 8'd167; default: lrg = 8'd204;
    endcase
endfunction

function automatic [7:0] lbl(input logic [1:0] k);
    case (k)
        2'd0: lbl = 8'd2; 2'd1: lbl = 8'd65; 2'd2: lbl = 8'd140; default: lbl = 8'd204;
    endcase
endfunction

logic [7:0] pal_r [0:31];
logic [7:0] pal_g [0:31];
logic [7:0] pal_b [0:31];

typedef enum logic [2:0] { PB_SCAN, PB_FIND, PB_READ, PB_DIV, PB_STEP, PB_STORE, PB_DONE } pb_t;
pb_t         pbs;
logic  [4:0] pi;                               // entry
logic        pwait;
logic  [7:0] cr, cg, cb;                       // resistor levels of the entry
logic [17:0] cy, ymin, ymax;
logic  [2:0] pk;                               // division step 0-7
logic  [7:0] y1;
logic signed [10:0] cu, cv, tgt, t1, t2, t3, t4;
logic [31:0] dv_num, dv_q;
logic [32:0] dv_rem;
logic [19:0] dv_den;
logic  [5:0] dv_n;
logic        dv_neg;

wire  [7:0] prom_r = lrg(prom_d[2:0]);
wire  [7:0] prom_g = lrg(prom_d[5:3]);
wire  [7:0] prom_b = lbl(prom_d[7:6]);
wire [17:0] prom_y = 18'(prom_r) * 18'd299 + 18'(prom_g) * 18'd587 + 18'(prom_b) * 18'd114;

assign prom_a = {4'd0, pi};

// division step k: numerator magnitude, sign, divisor
wire signed [10:0] d_b = $signed({3'd0, cb}) - $signed({3'd0, y1});
wire signed [10:0] d_r = $signed({3'd0, cr}) - $signed({3'd0, y1});
wire  [9:0] ab = d_b[10] ? 10'(-d_b) : d_b[9:0];
wire  [9:0] ar = d_r[10] ? 10'(-d_r) : d_r[9:0];
wire  [9:0] au = cu[10] ? 10'(-cu) : cu[9:0];
wire  [9:0] av = cv[10] ? 10'(-cv) : cv[9:0];

logic [31:0] k_num;
logic        k_neg;
logic [19:0] k_den;
always_comb begin
    k_den = 20'd1000;
    k_neg = 1'b0;
    case (pk)
        3'd0: k_num = {14'd0, cy};
        3'd1: begin k_num = 32'(ab) * 32'd492;  k_neg = d_b[10]; end
        3'd2: begin k_num = 32'(ar) * 32'd877;  k_neg = d_r[10]; end
        3'd3: begin k_num = {6'd0, cy - ymin, 8'd0}; k_den = {2'd0, ymax - ymin}; end
        3'd4: begin k_num = 32'(av) * 32'd1140; k_neg = cv[10]; end
        3'd5: begin k_num = 32'(au) * 32'd395;  k_neg = cu[10]; end
        3'd6: begin k_num = 32'(av) * 32'd581;  k_neg = cv[10]; end
        default: begin k_num = 32'(au) * 32'd2032; k_neg = cu[10]; end
    endcase
end

wire signed [10:0] dv_res = dv_neg ? -$signed(dv_q[10:0]) : $signed(dv_q[10:0]);

function automatic [7:0] clamp8(input logic signed [11:0] v);
    clamp8 = v < 12'sd0 ? 8'd0 : v > 12'sd255 ? 8'd255 : v[7:0];
endfunction

wire signed [11:0] sum_r = 12'(tgt) + 12'(t1);
wire signed [11:0] sum_g = 12'(tgt) - 12'(t2) - 12'(t3);
wire signed [11:0] sum_b = 12'(tgt) + 12'(t4);
wire        [32:0] dv_try = {dv_rem[31:0], dv_num[31]};

always_ff @(posedge clk) begin
    if (reset) begin
        pbs   <= PB_SCAN;
        pi    <= 5'd0;
        pwait <= 1'b1;
        ymin  <= 18'd255000;
        ymax  <= 18'd0;
    end else begin
        case (pbs)
            // pass 1: luminance range over the 32 entries (the PROM answers the clk after the address)
            PB_SCAN: begin
                pwait <= ~pwait;
                if (!pwait) begin
                    if (prom_y < ymin) ymin <= prom_y;
                    if (prom_y > ymax) ymax <= prom_y;
                    pi <= pi + 5'd1;
                    if (pi == 5'd31) pbs <= PB_FIND;
                end
            end
            PB_FIND: begin
                pwait <= 1'b1;
                pbs   <= PB_READ;
            end
            // pass 2: per entry, 8 divisions then the store
            PB_READ: begin
                pwait <= ~pwait;
                if (!pwait) begin
                    cr <= prom_r;
                    cg <= prom_g;
                    cb <= prom_b;
                    cy <= prom_y;
                    pk <= 3'd0;
                    pbs <= PB_STEP;
                end
            end
            PB_STEP: begin
                dv_num <= k_num;
                dv_den <= k_den;
                dv_neg <= k_neg;
                dv_rem <= 33'd0;
                dv_n   <= 6'd32;
                pbs    <= PB_DIV;
            end
            PB_DIV: begin
                if (dv_n != 6'd0) begin
                    if (dv_try >= {13'd0, dv_den}) begin
                        dv_rem <= dv_try - {13'd0, dv_den};
                        dv_q   <= {dv_q[30:0], 1'b1};
                    end else begin
                        dv_rem <= dv_try;
                        dv_q   <= {dv_q[30:0], 1'b0};
                    end
                    dv_num <= {dv_num[30:0], 1'b0};
                    dv_n   <= dv_n - 6'd1;
                end else begin
                    case (pk)
                        3'd0: y1  <= dv_q[7:0];
                        3'd1: cu  <= dv_res;
                        3'd2: cv  <= dv_res;
                        3'd3: tgt <= dv_res;
                        3'd4: t1  <= dv_res;
                        3'd5: t2  <= dv_res;
                        3'd6: t3  <= dv_res;
                        default: t4 <= dv_res;
                    endcase
                    pk  <= pk + 3'd1;
                    pbs <= (pk == 3'd7) ? PB_STORE : PB_STEP;
                end
            end
            PB_STORE: begin
                pal_r[pi] <= clamp8(sum_r);
                pal_g[pi] <= clamp8(sum_g);
                pal_b[pi] <= clamp8(sum_b);
                pi    <= pi + 5'd1;
                pwait <= 1'b1;
                pbs   <= (pi == 5'd31) ? PB_DONE : PB_READ;
            end
            default: ;
        endcase
    end
end

/////////////////////////////  Tile layer (per pixel, 8 clk)  /////////////////////////////

wire       flp = flip ^ crt_flip;
wire [7:0] gx  = hc[7:0] ^ {8{flp}};
wire [7:0] gy  = vc[7:0] ^ {8{flp}};

// 32 x 32 map of 8 x 8 chars, columns right to left: index = row * 32 + (31 - column)
wire [9:0] tile_idx = {gy[7:3], ~gx[7:3]};

logic [7:0] tv;                                // video byte (ph1)
logic [7:0] s_tv, s_tc;                        // tile entry (ph2)
logic [2:0] s_gx, s_gy;
logic       s_vis;
logic [7:0] ch_2, ch_1, ch_0;                  // char planes (ph4 .. ph6)
logic [7:0] spr_px;                            // line buffer entry (ph7)

always_ff @(posedge clk) begin
    if (ph == 3'd1) tv <= pr_o[2].b_q;
    if (ph == 3'd2) begin
        s_tv  <= tv;
        s_tc  <= pr_o[2].b_q;
        s_gx  <= gx[2:0];
        s_gy  <= gy[2:0];
        s_vis <= h_vis && v_vis;
    end
    if (ph == 3'd4) ch_2 <= rom0_d;
    if (ph == 3'd5) ch_1 <= rom0_d;
    if (ph == 3'd6) ch_0 <= rom0_d;
    if (ph == 3'd7) spr_px <= pr_o[5].b_q;
end

// char code = video + 256 * colour, modulo the 3072 chars in the region; 8 bytes per char, bit 7 = x 0;
// pen bit 2 / 1 / 0 = planes at +0xC000 / +0x6000 / +0
function automatic [3:0] mod12(input logic [7:0] v);
    mod12 = 4'(v % 8'd12);
endfunction

wire [11:0] ch_code = {mod12(s_tc), s_tv};
wire [16:0] ch_off  = {2'd0, ch_code, s_gy};

always_comb begin
    if (s_req || s_issue) rom0_a = SND_BASE + {2'd0, sa - 16'h4000};
    else begin
        case (ph)
            3'd3:    rom0_a = GFX_BASE + {1'b0, ch_off} + 18'h0C000;
            3'd4:    rom0_a = GFX_BASE + {1'b0, ch_off} + 18'h06000;
            3'd5:    rom0_a = GFX_BASE + {1'b0, ch_off};
            default: rom0_a = 18'd0;
        endcase
    end
end

logic [2:0] k_ch;
always_ff @(posedge clk) if (ph == 3'd7) k_ch <= 3'd7 - s_gx;

wire [2:0] ch_pen = {ch_2[k_ch], ch_1[k_ch], ch_0[k_ch]};

// colour: sprite (pen != 0) = palette bank * 16 + its colour bit * 8 + pen, else char = palette bank * 16 + pen
logic       c_vis;
logic [4:0] c_idx;
always_ff @(posedge clk) if (ph == 3'd0) begin
    c_vis <= s_vis;
    if (spr_px[2:0] != 3'd0) c_idx <= {pbank, spr_px[3:0]};
    else                     c_idx <= {pbank, 1'b0, ch_pen};
end

always_ff @(posedge clk) if (ph == 3'd4) begin
    video_r <= c_vis ? pal_r[c_idx] : 8'd0;
    video_g <= c_vis ? pal_g[c_idx] : 8'd0;
    video_b <= c_vis ? pal_b[c_idx] : 8'd0;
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
// Entry n (video RAM 4n): attribute (bit 0 enable, bit 1 flip y, bit 2 flip x, bits 5-4 bank), code, y, x; part 1
// at (240 - x, 240 - y) with colour bit 1, part 2 (code at 20 + 4n) 256 lines lower with colour bit 0. Later on top.
typedef enum logic [2:0] { SP_IDLE, SP_RD, SP_EV, SP_FETCH, SP_DRAW } sp_t;
sp_t        sp;
logic [2:0] offs;
logic [2:0] rd_n;                                 // byte being read: 0-3 entry, 4 wrap code
logic       rd_pend;
logic [7:0] s_attr, s_code, s_y, s_x, s_wcode;
logic       part;                                 // 0 = part 1, 1 = wrap part
logic [7:0] ln;                                   // game line being prepared
logic       wr_half;
logic [9:0] s_cd;
logic [3:0] s_row;
logic       s_col;
logic [2:0] f_n;
logic       f_pend;
logic [2:0] f_pidx;
logic [7:0] gb [0:5];                             // L P2 P1 P0, R P2 P1 P0
logic [3:0] d_i;

wire        line_start = ce_px && hc == 9'd383;
wire  [8:0] nxt_vc     = (vc == 9'd271) ? 9'd0 : vc + 9'd1;
wire  [8:0] prep_vc    = (nxt_vc == 9'd271) ? 9'd0 : nxt_vc + 9'd1;
wire        prep_vis   = prep_vc >= 9'd8 && prep_vc < 9'd248;

// video RAM port B for the engine in pixel phases 2-6 (the tile video uses phases 0-1)
wire        rd_ok    = ph >= 3'd2 && ph <= 3'd6;
wire        rd_issue = sp == SP_RD && !rd_pend && rd_ok;
wire  [5:0] rd_addr  = (rd_n == 3'd4) ? {1'b1, offs, 2'd0} : {1'b0, offs, rd_n[1:0]};

wire signed [9:0] sy_1 = 10'sd240 - $signed({2'b00, s_y});
wire signed [9:0] sy_p = part ? sy_1 + 10'sd256 : sy_1;
wire signed [9:0] row  = $signed({2'b00, ln}) - sy_p;
wire        hit        = s_attr[0] && row >= 10'sd0 && row < 10'sd16;

// code = byte + 256 * bank, modulo the 768 sprites (bank 3 = bank 0)
wire  [7:0] cd_byte = part ? s_wcode : s_code;
wire  [9:0] cd_mod  = {(s_attr[5:4] == 2'd3) ? 2'd0 : s_attr[5:4], cd_byte};

// gfx address of fetch n: L half (x 0-7) at +16, R half at +0; planes P2 +0xC000, P1 +0x6000, P0 +0
wire  [3:0] f_row  = s_attr[1] ? 4'd15 - s_row : s_row;
wire [16:0] f_base = {2'd0, s_cd, 5'd0} + {13'd0, f_row};
logic [16:0] f_off;
always_comb begin
    case (f_n)
        3'd0:    f_off = f_base + 17'h0C010;
        3'd1:    f_off = f_base + 17'h06010;
        3'd2:    f_off = f_base + 17'h00010;
        3'd3:    f_off = f_base + 17'h0C000;
        3'd4:    f_off = f_base + 17'h06000;
        default: f_off = f_base;
    endcase
end

wire f_issue = sp == SP_FETCH && f_n < 3'd6 && !cpu_rom;

always_comb rom1_a = cpu_rom ? {3'd0, a[14:0]} : GFX_BASE + {1'b0, f_off};

// draw: pixel d_i shows sprite column (flip x ? 15 - d_i : d_i); x = 240 - byte 3 (may be off the left edge)
wire [3:0] d_c   = s_attr[2] ? 4'd15 - d_i : d_i;
wire [2:0] d_bit = 3'd7 - d_c[2:0];
wire [2:0] d_pen = d_c[3] ? {gb[3][d_bit], gb[4][d_bit], gb[5][d_bit]} : {gb[0][d_bit], gb[1][d_bit], gb[2][d_bit]};
wire signed [9:0] d_x = 10'sd240 - $signed({2'b00, s_x}) + $signed({6'd0, d_i});
wire        d_in  = d_x >= 10'sd0 && d_x < 10'sd256;

always_ff @(posedge clk) begin
    f_pend <= f_issue;
    f_pidx <= f_n;
    if (f_pend) gb[f_pidx] <= rom1_d;

    rd_pend <= rd_issue;
    if (rd_pend) begin
        case (rd_n)
            3'd0: s_attr  <= pr_o[2].b_q;
            3'd1: s_code  <= pr_o[2].b_q;
            3'd2: s_y     <= pr_o[2].b_q;
            3'd3: s_x     <= pr_o[2].b_q;
            default: s_wcode <= pr_o[2].b_q;
        endcase
        rd_n <= rd_n + 3'd1;
        if (rd_n == 3'd4) begin
            part <= 1'b0;
            sp   <= SP_EV;
        end
    end

    if (reset) sp <= SP_IDLE;
    else if (line_start) begin
        sp      <= prep_vis ? SP_RD : SP_IDLE;
        offs    <= 3'd0;
        rd_n    <= 3'd0;
        ln      <= prep_vc[7:0] ^ {8{flp}};
        wr_half <= prep_vc[0];
    end else begin
        case (sp)
            SP_EV: begin
                s_col <= ~part;
                if (hit) begin
                    s_cd  <= cd_mod;
                    s_row <= row[3:0];
                    f_n   <= 3'd0;
                    sp    <= SP_FETCH;
                end else if (!part) begin
                    part <= 1'b1;
                end else begin
                    offs <= offs + 3'd1;
                    rd_n <= 3'd0;
                    sp   <= (offs == 3'd7) ? SP_IDLE : SP_RD;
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
                    if (!part) begin
                        part <= 1'b1;
                        sp   <= SP_EV;
                    end else begin
                        offs <= offs + 3'd1;
                        rd_n <= 3'd0;
                        sp   <= (offs == 3'd7) ? SP_IDLE : SP_RD;
                    end
                end
            end
            default: ;
        endcase
    end
end

/////////////////////////////  RAM pool ports  /////////////////////////////

always_comb begin
    // block 0: work RAM 0000-07FF; port B = hiscore
    pr_i[0].a_addr = {5'd0, a[10:0]};
    pr_i[0].a_d    = do_;
    pr_i[0].a_we   = cpu_we && sel_ram;
    pr_i[0].b_addr = hs_address;
    pr_i[0].b_d    = hs_data_in;
    pr_i[0].b_we   = hs_write;

    pr_i[1] = '0;

    // block 2: video 000-3FF, colour 400-7FF; port B = tile video (ph0 video, ph1 colour) or the sprite engine
    pr_i[2].a_addr = {5'd0, vid_ca};
    pr_i[2].a_d    = do_;
    pr_i[2].a_we   = cpu_we && (sel_vid || sel_vidm);
    pr_i[2].b_addr = rd_issue ? {10'd0, rd_addr} : {5'd0, ph == 3'd1, tile_idx};
    pr_i[2].b_d    = 8'd0;
    pr_i[2].b_we   = 1'b0;

    pr_i[3] = '0;

    // block 4: sound RAM 0000-03FF
    pr_i[4].a_addr = {6'd0, sa[9:0]};
    pr_i[4].a_d    = sdo;
    pr_i[4].a_we   = snd_we && s_sel_ram;
    pr_i[4].b_addr = 16'd0;
    pr_i[4].b_d    = 8'd0;
    pr_i[4].b_we   = 1'b0;

    // block 5: sprite line buffer; port A = engine (opaque pixels only), port B = display read + clear
    pr_i[5].a_addr = {7'd0, wr_half, d_x[7:0]};
    pr_i[5].a_d    = {4'd0, s_col, d_pen};
    pr_i[5].a_we   = sp == SP_DRAW && d_in && d_pen != 3'd0;
    pr_i[5].b_addr = {7'd0, vc[0], gx};
    pr_i[5].b_d    = 8'd0;
    pr_i[5].b_we   = ph == 3'd7 && h_vis && v_vis;
end

assign hs_data_out = pr_o[0].b_q;

endmodule
