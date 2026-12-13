// Copyright (C) 2026 Rodimus
// ym3526sv: Yamaha YM3526 (OPL) / YM3812 (OPL2) FM synthesizer, 9 channels x 2 operators, rhythm mode, AM / PM LFOs,
// timers A / B with IRQ and status register, CSM.
// Based on MAME ymopl.cpp, ymfm_mame.h, ymfm_opl.cpp, ymfm_fm.ipp, ymfm_fm.h (Aaron Giles, BSD-3-Clause)
//
// One output sample per 72 chip clocks (ce). At each sample the 18 operators are computed one after another by one
// shared datapath (<= 120 clk; see README for the clock requirement and the timing contract). Data writes, /IC, timer A
// expiries (CSM) and sample ticks go through one queue in arrival order, so a register write lands in the first sample
// computed after it. The bus side (address latch, timers, status, IRQ) runs at the pins, in real time. No multipliers,
// no DSP blocks; the operator registers and the operator / channel state are small RAMs. The FM engine shared with our
// other Yamaha FM chips (Rodimus_Chips_MiSTer/fmsv): fmsv_rate / fmsv_eg (effective rates, key state + envelope),
// fmsv_op (operator output incl. the OPL2 waveforms; sine + power in one M10K ROM), fmsv_fp (YM3014 format).
//
// TYPE        0 = YM3526 (OPL), 1 = YM3812 (OPL2: register 01 bit 5 WSE + E0-F5 waveform select),
//             2 = YM3526 or YM3812 chosen at run time by the opl2 input (opl2 = 0 behaves as TYPE 0, opl2 = 1 as TYPE 1).
// opl2        TYPE 2 only (ignored otherwise): sampled while rst is high, the value in the last rst clk holds until the
//             next reset; changes outside rst have no effect. Power-up without a reset = opl2 0 (YM3526).

module ym3526sv #(
    parameter int TYPE  = 0,                    // 0 = YM3526 (OPL), 1 = YM3812 (OPL2), 2 = chosen at run time by opl2
    parameter int QLOG2 = 4                     // bus event queue depth = 2 ** QLOG2
) (
    input  logic               clk,
    input  logic               rst,             // power-on reset (synchronous, high)
    input  logic               opl2,            // TYPE 2: 1 = YM3812, 0 = YM3526 (taken while rst is high)
    input  logic               ce,              // chip clock enable (phiM), one pulse per chip clock
    input  logic               cs_n,            // /CS
    input  logic               we_n,            // /WR
    input  logic               rd_n,            // /RD (no side effects on the YM3526 / YM3812: dout is live)
    input  logic               a0,              // A0: 0 = address / status, 1 = data
    input  logic         [7:0] din,             // D7-D0 in
    output logic         [7:0] dout,            // D7-D0 out: status (A0 = 0), 0xFF (A0 = 1)
    output logic               irq_n,           // /IRQ
    input  logic               ic_n,            // /IC: a falling edge resets the chip (registers, voices, timers)
    output logic signed [15:0] snd,             // sound output (MAME stream value, full scale 32768)
    output logic               sample_ce,       // one clk when snd changes
    output logic               ovf              // sticky: a bus event was lost (queue full)
);

// ---------------------------------------------------------------------------------------------------------------
// constants
// ---------------------------------------------------------------------------------------------------------------
localparam bit DYN  = (TYPE == 2);              // chip chosen at run time by opl2
localparam bit OPL2 = (TYPE == 1);
localparam int QN = 1 << QLOG2;
localparam logic [QLOG2:0] QFULL = {1'b1, {QLOG2{1'b0}}};   // QN as a count

// osel = 1: the chip is a YM3812 (constant for TYPE 0 / 1). TYPE 2: opl2 while rst is high, else the value latched then.
logic osel;
generate
    if (DYN) begin : g_dyn
        logic opl2_q = 1'b0;
        always_ff @(posedge clk) if (rst) opl2_q <= opl2;
        assign osel = rst ? opl2 : opl2_q;
    end else begin : g_fix
        assign osel = OPL2;
        wire unused_opl2 = opl2;
    end
endgenerate

localparam logic [3:0] S_IDLE = 4'd0;
localparam logic [3:0] S_GLB  = 4'd1;
localparam logic [3:0] S_C    = 4'd2;
localparam logic [3:0] S_K    = 4'd3;
localparam logic [3:0] S_E    = 4'd4;
localparam logic [3:0] S_P    = 4'd5;
localparam logic [3:0] S_O1   = 4'd6;
localparam logic [3:0] S_O2   = 4'd7;
localparam logic [3:0] S_O3   = 4'd8;
localparam logic [3:0] S_O4   = 4'd9;
localparam logic [3:0] S_O5   = 4'd10;
localparam logic [3:0] S_FIN  = 4'd11;

localparam logic [1:0] EG_RL = 2'd3;            // envelope state release (fmsv_eg; ymfm EG_RELEASE)

localparam logic [2:0] K_FM  = 3'd0;            // 2-op, modulator -> carrier
localparam logic [2:0] K_ADD = 3'd1;            // 2-op, modulator + carrier
localparam logic [2:0] K_BD  = 3'd2;            // rhythm channel 6: bass drum
localparam logic [2:0] K_HS  = 3'd3;            // rhythm channel 7: high hat + snare drum
localparam logic [2:0] K_TT  = 3'd4;            // rhythm channel 8: tom + top cymbal

