//============================================================================
//  mystston_board.sv - Mysterious Stones (Technos Japan 1984, Data East designed hardware)
//  Copyright (C) 2026 Rodimus
//
//  Based on MAME technos/mystston.cpp (Nicola Salmoria, BSD-3-Clause)
//  Based on MAME devices/sound/ay8910.cpp (Couriersud, BSD-3-Clause)
//  48 MHz clock: pixel 6 MHz (/8), M6502 1.5 MHz (/32), PSGs (AY-3-8910) 1.5 MHz (/32).
//  Raster 384 x 272, visible 256 x 240 (lines 8-247). IRQ at h 256 of lines 7, 23 ... 247, held until a write to
//  2010; NMI while a coin input is active.
//  Pools: t65_0 main CPU, ay8910_0 / 1 PSGs, RAM blocks 0 (work 0000-0FFF incl. sprites 0780-07DF, port B = sprite
//  engine), 2 (fg 1000-17FF, port B = video), 3 (bg 1800-1FFF, port B = video), 5 (sprite line buffer). rom0 = tile
//  fetch, rom1 = CPU (one slot per CPU cycle) + sprite engine, prom = fg colours (32 entries).
//  Flip (control bit 7 ^ DSW1 bit 5) and CRT Flip mirror the whole picture about the visible area (x -> 255 - x,
//  y -> 255 - y; the bg scroll is added after the mirror), so the board renders game space and reads it mirrored.
//  Hiscore: hiscore.dat ranges 001A / 0308 (work RAM) and 1033-103A (fg RAM); while the hiscore module reads or
//  writes (CPUs paused) it takes port B of block 0 (sprite engine) or block 2 (video), by hs_address bit 12.
//============================================================================

module mystston_board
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
    input  logic        hs_write,
    input  logic        hs_access       // hiscore module reading / writing (CPUs paused)
);

// index-0 bases of the board's regions (tools/gen_mra.py REGION_OVERRIDE mystston)
localparam logic [17:0] FG_BASE = 18'h0C000;   // fg tiles + sprites (0xC000, planes at +0 / +0x4000 / +0x8000)
localparam logic [17:0] BG_BASE = 18'h18000;   // bg tiles (0xC000)

/////////////////////////////  Clock enables  /////////////////////////////

logic [4:0] div;
always_ff @(posedge clk) div <= div + 5'd1;

wire [2:0] ph      = div[2:0];
wire       ce_px   = ph == 3'd7;
wire       cpu_ce  = div == 5'd31 && !pause;
wire       cpu_rom = div == 5'd29;
wire       psg_ce  = div == 5'd15 && !pause;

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

wire sel_ram  = a < 16'h1000;                  // 0000-0FFF (sprites 0780-07DF inside)
wire sel_fg   = a[15:11] == 5'b00010;          // 1000-17FF code low (000-3FF) + code high (400-7FF)
wire sel_bg   = a[15:11] == 5'b00011;          // 1800-1FFF, 2 pages of code low / high
wire sel_io   = a[15:13] == 3'b001;            // 2000-3FFF, A6-A4 select, mirrored
wire sel_pal  = sel_io && a[6:5] == 2'b11;     // 2060-207F palette RAM (32 bytes)
wire sel_rom  = a[15:14] != 2'b00;             // 4000-FFFF

logic [7:0] palram [0:31];
logic [7:0] cpu_rom_q;
logic [7:0] vctl, scroll;
logic       irq;
logic [7:0] psg_latch, psg_sel;

