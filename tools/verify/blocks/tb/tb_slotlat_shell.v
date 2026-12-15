`timescale 1ns/1ps
`default_nettype none
// tb_slotlat_shell: checks of ce_slotlat + ce_core (the fast engine E2) that tb_slotlat_equiv.v does not make.
//
// Reference: the unchanged engine ref/ce_core_ref.v (flip-flop configuration, LC = 0) with the flip-flop slot table
// ref/ce_slotmem.v. DUT: ce_core (LC = 1, LCLR = 1, WEXT = 1) with ce_slotlat (SA = 5).
//
// Compile options: -D TB_WRAP (the DUT pair is taken inside the wrapper ce_eng_lat.v instead of instantiated here),
// -D TB_FLOP_MV=1 (ce_core FLOP_MV = 1), -D TB_WDR_POS (the shell's WDR_MODE = 0 stage). Run all four.
// Write timing on the DUT = the chip shell's write timing (WDR_MODE = 1 unless TB_WDR_POS):
//   cfg_we, cfg_addr, cfg_wdata change at the rising edge that starts the write cycle and are valid for that cycle;
//   the staged data wdr is loaded from cfg_wdata at the falling edge inside that cycle; writes may follow each other
//   with no gap. The reference is written in the same cycles (it takes cfg_wdata at the edge that ends the cycle).
//
// T1  after reset the clear sweep leaves every slot word and every core latch word at 0 (they start at X)
// T2  all 64 slot words written back to back, then compared word by word with the reference table
// T3  stopped engine: c_word is slot 0 and follows a write to slot 0
// T4  lock-step run of 3000 clocks on 1-clock slots (ring, 8 reaction rows, sample, drive data, compare, two match
//     words, CRC-15; the program of tb_slotlat_equiv.v plus rows 3 to 7, with s[0] rising once in 64 clocks instead of at
//     random, because with a random s[0] the engine sits in the 4-clock slot 4 for 96 % of the run): slot, pout, poe,
//     rx_word, rx_push, tx_pull, flag0, lfsr_val equal to the reference in every clock; pout_d / poe_d equal to the next
//     pout / poe. The run bit: the reference's is a register written through 0x24C, so it is 1 from the clock AFTER the
//     write; the DUT uses c_run_in directly. c_run_in is therefore raised one clock after the reference's write.
// T5  activity counters of T4 are not zero (a pass must not be an idle run)
// T6  stop, taken in the clock in which row 7 fires (so that a "repeat count from RX" request is pending): one clock later
//     the DUT is in slot 0 with slot 0's word, the sequencer registers and the pending request are 0; rx_word, lfsr_val,
//     flag0, o_fail, pout, poe unchanged; no row hit, transition, push or pull while stopped although s[0] rises
// T7  restart from the stop without a soft reset: the DUT runs the ring again from slot 0
// T8  soft_rst for one clock while running: the next clock is slot 0 with slot 0's word, then the ring goes on
// T9  soft_rst for one clock while stopped, with flag0 = 1 and o_fail = 1 before it: pout, poe, rx_word, flag0, o_fail
//     are 0 and the LFSR holds its init word
// T10 two rows (4 and 5) hit in the same clock with different targets and actions: only the lower row wins
//     (target 1, action 1, next slot 1); a core in which both win gives target 3, action 3
`ifndef TB_FLOP_MV
`define TB_FLOP_MV 0
`endif
`ifdef TB_WRAP
  `define DCORE u_dut.u_core
  `define DMEM  u_dut.u_mem
`else
  `define DCORE u_dut_core
  `define DMEM  u_dut_mem
`endif
module tb_slotlat_shell;
    reg clk = 1'b0;
    always #10 clk = ~clk;

    reg         rst_n      = 1'b0;
    reg         c_run_in   = 1'b0;
    reg         soft_rst   = 1'b0;
    reg  [3:0]  s_in       = 4'd0;
    reg         fifo_ready = 1'b1;
    reg  [31:0] tx_word    = 32'hA55A_C33C;
    reg         peer_in    = 1'b0;

    reg         cfg_we     = 1'b0;
    reg  [9:0]  cfg_addr   = 10'd0;
    reg  [31:0] cfg_wdata  = 32'd0;
    reg  [31:0] wdr        = 32'd0;     // the shell's write-data stage (gp_wdr_stage)
