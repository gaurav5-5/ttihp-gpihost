`default_nettype none
// lk_eng.v (test support for tb_lock.v, not part of the chip): two complete SRAM engines with the same ports, so
// that a test bench can run them side by side and compare ports only.
//   lk_eng_ref  the reference engine: ref/ce_core_ref.v (its own run bit at 0x24C, its own write-data register)
//               + ce_slotsram (c_run tied to 1: the behaviour of the slot table before it learnt about stops)
//               + ce_sramarb + the PDK macro model.
//   lk_eng_new  the same engine with the chip's ce_core (c_run_in, soft_rst, wdr_in) and, around it, what the chip shell
//               does for an engine: the run flip-flop written at 0x24C, write enables gated by "stopped" with 0x24C not
//               forwarded, and the shell's write-data stage src/gp_wdr_stage.v. Inputs soft_rst and run_hold
//               let a test bench play the shell's soft-reset sequence for a running engine.
// The bus (cfg_we, cfg_addr, cfg_wdata) of both is a registered bus: it changes at a rising clock edge and cfg_wdata
// changes only together with a write (as the bridge's register does).

module lk_eng_ref #(
    parameter A6 = 0,
    parameter LC = 1,
    parameter LK = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [3:0]  pin_in,
    input  wire        cfg_we,
    input  wire [9:0]  cfg_addr,
    input  wire [31:0] cfg_wdata,
    input  wire        fifo_ready,
    input  wire [31:0] tx_word,
    input  wire        peer_in,
    output wire [3:0]  pout,
    output wire [3:0]  poe,
    output wire        tx_pull,
    output wire        rx_push,
    output wire [31:0] rx_word,
    output wire        flag0,
    output wire [15:0] lfsr_val,
    output wire        dbg_match2,
    output wire [5:0]  slot_addr,
    output wire [37:0] slot_word,
    output wire        rhit,
    output wire        etrans,
    output wire [3:0]  ridx,
    output wire        busy,
    output wire        rq_hi,
    output wire        rq_lo,
    output wire        rq_we,
    output wire [7:0]  rq_addr,
    output wire [31:0] rq_din,
    output wire [31:0] rq_bm
);
    // ---- part 1: pin synchroniser, core
    reg [3:0] s1, s2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1 <= 4'd0;
            s2 <= 4'd0;
        end else begin
            s1 <= pin_in;
            s2 <= s1;
        end
    end
    wire [95:0] rtgt;
    wire [3:0]  scan_row;   // the table scan's row; the reference core answers from its full row-target bus
    wire        tlu, t_vld;
    wire [7:0]  tlu_addr;
    wire [31:0] t_word;
    ce_core_ref #(.SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .LC(LC), .LCLR(1), .A6(A6)) u_core (
        .clk(clk), .rst_n(rst_n), .s(s2), .pout(pout), .poe(poe), .slot_addr(slot_addr), .slot_word(slot_word),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(tx_pull), .rx_push(rx_push), .rx_word(rx_word), .flag0(flag0), .lfsr_val(lfsr_val), .dbg_match2(dbg_match2),
        .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .o_rtgt(rtgt),
        .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(t_vld), .tlu_word(t_word));
    // ---- part 2: slot table, arbiter, macro
    wire        gnt;
    wire [31:0] m_dout;
    ce_slotsram #(.EN(0), .LK(LK), .AW(8), .SL(64), .A6(A6)) u_mem (
        .clk(clk), .rst_n(rst_n), .c_run(1'b1), .c_rhit(rhit), .c_etrans(etrans), .c_ridx(ridx), .c_slot(slot_addr), .c_scan_tgt(rtgt[scan_row*6 +: 6]), .o_scan_row(scan_row), .c_word(slot_word),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .rq_gnt(gnt), .m_dout(m_dout), .busy(busy),
        .c_tlu(tlu), .c_tlu_addr(tlu_addr), .t_vld(t_vld), .t_word(t_word));
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;
    ce_sramarb #(.NE(1), .AW(8)) u_arb (.rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .gnt(gnt), .m_men(m_men), .m_wen(m_wen), .m_ren(m_ren), .m_addr(m_addr), .m_din(m_din), .m_bm(m_bm));
    RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (
        .A_CLK(clk), .A_MEN(m_men), .A_WEN(m_wen), .A_REN(m_ren), .A_ADDR(m_addr), .A_DIN(m_din), .A_DLY(1'b1),
        .A_DOUT(m_dout), .A_BM(m_bm),
        .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(8'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0));
endmodule

module lk_eng_new #(
    parameter A6       = 0,
    parameter LK       = 1,
    parameter WDR_MODE = 1,
    parameter FLOP_MV  = 0
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        soft_rst,
    input  wire        run_hold,   // 1: the engine's run input is low although the run flip-flop is 1 (the shell's soft-reset sequence)
    input  wire [3:0]  pin_in,
    input  wire        cfg_we,
    input  wire [9:0]  cfg_addr,
    input  wire [31:0] cfg_wdata,
    input  wire        fifo_ready,
    input  wire [31:0] tx_word,
    input  wire        peer_in,
    output wire [3:0]  pout,
    output wire [3:0]  poe,
    output wire        tx_pull,
    output wire        rx_push,
    output wire [31:0] rx_word,
    output wire        flag0,
    output wire [15:0] lfsr_val,
    output wire        dbg_match2,
    output wire [5:0]  slot_addr,
    output wire [37:0] slot_word,
    output wire        rhit,
    output wire        etrans,
    output wire [3:0]  ridx,
    output wire        busy,
    output wire        rq_hi,
    output wire        rq_lo,
    output wire        rq_we,
    output wire [7:0]  rq_addr,
    output wire [31:0] rq_din,
    output wire [31:0] rq_bm
);
    // ---- part 1: the shell's part for one engine (run flip-flop, write gating, write-data stage)
    // The run flip-flop takes its value at the edge that ends the cycle of the write to 0x24C. That is the clock in which
    // the reference's own run bit changes, so the two engines stay in step. (gp_cfg_bridge sets run_ctrl one clock earlier
    // relative to its blk_we; that only moves the start by one clock.)
    reg  run;
    wire is_run = (cfg_addr == 10'h24C);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run <= 1'b0;
        end else begin
            if (cfg_we && is_run) begin
                run <= cfg_wdata[0];
            end
        end
    end
    wire        blk_we = cfg_we && !run && !is_run;
    wire        run_o  = run && !run_hold;          // what the engine sees as its run input
    wire [31:0] wdr;
    gp_wdr_stage #(.W(32), .WDR_MODE(WDR_MODE)) u_wdr (.clk(clk), .rst_n(rst_n), .d(cfg_wdata), .q(wdr));

    // ---- part 2: pin synchroniser, core
    reg [3:0] s1, s2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1 <= 4'd0;
            s2 <= 4'd0;
        end else begin
            s1 <= pin_in;
            s2 <= s1;
        end
    end
    wire [3:0]  scan_row;
    wire [5:0]  scan_tgt;
    wire        tlu, t_vld;
    wire [7:0]  tlu_addr;
    wire [31:0] t_word;
    wire [3:0]  pout_d, poe_d;
    wire        o_fail, o_match2;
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
    ce_core #(.SA(6), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .LC(1), .LCLR(1), .A6(A6), .WEXT(1), .FLOP_MV(FLOP_MV)) u_core (
        .clk(clk), .rst_n(rst_n), .c_run_in(run_o), .soft_rst(soft_rst), .wdr_in(wdr), .clr_in(clr_tb),
        .s(s2), .pout(pout), .poe(poe), .pout_d(pout_d), .poe_d(poe_d), .slot_addr(slot_addr), .slot_word(slot_word),
        .cfg_we(blk_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(tx_pull), .rx_push(rx_push), .rx_word(rx_word), .flag0(flag0), .lfsr_val(lfsr_val), .dbg_match2(dbg_match2),
        .o_fail(o_fail), .o_match2(o_match2),
        .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(scan_row), .o_scan_tgt(scan_tgt), .o_slot_nxt(),
        .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(t_vld), .tlu_word(t_word));
    // ---- part 3: slot table, arbiter, macro
    wire        gnt;
    wire [31:0] m_dout;
    ce_slotsram #(.EN(0), .LK(LK), .AW(8), .SL(64), .A6(A6)) u_mem (
        .clk(clk), .rst_n(rst_n), .c_run(run_o), .c_rhit(rhit), .c_etrans(etrans), .c_ridx(ridx), .c_slot(slot_addr), .c_scan_tgt(scan_tgt), .o_scan_row(scan_row), .c_word(slot_word),
        .cfg_we(blk_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .rq_gnt(gnt), .m_dout(m_dout), .busy(busy),
        .c_tlu(tlu), .c_tlu_addr(tlu_addr), .t_vld(t_vld), .t_word(t_word));
    wire        m_men, m_wen, m_ren;
    wire [7:0]  m_addr;
    wire [31:0] m_din, m_bm;
    ce_sramarb #(.NE(1), .AW(8)) u_arb (.rq_hi(rq_hi), .rq_lo(rq_lo), .rq_we(rq_we), .rq_addr(rq_addr), .rq_din(rq_din), .rq_bm(rq_bm),
        .gnt(gnt), .m_men(m_men), .m_wen(m_wen), .m_ren(m_ren), .m_addr(m_addr), .m_din(m_din), .m_bm(m_bm));
    RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (
        .A_CLK(clk), .A_MEN(m_men), .A_WEN(m_wen), .A_REN(m_ren), .A_ADDR(m_addr), .A_DIN(m_din), .A_DLY(1'b1),
        .A_DOUT(m_dout), .A_BM(m_bm),
        .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(8'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0));
endmodule
`default_nettype wire
