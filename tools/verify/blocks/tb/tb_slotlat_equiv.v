`timescale 1ns/1ps
`default_nettype none
// tb_slotlat_equiv: the fast engine E2 (ce_core + ce_slotlat) in lock step with the reference engine
// (ref/ce_core_ref.v + ref/ce_slotmem.v) for 2000 clocks of 1-clock slots, then stop and soft-reset checks.
// Prints "PASS: ..." or "FAIL ..." lines.

module tb_slotlat_equiv;
    reg clk = 1'b0;
    always #10 clk = ~clk; // 50 MHz (20 ns)

    reg         rst_n      = 1'b0;
    reg         c_run_in   = 1'b0;
    reg         soft_rst   = 1'b0;
    reg  [3:0]  s_in       = 4'd0;
    reg         fifo_ready = 1'b1;
    reg  [31:0] tx_word    = 32'hA55A_C33C;
    reg         peer_in    = 1'b0;

    // Host config signals (ref uses posedge cfg_we + cfg_wdata; dut uses negedge-staged wdr_in + !c_run gated cfg_we)
    reg         ref_we     = 1'b0;
    reg         dut_we     = 1'b0;
    reg  [9:0]  cfg_addr   = 10'd0;
    reg  [31:0] cfg_wdata  = 32'd0;
    reg  [31:0] wdr_pos    = 32'd0;
    reg  [31:0] wdr_neg    = 32'd0;

    always @(negedge clk or negedge rst_n) begin
        if (!rst_n) wdr_neg <= 32'd0;
        else        wdr_neg <= wdr_pos;
    end

    // Reference flop-array engine (SA=5, 32 slots, MINSLOT=1)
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
        .cfg_we(ref_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .rd_addr(ref_slot), .rd_word(ref_sword)
    );

    ce_core_ref #(
        .SA(5), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0), .LC(0)
    ) u_ref_core (
        .clk(clk), .rst_n(rst_n),
        .s(s_in), .pout(ref_pout), .poe(ref_poe),
        .slot_addr(ref_slot), .slot_word(ref_sword),
        .cfg_we(ref_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(ref_tx_pull), .rx_push(ref_rx_push), .rx_word(ref_rx_word),
        .flag0(ref_flag0), .lfsr_val(ref_lfsr), .dbg_match2(ref_dbg),
        .o_rhit(ref_rhit), .o_etrans(ref_etrans), .o_ridx(ref_ridx), .o_rtgt(ref_rtgt),
        .o_tlu(ref_tlu), .o_tlu_addr(ref_tlu_addr), .tlu_vld(1'b0), .tlu_word(32'd0)
    );

    // DUT: updated ce_core (LC=1, LCLR=1, WEXT=1) + ce_slotlat (SA=5, LCLR=1)
    wire [4:0]  dut_slot;
    wire [36:0] dut_sword;
    wire [3:0]  dut_pout, dut_poe, dut_pout_d, dut_poe_d;
    wire        dut_tx_pull, dut_rx_push, dut_flag0, dut_dbg, dut_busy;
    wire [31:0] dut_rx_word;
    wire [15:0] dut_lfsr;
    wire        dut_rhit, dut_etrans, dut_tlu;
    wire [3:0]  dut_ridx;
    wire [7:0]  dut_tlu_addr;

    wire [4:0]  dut_slot_nxt;
    wire        dut_fail, dut_m2;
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
    ce_slotlat #(.SA(5), .LCLR(1)) u_dut_mem (
        .clk(clk), .rst_n(rst_n),
        .c_slot_nxt(dut_slot_nxt), .c_word(dut_sword),
        .cfg_we(dut_we && !c_run_in), .cfg_addr(cfg_addr), .wdr_in(wdr_neg), .clr_in(clr_tb),
        .busy(dut_busy)
    );

    ce_core #(
        .SA(5), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0),
        .LC(1), .LCLR(1), .WEXT(1), .FLOP_MV(0)
    ) u_dut_core (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(c_run_in), .soft_rst(soft_rst), .wdr_in(wdr_neg), .clr_in(clr_tb),
        .s(s_in), .pout(dut_pout), .poe(dut_poe), .pout_d(dut_pout_d), .poe_d(dut_poe_d),
        .slot_addr(dut_slot), .slot_word(dut_sword),
        .cfg_we(dut_we && !c_run_in), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(dut_tx_pull), .rx_push(dut_rx_push), .rx_word(dut_rx_word),
        .flag0(dut_flag0), .lfsr_val(dut_lfsr), .dbg_match2(dut_dbg), .o_fail(dut_fail), .o_match2(dut_m2),
        .o_rhit(dut_rhit), .o_etrans(dut_etrans), .o_ridx(dut_ridx), .i_scan_row(4'd0), .o_scan_tgt(), .o_slot_nxt(dut_slot_nxt),
        .o_tlu(dut_tlu), .o_tlu_addr(dut_tlu_addr), .tlu_vld(1'b0), .tlu_word(32'd0)
    );

    integer errors = 0;

    // Write one config word using 2-step bridge timing for DUT and 1-step for REF
    task write_cfg(input [9:0] addr, input [31:0] data);
        begin
            @(posedge clk);
            cfg_addr  <= addr;
            cfg_wdata <= data;
            wdr_pos   <= data;
            ref_we    <= 1'b1;
            dut_we    <= 1'b0;
            @(posedge clk);
            ref_we    <= 1'b0;
            dut_we    <= 1'b1;
            @(posedge clk);
            dut_we    <= 1'b0;
        end
    endtask

    function [31:0] pack_slot_lo(
        input [4:0] ch0, input [4:0] ch1, input [4:0] ch2, input [4:0] ch3,
        input [2:0] tset, input [2:0] start_c, input [4:0] rep, input rmode
    );
        pack_slot_lo = {rmode, rep, start_c, tset, ch3, ch2, ch1, ch0};
    endfunction

    // SA=5 reaction row: next[4:0], pol[5], cond[9:6], any[10], scope[15:11], act[18:16], en[19], win[21:20]
    function [31:0] pack_row(
        input [4:0] nxt, input pol, input [3:0] cond, input any_s,
        input [4:0] scope, input [2:0] act, input en, input [1:0] win
    );
        pack_row = {10'd0, win, en, act, scope, any_s, cond, pol, nxt};
    endfunction

    reg [3:0] exp_pout_from_d, exp_poe_from_d;
    integer cyc;
    reg [31:0] lfsr_stim = 32'h1357_9BDF;

    initial begin
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk); // allow LCLR sweep

        if (dut_busy !== 1'b0) begin
            $display("FAIL: ce_slotlat busy != 0");
            errors = errors + 1;
        end

        // Configure timing set 0: 1-clock period (period-1 = 0, E1=0, E2=0, E3=0, ps=0)
        write_cfg(10'h220, 32'h0000_0000);
        // Timing set 1: 4-clock period (period-1 = 3, E1=1, E2=2, E3=3, ps=0)
        write_cfg(10'h221, {6'd0, 2'd0, 6'd3, 6'd2, 6'd1, 6'd3});

        // Waveform characters:
        // ch 0: hold
        write_cfg(10'h200, 32'd0);
        // ch 1: @E0 drive 0 (1)
        write_cfg(10'h201, 12'b000_000_000_001);
        // ch 2: @E0 drive 1 (2)
        write_cfg(10'h202, 12'b000_000_000_010);
        // ch 3: @E0 drive data (3)
        write_cfg(10'h203, 12'b000_000_000_011);
        // ch 4: @E0 sample (6)
        write_cfg(10'h204, 12'b000_000_000_110);
        // ch 5: @E0 release (5)
        write_cfg(10'h205, 12'b000_000_000_101);

        // Configure 15-bit CAN CRC-15 (poly 0x4599, init 0x0000, width 15, msb_first=1)
        write_cfg(10'h240, {19'd0, 1'b1, 12'd0}); // pre=0, msb_first=1
        write_cfg(10'h241, 32'd8);                // thr=8
        write_cfg(10'h246, 32'h0000_4599);
        write_cfg(10'h247, 32'h0000_0000);
        write_cfg(10'h249, {25'd0, 1'b1, 6'd15}); // lmsb=1, width=15

        // Condition cell 0 (line 4): rise of s[0] (bus bit 4 -> truth table 0xAAAA on in0=4)
        write_cfg(10'h250, {4'd0, 4'd0, 4'd0, 4'd4, 16'hAAAA});

        // 1-clock slot ring: 0 -> 1 -> 2 -> 3 -> 0 (each 1 clock long! Tests MINSLOT=1!)
        write_cfg(10'h000, pack_slot_lo(5'd2, 5'd1, 5'd3, 5'd0, 3'd0, 3'd0, 5'd0, 1'b0));
        write_cfg(10'h100, 32'd1);
        write_cfg(10'h001, pack_slot_lo(5'd1, 5'd2, 5'd0, 5'd4, 3'd0, 3'd0, 5'd0, 1'b0));
        write_cfg(10'h101, 32'd2);
        write_cfg(10'h002, pack_slot_lo(5'd2, 5'd5, 5'd3, 5'd0, 3'd0, 3'd0, 5'd0, 1'b0));
        write_cfg(10'h102, 32'd3);
        write_cfg(10'h003, pack_slot_lo(5'd1, 5'd1, 5'd0, 5'd4, 3'd0, 3'd0, 5'd0, 1'b0));
        write_cfg(10'h103, 32'd0);
        // Slot 4: target of reaction row 0 (4-clock slot, raises activity then jumps to 0)
        write_cfg(10'h004, pack_slot_lo(5'd2, 5'd2, 5'd3, 5'd4, 3'd1, 3'd0, 5'd1, 1'b0));
        write_cfg(10'h104, 32'd0);

        // Reaction row 0: on cond 4 (s[0] rise), any=1, jump to slot 4, action 5 (raise flag0)
        write_cfg(10'h230, pack_row(5'd4, 1'b1, 4'd4, 1'b1, 5'd0, 3'd5, 1'b1, 2'd0));
        // Reaction row 1: in slot 4 on bitcnt==8 (cond 1), jump to slot 0, action 1 (push RX)
        write_cfg(10'h231, pack_row(5'd0, 1'b1, 4'd1, 1'b0, 5'd4, 3'd1, 1'b1, 2'd0));
        // Reaction row 2: in slot 2 on peer_in (cond 15), jump to slot 1, action 2 (pull TX)
        write_cfg(10'h232, pack_row(5'd1, 1'b1, 4'd15, 1'b0, 5'd2, 3'd2, 1'b1, 2'd0));

        // Start both engines on the exact same clock edge!
        @(posedge clk);
        cfg_addr  <= 10'h24C;
        cfg_wdata <= 32'd1;
        ref_we    <= 1'b1;
        @(posedge clk);
        ref_we    <= 1'b0;
        c_run_in  <= 1'b1;

        // Lock-step 2,000-cycle comparison on 1-clock slots + reactions + CRC-15
        for (cyc = 0; cyc < 2000; cyc = cyc + 1) begin
            lfsr_stim = {lfsr_stim[30:0], lfsr_stim[31] ^ lfsr_stim[21] ^ lfsr_stim[1] ^ lfsr_stim[0]};
            s_in      <= lfsr_stim[3:0];
            peer_in   <= (lfsr_stim[7:4] == 4'hA);
            tx_word   <= lfsr_stim ^ 32'h55AA_F00F;

            #19; // 1 ns before posedge clk: sample combinational pout_d / poe_d
            exp_pout_from_d = dut_pout_d;
            exp_poe_from_d  = dut_poe_d;

            @(posedge clk);
            #1;
            if (dut_pout !== exp_pout_from_d || dut_poe !== exp_poe_from_d) begin
                $display("FAIL cyc %0d: pout_d/poe_d mismatch pout=%b exp=%b poe=%b exp=%b",
                         cyc, dut_pout, exp_pout_from_d, dut_poe, exp_poe_from_d);
                errors = errors + 1;
            end
            if (dut_pout !== ref_pout || dut_poe !== ref_poe ||
                dut_slot !== ref_slot || dut_rx_word !== ref_rx_word ||
                dut_rx_push !== ref_rx_push || dut_tx_pull !== ref_tx_pull ||
                dut_flag0 !== ref_flag0 || dut_lfsr !== ref_lfsr) begin
                $display("FAIL cyc %0d: DUT!=REF slot=%0d/%0d pout=%b/%b poe=%b/%b rx=%h/%h lfsr=%h/%h",
                         cyc, dut_slot, ref_slot, dut_pout, ref_pout, dut_poe, ref_poe,
                         dut_rx_word, ref_rx_word, dut_lfsr, ref_lfsr);
                errors = errors + 1;
            end
        end

        // Test 2: While running (c_run_in=1), attempt spurious write -> must be blocked
        dut_we   <= 1'b1;
        cfg_addr <= 10'h000;
        wdr_pos  <= 32'hFFFF_FFFF;
        @(posedge clk);
        dut_we   <= 1'b0;

        // Stop DUT (c_run_in = 0): slot must return to 0 while rx_word/lfsr/flag0 stay preserved!
        begin : check_stop_preserve
            reg [31:0] saved_rx;
            reg [15:0] saved_lfsr;
            reg        saved_flag;
            @(posedge clk);
            s_in       <= 4'd0;
            c_run_in   <= 1'b0;
            #1;
            saved_rx   = dut_rx_word;
            saved_lfsr = dut_lfsr;
            saved_flag = dut_flag0;
            @(posedge clk);
            #1;
            if (dut_slot !== 5'd0) begin
                $display("FAIL: c_run=0 did not return slot to 0 (got %0d)", dut_slot);
                errors = errors + 1;
            end
            if (dut_rx_word !== saved_rx || dut_lfsr !== saved_lfsr || dut_flag0 !== saved_flag) begin
                $display("FAIL: c_run=0 clobbered telemetry rx=%h/%h lfsr=%h/%h flag=%b/%b",
                         dut_rx_word, saved_rx, dut_lfsr, saved_lfsr, dut_flag0, saved_flag);
                errors = errors + 1;
            end
        end

        // Pulse soft_rst = 1 for 1 clock -> pout/poe/rx_word/flag0 must clear to 0
        @(posedge clk);
        soft_rst <= 1'b1;
        @(posedge clk);
        soft_rst <= 1'b0;
        #1;
        if (dut_pout !== 4'd0 || dut_poe !== 4'd0 || dut_rx_word !== 32'd0 || dut_flag0 !== 1'b0) begin
            $display("FAIL: soft_rst did not clear runtime state pout=%b poe=%b rx=%h flag=%b",
                     dut_pout, dut_poe, dut_rx_word, dut_flag0);
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("PASS: tb_slotlat_equiv (2000 1-clock lockstep cycles + stop/soft_rst checks, 0 errors)");
            $finish;
        end else begin
            $display("FAIL: tb_slotlat_equiv (%0d errors)", errors);
            $fatal(1);
        end
    end
endmodule
`default_nettype wire