`ifdef TB_WDR_POS
    // WDR_MODE = 0: loaded at the rising edge that ends the write cycle
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wdr <= 32'd0;
        end else begin
            wdr <= cfg_wdata;
        end
    end
`else
    // WDR_MODE = 1: loaded at the falling edge inside the write cycle
    always @(negedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wdr <= 32'd0;
        end else begin
            wdr <= cfg_wdata;
        end
    end
`endif

    // ---- reference
    wire [4:0]  ref_slot;
    wire [36:0] ref_sword;
    wire [3:0]  ref_pout, ref_poe;
    wire        ref_tx_pull, ref_rx_push, ref_flag0, ref_dbg;
    wire [31:0] ref_rx_word;
    wire [15:0] ref_lfsr;
    wire        ref_rhit, ref_etrans, ref_tlu;
    wire [3:0]  ref_ridx;
    wire [79:0] ref_rtgt;
    wire [7:0]  ref_tlu_addr;

    ce_slotmem #(.SA(5)) u_ref_mem (
        .clk(clk), .rst_n(rst_n),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .rd_addr(ref_slot), .rd_word(ref_sword)
    );
    ce_core_ref #(.SA(5), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0), .LC(0)) u_ref_core (
        .clk(clk), .rst_n(rst_n),
        .s(s_in), .pout(ref_pout), .poe(ref_poe),
        .slot_addr(ref_slot), .slot_word(ref_sword),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(ref_tx_pull), .rx_push(ref_rx_push), .rx_word(ref_rx_word),
        .flag0(ref_flag0), .lfsr_val(ref_lfsr), .dbg_match2(ref_dbg),
        .o_rhit(ref_rhit), .o_etrans(ref_etrans), .o_ridx(ref_ridx), .o_rtgt(ref_rtgt),
        .o_tlu(ref_tlu), .o_tlu_addr(ref_tlu_addr), .tlu_vld(1'b0), .tlu_word(32'd0)
    );

    // the shell's power-on clear (gp_cfg_bridge nclr): high from reset until the first clock edge; the blocks take it as clr_in
    reg  nclr_tb;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            nclr_tb <= 1'b0;
        end else begin
            nclr_tb <= 1'b1;
        end
    end
    wire clr_tb = !nclr_tb;

    // ---- DUT
    wire [4:0]  dut_slot;
    wire [36:0] dut_sword;
    wire [3:0]  dut_pout, dut_poe, dut_pout_d, dut_poe_d;
    wire        dut_tx_pull, dut_rx_push, dut_flag0, dut_dbg, dut_busy, dut_fail, dut_match2;
    wire [31:0] dut_rx_word;
    wire [15:0] dut_lfsr;
    wire        dut_rhit, dut_etrans, dut_tlu;
    wire [3:0]  dut_ridx;
    wire [7:0]  dut_tlu_addr;
    wire        dut_we = cfg_we && !c_run_in && (cfg_addr != 10'h24C);   // the shell: gated by "stopped", 0x24C not forwarded

`ifdef TB_WRAP
    // the same pair inside the engine wrapper ce_eng_lat; the nets between the two are read through the hierarchy
    ce_eng_lat #(.SA(5), .LCLR(1), .FLOP_MV(`TB_FLOP_MV)) u_dut (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(c_run_in), .soft_rst(soft_rst),
        .s(s_in), .pout(dut_pout), .poe(dut_poe), .pout_d(dut_pout_d), .poe_d(dut_poe_d),
        .cfg_we(dut_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(wdr), .clr_in(clr_tb),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(dut_tx_pull), .rx_push(dut_rx_push), .rx_word(dut_rx_word),
        .flag0(dut_flag0), .lfsr_val(dut_lfsr), .o_fail(dut_fail), .o_match2(dut_match2)
    );
    assign dut_slot     = u_dut.slot;
    assign dut_sword    = u_dut.sword;
    assign dut_rhit     = u_dut.rhit;
    assign dut_etrans   = u_dut.etrans;
    assign dut_ridx     = u_dut.ridx;
    assign dut_tlu      = u_dut.tlu;
    assign dut_tlu_addr = u_dut.tlu_addr;
    assign dut_busy     = u_dut.busy;
    assign dut_dbg      = u_dut.dbg;
`else
    wire [4:0]  dut_slot_nxt;
    ce_slotlat #(.SA(5), .LCLR(1)) u_dut_mem (
        .clk(clk), .rst_n(rst_n),
        .c_slot_nxt(dut_slot_nxt), .c_word(dut_sword),
        .cfg_we(dut_we), .cfg_addr(cfg_addr), .wdr_in(wdr), .clr_in(clr_tb),
        .busy(dut_busy)
    );
    ce_core #(.SA(5), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0),
              .LC(1), .LCLR(1), .WEXT(1), .FLOP_MV(`TB_FLOP_MV)) u_dut_core (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(c_run_in), .soft_rst(soft_rst), .wdr_in(wdr), .clr_in(clr_tb),
        .s(s_in), .pout(dut_pout), .poe(dut_poe), .pout_d(dut_pout_d), .poe_d(dut_poe_d),
        .slot_addr(dut_slot), .slot_word(dut_sword),
        .cfg_we(dut_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(dut_tx_pull), .rx_push(dut_rx_push), .rx_word(dut_rx_word),
        .flag0(dut_flag0), .lfsr_val(dut_lfsr), .dbg_match2(dut_dbg), .o_fail(dut_fail), .o_match2(dut_match2),
        .o_rhit(dut_rhit), .o_etrans(dut_etrans), .o_ridx(dut_ridx), .i_scan_row(4'd0), .o_scan_tgt(), .o_slot_nxt(dut_slot_nxt),
        .o_tlu(dut_tlu), .o_tlu_addr(dut_tlu_addr), .tlu_vld(1'b0), .tlu_word(32'd0)
    );
`endif

    integer errors = 0;

    // one write per call, in consecutive clocks (no gap); wr_end closes the burst
    task wr(input [9:0] a, input [31:0] d);
        begin
            @(posedge clk);
            cfg_we    <= 1'b1;
            cfg_addr  <= a;
            cfg_wdata <= d;
        end
    endtask
    task wr_end;
        begin
            @(posedge clk);
            cfg_we <= 1'b0;
        end
    endtask

    function [31:0] pack_slot_lo(
        input [4:0] ch0, input [4:0] ch1, input [4:0] ch2, input [4:0] ch3,
        input [2:0] tset, input [2:0] start_c, input [4:0] rep, input rmode
    );
        pack_slot_lo = {rmode, rep, start_c, tset, ch3, ch2, ch1, ch0};
    endfunction
    // SA = 5 reaction row: next[4:0], pol[5], cond[9:6], any[10], scope[15:11], act[18:16], en[19], win[21:20]
    function [31:0] pack_row(
        input [4:0] nxt, input pol, input [3:0] cond, input any_s,
        input [4:0] scope, input [2:0] act, input en, input [1:0] win
    );
        pack_row = {10'd0, win, en, act, scope, any_s, cond, pol, nxt};
    endfunction

    integer wi, cyc, k;
    reg [31:0] wrand = 32'hC0FF_EE11;
    reg [31:0] stim  = 32'h1357_9BDF;
    reg [3:0]  exp_pout, exp_poe;
    integer n_slotchg, n_poutchg, n_poechg, n_lfsrchg, n_push, n_pull, n_slot4, n_flag, n_rxchg, n_fail, n_m2;
    reg [4:0]  last_slot;
    reg [3:0]  last_pout, last_poe;
    reg [15:0] last_lfsr;
    reg [31:0] last_rx;
    reg [31:0] sv_rx;
    reg [15:0] sv_lfsr;
    reg        sv_flag, sv_fail;
    reg [3:0]  sv_pout, sv_poe;
    reg [4:0]  exp_slot;
    reg        exp_flag;
    reg        seen;

    initial begin
        n_slotchg = 0; n_poutchg = 0; n_poechg = 0; n_lfsrchg = 0; n_push = 0; n_pull = 0; n_slot4 = 0; n_flag = 0; n_rxchg = 0; n_fail = 0; n_m2 = 0;
        last_slot = 5'd0; last_pout = 4'd0; last_poe = 4'd0; last_lfsr = 16'd0; last_rx = 32'd0;

        // ---------------- T1: reset, then the clear sweep
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        #3 rst_n = 1'b1;
        repeat (2) @(posedge clk);
        #1;
        if (`DMEM.word_flat !== {(37*32){1'b0}}) begin
            $display("FAIL T1 slot words not all 0 after the clear sweep");
            errors = errors + 1;
        end
        if ((|`DCORE.chr_flat) !== 1'b0 || (|`DCORE.ts_flat) !== 1'b0 ||
            (|`DCORE.row_flat) !== 1'b0 || (|`DCORE.cell_flat) !== 1'b0) begin
            $display("FAIL T1 core configuration words not all 0 after the clear sweep");
            errors = errors + 1;
        end
        if (dut_busy !== 1'b0) begin
            $display("FAIL T1 busy (got=%b exp=0)", dut_busy);
            errors = errors + 1;
        end

        // ---------------- T2: all 64 slot words, back to back, shell timing
        for (wi = 0; wi < 64; wi = wi + 1) begin
            wrand = {wrand[30:0], wrand[31] ^ wrand[21] ^ wrand[1] ^ wrand[0]} ^ {wi[7:0], 24'd0};
            if (wi < 32) begin
                wr(wi[9:0], wrand);
            end else begin
                wr(10'h100 + wi[9:0] - 10'd32, wrand);
            end
        end
        wr_end;
        repeat (2) @(posedge clk);
        #1;
        for (wi = 0; wi < 32; wi = wi + 1) begin
            if (`DMEM.word_flat[wi*37 +: 37] !== {u_ref_mem.hi_flat[wi*5 +: 5], u_ref_mem.lo_flat[wi*32 +: 32]}) begin
                $display("FAIL T2 slot %0d after back-to-back writes (got=%h exp=%h)", wi,
                         `DMEM.word_flat[wi*37 +: 37], {u_ref_mem.hi_flat[wi*5 +: 5], u_ref_mem.lo_flat[wi*32 +: 32]});
                errors = errors + 1;
            end
        end

        // ---------------- T3: stopped engine presents slot 0, also after a new write to slot 0
        if (dut_sword !== {u_ref_mem.hi_flat[4:0], u_ref_mem.lo_flat[31:0]}) begin
            $display("FAIL T3 stopped engine does not present slot 0 (got=%h exp=%h)", dut_sword,
                     {u_ref_mem.hi_flat[4:0], u_ref_mem.lo_flat[31:0]});
            errors = errors + 1;
        end
        wr(10'h000, 32'h1234_5678);
        wr(10'h100, 32'h0000_0015);
        wr_end;
        repeat (2) @(posedge clk);
        #1;
        if (dut_sword !== 37'h15_1234_5678) begin
            $display("FAIL T3 c_word after a write to slot 0 (got=%h exp=1512345678)", dut_sword);
            errors = errors + 1;
        end

        // ---------------- T4: the program of tb_slotlat_equiv.v, written back to back
        wr(10'h220, {6'd0, 2'd0, 6'd63, 6'd63, 6'd63, 6'd0});     // timing set 0: 1-clock period; E1..E3 never occur, so the E0 action of a character runs (with E1 = E2 = E3 = 0 all four events fall in the one clock and the empty E3 action wins)
        wr(10'h221, {6'd0, 2'd0, 6'd3, 6'd2, 6'd1, 6'd3});       // timing set 1: 4 clocks, E1 = 1, E2 = 2, E3 = 3
        wr(10'h200, 32'd0);                                      // ch 0 hold
        wr(10'h201, 32'h0000_0001);                              // ch 1 drive 0 at E0
        wr(10'h202, 32'h0000_0002);                              // ch 2 drive 1
        wr(10'h203, 32'h0000_0003);                              // ch 3 drive data
        wr(10'h204, 32'h0000_0006);                              // ch 4 sample
        wr(10'h205, 32'h0000_0005);                              // ch 5 release
        wr(10'h206, 32'h0000_0007);                              // ch 6 compare level with data at E0
        wr(10'h207, 32'h0000_0038);                              // ch 7 compare level with data at E1 (sets fail in the 4-clock slot)
        wr(10'h242, 32'h0000_0005);                              // match 1 value
        wr(10'h243, 32'h0000_0007);                              // match 1 mask
        wr(10'h244, 32'h0000_0002);                              // match 2 value
        wr(10'h245, 32'h0000_0003);                              // match 2 mask
        wr(10'h240, {19'd0, 1'b1, 12'd0});                       // pre = 0, msb_first
        wr(10'h241, 32'd8);                                      // bit-count threshold 8
        wr(10'h246, 32'h0000_4599);                              // CRC-15 polynomial
        wr(10'h247, 32'h0000_0000);                              // LFSR init
        wr(10'h249, {25'd0, 1'b1, 6'd15});                       // LFSR msb first, width 15
        wr(10'h250, {4'd0, 4'd0, 4'd0, 4'd4, 16'hAAAA});         // cell 0: rise of s[0]
        wr(10'h000, pack_slot_lo(5'd2, 5'd1, 5'd3, 5'd6, 3'd0, 3'd0, 5'd0, 1'b0));
        wr(10'h100, 32'd1);
        wr(10'h001, pack_slot_lo(5'd1, 5'd2, 5'd0, 5'd4, 3'd0, 3'd0, 5'd0, 1'b0));
        wr(10'h101, 32'd2);
        wr(10'h002, pack_slot_lo(5'd2, 5'd5, 5'd3, 5'd0, 3'd0, 3'd0, 5'd0, 1'b0));
        wr(10'h102, 32'd3);
        wr(10'h003, pack_slot_lo(5'd1, 5'd1, 5'd0, 5'd4, 3'd0, 3'd0, 5'd0, 1'b0));
        wr(10'h103, 32'd0);
        wr(10'h004, pack_slot_lo(5'd2, 5'd7, 5'd3, 5'd4, 3'd1, 3'd0, 5'd1, 1'b0));
        wr(10'h104, 32'd0);
        wr(10'h230, pack_row(5'd4, 1'b1, 4'd4, 1'b1, 5'd0, 3'd5, 1'b1, 2'd0));    // row 0: rise of s[0], any slot -> slot 4, raise flag0
        wr(10'h231, pack_row(5'd0, 1'b1, 4'd1, 1'b0, 5'd4, 3'd1, 1'b1, 2'd0));    // row 1: slot 4, bit count reached -> slot 0, push RX
        wr(10'h232, pack_row(5'd1, 1'b1, 4'd15, 1'b0, 5'd2, 3'd2, 1'b1, 2'd0));   // row 2: slot 2, peer_in -> slot 1, pull TX
        wr(10'h233, pack_row(5'd2, 1'b1, 4'd13, 1'b0, 5'd3, 3'd6, 1'b1, 2'd0));   // row 3: slot 3, flag0 -> slot 2, clear flag0
        wr(10'h234, pack_row(5'd2, 1'b1, 4'd1, 1'b0, 5'd1, 3'd3, 1'b1, 2'd0));    // row 4: slot 1, bit count reached -> slot 2, clear counters, LFSR init
        wr(10'h235, pack_row(5'd1, 1'b1, 4'd3, 1'b0, 5'd0, 3'd1, 1'b1, 2'd0));    // row 5: slot 0, match 1 -> slot 1, push RX
        wr(10'h236, pack_row(5'd3, 1'b1, 4'd12, 1'b0, 5'd2, 3'd7, 1'b1, 2'd0));   // row 6: slot 2, match 2 -> slot 3, re-seed LFSR
        wr(10'h237, pack_row(5'd2, 1'b1, 4'd2, 1'b0, 5'd4, 3'd4, 1'b1, 2'd3));    // row 7: slot 4, after E2, fifo_ready -> slot 2, next slot's repeat count := RX[4:0]
                                                                                 // (target not slot 0: T6 stops in this clock and must see the engine leave slot 2)
        wr(10'h24C, 32'd1);          // the reference's run bit (not forwarded to the DUT); it is 1 from the next clock
        @(posedge clk);
        cfg_we   <= 1'b0;
        c_run_in <= 1'b1;            // the DUT's run bit, one clock after the reference's write

        for (cyc = 0; cyc < 3000; cyc = cyc + 1) begin
            @(negedge clk);
            stim     = {stim[30:0], stim[31] ^ stim[21] ^ stim[1] ^ stim[0]};
            s_in     = {stim[3:1], ((cyc % 64) >= 7) && ((cyc % 64) <= 9)};
            peer_in  = (stim[7:4] == 4'hA);
            tx_word  = stim ^ 32'h55AA_F00F;
            #9;
            exp_pout = dut_pout_d;
            exp_poe  = dut_poe_d;
            @(posedge clk);
            #1;
            if (dut_pout !== exp_pout || dut_poe !== exp_poe) begin
                $display("FAIL T4 cyc %0d pout_d / poe_d (got=%b %b exp=%b %b)", cyc, dut_pout, dut_poe, exp_pout, exp_poe);
                errors = errors + 1;
            end
            if (dut_pout !== ref_pout || dut_poe !== ref_poe || dut_slot !== ref_slot || dut_rx_word !== ref_rx_word ||
                dut_rx_push !== ref_rx_push || dut_tx_pull !== ref_tx_pull || dut_flag0 !== ref_flag0 ||
                dut_lfsr !== ref_lfsr || dut_sword !== ref_sword) begin
                $display("FAIL T4 cyc %0d DUT / REF slot %0d/%0d pout %b/%b poe %b/%b rx %h/%h lfsr %h/%h flag %b/%b word %h/%h",
                         cyc, dut_slot, ref_slot, dut_pout, ref_pout, dut_poe, ref_poe, dut_rx_word, ref_rx_word,
                         dut_lfsr, ref_lfsr, dut_flag0, ref_flag0, dut_sword, ref_sword);
                errors = errors + 1;
            end
            if (ref_slot !== last_slot)    n_slotchg = n_slotchg + 1;
            if (ref_pout !== last_pout)    n_poutchg = n_poutchg + 1;
            if (ref_poe !== last_poe)      n_poechg  = n_poechg + 1;
            if (ref_lfsr !== last_lfsr)    n_lfsrchg = n_lfsrchg + 1;
            if (ref_rx_word !== last_rx)   n_rxchg   = n_rxchg + 1;
            if (ref_rx_push)               n_push    = n_push + 1;
            if (ref_tx_pull)               n_pull    = n_pull + 1;
            if (ref_slot == 5'd4)          n_slot4   = n_slot4 + 1;
            if (ref_flag0)                 n_flag    = n_flag + 1;
            if (dut_fail)                  n_fail    = n_fail + 1;
            if (dut_match2)                n_m2      = n_m2 + 1;
            if (dut_match2 !== u_ref_core.match2) begin
                $display("FAIL T4 cyc %0d o_match2 (got=%b exp=%b)", cyc, dut_match2, u_ref_core.match2);
                errors = errors + 1;
            end
            if (dut_fail !== u_ref_core.fail_q) begin
                $display("FAIL T4 cyc %0d o_fail (got=%b exp=%b)", cyc, dut_fail, u_ref_core.fail_q);
                errors = errors + 1;
            end
            last_slot = ref_slot; last_pout = ref_pout; last_poe = ref_poe; last_lfsr = ref_lfsr; last_rx = ref_rx_word;
        end

        // ---------------- T5: the run was not idle
        $display("INFO T5 activity of the reference in 3000 clocks: slot changes %0d, pout changes %0d, poe changes %0d, rx_word changes %0d, lfsr changes %0d, rx pushes %0d, tx pulls %0d, clocks in slot 4 %0d, clocks with flag0 %0d, clocks with fail %0d, clocks with match2 %0d",
                 n_slotchg, n_poutchg, n_poechg, n_rxchg, n_lfsrchg, n_push, n_pull, n_slot4, n_flag, n_fail, n_m2);
        if (n_slotchg < 1000 || n_poutchg < 100 || n_poechg < 100 || n_rxchg < 100 || n_lfsrchg < 100 ||
            n_push < 10 || n_pull < 10 || n_slot4 < 100 || n_flag < 100 || n_fail < 10 || n_m2 < 10 || n_m2 > 2900) begin
            $display("FAIL T5 the lock-step run did not exercise the engine enough (see the INFO line)");
            errors = errors + 1;
        end

        // ---------------- T6: stop, in the clock in which row 7 fires
        k = 0;
        seen = 1'b0;
        while (!seen && k < 1000) begin
            @(negedge clk);
            stim     = {stim[30:0], stim[31] ^ stim[21] ^ stim[1] ^ stim[0]};
            s_in     = {stim[3:1], ((k % 64) >= 7) && ((k % 64) <= 9)};
            peer_in  = (stim[7:4] == 4'hA);
            #9;
            seen = `DCORE.rhit && (`DCORE.ridx == 4'd7);
            k = k + 1;
            if (!seen) begin
                @(posedge clk);
            end
        end
        if (!seen) begin
            $display("FAIL T6 precondition: row 7 did not fire in 1000 clocks");
            errors = errors + 1;
        end
        @(posedge clk);
        c_run_in <= 1'b0;
        #1;
        if (`DCORE.rep_rx !== 1'b1) begin
            $display("FAIL T6 precondition: no pending repeat-count request at the stop (got=%b exp=1)", `DCORE.rep_rx);
            errors = errors + 1;
        end
        sv_rx = dut_rx_word; sv_lfsr = dut_lfsr; sv_flag = dut_flag0; sv_fail = dut_fail; sv_pout = dut_pout; sv_poe = dut_poe;
        for (k = 0; k < 6; k = k + 1) begin
            @(negedge clk);
            s_in    = ~s_in;
            peer_in = ~peer_in;
            #9;                     // 1 ns before the edge: s[0] rises in every second clock, which fires row 0 in a running engine
            if (dut_rhit !== 1'b0 || dut_etrans !== 1'b0 || dut_rx_push !== 1'b0 || dut_tx_pull !== 1'b0) begin
                $display("FAIL T6 a stopped engine fires, clock %0d (got rhit=%b etrans=%b rx_push=%b tx_pull=%b, exp all 0)", k, dut_rhit, dut_etrans, dut_rx_push, dut_tx_pull);
                errors = errors + 1;
            end
            @(posedge clk);
            #1;
            if (dut_slot !== 5'd0) begin
                $display("FAIL T6 stopped engine not in slot 0, clock %0d (got=%0d exp=0)", k, dut_slot);
                errors = errors + 1;
            end
            if (dut_sword !== `DMEM.word_flat[36:0]) begin
                $display("FAIL T6 stopped engine does not present slot 0's word, clock %0d (got=%h exp=%h)", k, dut_sword, `DMEM.word_flat[36:0]);
                errors = errors + 1;
            end
            if ({`DCORE.started, `DCORE.pcnt, `DCORE.xcnt, `DCORE.sl, `DCORE.p1, `DCORE.p2, `DCORE.rep_rx} !== 28'd0) begin
                $display("FAIL T6 stopped engine: sequencer registers not 0, clock %0d (started=%b pcnt=%0d xcnt=%0d sl=%0d p1=%b p2=%b rep_rx=%b)", k,
                         `DCORE.started, `DCORE.pcnt, `DCORE.xcnt, `DCORE.sl, `DCORE.p1, `DCORE.p2, `DCORE.rep_rx);
                errors = errors + 1;
            end
            if (dut_rx_word !== sv_rx || dut_lfsr !== sv_lfsr || dut_flag0 !== sv_flag || dut_fail !== sv_fail ||
                dut_pout !== sv_pout || dut_poe !== sv_poe) begin
                $display("FAIL T6 stop changed telemetry or pads, clock %0d (rx %h/%h lfsr %h/%h flag %b/%b fail %b/%b pout %b/%b poe %b/%b)",
                         k, dut_rx_word, sv_rx, dut_lfsr, sv_lfsr, dut_flag0, sv_flag, dut_fail, sv_fail, dut_pout, sv_pout, dut_poe, sv_poe);
                errors = errors + 1;
            end
        end

        // ---------------- T7: restart without a soft reset: ring 0 -> 1 -> 2 -> 3 -> 0 in 1-clock slots
        @(negedge clk);
        s_in    = 4'd0;
        peer_in = 1'b0;
        repeat (2) @(posedge clk);
        c_run_in <= 1'b1;
        // expected walk with the inputs quiet: 0 -> 1 -> 2 -> 3 -> 0; if flag0 is still set from the run, row 3 fires once in
        // slot 3 (jump to slot 2, clear flag0)
        exp_slot = 5'd0;
        exp_flag = sv_flag;
        for (k = 1; k <= 10; k = k + 1) begin
            if (exp_slot == 5'd3 && exp_flag) begin
                exp_slot = 5'd2;
                exp_flag = 1'b0;
            end else begin
                if (exp_slot == 5'd3) begin
                    exp_slot = 5'd0;
                end else begin
                    exp_slot = exp_slot + 5'd1;
                end
            end
            @(posedge clk);
            #1;
            if (dut_slot !== exp_slot) begin
                $display("FAIL T7 restart, clock %0d (got=%0d exp=%0d)", k, dut_slot, exp_slot);
                errors = errors + 1;
            end
        end
        // ---------------- T8: soft reset while running, taken in a clock in which the engine is in slot 2
        k = 0;
        while (dut_slot !== 5'd2 && k < 20) begin
            @(posedge clk);
            #1;
            k = k + 1;
        end
        soft_rst <= 1'b1;
        @(posedge clk);
        soft_rst <= 1'b0;
        #1;
        if (dut_slot !== 5'd0 || dut_sword !== `DMEM.word_flat[36:0]) begin
            $display("FAIL T8 after soft_rst while running (slot got=%0d exp=0, c_word got=%h exp=%h)", dut_slot, dut_sword, `DMEM.word_flat[36:0]);
            errors = errors + 1;
        end
        @(posedge clk);
        #1;
        if (dut_slot !== 5'd1 || dut_sword !== `DMEM.word_flat[37 +: 37]) begin
            $display("FAIL T8 second clock after soft_rst while running (slot got=%0d exp=1, c_word got=%h exp=%h)", dut_slot, dut_sword, `DMEM.word_flat[37 +: 37]);
            errors = errors + 1;
        end
        // build flag0 = 1 and fail = 1 (rise of s[0]: row 0, slot 4, raise flag0; in slot 4 signal 1 is compared with the
        // data bit at E1, so s[1] is driven with the opposite level), then stop in that clock
        k = 0;
        while (!(dut_flag0 && dut_fail) && k < 40) begin
            @(negedge clk);
            s_in = {2'b00, !`DCORE.dbit, (k >= 2) && (k <= 4)};
            @(posedge clk);
            #1;
            k = k + 1;
        end
        c_run_in <= 1'b0;
        @(negedge clk);
        s_in = 4'd0;
        repeat (2) @(posedge clk);
        #1;
        if (dut_flag0 !== 1'b1 || dut_fail !== 1'b1) begin
            $display("FAIL T9 precondition: flag0 and fail not both 1 before the soft reset (flag0=%b fail=%b)", dut_flag0, dut_fail);
            errors = errors + 1;
        end

        // ---------------- T9: soft reset while stopped (LFSR init word made non-zero first, so that "init" differs from "0")
        wr(10'h247, 32'h0000_1234);
        wr_end;
        repeat (2) @(posedge clk);
        soft_rst <= 1'b1;
        @(posedge clk);
        soft_rst <= 1'b0;
        #1;
        if (dut_pout !== 4'd0 || dut_poe !== 4'd0 || dut_rx_word !== 32'd0 || dut_flag0 !== 1'b0 || dut_fail !== 1'b0 || dut_slot !== 5'd0) begin
            $display("FAIL T9 soft_rst left runtime state (pout=%b poe=%b rx=%h flag=%b fail=%b slot=%0d, all exp=0)",
                     dut_pout, dut_poe, dut_rx_word, dut_flag0, dut_fail, dut_slot);
            errors = errors + 1;
        end
        if (dut_lfsr !== 16'h1234) begin
            $display("FAIL T9 soft_rst LFSR (got=%h exp=1234)", dut_lfsr);
            errors = errors + 1;
        end
        if (`DMEM.word_flat[36:0] !== {5'd1, pack_slot_lo(5'd2, 5'd1, 5'd3, 5'd6, 3'd0, 3'd0, 5'd0, 1'b0)}) begin
            $display("FAIL T9 soft_rst changed configuration (slot 0 = %h)", `DMEM.word_flat[36:0]);
            errors = errors + 1;
        end

        // ---------------- T10: two rows hit in the same clock; the lower row alone must win
        // rows 4 and 5 get the same condition (rise of s[0], any slot) but different targets and actions:
        //   row 4 -> slot 1, action 1 (push RX);  row 5 -> slot 2, action 2 (pull TX).
        // Right: target 1, action 1, next slot 1. If both win, targets and actions are ORed: target 3, action 3.
        wr(10'h230, 32'd0);
        wr(10'h231, 32'd0);
        wr(10'h232, 32'd0);
        wr(10'h233, 32'd0);
        wr(10'h234, pack_row(5'd1, 1'b1, 4'd4, 1'b1, 5'd0, 3'd1, 1'b1, 2'd0));
        wr(10'h235, pack_row(5'd2, 1'b1, 4'd4, 1'b1, 5'd0, 3'd2, 1'b1, 2'd0));
        wr(10'h236, 32'd0);
        wr(10'h237, 32'd0);
        wr_end;
        repeat (2) @(posedge clk);
        c_run_in <= 1'b1;
        seen = 1'b0;
        k = 0;
        while (!seen && k < 40) begin
            @(negedge clk);
            s_in = {3'b000, (k >= 2) && (k <= 4)};
            #9;
            if (`DCORE.rh_v[4] === 1'b1 && `DCORE.rh_v[5] === 1'b1) begin
                seen = 1'b1;
                if (`DCORE.rh_v !== 16'h0030 || dut_rhit !== 1'b1 || `DCORE.rtgt !== 5'd1 || `DCORE.ract !== 4'd1) begin
                    $display("FAIL T10 rows 4 and 5 hit together: rh_v=%h rhit=%b target=%0d action=%0d (exp rh_v=0030 rhit=1 target=1 action=1)",
                             `DCORE.rh_v, dut_rhit, `DCORE.rtgt, `DCORE.ract);
                    errors = errors + 1;
                end
                @(posedge clk);
                #1;
                if (dut_slot !== 5'd1) begin
                    $display("FAIL T10 slot after the double hit (got=%0d exp=1)", dut_slot);
                    errors = errors + 1;
                end
            end else begin
                @(posedge clk);
            end
            k = k + 1;
        end
        if (!seen) begin
            $display("FAIL T10 precondition: rows 4 and 5 never hit in the same clock in 40 clocks");
            errors = errors + 1;
        end
        c_run_in <= 1'b0;
        @(negedge clk);
        s_in = 4'd0;
        repeat (2) @(posedge clk);

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
        end
        $finish;
    end

    initial begin
        #2000000;
        $display("FAIL T0 watchdog: the test did not finish");
        $display("RESULT: FAIL (%0d errors)", errors + 1);
        $finish;
    end
endmodule
`default_nettype wire
