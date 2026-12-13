// Copyright (C) 2026 Rodimus
// ym3526sv on the fleet master bus types (chip_pool_pkg::ym3526_i_t / ym3526_o_t; proposed in
// verify/pool_type_proposal.sv). TYPE / QLOG2 as in ym3526sv (0 = YM3526, 1 = YM3812, 2 = chosen at run time by
// i.opl2, taken while i.rst is high; bus event queue depth 2 ** QLOG2). Fields are assigned one by one (Quartus 17: no
// whole-struct outputs driven from a sub-instance).

module ym3526sv_fleet #(
    parameter int TYPE  = 0,
    parameter int QLOG2 = 4
) (
    input  logic                       clk,
    input  chip_pool_pkg::ym3526_i_t   i,
    output chip_pool_pkg::ym3526_o_t   o
);

logic        [7:0] dout;
logic              irq_n;
logic signed [15:0] snd;
logic              sample_ce, ovf;

ym3526sv #(.TYPE(TYPE), .QLOG2(QLOG2)) chip (
    .clk(clk), .rst(i.rst), .opl2(i.opl2), .ce(i.ce),
    .cs_n(i.cs_n), .we_n(i.we_n), .rd_n(i.rd_n), .a0(i.a0), .din(i.din), .dout(dout), .irq_n(irq_n), .ic_n(i.ic_n),
    .snd(snd), .sample_ce(sample_ce), .ovf(ovf)
);

assign o.dout      = dout;
assign o.irq_n     = irq_n;
assign o.snd       = snd;
assign o.sample_ce = sample_ce;
assign o.ovf       = ovf;

endmodule