// ---------------------------------------------------------------------------------------------------------------
// tables
// ---------------------------------------------------------------------------------------------------------------
// BEGIN GENERATED TABLES (verify/gen_tables.py; do not edit by hand)
// key scale level base per F-number bits 9:6 (block 7 values)
function automatic [5:0] ksl_base(input [3:0] a);
    case (a)
        4'd0: ksl_base = 6'h00;
        4'd1: ksl_base = 6'h18;
        4'd2: ksl_base = 6'h20;
        4'd3: ksl_base = 6'h25;
        4'd4: ksl_base = 6'h28;
        4'd5: ksl_base = 6'h2b;
        4'd6: ksl_base = 6'h2d;
        4'd7: ksl_base = 6'h2f;
        4'd8: ksl_base = 6'h30;
        4'd9: ksl_base = 6'h32;
        4'd10: ksl_base = 6'h33;
        4'd11: ksl_base = 6'h34;
        4'd12: ksl_base = 6'h35;
        4'd13: ksl_base = 6'h36;
        4'd14: ksl_base = 6'h37;
        4'd15: ksl_base = 6'h38;
        default: ksl_base = 6'h0;
    endcase
endfunction

// frequency multiple as an x.1 value (0.5, 1, 2, ... 10, 10, 12, 12, 15, 15)
function automatic [4:0] mult_x(input [3:0] a);
    case (a)
        4'd0: mult_x = 5'h01;
        4'd1: mult_x = 5'h02;
        4'd2: mult_x = 5'h04;
        4'd3: mult_x = 5'h06;
        4'd4: mult_x = 5'h08;
        4'd5: mult_x = 5'h0a;
        4'd6: mult_x = 5'h0c;
        4'd7: mult_x = 5'h0e;
        4'd8: mult_x = 5'h10;
        4'd9: mult_x = 5'h12;
        4'd10: mult_x = 5'h14;
        4'd11: mult_x = 5'h14;
        4'd12: mult_x = 5'h18;
        4'd13: mult_x = 5'h18;
        4'd14: mult_x = 5'h1e;
        4'd15: mult_x = 5'h1e;
        default: mult_x = 5'h0;
    endcase
endfunction

// vibrato step per eighth of the PM cycle (depth 1; depth 0 = this >>> 1)
function automatic signed [4:0] pm_step(input [2:0] a);
    case (a)
        3'd0: pm_step = 5'sd8;
        3'd1: pm_step = 5'sd4;
        3'd2: pm_step = 5'sd0;
        3'd3: pm_step = -5'sd4;
        3'd4: pm_step = -5'sd8;
        3'd5: pm_step = -5'sd4;
        3'd6: pm_step = 5'sd0;
        3'd7: pm_step = 5'sd4;
        default: pm_step = 5'sh0;
    endcase
endfunction
// END GENERATED TABLES

