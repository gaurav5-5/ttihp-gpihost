`default_nettype none
// tt_um_gaurav5_5_gpihost.v: GPIHost "1 + 1 Time-Slice + Latch LUT4 Fabric" full-chip top.
//   - E0:     1 x 64-slot SRAM-backed Time-Slice engine (SA=6, A1..A6=1, LF16=0, LC=1) owning sram0 (256x32)
//   - E1:     unpopulated in the 3-slot shell address map when N_SRAM=1 (outputs and arbiter port tied off)
//   - E2:     1 x 2**E2_SA-slot 1-clock Local-Latch Time-Slice engine (SA=E2_SA, A1..A5=1, A6=0, LF16=0, LC=1)
//   - u_bx:   Latch-configured acyclic LUT4 + FF fabric (bx_block, STORE=BX_STORE)
//   - Shell:  gp_host_link (ui_in[7:6], uo_out[7:6]) + gp_cfg_bridge + gp_pinmat (20 protocol pins) + gp_stream_fifos

module tt_um_gaurav5_5_gpihost #(
    parameter FD       = 4,
    parameter FAST_PAD = 1,
    parameter WDR_MODE = 1,
    parameter FLOP_MV  = 0,
    parameter E2_SA    = 5,
    parameter BX_STORE = 1,
    parameter LCLR     = 1,
    parameter N_SRAM   = 1
) (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    wire _unused_ena = &{1'b0, ena};

    // ---- 1. Host link & configuration bridge
    wire        mem_we, mem_re_unused, reg_we, irq_att;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata, mem_rdata, reg_addr, reg_rdata;

    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [3:0]  blk_we, run_ctrl_unused, blk_run, soft_rst;
    wire        pm_we, pm_clr;
    wire [31:0] e0_wdr, e1_wdr, e2_wdr, bx_wdr;
    wire [19:0] pm_wdr;
    wire [2:0]  fifo_flush, rx_pop, tx_push;
    wire [5:0]  pipe_cfg;

    wire [95:0] rx_head, eng_tx_word, eng_rx_word;
    wire [8:0]  tx_cnt, rx_cnt;
    wire [2:0]  tx_full, tx_empty, rx_ovf, tx_ovf, eng_fifo_ready;
    wire [2:0]  e_tx_pull, e_rx_push, e_flag0, e_fail, e_match2;
    wire [47:0] e_lfsr;
    wire [1:0]  sram_busy;
    wire [13:0] pi;
    wire [11:0] e_s, e_pout, e_poe, e_pout_d, e_poe_d;
    wire [7:0]  bx_bo;
    wire [5:0]  peer_sel;

    gp_host_link u_link (
        .clk(clk), .rst_n(rst_n),
        .pin_frm(ui_in[6]), .pin_din(ui_in[7]),
        .pin_dout(uo_out[6]), .pin_irq(uo_out[7]),
        .mem_we(mem_we), .mem_re(mem_re_unused),
        .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata),
        .irq_att(irq_att)
    );

    localparam [4:0] WDR_STAGES = (N_SRAM >= 2) ? 5'b11111 : 5'b11101;

    gp_cfg_bridge #(.WDR_MODE(WDR_MODE), .WDR_STAGES(WDR_STAGES)) u_bridge (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(pm_clr),
        .e0_wdr(e0_wdr), .e1_wdr(e1_wdr), .e2_wdr(e2_wdr), .bx_wdr(bx_wdr), .pm_wdr(pm_wdr),
        .run_ctrl(run_ctrl_unused), .blk_run(blk_run), .soft_rst(soft_rst),
        .fifo_flush(fifo_flush), .rx_pop(rx_pop), .tx_push(tx_push),
        .pipe_cfg(pipe_cfg),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt),
        .tx_full(tx_full), .tx_empty(tx_empty), .rx_ovf(rx_ovf), .tx_ovf(tx_ovf),
        .busy({2'b00, sram_busy}),
        .pi(pi), .bx_bo(bx_bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(eng_rx_word)
    );
    wire _unused_br = &{1'b0, mem_re_unused, run_ctrl_unused};

    // ---- 2. Pad conditioning & 20-pin generic pin matrix
    gp_pinmat #(.FAST_PAD(FAST_PAD)) u_pinmat (
        .clk(clk), .rst_n(rst_n),
        .uio_in(uio_in), .pin_in(ui_in[5:0]),
        .uio_out(uio_out), .uio_oe(uio_oe), .pin_out(uo_out[5:0]),
        .cfg_we(pm_we), .cfg_addr(cfg_addr[5:0]), .cfg_wdata(cfg_wdata),
        .cfg_wdr(pm_wdr), .cfg_clr((LCLR != 0) ? pm_clr : 1'b0),
        .e_pout_d(e_pout_d), .e_poe_d(e_poe_d),
        .e_pout(e_pout), .e_poe(e_poe),
        .bo(bx_bo), .pi(pi), .e_s(e_s)
    );

    // ---- 3. Six streaming FIFOs & autonomous inter-engine router
    gp_stream_fifos #(.FD(FD)) u_fifos (
        .clk(clk), .rst_n(rst_n),
        .tx_push(tx_push), .host_wdata(cfg_wdata),
        .rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),
        .eng_rx_push(e_rx_push), .eng_rx_word(eng_rx_word),
        .eng_tx_pull(e_tx_pull), .eng_tx_word(eng_tx_word), .eng_fifo_ready(eng_fifo_ready),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt),
        .tx_full(tx_full), .tx_empty(tx_empty), .rx_ovf(rx_ovf), .tx_ovf(tx_ovf)
    );

    // ---- 4. Peer input routing (2 bits/engine from bx_block peer_sel[5:0])
    reg [2:0] peer_in;
    integer pe;
    always @* begin
        for (pe = 0; pe < 3; pe = pe + 1) begin
            case (peer_sel[2*pe +: 2])
                2'd0:    peer_in[pe] = e_flag0[(pe + 2) % 3]; // ring predecessor flag0 (default)
                2'd1:    peer_in[pe] = e_flag0[(pe + 1) % 3]; // other sibling flag0
                2'd2:    peer_in[pe] = bx_bo[pe];             // dedicated bo[0..2]
                default: peer_in[pe] = bx_bo[3];              // broadcast bo[3]
            endcase
        end
    end

    // ---- 5. SRAM-backed engine(s) (E0 when N_SRAM=1; E0 & E1 when N_SRAM=2) + 256x32 sram0
    wire [1:0]  rq_hi, rq_lo, rq_we, rq_gnt;
    wire [15:0] rq_addr;
    wire [63:0] rq_din, rq_bm;
    wire [31:0] m_dout;
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;

    genvar ge;
    generate
        for (ge = 0; ge < N_SRAM; ge = ge + 1) begin : g_sram_eng
            wire [5:0]  slot;
            wire [37:0] sword;
            wire        rhit, etrans, tlu, t_vld, dbg_unused;
            wire [3:0]  ridx;
            wire [3:0]  scan_row;
            wire [5:0]  scan_tgt;
            wire [5:0]  slot_nxt_unused;
            wire [7:0]  tlu_addr;
            wire [31:0] t_word;
            wire [31:0] wdr_bus = (ge == 0) ? e0_wdr : e1_wdr;

            ce_core #(
                .SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1),
                .LF16(0), .LC(1), .LCLR(LCLR), .A6(1), .WEXT(1), .FLOP_MV(FLOP_MV)
            ) u_core (
                .clk(clk), .rst_n(rst_n),
                .c_run_in(blk_run[ge]), .soft_rst(soft_rst[ge]), .wdr_in(wdr_bus), .clr_in(pm_clr),
                .s(e_s[4*ge +: 4]),
                .pout(e_pout[4*ge +: 4]), .poe(e_poe[4*ge +: 4]),
                .pout_d(e_pout_d[4*ge +: 4]), .poe_d(e_poe_d[4*ge +: 4]),
                .slot_addr(slot), .slot_word(sword),
                .cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .fifo_ready(eng_fifo_ready[ge]), .tx_word(eng_tx_word[32*ge +: 32]),
                .peer_in(peer_in[ge]),
                .tx_pull(e_tx_pull[ge]), .rx_push(e_rx_push[ge]), .rx_word(eng_rx_word[32*ge +: 32]),
                .flag0(e_flag0[ge]), .lfsr_val(e_lfsr[16*ge +: 16]),
                .dbg_match2(dbg_unused), .o_fail(e_fail[ge]), .o_match2(e_match2[ge]),
                .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(scan_row), .o_scan_tgt(scan_tgt), .o_slot_nxt(slot_nxt_unused),
                .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(t_vld), .tlu_word(t_word)
            );

            ce_slotsram #(.EN(ge), .LK(1), .AW(8), .SL(64), .A6(1)) u_mem (
                .clk(clk), .rst_n(rst_n), .c_run(blk_run[ge]),
                .c_rhit(rhit), .c_etrans(etrans), .c_ridx(ridx), .c_slot(slot), .c_scan_tgt(scan_tgt), .o_scan_row(scan_row), .c_word(sword),
                .cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                .rq_hi(rq_hi[ge]), .rq_lo(rq_lo[ge]), .rq_we(rq_we[ge]),
                .rq_addr(rq_addr[8*ge +: 8]), .rq_din(rq_din[32*ge +: 32]), .rq_bm(rq_bm[32*ge +: 32]),
                .rq_gnt(rq_gnt[ge]), .m_dout(m_dout), .busy(sram_busy[ge]),
                .c_tlu(tlu), .c_tlu_addr(tlu_addr), .t_vld(t_vld), .t_word(t_word)
            );

            wire _unused_se = &{1'b0, dbg_unused, slot_nxt_unused};
        end
    endgenerate

    // When N_SRAM = 1, engine slot 1 is unpopulated while the 3-slot shell address map remains intact:
    // its pad outputs/enables, FIFO strobes, status flags, LFSR, busy bit, and SRAM arbiter request port are tied to 0.
    generate
        if (N_SRAM < 2) begin : g_no_e1
            assign e_pout[7:4]        = 4'd0;
            assign e_poe[7:4]         = 4'd0;
            assign e_pout_d[7:4]      = 4'd0;
            assign e_poe_d[7:4]       = 4'd0;
            assign e_tx_pull[1]       = 1'b0;
            assign e_rx_push[1]       = 1'b0;
            assign eng_rx_word[63:32] = 32'd0;
            assign e_flag0[1]         = 1'b0;
            assign e_fail[1]          = 1'b0;
            assign e_match2[1]        = 1'b0;
            assign e_lfsr[31:16]      = 16'd0;
            assign sram_busy[1]       = 1'b0;
            assign rq_hi[1]           = 1'b0;
            assign rq_lo[1]           = 1'b0;
            assign rq_we[1]           = 1'b0;
            assign rq_addr[15:8]      = 8'd0;
            assign rq_din[63:32]      = 32'd0;
            assign rq_bm[63:32]       = 32'd0;
            wire _unused_e1 = &{1'b0, e_s[7:4], blk_run[1], soft_rst[1], blk_we[1], e1_wdr, peer_in[1],
                                eng_fifo_ready[1], eng_tx_word[63:32], rq_gnt[1]};
        end
    endgenerate

    ce_sramarb #(.NE(2), .AW(8)) u_arb (
        .rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .gnt(rq_gnt), .m_men(m_men), .m_wen(m_wen), .m_ren(m_ren), .m_addr(m_addr), .m_din(m_din), .m_bm(m_bm)
    );

    RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (
        .A_CLK(clk), .A_MEN(m_men), .A_WEN(m_wen), .A_REN(m_ren),
        .A_ADDR(m_addr), .A_DIN(m_din), .A_DLY(1'b1),
        .A_DOUT(m_dout), .A_BM(m_bm),
        .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0),
        .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0), .A_BIST_ADDR(8'd0),
        .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0)
    );

    // ---- 6. Engine E2 (1-clock Local-Latch Time-Slice engine)
    ce_eng_lat #(.SA(E2_SA), .LCLR(LCLR), .FLOP_MV(FLOP_MV)) u_e2 (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(blk_run[2]), .soft_rst(soft_rst[2]),
        .s(e_s[11:8]),
        .pout(e_pout[11:8]), .poe(e_poe[11:8]),
        .pout_d(e_pout_d[11:8]), .poe_d(e_poe_d[11:8]),
        .cfg_we(blk_we[2]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(e2_wdr), .clr_in(pm_clr),
        .fifo_ready(eng_fifo_ready[2]), .tx_word(eng_tx_word[95:64]),
        .peer_in(peer_in[2]),
        .tx_pull(e_tx_pull[2]), .rx_push(e_rx_push[2]), .rx_word(eng_rx_word[95:64]),
        .flag0(e_flag0[2]), .lfsr_val(e_lfsr[47:32]),
        .o_fail(e_fail[2]), .o_match2(e_match2[2])
    );

    // ---- 7. Registered engine event nets & bx_block (LUT4 + FF fabric)
    reg [2:0] match2_q, tx_pull_q, rx_push_q;
    integer re;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            match2_q  <= 3'd0;
            tx_pull_q <= 3'd0;
            rx_push_q <= 3'd0;
        end else begin
            for (re = 0; re < 3; re = re + 1) begin
                if (soft_rst[re]) begin
                    match2_q[re]  <= 1'b0;
                    tx_pull_q[re] <= 1'b0;
                    rx_push_q[re] <= 1'b0;
                end else begin
                    match2_q[re]  <= e_match2[re];
                    tx_pull_q[re] <= e_tx_pull[re];
                    rx_push_q[re] <= e_rx_push[re];
                end
            end
        end
    end

    wire [2:0]  rx_avail = {|rx_cnt[8:6], |rx_cnt[5:3], |rx_cnt[2:0]};
    wire [29:0] bx_eng;
    generate
        for (ge = 0; ge < 3; ge = ge + 1) begin : g_bx_eng
            assign bx_eng[10*ge +: 10] = {
                rx_push_q[ge], tx_pull_q[ge], match2_q[ge],
                rx_avail[ge], tx_empty[ge], e_flag0[ge], e_pout[4*ge +: 4]
            };
        end
    endgenerate

    bx_block #(.STORE(BX_STORE), .LCLR(LCLR)) u_bx (
        .clk(clk), .rst_n(rst_n),
        .bx_run(blk_run[3]), .soft_rst(soft_rst[3]),
        .cfg_we(blk_we[3]), .cfg_addr(cfg_addr),
        .cfg_wdata(cfg_wdata), .wdr_in(bx_wdr), .clr_in(pm_clr),
        .pi(pi), .eng(bx_eng), .bo(bx_bo), .peer_sel(peer_sel)
    );

endmodule
`default_nettype wire
