`timescale 1ns/1ps
`default_nettype none
// tb_a6_srst_race.v: two SRAM engines (E0, E1) sharing one 256x32 macro behind the real gp_cfg_bridge.
// One directed case (tb_race_sweep.v sweeps the timing):
//   E1 issues an A6 table lookup (act_tlu) in the exact cycle before gp_cfg_bridge drops blk_run[1] for a
//      sequenced soft-reset while E0 contends on rq_hi for 1 clock, delaying E1's lk_gnt into the soft_rst cycle.
//      Without clearing lk_rq/lk_wt on !c_run in ce_slotsram, tlu_vld pulses one clock AFTER soft_rst cleared tx_sr
//      and corrupts E1's tx_sr with stale lookup data before E1 restarts!
// Checked: E1's tx_sr is 0 when the bridge releases E1 after the sequence.

module tb_a6_srst_race;
    reg clk = 1'b0;
    always #10 clk = ~clk;
    reg rst_n = 1'b0;

    // Host link side signals into real gp_cfg_bridge
    reg         mem_we    = 1'b0;
    reg  [15:0] mem_addr  = 16'd0;
    reg  [7:0]  mem_wdata = 8'd0;
    wire [7:0]  mem_rdata;
    reg         reg_we    = 1'b0;
    reg  [7:0]  reg_addr  = 8'd0;
    wire [7:0]  reg_rdata;
    wire        irq_att;

    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [3:0]  blk_we;
    wire        pm_we, cfg_clr;
    wire [31:0] e0_wdr, e1_wdr, e2_wdr, bx_wdr;
    wire [19:0] pm_wdr;
    wire [3:0]  run_ctrl, blk_run, soft_rst;
    wire [2:0]  fifo_flush, rx_pop, tx_push;
    wire [5:0]  pipe_cfg;

    wire [1:0]  e_busy;
    wire [1:0]  e_flag0, e_fail;
    wire [31:0] e0_rx, e1_rx;
    wire [15:0] e0_lf, e1_lf;

    gp_cfg_bridge #(.WDR_MODE(1)) u_br (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(cfg_clr),
        .e0_wdr(e0_wdr), .e1_wdr(e1_wdr), .e2_wdr(e2_wdr), .bx_wdr(bx_wdr), .pm_wdr(pm_wdr),
        .run_ctrl(run_ctrl), .blk_run(blk_run), .soft_rst(soft_rst),
        .fifo_flush(fifo_flush), .rx_pop(rx_pop), .tx_push(tx_push), .pipe_cfg(pipe_cfg),
        .rx_head(96'd0), .tx_cnt(9'd0), .rx_cnt(9'd0), .tx_full(3'd0), .tx_empty(3'b111),
        .rx_ovf(3'd0), .tx_ovf(3'd0),
        .busy({2'b00, e_busy}), .pi(14'd0), .bx_bo(8'd0),
        .e_lfsr({16'd0, e1_lf, e0_lf}), .e_flag0({1'b0, e_flag0}), .e_fail({1'b0, e_fail}),
        .e_rxsr({32'd0, e1_rx, e0_rx})
    );

    // Two SRAM engines E0 (EN=0) and E1 (EN=1) sharing one ce_sramarb(NE=2) and one 256x32 SRAM macro
    wire [1:0]  rq_hi, rq_lo, rq_we, rq_gnt;
    wire [15:0] rq_addr;
    wire [63:0] rq_din, rq_bm;
    wire [31:0] m_dout;
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;

    reg  [3:0]  s0 = 4'd0, s1 = 4'd0;
    reg  [1:0]  fifo_rdy = 2'b00;

    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : g_e
            wire [5:0]  slot;
            wire [37:0] sword;
            wire        rhit, etrans, tlu, t_vld, pull, push, dbg;
            wire [3:0]  ridx, pout, poe, pout_d, poe_d;
            wire [3:0]  scan_row;
            wire [5:0]  scan_tgt;
            wire [7:0]  tlu_addr;
            wire [31:0] t_word;
            wire [31:0] wdr = (g == 0) ? e0_wdr : e1_wdr;
            wire [3:0]  sin = (g == 0) ? s0 : s1;
            wire [31:0] rxw;
            wire [15:0] lfv;

            ce_core #(.SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .LC(1), .LCLR(1), .A6(1), .WEXT(1), .FLOP_MV(0)) u_core (
                .clk(clk), .rst_n(rst_n), .c_run_in(blk_run[g]), .soft_rst(soft_rst[g]), .wdr_in(wdr), .clr_in(cfg_clr),
                .s(sin), .pout(pout), .poe(poe), .pout_d(pout_d), .poe_d(poe_d),
                .slot_addr(slot), .slot_word(sword),
                .cfg_we(blk_we[g]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .fifo_ready(fifo_rdy[g]), .tx_word(32'h11223344), .peer_in(1'b0),
                .tx_pull(pull), .rx_push(push), .rx_word(rxw),
                .flag0(e_flag0[g]), .lfsr_val(lfv), .dbg_match2(dbg), .o_fail(e_fail[g]), .o_match2(),
                .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(scan_row), .o_scan_tgt(scan_tgt), .o_slot_nxt(),
                .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(t_vld), .tlu_word(t_word)
            );

            ce_slotsram #(.EN(g), .LK(1), .AW(8), .SL(64), .A6(1)) u_mem (
                .clk(clk), .rst_n(rst_n), .c_run(blk_run[g]),
                .c_rhit(rhit), .c_etrans(etrans), .c_ridx(ridx), .c_slot(slot), .c_scan_tgt(scan_tgt), .o_scan_row(scan_row), .c_word(sword),
                .cfg_we(blk_we[g]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .rq_hi(rq_hi[g]), .rq_lo(rq_lo[g]), .rq_we(rq_we[g]),
                .rq_addr(rq_addr[g*8 +: 8]), .rq_din(rq_din[g*32 +: 32]), .rq_bm(rq_bm[g*32 +: 32]),
                .rq_gnt(rq_gnt[g]), .m_dout(m_dout), .busy(e_busy[g]),
                .c_tlu(tlu), .c_tlu_addr(tlu_addr), .t_vld(t_vld), .t_word(t_word)
            );

            if (g == 0) begin : g_o0
                assign e0_rx = rxw;
                assign e0_lf = lfv;
            end else begin : g_o1
                assign e1_rx = rxw;
                assign e1_lf = lfv;
            end
        end
    endgenerate

    ce_sramarb #(.NE(2), .AW(8)) u_arb (
        .rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .gnt(rq_gnt), .m_men(m_men), .m_wen(m_wen), .m_ren(m_ren), .m_addr(m_addr), .m_din(m_din), .m_bm(m_bm)
    );

    RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (
        .A_CLK(clk), .A_MEN(m_men), .A_WEN(m_wen), .A_REN(m_ren), .A_ADDR(m_addr), .A_DIN(m_din), .A_DLY(1'b1),
        .A_DOUT(m_dout), .A_BM(m_bm),
        .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(8'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0)
    );

    task bridge_word(input [11:0] waddr, input [31:0] d);
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1) begin
                @(posedge clk);
                mem_we    <= 1'b1;
                mem_addr  <= {2'b00, waddr, b[1:0]};
                mem_wdata <= d[b*8 +: 8];
            end
            @(posedge clk);
            mem_we <= 1'b0;
            // Wait >= 8 clocks for SRAM write grant if writing engine window
            repeat (10) @(posedge clk);
        end
    endtask

    task bridge_reg_wr(input [7:0] a, input [7:0] d);
        begin
            @(posedge clk);
            reg_we    <= 1'b1;
            reg_addr  <= a;
            mem_wdata <= d;
            @(posedge clk);
            reg_we    <= 1'b0;
        end
    endtask

    integer errors = 0;
    integer w;

    initial begin
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        #3 rst_n = 1'b1;
        repeat (4) @(posedge clk);

        // 1. Write lookup table word sram[0x80] = 32'hDEAD_BEEF via E0 raw macro window (waddr 0x380)
        //    c_tbase = 2'b10 (words 128..191), written at 0x24D[1:0] below
        bridge_word(12'h380, 32'hDEAD_BEEF);

        // 2. Configure E0 (base 0x000) and E1 (base 0x400):
        //    Timing set 0: period-1 = 5 (6-clock slot)
        bridge_word(12'h220, 32'd5);
        bridge_word(12'h620, 32'd5);
        //    Table base 0x24D: bits [1:0] = c_tbase = 2'd2 (base 128)
        bridge_word(12'h24D, 32'd2);
        bridge_word(12'h64D, 32'd2);
        //    Slot 0 low/high -> loop to slot 0
        bridge_word(12'h000, 32'd0);
        bridge_word(12'h100, 32'd0);
        bridge_word(12'h400, 32'd0);
        bridge_word(12'h500, 32'd0);
        //    Row 0 on BOTH E0 and E1: when fifo_ready == 1 (cond=2, pol=1), any=1, en=1, action=8 (A6 lookup, bit 24=1)
        //    SA=6: next[5:0]=0, pol[6]=1, cond[10:7]=2, any[11]=1, scope[17:12]=0, act[20:18]=0, en[21]=1, win[23:22]=0, a3[24]=1
        bridge_word(12'h230, (32'd1 << 24) | (32'd1 << 21) | (32'd1 << 11) | (32'd2 << 7) | (32'd1 << 6));
        bridge_word(12'h630, (32'd1 << 24) | (32'd1 << 21) | (32'd1 << 11) | (32'd2 << 7) | (32'd1 << 6));

        // Wait for initial scans to finish
        w = 0;
        while ((|e_busy) && w < 500) begin @(posedge clk); w = w + 1; end

        // Mandatory soft-reset before first run (Host Rule 6)
        bridge_reg_wr(8'h04, 8'h03);
        repeat (4) @(posedge clk);

        // Start BOTH E0 and E1
        bridge_reg_wr(8'h03, 8'h03);
        repeat (4) @(posedge clk);

        // Now trigger BOTH E0 and E1 A6 table lookup in the EXACT cycle we request soft-reset of E1 ONLY (reg 0x04 = 8'h02)!
        // Cycle T0-1 -> T0: fifo_rdy = 2'b11 -> BOTH E0 and E1 fire act_tlu! Simultaneously reg_we(0x04, 8'h02) is high!
        // At edge T0:
        //   - E0 and E1 latch lk_rq <= 1.
        //   - Bridge sets seq[1] <= 1 -> blk_run[1] drops to 0 in T0->T1 (while E0 keeps running!).
        // In T0->T1: E0 wins rq_hi (EN=0 beats EN=1!), so E1's lk_rq stays pending into T1->T2 (the soft_rst[1] == 1 cycle)!
        // In T1->T2: E1 gets lk_gnt while soft_rst[1] == 1 -> lk_wt <= 1 at T2 -> tlu_vld pulses in T2->T3 AFTER soft_rst[1] cleared tx_sr!
        @(negedge clk);
        fifo_rdy  = 2'b11;
        reg_we    = 1'b1;
        reg_addr  = 8'h04;
        mem_wdata = 8'h02; // soft_rst E1 while running!
        @(posedge clk);    // edge T0
        #1;
        fifo_rdy  = 2'b00;
        reg_we    = 1'b0;

        // Wait for bridge soft-reset sequence on E1 to complete (u_br.seq[1] == 0 and e_busy[1] == 0)
        repeat (2) @(posedge clk);
        w = 0;
        while ((u_br.seq[1] || e_busy[1]) && w < 500) begin
            @(posedge clk);
            w = w + 1;
        end
        if (w >= 500) begin
            $display("FAIL timeout waiting for E1 soft-reset sequence");
            errors = errors + 1;
        end

        // At release, E1 was just soft-reset and fifo_rdy[1] has been 0 ever since T0!
        // So E1's tx_sr MUST be 32'h0000_0000, NOT 32'h0000_00EF from the pre-reset lookup!
        if (g_e[1].u_core.tx_sr !== 32'd0) begin
            $display("FAIL stale A6 lookup corrupted E1 tx_sr after soft_rst: got %08x, expected 00000000", g_e[1].u_core.tx_sr);
            errors = errors + 1;
        end else begin
            $display("INFO E1 tx_sr clean after soft_rst contention race: %08x (w=%0d clocks)", g_e[1].u_core.tx_sr, w);
        end

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
            $finish_and_return(1);
        end
    end
endmodule
`default_nettype wire
