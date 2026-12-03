//============================================================================
//  board_template.sv - Technos6502 board template (NOT in files.qip, never compiled).
//  Copyright (C) 2026 Rodimus
//
//  Boards never instantiate a CPU, sound chip, ROM store or board RAM. Drive the pool ports. Copy this file to start a board.
//  Pools: rtl/technos6502_dispatcher.sv (chip_pool_pkg slots, Shared ROM blocks, Shared RAM pool rpool).
//  Boards go in rtl/boards/<board>/; replace the board's tie-off in the dispatcher. Keep only the slots the board uses
//  (slot users: setup note Pool contract); an unused output slot is driven to its idle value by the dispatcher.
//  Slots: t65_0 main CPU, t65_1 sub / sound CPU, ay8910_0 / 1 PSGs, mc68705p3_0 MCU (maniach; rom_* fields are the
//  dispatcher's, leave them 0). maniach phase adds m6809r_0 (sound CPU) and ym3526_0 (type pending).
//  ROM: rom0 / rom1 = the packed store's two read ports (index-0 addresses, board region bases from tools/gen_mra.py),
//  prom = the colour PROM block (index-0 0x36000 + offset). RAM: pr_i / pr_o = RAM blocks 0-5 (block map: dispatcher;
//  5 = sprite line buffer).
//  All reads: address in clock n, data in clock n + 1.
//  CRT Flip is mandatory: crt_flip mirrors the picture 180 degrees inside the board (HDMI follows).
//============================================================================

module board_template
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
    output chip_pool_pkg::mc68705p3_i_t mc68705p3_0_i,
    input  chip_pool_pkg::mc68705p3_o_t mc68705p3_0_o,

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

assign ce_pix        = 1'b0;
assign t65_0_i       = '0;
assign t65_1_i       = '0;
assign ay8910_0_i    = {1'b1, {($bits(chip_pool_pkg::ay8910_i_t) - 1){1'b0}}};
assign ay8910_1_i    = {1'b1, {($bits(chip_pool_pkg::ay8910_i_t) - 1){1'b0}}};
assign mc68705p3_0_i = {1'b1, {($bits(chip_pool_pkg::mc68705p3_i_t) - 1){1'b0}}};
assign rom0_a        = '0;
assign rom1_a        = '0;
assign prom_a        = '0;
assign pr_i          = '0;
assign video_r       = 8'd0;
assign video_g       = 8'd0;
assign video_b       = 8'd0;
assign video_hs      = 1'b0;
assign video_vs      = 1'b0;
assign video_hblank  = 1'b1;
assign video_vblank  = 1'b1;
assign audio         = 16'sd0;
assign hs_data_out   = 8'd0;

endmodule
