`timescale 1ns/1ps
`default_nettype none
// tb_race_sweep.v: sweep of the A6 lookup / soft-reset race against the real gp_cfg_bridge.
// Two SRAM engines (E0 EN=0, E1 EN=1, A6=1) share one ce_sramarb(NE=2) and one 256x32 macro model, as tb_a6_srst_race.v.
// Row 0 of both engines fires a table lookup (action 8) in every clock in which that engine's fifo_ready is 1.
// Each trial: both engines run; a soft reset of E1 is requested in cycle T; E1 issues one lookup in cycle T+k;
// E0 issues lookups in cycles T+k .. T+k+L-1 (L = 0: none), which win the macro port over E1 (lower engine number).
//   MODE 0: request by REG_WRITE 0x04 while E1 runs (the bridge's restart sequence)
//   MODE 1: REG_WRITE 0x03 stops E1 in cycle T, REG_WRITE 0x04 in cycle T+1 (the bridge's "stopped block" strobe)
// Checks (one FAIL line per violation):
//   C1  no E1 t_vld in any clock after E1's soft_rst clock, until E1's next own lookup after release
//   C2  at the clock E1's run rises again: E1 tx_sr == 0 and E1 lk_rq == lk_wt == 0
//   C3  E0 (keeps running): every E0 lookup is answered exactly once, with the macro word 0xDEADBEEF
//   C4  after release, a new E1 lookup is answered within 12 clocks and loads tx_sr with 0x000000EF
`ifndef MODE
`define MODE 0
`endif
module tb_race_sweep;
    reg clk = 1'b0;
    always #10 clk = ~clk;
    reg rst_n = 1'b0;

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
    wire [1:0]  e_busy, e_flag0, e_fail;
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

    wire [1:0]  rq_hi, rq_lo, rq_we, rq_gnt;
    wire [15:0] rq_addr;
    wire [63:0] rq_din, rq_bm;
    wire [31:0] m_dout;
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;
    reg  [1:0]  fifo_rdy = 2'b00;
    wire [1:0]  tlu_v, tvld_v;
    wire [63:0] tword_v;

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
            wire [31:0] rxw;
            wire [15:0] lfv;
            ce_core #(.SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .LC(1), .LCLR(1), .A6(1), .WEXT(1), .FLOP_MV(0)) u_core (
                .clk(clk), .rst_n(rst_n), .c_run_in(blk_run[g]), .soft_rst(soft_rst[g]), .wdr_in(wdr), .clr_in(cfg_clr),
                .s(4'd0), .pout(pout), .poe(poe), .pout_d(pout_d), .poe_d(poe_d),
                .slot_addr(slot), .slot_word(sword),
                .cfg_we(blk_we[g]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .fifo_ready(fifo_rdy[g]), .tx_word(32'h11223344), .peer_in(1'b0),
                .tx_pull(pull), .rx_push(push), .rx_word(rxw),
                .flag0(e_flag0[g]), .lfsr_val(lfv), .dbg_match2(dbg), .o_fail(e_fail[g]), .o_match2(),
                .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(scan_row), .o_scan_tgt(scan_tgt),
`ifndef OLD_CORE
                .o_slot_nxt(),