always_ff @(posedge clk) if (div == 5'd30) cpu_rom_q <= rom1_d;

wire [7:0] in0  = in_ports[7:0];
wire [7:0] in1  = in_ports[15:8];
wire [7:0] dsw0 = in_ports[23:16];
wire [7:0] dsw1 = {~vblank, in_ports[30:24]};  // bit 7 = vblank, active low

logic [7:0] cpu_di;
always_comb begin
    cpu_di = 8'h00;
    if (sel_rom)      cpu_di = cpu_rom_q;
    else if (sel_ram) cpu_di = pr_o[0].a_q;
    else if (sel_fg)  cpu_di = pr_o[2].a_q;
    else if (sel_bg)  cpu_di = pr_o[3].a_q;
    else if (sel_pal) cpu_di = palram[a[4:0]];
    else if (sel_io) begin
        case (a[6:4])
            3'd0:    cpu_di = in0;
            3'd1:    cpu_di = in1;
            3'd2:    cpu_di = dsw0;
            3'd3:    cpu_di = dsw1;
            default: cpu_di = 8'h00;
        endcase
    end
end

always_comb begin
    t65_0_i.res_n  = ~reset;
    t65_0_i.enable = cpu_ce;
    t65_0_i.rdy    = 1'b1;
    t65_0_i.irq_n  = ~irq;
    t65_0_i.nmi_n  = in0[6] & in0[7];          // coin inputs, active low
    t65_0_i.di     = cpu_di;
end

// IRQ: set at h 256 of lines 7, 23 ... 247 (16 per frame), cleared by a write to 2010
always_ff @(posedge clk) begin
    if (reset) irq <= 1'b0;
    else begin
        if (cpu_we && sel_io && a[6:4] == 3'd1) irq <= 1'b0;
        if (ce_px && hc == 9'd255 && vc[3:0] == 4'd7 && vc < 9'd248) irq <= 1'b1;
    end
end

// video control (fg colour bits 0-1, bg page bit 2, flip bit 7), scroll, palette RAM, PSG data latch and select
logic [1:0] ay_op [0:1];    // bit 1 = pending, bit 0 = data (1) / address (0)
// select bit 4 / 6 of the previous write = the PSG's BC1: 1 = latch address, 0 = write data; bit 5 / 7 = BDIR
always_ff @(posedge clk) begin
    ay_op[0][1] <= 1'b0;
    ay_op[1][1] <= 1'b0;
    if (reset) begin
        vctl      <= 8'h00;
        scroll    <= 8'h00;
        psg_latch <= 8'h00;
        psg_sel   <= 8'h00;
    end else if (cpu_we && sel_io) begin
        if (sel_pal) palram[a[4:0]] <= do_;
        case (a[6:4])
            3'd0: vctl      <= do_;
            3'd2: scroll    <= do_;
            3'd3: psg_latch <= do_;
            3'd4: begin
                psg_sel <= do_;
                if (psg_sel[5] && !do_[5]) ay_op[0] <= {1'b1, ~psg_sel[4]};
                if (psg_sel[7] && !do_[7]) ay_op[1] <= {1'b1, ~psg_sel[6]};
            end
            default: ;
        endcase
    end
end

/////////////////////////////  PSGs  /////////////////////////////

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
    ay8910_0_i.ym     = 1'b0;

    ay8910_1_i.rst    = reset;
    ay8910_1_i.ce     = psg_ce;
    ay8910_1_i.sel    = 1'b1;
    ay8910_1_i.bdir   = ay_cnt[1] != 2'd0;
    ay8910_1_i.bc2    = 1'b1;
    ay8910_1_i.bc1    = ay_cnt[1] != 2'd0 && !ay_data[1];
    ay8910_1_i.din    = psg_latch;
    ay8910_1_i.ioa_in = 8'hFF;
    ay8910_1_i.iob_in = 8'hFF;
    ay8910_1_i.ym     = 1'b0;
end

// Sound output network (schematic, top board): each of the 6 PSG outputs -> 1k + 5.1k in series -> one summing node,
// node 1k to ground, node -> 10u -> 4.7k -> 10k volume -> MS1516 amp. Each output pin is a source follower (ay8910.cpp
// MOSFET parameters), linearised per volume step over the node's range as I = A - G * Vn, so the node is
// Vn = sum(A) / (1/1k + sum(G)): loud channels load the node and pull the others down, as on the board.
// A in 10 nA, G in 10 nS, Vn in V / 32768. The coupling cap is a ~0.9 Hz high-pass (board: 10u into ~15k).
function automatic logic [14:0] net_a(input logic [3:0] s);
    case (s)
        4'd0:  net_a = 15'd1;     4'd1:  net_a = 15'd902;   4'd2:  net_a = 15'd1251;  4'd3:  net_a = 15'd1800;
        4'd4:  net_a = 15'd2555;  4'd5:  net_a = 15'd3651;  4'd6:  net_a = 15'd5122;  4'd7:  net_a = 15'd7739;
        4'd8:  net_a = 15'd8991;  4'd9:  net_a = 15'd13176; 4'd10: net_a = 15'd16702; 4'd11: net_a = 15'd19409;
        4'd12: net_a = 15'd22845; 4'd13: net_a = 15'd26184; 4'd14: net_a = 15'd29331; default: net_a = 15'd32391;
    endcase
endfunction

function automatic logic [13:0] net_g(input logic [3:0] s);
    case (s)
        4'd0:  net_g = 14'd0;     4'd1:  net_g = 14'd438;   4'd2:  net_g = 14'd606;   4'd3:  net_g = 14'd866;
        4'd4:  net_g = 14'd1221;  4'd5:  net_g = 14'd1725;  4'd6:  net_g = 14'd2384;  4'd7:  net_g = 14'd3508;
        4'd8:  net_g = 14'd4024;  4'd9:  net_g = 14'd5656;  4'd10: net_g = 14'd6925;  4'd11: net_g = 14'd7837;
        4'd12: net_g = 14'd8924;  4'd13: net_g = 14'd9910;  4'd14: net_g = 14'd10779; default: net_g = 14'd11573;
    endcase
endfunction

localparam logic [17:0] NET_GN = 18'd100000;   // 1k to ground, in 10 nS

logic        smp_d;
logic [29:0] net_idx;     // PSG1 then PSG0 channel steps (5 bits each, AY uses 3:0)
logic  [2:0] net_ch;      // channel being summed, 6 = done
logic        net_sum;
logic [17:0] sum_a;
logic [16:0] sum_g;
logic [32:0] div_rem;
logic [34:0] div_den;
logic [16:0] div_q;
logic  [4:0] div_n;
logic        div_busy;
logic        node_new;
logic [15:0] node;        // Vn
logic [31:0] dc_acc;      // Vn DC level, 16.16
wire         div_ge = {2'b0, div_rem} >= div_den;

always_ff @(posedge clk) begin
    smp_d    <= ay8910_0_o.sample;
    node_new <= 1'b0;
    if (reset) begin
        net_sum  <= 1'b0;
        div_busy <= 1'b0;
        node     <= 16'd0;
    end else begin
        if (smp_d) begin
            net_idx <= {ay8910_1_o.ch_idx, ay8910_0_o.ch_idx};
            net_ch  <= 3'd0;
            net_sum <= 1'b1;
            sum_a   <= 18'd0;
            sum_g   <= 17'd0;
        end else if (net_sum) begin
            if (net_ch == 3'd6) begin
                net_sum  <= 1'b0;
                div_busy <= 1'b1;
                div_rem  <= {sum_a, 15'd0};
                div_den  <= {1'b0, NET_GN + {1'b0, sum_g}, 16'd0};
                div_q    <= 17'd0;
                div_n    <= 5'd16;
            end else begin
                sum_a  <= sum_a + 18'(net_a(net_idx[net_ch * 5 +: 4]));
                sum_g  <= sum_g + 17'(net_g(net_idx[net_ch * 5 +: 4]));
                net_ch <= net_ch + 3'd1;
            end
        end
        if (div_busy) begin
            if (div_ge)
                div_rem <= 33'({2'b0, div_rem} - div_den);
            div_q   <= {div_q[15:0], div_ge};
            div_den <= div_den >> 1;
            div_n   <= div_n - 5'd1;
            if (div_n == 5'd0) begin
                div_busy <= 1'b0;
                node     <= {div_q[14:0], div_ge};
                node_new <= 1'b1;
            end
        end
    end
end

wire signed [32:0] dc_diff = $signed({1'b0, node, 16'd0}) - $signed({1'b0, dc_acc});
wire signed [17:0] node_ac = $signed({2'b0, node}) - $signed({2'b0, dc_acc[31:16]});
wire signed [26:0] node_mul = node_ac * $signed(9'sd223);
wire signed [18:0] node_out = node_mul[26:8];

always_ff @(posedge clk) begin
    if (reset) begin
        dc_acc <= 32'd0;
        audio  <= 16'sd0;
    end else if (node_new) begin
        dc_acc <= 32'($signed({1'b0, dc_acc}) + (dc_diff >>> 15));
        audio  <= (node_out > 19'sd32767) ? 16'sd32767 : (node_out < -19'sd32768) ? -16'sd32768 : node_out[15:0];
    end
end

/////////////////////////////  Tile layers (per pixel, 8 clk)  /////////////////////////////

wire       flp = vctl[7] ^ dsw1[5] ^ crt_flip;
wire [7:0] gx  = hc[7:0] ^ {8{flp}};
wire [7:0] gy  = vc[7:0] ^ {8{flp}};
wire [8:0] by  = {1'b0, gy} + {1'b0, scroll};  // bg map y (512-line map)

// tile maps are column-scanned with x reversed: index = (cols - 1 - col) * rows + row
wire [9:0] fg_idx = {~gx[7:3], gy[7:3]};
wire [8:0] bg_idx = {~gx[7:4], by[8:4]};

logic [7:0] fglo, bglo;
logic [10:0] s_fgc;                            // fg code (11 bits)
logic [8:0]  s_bgc;                            // bg code (9 bits)
logic [2:0]  s_fgy;
logic [3:0]  s_bgy, s_gx;
logic        s_vis;
logic [7:0]  f_p2, f_p1, f_p0, b_p2, b_p1, b_p0, spr_px;

always_ff @(posedge clk) begin
    if (ph == 3'd1) begin
        fglo <= pr_o[2].b_q;
        bglo <= pr_o[3].b_q;
    end
    if (ph == 3'd2) begin
        s_fgc <= {pr_o[2].b_q[2:0], fglo};
        s_bgc <= {pr_o[3].b_q[0], bglo};
        s_fgy <= gy[2:0];
        s_bgy <= by[3:0] ^ {4{by[8]}};         // map rows 16-31 are drawn flipped in y
        s_gx  <= gx[3:0];
        s_vis <= h_vis && v_vis;
    end
    if (ph == 3'd4) f_p2 <= rom0_d;
    if (ph == 3'd5) f_p1 <= rom0_d;
    if (ph == 3'd6) f_p0 <= rom0_d;
    if (ph == 3'd7) begin
        b_p2   <= rom0_d;
        spr_px <= pr_o[5].b_q;
    end
    if (ph == 3'd0) b_p1 <= rom0_d;
    if (ph == 3'd1) b_p0 <= rom0_d;
end

wire [15:0] fg_off = {2'd0, s_fgc, s_fgy};
wire [15:0] bg_off = {2'd0, s_bgc, 5'd0} + {12'd0, s_bgy} + (s_gx[3] ? 16'd0 : 16'd16);

always_comb begin
    case (ph)
        3'd3:    rom0_a = FG_BASE + {2'd0, fg_off};
        3'd4:    rom0_a = FG_BASE + {2'd0, fg_off + 16'h4000};
        3'd5:    rom0_a = FG_BASE + {2'd0, fg_off + 16'h8000};
        3'd6:    rom0_a = BG_BASE + {2'd0, bg_off};
        3'd7:    rom0_a = BG_BASE + {2'd0, bg_off + 16'h4000};
        3'd0:    rom0_a = BG_BASE + {2'd0, bg_off + 16'h8000};
        default: rom0_a = 18'd0;
    endcase
end

// pixel N's x bits and fg colour, kept while the next pixel's tile entries load
logic [2:0] c_bit;
logic [1:0] c_fgcol;
logic       c_vis0;
always_ff @(posedge clk) if (ph == 3'd7) begin
    c_bit   <= 3'd7 - s_gx[2:0];
    c_fgcol <= {vctl[0], vctl[1]};
    c_vis0  <= s_vis;
end

wire [2:0] fg_pen = {f_p0[c_bit], f_p1[c_bit], f_p2[c_bit]};
wire [2:0] bg_pen = {b_p0[c_bit], b_p1[c_bit], b_p2[c_bit]};

// colours: 0-15 sprites (palette RAM), 16-23 bg (palette RAM), 32-63 fg (PROM)
logic       c_prom, c_vis;
logic [4:0] c_idx;
always_ff @(posedge clk) if (ph == 3'd2) begin
    c_vis <= c_vis0;
    if (fg_pen != 3'd0) begin
        c_prom <= 1'b1;
        c_idx  <= {c_fgcol, fg_pen};
    end else if (spr_px[2:0] != 3'd0) begin
        c_prom <= 1'b0;
        c_idx  <= {1'b0, spr_px[3:0]};
    end else begin
        c_prom <= 1'b0;
        c_idx  <= {2'b10, bg_pen};
    end
end

assign prom_a = {4'd0, c_idx};

logic [7:0] pdat;
always_ff @(posedge clk) if (ph == 3'd4) pdat <= c_prom ? prom_d : palram[c_idx];

// resistor levels (R / G 4.7k 3.3k 1.5k, B 3.3k 1.5k, 4.7k pull-up, scaled to 255)
function automatic [7:0] lv3(input logic [2:0] v);
    case (v)
        3'd0: lv3 = 8'd0;
        3'd1: lv3 = 8'd60;
        3'd2: lv3 = 8'd72;
        3'd3: lv3 = 8'd132;
        3'd4: lv3 = 8'd123;
        3'd5: lv3 = 8'd183;
        3'd6: lv3 = 8'd195;
        3'd7: lv3 = 8'd255;
    endcase
endfunction

function automatic [7:0] lv2(input logic [1:0] v);
    case (v)
        2'd0: lv2 = 8'd0;
        2'd1: lv2 = 8'd85;
        2'd2: lv2 = 8'd145;
        2'd3: lv2 = 8'd231;
    endcase
endfunction

always_ff @(posedge clk) if (ph == 3'd5) begin
    video_r <= c_vis ? lv3(pdat[2:0]) : 8'd0;
    video_g <= c_vis ? lv3(pdat[5:3]) : 8'd0;
    video_b <= c_vis ? lv2(pdat[7:6]) : 8'd0;
end

always_ff @(posedge clk) if (ce_px) begin
    video_hblank <= !h_vis;
    video_vblank <= !v_vis;
    video_hs     <= hc >= hs_at && hc < hs_at + 9'd32;
    video_vs     <= vc >= vs_at && vc < vs_at + 9'd3;
end

/////////////////////////////  Sprites  /////////////////////////////

// Line engine: during raster line vc it draws game line ((vc + 1) ^ flip) into line buffer half ~vc[0]; the display
// reads half vc[0] and clears each pixel after reading it. Only lines that are displayed are prepared.
// Sprite RAM 0780-07DF: 24 entries of 4 bytes, later entries on top, pen 0 transparent; attr bit 0 enable,
// bit 1 flip y, bit 2 flip x, bit 3 colour, bit 4 code bit 8; x = 240 - byte 3, y = 240 - byte 2.
typedef enum logic [2:0] { SP_IDLE, SP_A0, SP_A1, SP_A2, SP_A3, SP_EV, SP_FETCH, SP_DRAW } sp_t;
sp_t        sp;
logic [4:0] offs;
logic [7:0] s_attr, s_code, s_y;
logic [7:0] ln;
logic       wr_half;
logic [8:0] s_cd;
logic [3:0] s_row;
logic signed [9:0] s_x;
logic       s_fx, s_col;
logic [2:0] f_n;
logic       f_pend;
logic [2:0] f_pidx;
logic [7:0] gb [0:5];
logic [3:0] d_i;
logic [1:0] sp_byte;

wire        line_start = ce_px && hc == 9'd383;
wire  [8:0] nxt_vc     = (vc == 9'd271) ? 9'd0 : vc + 9'd1;
wire  [8:0] prep_vc    = (nxt_vc == 9'd271) ? 9'd0 : nxt_vc + 9'd1;
wire        prep_vis   = prep_vc >= 9'd8 && prep_vc < 9'd248;

wire  [7:0] sy_c  = 8'd240 - s_y;
wire signed [9:0] row_a = $signed({2'b00, ln}) - $signed({2'b00, sy_c});
wire        hit   = s_attr[0] && row_a >= 10'sd0 && row_a < 10'sd16;

always_comb begin
    case (sp)
        SP_A1:   sp_byte = 2'd1;
        SP_A2:   sp_byte = 2'd2;
        SP_A3:   sp_byte = 2'd3;
        default: sp_byte = 2'd0;
    endcase
end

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

always_comb rom1_a = cpu_rom ? {2'd0, a - 16'h4000} : FG_BASE + {2'd0, f_off};

wire [3:0] d_c   = s_fx ? 4'd15 - d_i : d_i;
wire [2:0] d_bit = 3'd7 - d_c[2:0];
wire [2:0] d_pen = d_c[3] ? {gb[3][d_bit], gb[4][d_bit], gb[5][d_bit]} : {gb[0][d_bit], gb[1][d_bit], gb[2][d_bit]};
wire signed [9:0] d_x = s_x + $signed({6'd0, d_i});
wire       d_in  = d_x >= 10'sd0 && d_x < 10'sd256;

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
            SP_A1: begin s_attr <= pr_o[0].b_q; sp <= SP_A2; end
            SP_A2: begin s_code <= pr_o[0].b_q; sp <= SP_A3; end
            SP_A3: begin s_y    <= pr_o[0].b_q; sp <= SP_EV; end
            SP_EV: begin
                s_x   <= 10'sd240 - $signed({2'b00, pr_o[0].b_q});
                s_fx  <= s_attr[2];
                s_col <= s_attr[3];
                s_cd  <= {s_attr[4], s_code};
                s_row <= row_a[3:0];
                f_n   <= 3'd0;
                if (hit) sp <= SP_FETCH;
                else begin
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
    // block 0: work RAM 0000-0FFF; port B = sprite engine (0780-07DF)
    pr_i[0].a_addr = {4'd0, a[11:0]};
    pr_i[0].a_d    = do_;
    pr_i[0].a_we   = cpu_we && sel_ram;
    pr_i[0].b_addr = hs_access ? {4'd0, hs_address[11:0]} : 16'h0780 + {9'd0, offs, sp_byte};
    pr_i[0].b_d    = hs_data_in;
    pr_i[0].b_we   = hs_access && hs_write && !hs_address[12];

    pr_i[1] = '0;

    // block 2: fg code low 1000-13FF -> 000-3FF, code high 1400-17FF -> 400-7FF; port B = video
    pr_i[2].a_addr = {5'd0, a[10:0]};
    pr_i[2].a_d    = do_;
    pr_i[2].a_we   = cpu_we && sel_fg;
    pr_i[2].b_addr = hs_access ? {5'd0, hs_address[10:0]} : {5'd0, ph == 3'd1, fg_idx};
    pr_i[2].b_d    = hs_data_in;
    pr_i[2].b_we   = hs_access && hs_write && hs_address[12];

    // block 3: bg 1800-1FFF -> 000-7FF: page (control bit 2) at bit 10, code high at bit 9; port B = video
    pr_i[3].a_addr = {5'd0, a[10:0]};
    pr_i[3].a_d    = do_;
    pr_i[3].a_we   = cpu_we && sel_bg;
    pr_i[3].b_addr = {5'd0, vctl[2], ph == 3'd1, bg_idx};
    pr_i[3].b_d    = 8'd0;
    pr_i[3].b_we   = 1'b0;

    pr_i[4] = '0;

    // block 5: sprite line buffer; port A = engine (opaque pixels only), port B = display read + clear
    pr_i[5].a_addr = {7'd0, wr_half, d_x[7:0]};
    pr_i[5].a_d    = {4'd0, s_col, d_pen};
    pr_i[5].a_we   = sp == SP_DRAW && d_in && d_pen != 3'd0;
    pr_i[5].b_addr = {7'd0, vc[0], gx};
    pr_i[5].b_d    = 8'd0;
    pr_i[5].b_we   = ph == 3'd7 && h_vis && v_vis;
end

// hiscore read data: the block its address was in one clock ago (registered address, one clock to q)
logic hs_fg_q;
always_ff @(posedge clk) hs_fg_q <= hs_address[12];
assign hs_data_out = hs_fg_q ? pr_o[2].b_q : pr_o[0].b_q;

endmodule