// key scale attenuation (0.75 dB units): base(fnum bits 9:6) - 8 * (7 - block), not below 0
function automatic [5:0] ksl_att(input [2:0] blk, input [3:0] f4);
    logic [6:0] b, s;
    b = {1'b0, ksl_base(f4)};
    s = {1'b0, ~blk, 3'b000};
    ksl_att = (b > s) ? (b[5:0] - s[5:0]) : 6'd0;
endfunction

// operator register offset of channel c's modulator (op = 0) / carrier (op = 1): 8 * (c / 3) + c % 3 (+ 3)
function automatic [4:0] op_off(input [3:0] c, input op);
    case (c)
        4'd0:    op_off = op ? 5'd3  : 5'd0;
        4'd1:    op_off = op ? 5'd4  : 5'd1;
        4'd2:    op_off = op ? 5'd5  : 5'd2;
        4'd3:    op_off = op ? 5'd11 : 5'd8;
        4'd4:    op_off = op ? 5'd12 : 5'd9;
        4'd5:    op_off = op ? 5'd13 : 5'd10;
        4'd6:    op_off = op ? 5'd19 : 5'd16;
        4'd7:    op_off = op ? 5'd20 : 5'd17;
        4'd8:    op_off = op ? 5'd21 : 5'd18;
        default: op_off = 5'd31;
    endcase
endfunction

// ---------------------------------------------------------------------------------------------------------------
// bus capture: a write happens when the /CS + /WR strobe ends, with A0 / D from its last clk
// ---------------------------------------------------------------------------------------------------------------
logic       stb, stb_q, a0_h, ic_q;
logic [7:0] d_h;
logic       ev_wr, ev_dw, ev_rs, ev_tk, ev_ex, push, pop, qacc;
logic [6:0] cecnt;
logic [7:0] addr;                                // address latch (MAME m_address)
logic [19:0] qmem [0:QN-1];
logic [QLOG2-1:0] qw, qr;
logic [QLOG2:0]   qcnt;
logic [19:0] qhead;
logic [3:0]  st;

assign stb   = ~cs_n & ~we_n;
assign ev_wr = stb_q & ~stb;
assign ev_dw = ev_wr & a0_h;
assign ev_rs = ic_q & ~ic_n;
assign ev_tk = ce & (cecnt == 7'd71);
assign push  = ev_rs | ev_dw | ev_tk | ev_ex;
assign pop   = (st == S_IDLE) && (qcnt != 0);
assign qacc  = push && ((qcnt != QFULL) || pop);
assign qhead = qmem[qr];

always_ff @(posedge clk) begin
    if (rst) begin
        stb_q <= 1'b0;
        ic_q  <= 1'b1;
        a0_h  <= 1'b0;
        d_h   <= 8'd0;
        cecnt <= 7'd0;
        addr  <= 8'd0;
        qw    <= '0;
        qr    <= '0;
        qcnt  <= '0;
        ovf   <= 1'b0;
    end else begin
        stb_q <= stb;
        ic_q  <= ic_n;
        if (stb) begin
            a0_h <= a0;
            d_h  <= din;
        end
        if (ev_wr && !a0_h)
            addr <= d_h;
        if (ce)
            cecnt <= (cecnt == 7'd71) ? 7'd0 : cecnt + 7'd1;
        if (qacc) begin
            qmem[qw] <= {ev_rs, ev_dw, ev_ex, ev_tk, addr, d_h};
            qw <= qw + 1'b1;
        end else if (push)
            ovf <= 1'b1;
        if (pop)
            qr <= qr + 1'b1;
        if (qacc && !pop)
            qcnt <= qcnt + 1'b1;
        else if (!qacc && pop)
            qcnt <= qcnt - 1'b1;
    end
end

// ---------------------------------------------------------------------------------------------------------------
// timers, status, IRQ (bus side, real time). Order inside one clk: /IC, the write, then the chip clock of that clk
// (a timer expires on its period's last ce; its effects are seen from the next clk on).
// ---------------------------------------------------------------------------------------------------------------
logic [7:0]  r02, r03, r04;                      // timer A value, timer B value, mode
logic        fa, fb, ra, rb;                     // timer flags (status bits 6 / 5), timers running
logic [16:0] ca;                                 // timer A: chip clocks left
logic [18:0] cb;                                 // timer B: chip clocks left
logic [3:0]  tclk;                               // samples so far, low 4 bits (MAME m_total_clocks & 15)
logic [7:0]  n_r02, n_r03, n_r04;
logic        n_fa, n_fb, n_ra, n_rb;
logic [16:0] n_ca;
logic [18:0] n_cb;
logic [7:0]  w02, w03;                           // timer values after this clk's /IC and write
logic [8:0]  ta_p;                               // 256 - timer A value
logic [12:0] tb_p, tb_pd;                        // 16 * (256 - timer B value), minus the free-running x16 phase
logic        st_a, st_b, irq;

always_comb begin
    w02 = ev_rs ? 8'd0 : r02;
    w03 = ev_rs ? 8'd0 : r03;
    if (ev_dw && addr == 8'h02)
        w02 = d_h;
    if (ev_dw && addr == 8'h03)
        w03 = d_h;
    ta_p  = {w02 == 8'd0, ~w02 + 8'd1};
    tb_p  = {w03 == 8'd0, ~w03 + 8'd1, 4'd0};
    tb_pd = tb_p - {9'd0, tclk};
end

always_comb begin
    n_r02 = r02;
    n_r03 = r03;
    n_r04 = r04;
    n_fa  = fa;
    n_fb  = fb;
    n_ra  = ra;
    n_rb  = rb;
    n_ca  = ca;
    n_cb  = cb;
    ev_ex = 1'b0;
    if (ev_rs) begin                             // device_reset: status 0, registers 0, mode write 0 (timers off)
        n_r02 = 8'd0;
        n_r03 = 8'd0;
        n_r04 = 8'd0;
        n_fa  = 1'b0;
        n_fb  = 1'b0;
        n_ra  = 1'b0;
        n_rb  = 1'b0;
    end
    n_r02 = w02;
    n_r03 = w03;
    if (ev_dw) begin
        if (addr == 8'h04) begin                 // engine_mode_write
            n_r04 = d_h[7] ? (n_r04 | 8'h80) : d_h;
            if (d_h[7]) begin                    // IRQ reset: all flags, timers untouched
                n_fa = 1'b0;
                n_fb = 1'b0;
            end else begin
                if (d_h[6])
                    n_fa = 1'b0;
                if (d_h[5])
                    n_fb = 1'b0;
                if (!d_h[1])
                    n_rb = 1'b0;
                else if (!n_rb) begin            // timer B: period 16 * (256 - value) - (samples & 15)
                    n_rb = 1'b1;
                    n_cb = {tb_pd, 6'd0} + {3'd0, tb_pd, 3'd0};
                end
                if (!d_h[0])
                    n_ra = 1'b0;
                else if (!n_ra) begin            // timer A: period 4 * (256 - value) samples
                    n_ra = 1'b1;
                    n_ca = {ta_p, 8'd0} + {3'd0, ta_p, 5'd0};
                end
            end
        end
    end
    if (ce) begin
        if (n_ra) begin
            if (n_ca == 17'd1) begin             // expiry: flag, CSM check (queue), re-arm from the expiry
                ev_ex = 1'b1;
                n_fa  = 1'b1;
                n_ca  = {ta_p, 8'd0} + {3'd0, ta_p, 5'd0};
            end else
                n_ca = n_ca - 17'd1;
        end
        if (n_rb) begin
            if (n_cb == 19'd1) begin
                n_fb = 1'b1;
                n_cb = {tb_p, 6'd0} + {3'd0, tb_p, 3'd0};
            end else
                n_cb = n_cb - 19'd1;
        end
    end
end

always_ff @(posedge clk) begin
    if (rst) begin
        r02  <= 8'd0;
        r03  <= 8'd0;
        r04  <= 8'd0;
        fa   <= 1'b0;
        fb   <= 1'b0;
        ra   <= 1'b0;
        rb   <= 1'b0;
        ca   <= 17'd0;
        cb   <= 19'd0;
        tclk <= 4'd0;
    end else begin
        r02 <= n_r02;
        r03 <= n_r03;
        r04 <= n_r04;
        fa  <= n_fa;
        fb  <= n_fb;
        ra  <= n_ra;
        rb  <= n_rb;
        ca  <= n_ca;
        cb  <= n_cb;
        if (ev_tk)
            tclk <= tclk + 4'd1;
    end
end

assign st_a  = fa & ~r04[6];
assign st_b  = fb & ~r04[5];
assign irq   = st_a | st_b;
assign irq_n = ~irq;
assign dout  = a0 ? 8'hff : {irq, st_a, st_b, 5'b00110};

// ---------------------------------------------------------------------------------------------------------------
// synthesizer state
// ---------------------------------------------------------------------------------------------------------------
// registers (only the bits the synthesizer uses are kept)
logic       wse;                                 // 01 bit 5: waveform select enable (OPL2)
logic [1:0] r08;                                 // 08 bit 7 CSM, bit 6 note select
logic [7:0] rbd;                                 // BD AM depth, PM depth, rhythm, rhythm keys
logic [7:0] ra0 [0:8];                           // A0-A8 F-number low
logic [5:0] rb0 [0:8];                           // B0-B8 key, block, F-number bits 9:8
logic [3:0] rc0 [0:8];                           // C0-C8 feedback, connection

// globals
logic [13:0] egcnt;                              // envelope counter (sample count)
logic [23:0] lfsr;                               // noise
logic [13:0] amc;                                // AM LFO counter, 0..13439
logic [12:0] pmc;                                // PM LFO counter
logic [13:0] am_tri;                             // AM LFO triangle: counter, or 13503 - counter (low 8 bits fraction)
logic [5:0]  lfo_am;
logic signed [4:0] lfo_pm;
logic        modified;                           // a register was written since the last prepare
logic [12:0] pcount;                             // samples since the last prepare
logic [8:0]  active;                             // channels that produce output
logic        prep;                               // this sample prepares (key changes, active mask)
logic        csm_pend;                           // CSM key-on source (all operators), cleared by a prepare
logic        csm_after;                          // a timer A expiry queued right after this sample's tick
logic        csm_do;                             // ... and CSM was on: key-on source set in the next idle clk

// operator registers 20-35 / 40-55 / 60-75 / 80-95 / E0-F5, indexed by the register offset (address bits 4:0)
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] m20 [0:31];
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] m40 [0:31];
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] m60 [0:31];
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] m80 [0:31];
(* ramstyle = "MLAB, no_rw_check" *) logic [1:0] me0 [0:31];
logic [31:0] f20, f40, f60, f80, fe0;            // 1 = entry holds its reset value (0)
logic [7:0]  q20, q40, q60, q80;
logic [1:0]  qe0;
logic [4:0]  bf_q;
logic        bk_we;
logic [2:0]  bk_sel;
logic [4:0]  bk_a;
logic [7:0]  bk_d;

// operator state RAM: phase (20) | attenuation (10) | envelope state (2) | key (1), indexed by register offset
(* ramstyle = "MLAB, no_rw_check" *) logic [32:0] opmem [0:31];
logic [4:0]  op_ra, op_wa;
logic [32:0] op_rq, op_wd;
logic        op_we, op_rf;
logic [31:0] opflag;                             // 1 = entry holds its reset value

// channel RAM: feedback[1] (14) | feedback_in (14); feedback[0] is always the previous sample's feedback[1]
(* ramstyle = "MLAB, no_rw_check" *) logic [27:0] chmem [0:15];
logic [3:0]  ch_ra, ch_wa;
logic [27:0] ch_rq, ch_wd;
logic        ch_we, ch_rf;
logic [15:0] chflag;

assign bk_we  = pop && qhead[18];
assign bk_sel = qhead[15:13];
assign bk_a   = qhead[12:8];
assign bk_d   = qhead[7:0];

always_ff @(posedge clk) begin
    if (bk_we && bk_sel == 3'd1)
        m20[bk_a] <= bk_d;
    if (bk_we && bk_sel == 3'd2)
        m40[bk_a] <= bk_d;
    if (bk_we && bk_sel == 3'd3)
        m60[bk_a] <= bk_d;
    if (bk_we && bk_sel == 3'd4)
        m80[bk_a] <= bk_d;
    if (osel && bk_we && bk_sel == 3'd7)
        me0[bk_a] <= bk_d[1:0];
    q20 <= m20[op_ra];
    q40 <= m40[op_ra];
    q60 <= m60[op_ra];
    q80 <= m80[op_ra];
    qe0 <= me0[op_ra];
    if (op_we)
        opmem[op_wa] <= op_wd;
    op_rq <= opmem[op_ra];
    if (ch_we)
        chmem[ch_wa] <= ch_wd;
    ch_rq <= chmem[ch_ra];
end

// sequencer
logic [3:0]  ch_cur;
logic        opi;                                // 0 = modulator, 1 = carrier
logic [2:0]  okind;
logic        pass7;                              // the deferred rhythm channel 7 output pass
logic [8:0]  act_new;
logic [1:0]  actb;
logic signed [17:0] acc;

// working operator
logic [19:0] w_ph;
logic [9:0]  w_att;
logic [1:0]  w_st;
logic        w_key;

// cached operator values
logic [19:0] c_step;
logic [9:0]  c_tl;
logic [3:0]  c_sl4;
logic [5:0]  c_ar, c_dr, c_sr, c_rr;
logic        c_am;
logic [1:0]  c_ws;
logic [2:0]  c_fb;
logic        c_alg;

// channel feedback values (after this sample's shift)
logic signed [13:0] f0n, f1n, fin;

// per-operator values for the output stage
logic [9:0]  o_att0, o_att1, o_ph0, o_ph1, o_tl0, o_tl1;
logic        o_am0, o_am1;
logic [1:0]  o_ws0, o_ws1;
// rhythm channel 7, held for its output after channel 8
logic [9:0]  h_att0, h_att1, h_tl0, h_tl1;
logic        h_am0, h_am1, h_b8, h_act;
logic [1:0]  h_ws0, h_ws1;
logic [2:0]  p13;                                // operator 13 (channel 7 modulator) phase bits 7, 3, 2
logic        psel;
logic signed [12:0] va;                          // first rhythm voice / 2

// operator output (fmsv_op: two clks after its inputs)
logic signed [13:0] v2;

// ---------------------------------------------------------------------------------------------------------------
// operator cache: everything the operator / channel registers decide (ymfm cache_operator_data)
// ---------------------------------------------------------------------------------------------------------------
logic        rhy;
logic [7:0]  b20, b40, b60, b80;
logic [1:0]  be0;
logic [9:0]  cfn;
logic [2:0]  cblk;
logic [3:0]  ckc, cksr;
logic [4:0]  cmx;
logic [1:0]  cksl;
logic signed [4:0] cpm;
logic signed [7:0] cpm8, cpmf, cpmh;
logic [11:0] cf12;
logic [16:0] cps;
logic [19:0] cps20, cprod;
logic [3:0]  cmk;
logic [19:0] cstep;
logic [5:0]  cka;
logic [9:0]  ctl;
logic [3:0]  csl4;
logic [5:0]  car, cdr, crr, csr;
logic [1:0]  cws;

always_comb begin
    rhy  = rbd[5];
    b20  = bf_q[0] ? 8'd0 : q20;
    b40  = bf_q[1] ? 8'd0 : q40;
    b60  = bf_q[2] ? 8'd0 : q60;
    b80  = bf_q[3] ? 8'd0 : q80;
    be0  = bf_q[4] ? 2'd0 : qe0;
    cfn  = {rb0[ch_cur][1:0], ra0[ch_cur]};
    cblk = rb0[ch_cur][4:2];
    ckc  = {cblk, r08[0] ? cfn[8] : cfn[9]};     // keycode: block + fnum bit 9 (note select: bit 8)
    cmx  = mult_x(b20[3:0]);
    // phase step: fnum << 2 + PM * fnum bits 9:7 / 2, 12 bits; << block >> 2; * multiple >> 1
    cpm  = b20[6] ? (rbd[6] ? lfo_pm : (lfo_pm >>> 1)) : 5'sd0;
    cpm8 = {{3{cpm[4]}}, cpm};
    cpmf = (cfn[7] ? cpm8 : 8'sd0) + (cfn[8] ? (cpm8 <<< 1) : 8'sd0) + (cfn[9] ? (cpm8 <<< 2) : 8'sd0);
    cpmh = cpmf >>> 1;
    cf12 = {cfn, 2'b00} + {{4{cpmh[7]}}, cpmh};
    case (cblk)
        3'd0:    cps = {7'd0, cf12[11:2]};
        3'd1:    cps = {6'd0, cf12[11:1]};
        3'd2:    cps = {5'd0, cf12};
        3'd3:    cps = {4'd0, cf12, 1'b0};
        3'd4:    cps = {3'd0, cf12, 2'b00};
        3'd5:    cps = {2'd0, cf12, 3'b000};
        3'd6:    cps = {1'b0, cf12, 4'b0000};
        default: cps = {cf12, 5'b00000};
    endcase
    cps20 = {3'd0, cps};
    cmk   = cmx[4:1];
    cprod = (cmk[0] ? cps20 : 20'd0) + (cmk[1] ? (cps20 << 1) : 20'd0) + (cmk[2] ? (cps20 << 2) : 20'd0)
          + (cmk[3] ? (cps20 << 3) : 20'd0);
    cstep = (cmx == 5'd1) ? {4'd0, cps[16:1]} : cprod;
    // total level x 8 + key scale level (register bits 7:6 swapped: 01 = x4, 10 = x2, 11 = x8)
    cksl = {b40[6], b40[7]};
    cka  = ksl_att(cblk, cfn[9:6]);
    if (cksl == 2'd0)
        ctl = {1'b0, b40[5:0], 3'b000};
    else
        ctl = {1'b0, b40[5:0], 3'b000} + ({4'd0, cka} << cksl);
    // sustain level (fmsv_eg: 15 means 31), key-scale rate
    csl4 = b80[7:4];
    cksr = b20[4] ? ckc : {2'b00, ckc[3:2]};
    cws  = (osel && wse) ? be0 : 2'd0;
end

// rates: register rate x 4 + the key-scale rate; EG type (register 20 bit 5) holds the sustain level (rate 0)
fmsv_rate u_rar (.raw({b60[7:4], 2'b00}), .ksr({1'b0, cksr}), .rate(car));
fmsv_rate u_rdr (.raw({b60[3:0], 2'b00}), .ksr({1'b0, cksr}), .rate(cdr));
fmsv_rate u_rrr (.raw({b80[3:0], 2'b00}), .ksr({1'b0, cksr}), .rate(crr));

assign csr = b20[5] ? 6'd0 : crr;

// ---------------------------------------------------------------------------------------------------------------
// key state (applied only on a prepare; S_K) and envelope step (S_E): fmsv_eg, the cached rates held from S_C
// ---------------------------------------------------------------------------------------------------------------
logic        rk, kon;
logic        k_key, k_phz, k_act, e_invn, e_dpn, e_phz2;
logic [9:0]  e_att;
logic [1:0]  e_st;

always_comb begin
    case ({ch_cur, opi})
        5'd12, 5'd13: rk = rbd[4];               // bass drum: operators 12, 15
        5'd14:        rk = rbd[0];               // high hat: operator 13
        5'd15:        rk = rbd[3];               // snare drum: operator 16
        5'd16:        rk = rbd[2];               // tom: operator 14
        5'd17:        rk = rbd[1];               // top cymbal: operator 17
        default:      rk = 1'b0;
    endcase
    kon = rb0[ch_cur][5] | (rbd[5] & rk) | csm_pend;
end

fmsv_eg #(.HELD(1)) u_eg (
    .clk(clk), .att(w_att), .st(w_st), .key(w_key), .inv(1'b0), .dp(1'b0), .prep(prep), .keyin(kon), .ar(c_ar), .dr(c_dr), .sr(c_sr),
    .rr(c_rr), .sl4(c_sl4), .ssg(4'd0), .key_n(k_key), .phz(k_phz), .act(k_act), .egclk(1'b1), .egc(egcnt), .att_n(e_att),
    .st_n(e_st), .inv_n(e_invn), .dp_n(e_dpn), .phz2(e_phz2)
);

// ---------------------------------------------------------------------------------------------------------------
// output datapath: the operator index, envelope inputs and waveform per output state, into fmsv_op
// ---------------------------------------------------------------------------------------------------------------
logic        vsel;
logic [9:0]  vidx;
logic [9:0]  vatt, vtl;
logic        vam;
logic [1:0]  vws;
logic [9:0]  vam10;
logic signed [14:0] fsum;
logic [9:0]  fmod10;
logic [9:0]  h1n10, hv210;

always_comb begin
    // modulator self-feedback: (f0 + f1) >> (10 - feedback), low 10 bits
    fsum = {f0n[13], f0n} + {f1n[13], f1n};
    case (c_fb)
        3'd1:    fmod10 = {{4{fsum[14]}}, fsum[14:9]};
        3'd2:    fmod10 = {{3{fsum[14]}}, fsum[14:8]};
        3'd3:    fmod10 = {{2{fsum[14]}}, fsum[14:7]};
        3'd4:    fmod10 = {fsum[14], fsum[14:6]};
        3'd5:    fmod10 = fsum[14:5];
        3'd6:    fmod10 = fsum[13:4];
        3'd7:    fmod10 = fsum[12:3];
        default: fmod10 = 10'd0;
    endcase
    h1n10 = f1n[10:1];                           // FM carrier input: last sample's modulator value / 2
    hv210 = c_alg ? 10'd0 : v2[10:1];            // bass drum carrier input: this sample's modulator / 2
    case (st)
        S_O1: begin
            vsel = 1'b0;
            if (okind == K_HS)                   // high hat
                vidx = {psel, ((lfsr[23] ^ psel) ? 9'h034 : 9'h0d0)};
            else if (okind == K_TT)              // tom
                vidx = o_ph0;
            else
                vidx = o_ph0 + fmod10;
        end
        S_O2: begin
            vsel = 1'b1;
            if (okind == K_HS)                   // snare drum
                vidx = (h_b8 ? 10'h200 : 10'h100) ^ {1'b0, lfsr[23], 8'h00};
            else if (okind == K_TT)              // top cymbal
                vidx = {psel, 9'h100};
            else if (okind == K_FM)
                vidx = o_ph1 + h1n10;
            else
                vidx = o_ph1;
        end
        default: begin                           // S_O3: bass drum carrier
            vsel = 1'b1;
            vidx = o_ph1 + hv210;
        end
    endcase
    vatt = vsel ? o_att1 : o_att0;
    vtl  = vsel ? o_tl1 : o_tl0;
    vam  = vsel ? o_am1 : o_am0;
    vws  = vsel ? o_ws1 : o_ws0;
    vam10 = vam ? {4'd0, lfo_am} : 10'd0;
end

fmsv_op u_op (
    .clk(clk), .idx(vidx), .ws(vws), .att(vatt), .inv(1'b0), .tl(vtl), .am(vam10), .noise(1'b0), .nst(1'b0), .val(v2)
);

// channel results (operator values >> 1; rhythm channels x 2), widened to the accumulator
logic signed [12:0] t2, tf;
logic signed [13:0] tsum;
logic signed [17:0] add_fm, add_add, add_r, add_b;

always_comb begin
    t2      = v2[13:1];
    tf      = f1n[13:1];
    tsum    = {va[12], va} + {t2[12], t2};
    add_fm  = {{5{t2[12]}}, t2};
    add_add = {{5{t2[12]}}, t2} + {{5{tf[12]}}, tf};
    add_r   = {{3{tsum[13]}}, tsum, 1'b0};
    add_b   = {{4{t2[12]}}, t2, 1'b0};
end

// output: MAME's roundtrip_fp (YM3014 3.10 floating point), fmsv_fp
logic signed [19:0] acc20;
logic signed [15:0] fp_o;
logic        unused_bits;

assign acc20 = {{2{acc[17]}}, acc};

fmsv_fp u_fp (.x(acc20), .y(fp_o));

// bits computed but not needed (the low bits of the feedback sum, the unused register bits)
assign unused_bits = ^{fsum[2:0], rd_n, e_invn, e_dpn, e_phz2, f20[31:22], f40[31:22], f60[31:22], f80[31:22], fe0[31:22], opflag[31:22],
                       chflag[15:9], am_tri[13], am_tri[6:0], cps20[19:17]};

// ---------------------------------------------------------------------------------------------------------------
// RAM ports
// ---------------------------------------------------------------------------------------------------------------
logic [19:0] p_ph;
logic        go_out, endc;
logic [2:0]  kind;

always_comb begin
    p_ph  = w_ph + c_step;
    if (st == S_GLB)
        op_ra = op_off(4'd0, 1'b0);
    else if (st == S_P && !opi)
        op_ra = op_off(ch_cur, 1'b1);
    else
        op_ra = op_off(ch_cur + 4'd1, 1'b0);
    op_we = (st == S_P);
    op_wa = op_off(ch_cur, opi);
    op_wd = {p_ph, w_att, w_st, w_key};
    ch_ra = (st == S_GLB) ? 4'd0 : ch_cur + 4'd1;
    ch_wa = ch_cur;
    ch_wd = {f1n, fin};
    // this channel's output path
    go_out = prep ? (actb[0] | actb[1]) : active[ch_cur];
    if (rhy && ch_cur == 4'd6)
        kind = K_BD;
    else if (rhy && ch_cur == 4'd7)
        kind = K_HS;
    else if (rhy && ch_cur == 4'd8)
        kind = K_TT;
    else
        kind = c_alg ? K_ADD : K_FM;
    // the channel is done (state written back, next channel or the end)
    endc = (st == S_P && opi && (!go_out || kind == K_HS)) || (st == S_O4 && okind != K_BD && !pass7) || (st == S_O5);
    ch_we = endc;
end

// ---------------------------------------------------------------------------------------------------------------
// sequencer
// ---------------------------------------------------------------------------------------------------------------
logic        csm_aw;                             // register 08 bit 7 after this queue entry's write (CSM check)

always_comb begin
    am_tri = (amc < 14'd6720) ? amc : (14'd13503 - amc);
    csm_aw = qhead[19] ? 1'b0 : r08[1];
    if (qhead[18] && qhead[15:8] == 8'h08)
        csm_aw = qhead[7];
end

always_ff @(posedge clk) begin
    sample_ce <= 1'b0;
    if (rst) begin
        st        <= S_IDLE;
        wse       <= 1'b0;
        r08       <= 2'd0;
        rbd       <= 8'd0;
        for (int i = 0; i < 9; i = i + 1) begin
            ra0[i] <= 8'd0;
            rb0[i] <= 6'd0;
            rc0[i] <= 4'd0;
        end
        f20       <= '1;
        f40       <= '1;
        f60       <= '1;
        f80       <= '1;
        fe0       <= '1;
        egcnt     <= 14'd0;
        lfsr      <= 24'd1;
        amc       <= 14'd0;
        pmc       <= 13'd0;
        lfo_am    <= 6'd0;
        lfo_pm    <= 5'sd0;
        modified  <= 1'b1;
        pcount    <= 13'd0;
        active    <= 9'h1ff;
        prep      <= 1'b0;
        csm_pend  <= 1'b0;
        csm_after <= 1'b0;
        csm_do    <= 1'b0;
        opflag    <= '1;
        chflag    <= '1;
        ch_cur    <= 4'd0;
        opi       <= 1'b0;
        pass7     <= 1'b0;
        snd       <= 16'sd0;
    end else begin
        if (op_we)
            opflag[op_wa] <= 1'b0;
        if (ch_we)
            chflag[ch_wa] <= 1'b0;
        op_rf <= opflag[op_ra];
        ch_rf <= chflag[ch_ra];
        bf_q  <= {fe0[op_ra], f80[op_ra], f60[op_ra], f40[op_ra], f20[op_ra]};

        case (st)
            S_IDLE: begin
                csm_do <= 1'b0;
                if (csm_do) begin                        // the expiry right after the last tick comes first
                    csm_pend <= 1'b1;
                    modified <= 1'b1;
                end
                if (pop) begin
                    if (qhead[19]) begin                 // /IC: registers and voices reset
                        wse <= 1'b0;
                        r08 <= 2'd0;
                        rbd <= 8'd0;
                        for (int i = 0; i < 9; i = i + 1) begin
                            ra0[i] <= 8'd0;
                            rb0[i] <= 6'd0;
                            rc0[i] <= 4'd0;
                        end
                        f20      <= '1;
                        f40      <= '1;
                        f60      <= '1;
                        f80      <= '1;
                        fe0      <= '1;
                        opflag   <= '1;
                        chflag   <= '1;
                        csm_pend <= 1'b0;
                        modified <= 1'b1;
                    end
                    if (qhead[18]) begin                 // data write (address from the latch at the pins)
                        modified <= 1'b1;
                        case (qhead[15:13])
                            3'd1: f20[qhead[12:8]] <= 1'b0;
                            3'd2: f40[qhead[12:8]] <= 1'b0;
                            3'd3: f60[qhead[12:8]] <= 1'b0;
                            3'd4: f80[qhead[12:8]] <= 1'b0;
                            3'd7: fe0[qhead[12:8]] <= 1'b0;
                            default: ;
                        endcase
                        if (osel && qhead[15:8] == 8'h01)
                            wse <= qhead[5];
                        if (qhead[15:8] == 8'h08)
                            r08 <= qhead[7:6];
                        if (qhead[15:8] == 8'hbd)
                            rbd <= qhead[7:0];
                        if (qhead[15:12] == 4'ha && qhead[11:8] < 4'd9)
                            ra0[qhead[11:8]] <= qhead[7:0];
                        if (qhead[15:12] == 4'hb && qhead[11:8] < 4'd9)
                            rb0[qhead[11:8]] <= qhead[5:0];
                        if (qhead[15:12] == 4'hc && qhead[11:8] < 4'd9)
                            rc0[qhead[11:8]] <= qhead[3:0];
                    end
                    if (qhead[16]) begin                 // sample tick (a timer expiry in its clk comes after it)
                        csm_after <= qhead[17];
                        st        <= S_GLB;
                    end else if (qhead[17] && csm_aw) begin   // timer A expiry in CSM mode
                        csm_pend <= 1'b1;
                        modified <= 1'b1;
                    end
                end
            end

            S_GLB: begin
                prep     <= modified || (pcount >= 13'd4096);
                pcount   <= (modified || (pcount >= 13'd4096)) ? 13'd0 : pcount + 13'd1;
                modified <= 1'b0;
                egcnt    <= egcnt + 14'd1;
                lfsr     <= {lfsr[22:0], lfsr[22] ^ lfsr[8] ^ lfsr[7] ^ lfsr[0]};
                amc      <= (amc >= 14'd13439) ? 14'd0 : amc + 14'd1;
                lfo_am   <= rbd[7] ? am_tri[12:7] : {2'b00, am_tri[12:9]};
                pmc      <= pmc + 13'd1;
                lfo_pm   <= pm_step(pmc[12:10]);
                acc      <= 18'sd0;
                ch_cur   <= 4'd0;
                opi      <= 1'b0;
                pass7    <= 1'b0;
                st       <= S_C;
            end

            S_C: begin
                if (op_rf) begin
                    w_ph  <= 20'd0;
                    w_att <= 10'h3ff;
                    w_st  <= EG_RL;
                    w_key <= 1'b0;
                end else begin
                    w_ph  <= op_rq[32:13];
                    w_att <= op_rq[12:3];
                    w_st  <= op_rq[2:1];
                    w_key <= op_rq[0];
                end
                c_step <= cstep;
                c_tl   <= ctl;
                c_sl4  <= csl4;
                c_ar   <= car;
                c_dr   <= cdr;
                c_sr   <= csr;
                c_rr   <= crr;
                c_am   <= b20[7];
                c_ws   <= cws;
                if (!opi) begin
                    c_fb  <= rc0[ch_cur][3:1];
                    c_alg <= rc0[ch_cur][0];
                    if (ch_rf) begin
                        f0n <= 14'sd0;
                        f1n <= 14'sd0;
                        fin <= 14'sd0;
                    end else begin
                        f0n <= ch_rq[27:14];            // feedback[0] = old feedback[1]
                        f1n <= ch_rq[13:0];             // feedback[1] = old feedback_in
                        fin <= ch_rq[13:0];
                    end
                end
                st <= S_K;
            end

            S_K: begin                                   // key state (fmsv_eg stage 1)
                if (k_phz)
                    w_ph <= 20'd0;
                w_key <= k_key;
                actb[opi] <= k_act;
                st <= S_E;
            end

            S_E: begin
                w_att <= e_att;
                w_st  <= e_st;
                st    <= S_P;
            end

            S_P: begin
                if (!opi) begin
                    o_att0 <= w_att;
                    o_ph0  <= p_ph[19:10];
                    o_tl0  <= c_tl;
                    o_am0  <= c_am;
                    o_ws0  <= c_ws;
                    if (ch_cur == 4'd7) begin
                        p13  <= {p_ph[17], p_ph[13], p_ph[12]};
                        h_b8 <= p_ph[18];
                    end
                    opi <= 1'b1;
                    st  <= S_C;
                end else begin
                    o_att1 <= w_att;
                    o_ph1  <= p_ph[19:10];
                    o_tl1  <= c_tl;
                    o_am1  <= c_am;
                    o_ws1  <= c_ws;
                    if (ch_cur == 4'd8)
                        psel <= (p13[0] ^ p13[2]) | p13[1] | (p_ph[15] ^ p_ph[13]);
                    act_new[ch_cur] <= actb[0] | actb[1];
                    okind <= kind;
                    if (kind == K_HS) begin             // rhythm channel 7: output after channel 8 (phase select)
                        h_att0 <= o_att0;
                        h_tl0  <= o_tl0;
                        h_am0  <= o_am0;
                        h_ws0  <= o_ws0;
                        h_att1 <= w_att;
                        h_tl1  <= c_tl;
                        h_am1  <= c_am;
                        h_ws1  <= c_ws;
                        h_act  <= go_out;
                    end else if (go_out)
                        st <= S_O1;
                end
            end

            S_O1: st <= S_O2;
            S_O2: st <= S_O3;

            S_O3: begin
                if (okind == K_HS || okind == K_TT)
                    va <= v2[13:1];
                else
                    fin <= v2;
                st <= S_O4;
            end

            S_O4: begin
                case (okind)
                    K_FM:    acc <= acc + add_fm;
                    K_ADD:   acc <= acc + add_add;
                    K_BD:    ;
                    default: acc <= acc + add_r;
                endcase
                if (okind == K_BD)
                    st <= S_O5;
                else if (pass7)
                    st <= S_FIN;
            end

            S_O5: acc <= acc + add_b;

            S_FIN: begin
                snd       <= fp_o;
                sample_ce <= 1'b1;
                if (prep)
                    active <= act_new;
                if (prep)
                    csm_pend <= 1'b0;
                csm_do <= csm_after && r08[1];
                st <= S_IDLE;
            end

            default: st <= S_IDLE;
        endcase

        // the end of a channel: next channel, the held channel 7 rhythm output, or the end of the sample
        if (endc) begin
            if (ch_cur == 4'd8) begin
                if (rhy && h_act) begin
                    o_att0 <= h_att0;
                    o_tl0  <= h_tl0;
                    o_am0  <= h_am0;
                    o_ws0  <= h_ws0;
                    o_att1 <= h_att1;
                    o_tl1  <= h_tl1;
                    o_am1  <= h_am1;
                    o_ws1  <= h_ws1;
                    okind  <= K_HS;
                    pass7  <= 1'b1;
                    st     <= S_O1;
                end else
                    st <= S_FIN;
            end else begin
                ch_cur <= ch_cur + 4'd1;
                opi    <= 1'b0;
                st     <= S_C;
            end
        end
    end
end

endmodule