`endif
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
            assign tlu_v[g]  = tlu;
            assign tvld_v[g] = t_vld;
            assign tword_v[g*32 +: 32] = t_word;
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

    // ---- cycle counter and the trial plan (driven at the falling edge, sampled at the next rising edge)
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;
    reg     plan_on = 1'b0;
    integer t_req = 0, t_e1 = 0, t_e0s = 0, t_e0e = 0;
    always @(negedge clk) begin
        if (plan_on) begin
            fifo_rdy[1] = (cyc == t_e1);
            fifo_rdy[0] = (cyc >= t_e0s) && (cyc < t_e0e);
            if (`MODE == 0) begin
                reg_we    = (cyc == t_req);
                reg_addr  = 8'h04;
                mem_wdata = 8'h02;
            end else begin
                reg_we    = (cyc == t_req) || (cyc == t_req + 1);
                reg_addr  = (cyc == t_req) ? 8'h03 : 8'h04;
                mem_wdata = (cyc == t_req) ? 8'h01 : 8'h02;
            end
        end
    end

    // ---- monitors
    integer errors = 0;
    integer ntr = 0;
    reg     sr_seen = 1'b0;      // E1's soft_rst clock has passed in this trial
    reg     e1_newlk = 1'b0;     // E1's post-release lookup issued
    reg     run1_q = 1'b0;
    integer e0_req = 0, e0_ans = 0;
    integer sr_cyc = 0, vld_after = 0, rel_cyc = 0;
    integer k_cur = 0, l_cur = 0;
    always @(posedge clk) begin
        if (rst_n) begin
            // C1
            if (tvld_v[1] && sr_seen && !e1_newlk) begin
                errors = errors + 1;
                vld_after = vld_after + 1;
                $display("FAIL C1 k=%0d L=%0d E1 t_vld at cycle %0d, %0d clocks after its soft_rst clock (got=1 exp=0)",
                         k_cur, l_cur, cyc, cyc - sr_cyc);
            end
            if (soft_rst[1] && plan_on) begin
                sr_seen = 1'b1;
                sr_cyc  = cyc;
            end
            // C2 (blk_run[1] seen high now, low in the previous clock: the release)
            if (blk_run[1] && !run1_q && sr_seen) begin
                rel_cyc = cyc;
                if (g_e[1].u_core.tx_sr !== 32'd0 || g_e[1].u_mem.lk_rq !== 1'b0 || g_e[1].u_mem.lk_wt !== 1'b0) begin
                    errors = errors + 1;
                    $display("FAIL C2 k=%0d L=%0d at release: tx_sr=%08x lk_rq=%b lk_wt=%b (exp 00000000, 0, 0)",
                             k_cur, l_cur, g_e[1].u_core.tx_sr, g_e[1].u_mem.lk_rq, g_e[1].u_mem.lk_wt);
                end
            end
            run1_q = blk_run[1];
            // C3
            if (tlu_v[0]) e0_req = e0_req + 1;
            if (tvld_v[0]) begin
                e0_ans = e0_ans + 1;
                if (tword_v[31:0] !== 32'hDEADBEEF) begin
                    errors = errors + 1;
                    $display("FAIL C3 k=%0d L=%0d E0 t_word=%08x (exp deadbeef)", k_cur, l_cur, tword_v[31:0]);
                end
            end
        end
    end

    integer k, L, w, ans;
    initial begin
        repeat (4) @(posedge clk);
        #3 rst_n = 1'b1;
        repeat (4) @(posedge clk);
        bridge_word(12'h380, 32'hDEAD_BEEF);
        bridge_word(12'h220, 32'd5);
        bridge_word(12'h620, 32'd5);
        bridge_word(12'h24D, 32'd2);
        bridge_word(12'h64D, 32'd2);
        bridge_word(12'h000, 32'd0);
        bridge_word(12'h100, 32'd0);
        bridge_word(12'h400, 32'd0);
        bridge_word(12'h500, 32'd0);
        bridge_word(12'h230, (32'd1 << 24) | (32'd1 << 21) | (32'd1 << 11) | (32'd2 << 7) | (32'd1 << 6));
        bridge_word(12'h630, (32'd1 << 24) | (32'd1 << 21) | (32'd1 << 11) | (32'd2 << 7) | (32'd1 << 6));
        w = 0;
        while ((|e_busy) && w < 500) begin @(posedge clk); w = w + 1; end
        bridge_reg_wr(8'h04, 8'h03);
        repeat (4) @(posedge clk);
        bridge_reg_wr(8'h03, 8'h03);
        repeat (8) @(posedge clk);

        for (L = 0; L <= 4; L = L + 1) begin
            for (k = -5; k <= 2; k = k + 1) begin
                ntr = ntr + 1;
                k_cur = k; l_cur = L;
                @(negedge clk);
                sr_seen  = 1'b0;
                e1_newlk = 1'b0;
                t_req = cyc + 8;
                t_e1  = t_req + k;
                t_e0s = (L > 0) ? (t_req + k) : -100;
                t_e0e = (L > 0) ? (t_req + k + L) : -100;
                plan_on = 1'b1;
                while (cyc < t_req + 3) @(posedge clk);
                @(negedge clk);
                plan_on  = 1'b0;
                fifo_rdy = 2'b00;
                reg_we   = 1'b0;
                if (`MODE == 1) begin
                    repeat (4) @(posedge clk);
                    w = 0;                            // host rule: start only when busy = 0
                    while (e_busy[1] && w < 300) begin @(posedge clk); w = w + 1; end
                    bridge_reg_wr(8'h03, 8'h03);     // start E1 again (E0 never stopped)
                end
                // wait for the release of E1
                w = 0;
                while ((!blk_run[1] || u_br.seq[1]) && w < 300) begin @(posedge clk); w = w + 1; end
                if (w >= 300) begin
                    errors = errors + 1;
                    $display("FAIL C2 k=%0d L=%0d E1 never released (seq=%b busy=%b lk_rq=%b lk_wt=%b)",
                             k, L, u_br.seq[1], e_busy[1], g_e[1].u_mem.lk_rq, g_e[1].u_mem.lk_wt);
                end
                repeat (6) @(posedge clk);
                // C4: a new E1 lookup after the release
                @(negedge clk);
                e1_newlk = 1'b1;
                fifo_rdy[1] = 1'b1;
                @(negedge clk);
                fifo_rdy[1] = 1'b0;
                ans = 0;
                w = 0;
                while (w < 12) begin
                    @(posedge clk);
                    if (tvld_v[1]) ans = ans + 1;
                    w = w + 1;
                end
                if (ans != 1 || g_e[1].u_core.tx_sr !== 32'h0000_00EF) begin
                    errors = errors + 1;
                    $display("FAIL C4 k=%0d L=%0d new E1 lookup after release: answers=%0d tx_sr=%08x (exp 1, 000000ef)",
                             k, L, ans, g_e[1].u_core.tx_sr);
                end
                repeat (4) @(posedge clk);
            end
        end
        repeat (10) @(posedge clk);
        if (e0_req != e0_ans) begin
            errors = errors + 1;
            $display("FAIL C3 E0 lookups requested=%0d answered=%0d (exp equal)", e0_req, e0_ans);
        end
        $display("INFO MODE=%0d trials=%0d E0 lookups requested=%0d answered=%0d", `MODE, ntr, e0_req, e0_ans);
        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
        end
        $finish;
    end
    initial begin
        #4000000;
        $display("FAIL watchdog");
        $display("RESULT: FAIL (watchdog)");
        $finish;
    end
endmodule
`default_nettype wire
