`default_nettype none
// core_harness.v (test support, not part of the chip): the GPIHost chip core wired from the real blocks of src/, so that
// the protocol programs of this suite can be replayed on RTL with a byte-level host port instead of the serial link.
//   Host side: the byte / register port of the real gp_cfg_bridge (what gp_host_link drives), so every host-visible rule
//   (write gating, latch write-data stages, soft-reset sequence, busy, status word 0xE50, RX head reads, pops, pipe_cfg)
//   is the real RTL. Not included: gp_host_link (the serial frame layer, tested by its own suite).
//   Blocks: E0 = ce_core (all additions on) + ce_slotsram (LK = 1) with one 256x32 macro behind ce_sramarb (NE = 2);
//   E2 = ce_eng_lat (32 latch slots); bx_block (generated, K = 16 or K = 8 chosen by the file list); gp_pinmat
//   (FAST_PAD = 1); gp_stream_fifos (FD = 4).
//   N_SRAM = 1 (default) is the chip: one SRAM engine. The place of the second SRAM engine E1 in the address map, the
//   pin matrix, the FIFOs and the status word stays, with its outputs and its arbiter port tied to 0 as in the chip
//   top. N_SRAM = 2 also builds E1 (E0 and E1 then share the macro through the arbiter); no scenario of the suite uses it.
//   Glue written here, the same as in the chip top src/project.v except where noted:
//     bx_block eng bus per engine e: {rx_push_q, tx_pull_q, match2_q, rx_avail, tx_empty, flag0, pout[3:0]} (bit 9..0),
//       the three pulses registered once; rx_avail = RX FIFO e not empty; tx_empty = TX FIFO e empty.
//     peer_in[e]: peer_sel[2e+1:2e] = 0 flag0[(e+2)%3], 1 flag0[(e+1)%3], 2 bo[e], 3 bo[3].
//     busy = {1'b0 (bx), 1'b0 (E2 has no queue), busy E1, busy E0}.
//   Difference from the top: the top also clears the three registered eng-bus pulse bits on the soft reset; here they
//   clear only on rst_n. No engine runs before the run frame in these scenarios, so the bits are 0 at clock 0 in
//   both (not tested separately).
module core_harness #(
    parameter N_SRAM = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    // host side (gp_cfg_bridge port)
    input  wire        mem_we,
    input  wire [15:0] mem_addr,
    input  wire [7:0]  mem_wdata,
    output wire [7:0]  mem_rdata,
    input  wire        reg_we,
    input  wire [7:0]  reg_addr,
    output wire [7:0]  reg_rdata,
    // protocol pads
    input  wire [7:0]  uio_in,
    output wire [7:0]  uio_out,
    output wire [7:0]  uio_oe,
    input  wire [5:0]  pin_in,
    output wire [5:0]  pin_out
);
    // ---- part 1: bridge
    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [3:0]  blk_we;
    wire        pm_we;
    wire        cfg_clr;
    wire [31:0] e0_wdr, e1_wdr, e2_wdr, bx_wdr;
    wire [19:0] pm_wdr;
    wire [3:0]  run_ctrl, blk_run, soft_rst;
    wire [2:0]  fifo_flush, rx_pop, tx_push;
    wire [5:0]  pipe_cfg;
    wire [95:0] rx_head;
    wire [8:0]  tx_cnt, rx_cnt;
    wire [2:0]  tx_full, tx_empty, rx_ovf, tx_ovf;
    wire [3:0]  busy;
    wire [13:0] pi;
    wire [7:0]  bo;
    wire [47:0] e_lfsr;
    wire [2:0]  e_flag0, e_fail;
    wire [95:0] e_rxsr;
    wire        irq_att;
    gp_cfg_bridge #(.WDR_MODE(1), .WDR_STAGES(5'b11111), .SR_MIN(4)) u_br (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(cfg_clr),
        .e0_wdr(e0_wdr), .e1_wdr(e1_wdr), .e2_wdr(e2_wdr), .bx_wdr(bx_wdr), .pm_wdr(pm_wdr),
        .run_ctrl(run_ctrl), .blk_run(blk_run), .soft_rst(soft_rst), .fifo_flush(fifo_flush), .rx_pop(rx_pop),
        .tx_push(tx_push), .pipe_cfg(pipe_cfg),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(busy), .pi(pi), .bx_bo(bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(e_rxsr)
    );
    wire unused_irq = irq_att;

    // engine-side nets (index e = 0..2)
    wire [11:0] e_pout, e_poe, e_pout_d, e_poe_d;
    wire [11:0] e_s;
    wire [2:0]  e_tx_pull, e_rx_push, e_match2, e_fifo_ready, e_peer;
    wire [95:0] e_rx_word, e_tx_word;
    wire [1:0]  sram_busy;
    assign busy = {1'b0, 1'b0, sram_busy};
    // ---- part 2: SRAM engine(s) (E0; E0 and E1 when N_SRAM = 2) and the macro
    wire [1:0]  rq_hi, rq_lo, rq_we, gnt;
    wire [15:0] rq_addr;
    wire [63:0] rq_din, rq_bm;
    wire [31:0] m_dout;
    genvar ge;
    generate
        for (ge = 0; ge < N_SRAM; ge = ge + 1) begin : g_se
            wire [5:0]  slot;
            wire [37:0] sword;
            wire        rhit, etrans, tlu, t_vld, dbg;
            wire [3:0]  ridx;
            wire [3:0]  scan_row;
            wire [5:0]  scan_tgt;
            wire [7:0]  tlu_addr;
            wire [31:0] t_word;
            wire [31:0] wdr_e;
            if (ge == 0) begin : g_w0
                assign wdr_e = e0_wdr;
            end else begin : g_w1
                assign wdr_e = e1_wdr;
            end
            ce_core #(.SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .LC(1), .LCLR(1), .A6(1), .WEXT(1),
                      .FLOP_MV(0)) u_core (
                .clk(clk), .rst_n(rst_n), .c_run_in(blk_run[ge]), .soft_rst(soft_rst[ge]),
                .s(e_s[ge * 4 +: 4]), .pout(e_pout[ge * 4 +: 4]), .poe(e_poe[ge * 4 +: 4]),
                .pout_d(e_pout_d[ge * 4 +: 4]), .poe_d(e_poe_d[ge * 4 +: 4]),
                .slot_addr(slot), .slot_word(sword),
                .cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(wdr_e), .clr_in(cfg_clr),
                .fifo_ready(e_fifo_ready[ge]), .tx_word(e_tx_word[ge * 32 +: 32]), .peer_in(e_peer[ge]),
                .tx_pull(e_tx_pull[ge]), .rx_push(e_rx_push[ge]), .rx_word(e_rx_word[ge * 32 +: 32]),
                .flag0(e_flag0[ge]), .lfsr_val(e_lfsr[ge * 16 +: 16]), .dbg_match2(dbg),
                .o_fail(e_fail[ge]), .o_match2(e_match2[ge]),
                .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(scan_row), .o_scan_tgt(scan_tgt), .o_slot_nxt(),
                .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(t_vld), .tlu_word(t_word));
            ce_slotsram #(.EN(ge), .LK(1), .AW(8), .SL(64), .A6(1)) u_mem (
                .clk(clk), .rst_n(rst_n), .c_run(blk_run[ge]),
                .c_rhit(rhit), .c_etrans(etrans), .c_ridx(ridx), .c_slot(slot), .c_scan_tgt(scan_tgt), .o_scan_row(scan_row), .c_word(sword),
                .cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .rq_hi(rq_hi[ge]), .rq_lo(rq_lo[ge]), .rq_we(rq_we[ge]), .rq_addr(rq_addr[ge * 8 +: 8]),
                .rq_din(rq_din[ge * 32 +: 32]), .rq_bm(rq_bm[ge * 32 +: 32]),
                .rq_gnt(gnt[ge]), .m_dout(m_dout), .busy(sram_busy[ge]),
                .c_tlu(tlu), .c_tlu_addr(tlu_addr), .t_vld(t_vld), .t_word(t_word));
            wire unused_se = dbg;
            assign e_rxsr[ge * 32 +: 32] = e_rx_word[ge * 32 +: 32];
        end
    endgenerate
    // N_SRAM = 1: no E1. The same tie-offs as in the chip top.
    generate
        if (N_SRAM < 2) begin : g_no_e1
            assign e_pout[7:4]      = 4'd0;
            assign e_poe[7:4]       = 4'd0;
            assign e_pout_d[7:4]    = 4'd0;
            assign e_poe_d[7:4]     = 4'd0;
            assign e_tx_pull[1]     = 1'b0;
            assign e_rx_push[1]     = 1'b0;
            assign e_rx_word[63:32] = 32'd0;
            assign e_rxsr[63:32]    = 32'd0;
            assign e_flag0[1]       = 1'b0;
            assign e_fail[1]        = 1'b0;
            assign e_match2[1]      = 1'b0;
            assign e_lfsr[31:16]    = 16'd0;
            assign sram_busy[1]     = 1'b0;
            assign rq_hi[1]         = 1'b0;
            assign rq_lo[1]         = 1'b0;
            assign rq_we[1]         = 1'b0;
            assign rq_addr[15:8]    = 8'd0;
            assign rq_din[63:32]    = 32'd0;
            assign rq_bm[63:32]     = 32'd0;
            wire unused_e1 = &{1'b0, e_s[7:4], blk_run[1], soft_rst[1], blk_we[1], e1_wdr, e_peer[1],
                               e_fifo_ready[1], e_tx_word[63:32], gnt[1]};
        end
    endgenerate
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;
    ce_sramarb #(.NE(2), .AW(8)) u_arb (
        .rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .gnt(gnt), .m_men(m_men), .m_wen(m_wen), .m_ren(m_ren), .m_addr(m_addr), .m_din(m_din), .m_bm(m_bm));
    RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (
        .A_CLK(clk), .A_MEN(m_men), .A_WEN(m_wen), .A_REN(m_ren), .A_ADDR(m_addr), .A_DIN(m_din), .A_DLY(1'b1),
        .A_DOUT(m_dout), .A_BM(m_bm),
        .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(8'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0));
    // ---- part 3: engine E2 (latch slot table)
    ce_eng_lat #(.SA(5), .LCLR(1), .FLOP_MV(0)) u_e2 (
        .clk(clk), .rst_n(rst_n), .c_run_in(blk_run[2]), .soft_rst(soft_rst[2]),
        .s(e_s[11:8]), .pout(e_pout[11:8]), .poe(e_poe[11:8]), .pout_d(e_pout_d[11:8]), .poe_d(e_poe_d[11:8]),
        .cfg_we(blk_we[2]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(e2_wdr), .clr_in(cfg_clr),
        .fifo_ready(e_fifo_ready[2]), .tx_word(e_tx_word[95:64]), .peer_in(e_peer[2]),
        .tx_pull(e_tx_pull[2]), .rx_push(e_rx_push[2]), .rx_word(e_rx_word[95:64]),
        .flag0(e_flag0[2]), .lfsr_val(e_lfsr[47:32]), .o_fail(e_fail[2]), .o_match2(e_match2[2]));
    assign e_rxsr[95:64] = e_rx_word[95:64];
    // ---- part 4: bx_block, eng bus, peer routing
    reg  [2:0]  rx_push_q, tx_pull_q, match2_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_push_q <= 3'd0;
            tx_pull_q <= 3'd0;
            match2_q  <= 3'd0;
        end else begin
            rx_push_q <= e_rx_push;
            tx_pull_q <= e_tx_pull;
            match2_q  <= e_match2;
        end
    end
    wire [2:0]  rx_avail = {|rx_cnt[8:6], |rx_cnt[5:3], |rx_cnt[2:0]};
    wire [29:0] eng;
    genvar gb;
    generate
        for (gb = 0; gb < 3; gb = gb + 1) begin : g_eb
            assign eng[gb * 10 +: 10] = {rx_push_q[gb], tx_pull_q[gb], match2_q[gb], rx_avail[gb], tx_empty[gb],
                                         e_flag0[gb], e_pout[gb * 4 +: 4]};
        end
    endgenerate
    wire [5:0] peer_sel;
    bx_block #(.STORE(1), .LCLR(1)) u_bx (
        .clk(clk), .rst_n(rst_n), .bx_run(blk_run[3]), .soft_rst(soft_rst[3]),
        .cfg_we(blk_we[3]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(bx_wdr), .clr_in(cfg_clr),
        .pi(pi), .eng(eng), .bo(bo), .peer_sel(peer_sel));
    reg [2:0] peer;
    integer pe;
    always @* begin
        for (pe = 0; pe < 3; pe = pe + 1) begin
            case (peer_sel[pe * 2 +: 2])
                2'd0:    peer[pe] = e_flag0[(pe + 2) % 3];
                2'd1:    peer[pe] = e_flag0[(pe + 1) % 3];
                2'd2:    peer[pe] = bo[pe];
                default: peer[pe] = bo[3];
            endcase
        end
    end
    assign e_peer = peer;
    // ---- part 5: pin matrix and stream FIFOs
    gp_pinmat #(.FAST_PAD(1)) u_pm (
        .clk(clk), .rst_n(rst_n), .uio_in(uio_in), .pin_in(pin_in), .uio_out(uio_out), .uio_oe(uio_oe),
        .pin_out(pin_out), .cfg_we(pm_we), .cfg_addr(cfg_addr[5:0]),
        .cfg_wdata(cfg_wdata), .cfg_wdr(pm_wdr), .cfg_clr(cfg_clr),
        .e_pout_d(e_pout_d), .e_poe_d(e_poe_d), .e_pout(e_pout), .e_poe(e_poe), .bo(bo), .pi(pi), .e_s(e_s));
    gp_stream_fifos #(.FD(4)) u_sf (
        .clk(clk), .rst_n(rst_n), .tx_push(tx_push), .host_wdata(cfg_wdata), .rx_pop(rx_pop), .fifo_flush(fifo_flush),
        .pipe_cfg(pipe_cfg), .eng_rx_push(e_rx_push), .eng_rx_word(e_rx_word), .eng_tx_pull(e_tx_pull),
        .eng_tx_word(e_tx_word), .eng_fifo_ready(e_fifo_ready), .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt),
        .tx_full(tx_full), .tx_empty(tx_empty), .rx_ovf(rx_ovf), .tx_ovf(tx_ovf));
    wire unused_core = &{1'b0, run_ctrl, tx_full};
endmodule
`default_nettype wire
