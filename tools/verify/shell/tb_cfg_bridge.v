// tb_cfg_bridge.v - self-checking testbench for gp_cfg_bridge (both WDR_MODE values), driven at the host-link side ports.
//   -D WDR_MODE=0|1; -D CLKRUN runs the clock during reset (default: clock stopped during reset, latches unknown).
// Stand-ins for the blocks, all fed only from bridge outputs:
//   per block b (E0, E1, E2, bx): a latch word (ce_wcfg LAT = 1, data = that block's staged wdr, clr = cfg_clr) at block
//   offset 0x010, and a flip-flop word (data = cfg_wdata) at block offset 0x011; for gp_pinmat a 20-bit latch word at 0xE00;
//   per engine e a run counter: cleared by soft_rst[e], counts while run_ctrl[e] (models "the engine keeps running").
// Reference values come from the documented address map, run_ctrl paths and strobes, and the documented bit layouts
// (0xE50, REG_READ 0x05/0x07, irq sources).
// CB16: restart-sequence corner cases (stop + restart inside a sequence, release-clock requests, busy stuck at 1).
`timescale 1ns/1ps
`ifndef WDR_MODE
`define WDR_MODE 1
`endif
module tb_cfg_bridge;
    localparam MODE = `WDR_MODE;

    reg clk = 1'b0, rst_n = 1'b1;   // rst_n falls at 1 ns: a real edge for the asynchronous resets
    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask   // returns 1 ns after the falling edge

    // ---- host-link side stimulus (driven between edges, sampled by the DUT at the rising edge) ----
    reg        mem_we = 1'b0, reg_we = 1'b0;
    reg [15:0] mem_addr = 16'd0;
    reg [7:0]  mem_wdata = 8'd0, reg_addr = 8'd0;
    // status inputs
    reg [95:0] rx_head = 96'd0, e_rxsr = 96'd0;
    reg [8:0]  tx_cnt = 9'd0, rx_cnt = 9'd0;
    reg [2:0]  tx_full = 3'd0, tx_empty = 3'b111, rx_ovf = 3'd0, tx_ovf = 3'd0, e_flag0 = 3'd0, e_fail = 3'd0;
    reg [3:0]  busy = 4'd0;
    reg [13:0] pi = 14'd0;
    reg [7:0]  bx_bo = 8'd0;
    reg [47:0] e_lfsr = 48'd0;

    wire [7:0]  mem_rdata, reg_rdata;
    wire        irq_att, pm_we, cfg_clr;
    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata, e0_wdr, e1_wdr, e2_wdr, bx_wdr;
    wire [19:0] pm_wdr;
    wire [3:0]  blk_we, run_ctrl, blk_run, soft_rst;
    wire [3:0]  busy_sb;                // busy of the block stand-ins (below)
    wire [2:0]  fifo_flush, rx_pop, tx_push;
    wire [5:0]  pipe_cfg;

    gp_cfg_bridge #(.WDR_MODE(MODE)) dut (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(cfg_clr),
        .e0_wdr(e0_wdr), .e1_wdr(e1_wdr), .e2_wdr(e2_wdr), .bx_wdr(bx_wdr), .pm_wdr(pm_wdr),
        .run_ctrl(run_ctrl), .blk_run(blk_run), .soft_rst(soft_rst), .fifo_flush(fifo_flush), .rx_pop(rx_pop),
        .tx_push(tx_push), .pipe_cfg(pipe_cfg),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(busy | busy_sb), .pi(pi), .bx_bo(bx_bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(e_rxsr)
    );

    // ---- block stand-ins ----
    wire [127:0] wdr_all = {bx_wdr, e2_wdr, e1_wdr, e0_wdr};
    wire [127:0] lat_q, ff_q;
    wire [19:0]  pm_q;
    genvar gb;
    generate
        for (gb = 0; gb < 4; gb = gb + 1) begin : g_blk
            ce_wcfg #(.W(32), .LAT(1)) ul (.clk(clk), .rst_n(rst_n), .we(blk_we[gb] && (cfg_addr == 10'h010)),
                                           .clr(cfg_clr), .d(32'd0), .dq(wdr_all[gb*32 +: 32]), .q(lat_q[gb*32 +: 32]));
            ce_wcfg #(.W(32), .LAT(0)) uf (.clk(clk), .rst_n(rst_n), .we(blk_we[gb] && (cfg_addr == 10'h011)),
                                           .clr(cfg_clr), .d(cfg_wdata), .dq(32'd0), .q(ff_q[gb*32 +: 32]));
        end
    endgenerate
    ce_wcfg #(.W(20), .LAT(1)) upm (.clk(clk), .rst_n(rst_n), .we(pm_we && (cfg_addr[5:0] == 6'h00)),
                                    .clr(cfg_clr), .d(20'd0), .dq(pm_wdr), .q(pm_q));
    // the pin matrix's bypass word (gp_pinmat u_byp: cfg_addr 0x20, data pm_wdr[13:0] = the inverse of the host word)
    wire [13:0]  pmb_q;
    ce_wcfg #(.W(14), .LAT(1)) upb (.clk(clk), .rst_n(rst_n), .we(pm_we && (cfg_addr[5:0] == 6'h20)),
                                    .clr(cfg_clr), .d(14'd0), .dq(pm_wdr[13:0]), .q(pmb_q));
    // run counters: the "engines" keep counting while their run input (blk_run) is high; soft_rst clears them
    reg [15:0] rcnt [0:3];
    integer bi, bj, bm;
    always @(posedge clk or negedge rst_n) begin
        for (bj = 0; bj < 4; bj = bj + 1) begin
            if (!rst_n) rcnt[bj] <= 16'd0;
            else if (soft_rst[bj]) rcnt[bj] <= 16'd0;
            else if (blk_run[bj]) rcnt[bj] <= rcnt[bj] + 16'd1;
        end
    end
    // busy stand-ins (CB14 only, sb_on): E0, E1 and bx like ce_slotsram (busy rises one clock after the run input falls,
    // i.e. it is 1 from the second clock with run low, for sb_len clocks), E2 like ce_slotlat (busy always 0)
    localparam SPEC_MIN = 4;                // run low at least 4 clocks (needed by ce_slotsram)
    reg        sb_on = 1'b0;
    reg  [6:0] sb_len [0:3];
    reg  [6:0] bcnt [0:3];
    reg  [3:0] run_q_sb;
    integer    bs;
    assign     busy_sb = {bcnt[3] != 7'd0, bcnt[2] != 7'd0, bcnt[1] != 7'd0, bcnt[0] != 7'd0};
    always @(posedge clk or negedge rst_n) begin
        for (bs = 0; bs < 4; bs = bs + 1) begin
            if (!rst_n) begin
                run_q_sb[bs] <= 1'b0; bcnt[bs] <= 7'd0;
            end else begin
                run_q_sb[bs] <= blk_run[bs];
                if (sb_on && (bs != 2) && run_q_sb[bs] && !blk_run[bs]) bcnt[bs] <= sb_len[bs];
                else if (bcnt[bs] != 7'd0)                              bcnt[bs] <= bcnt[bs] - 7'd1;
            end
        end
    end
    // reference bridge for the sibling check: same inputs, except that the soft-reset request bits in strip are cleared
    reg  [3:0]  strip = 4'd0, req_set = 4'd0;
    wire [7:0]  r3_mem_rdata, r3_reg_rdata;
    wire        r3_irq_att, r3_pm_we;
    wire [9:0]  r3_cfg_addr;
    wire [31:0] r3_cfg_wdata;
    wire [3:0]  r3_blk_we, r3_run_ctrl, r3_blk_run, r3_soft_rst;
    wire [2:0]  r3_fifo_flush, r3_rx_pop, r3_tx_push;
    wire [5:0]  r3_pipe_cfg;
    gp_cfg_bridge #(.WDR_MODE(MODE)) dut3 (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata & ~{4'h0, strip}), .mem_rdata(r3_mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(r3_reg_rdata), .irq_att(r3_irq_att),
        .cfg_addr(r3_cfg_addr), .cfg_wdata(r3_cfg_wdata), .blk_we(r3_blk_we), .pm_we(r3_pm_we), .cfg_clr(),
        .e0_wdr(), .e1_wdr(), .e2_wdr(), .bx_wdr(), .pm_wdr(),
        .run_ctrl(r3_run_ctrl), .blk_run(r3_blk_run), .soft_rst(r3_soft_rst), .fifo_flush(r3_fifo_flush),
        .rx_pop(r3_rx_pop), .tx_push(r3_tx_push), .pipe_cfg(r3_pipe_cfg),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(busy | busy_sb), .pi(pi), .bx_bo(bx_bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(e_rxsr)
    );
    // cycle monitor (values of the clock that ends at each rising edge; bridge ports only)
    reg  [3:0] prev_run = 4'd0, low_reg1 = 4'd0, last_reg1 = 4'd0;
    integer    lowlen [0:3], last_low [0:3], nlow [0:3], hi_since [0:3];
    integer    n_m1 = 0, n_m2 = 0, n_m4 = 0, n_sib = 0, n_sibchk = 0, n_seqclk = 0;
    initial for (bm = 0; bm < 4; bm = bm + 1) begin lowlen[bm] = 0; last_low[bm] = 0; nlow[bm] = 0; hi_since[bm] = 0; end
    always @(posedge clk) begin
        for (bm = 0; bm < 4; bm = bm + 1) begin
            if (soft_rst[bm] && (blk_run[bm] || prev_run[bm])) begin
                n_m1 = n_m1 + 1; $display("FAIL CB14m strobe %0d with run high at t=%0t", bm, $time);
            end
            if (sb_on && blk_run[bm] && busy_sb[bm]) begin
                n_m2 = n_m2 + 1; $display("FAIL CB14m run %0d high while busy at t=%0t", bm, $time);
            end
            if (!blk_run[bm]) begin
                if (prev_run[bm]) begin lowlen[bm] = 1; low_reg1[bm] = run_ctrl[bm]; end
                else begin lowlen[bm] = lowlen[bm] + 1; low_reg1[bm] = low_reg1[bm] & run_ctrl[bm]; end
                hi_since[bm] = 0;
            end else begin
                if (!prev_run[bm]) begin
                    last_low[bm] = lowlen[bm]; last_reg1[bm] = low_reg1[bm]; nlow[bm] = nlow[bm] + 1; hi_since[bm] = 0;
                end
                hi_since[bm] = hi_since[bm] + 1;
            end
            if (sb_on && run_ctrl[bm] && !blk_run[bm]) begin          // in a sequence, seen from the ports
                n_seqclk = n_seqclk + 1;
                if ((reg_addr == 8'h04) && !reg_rdata[bm]) n_m4 = n_m4 + 1;
                if ((mem_addr == 16'h3943) && !mem_rdata[bm]) n_m4 = n_m4 + 1;       // 0xE50 busy field
                if ((mem_addr == 16'h3943) && !mem_rdata[4 + bm]) n_m4 = n_m4 + 1;   // 0xE50 run_ctrl field
            end
        end
        prev_run = blk_run;
        if (sb_on) begin
            n_sibchk = n_sibchk + 1;
            if ((((blk_run ^ r3_blk_run) | (soft_rst ^ r3_soft_rst)) & ~req_set) != 4'd0) n_sib = n_sib + 1;
            if ({blk_we, pm_we, fifo_flush, rx_pop, tx_push, pipe_cfg, cfg_addr, cfg_wdata[31:4], run_ctrl,
                 irq_att} !== {r3_blk_we, r3_pm_we, r3_fifo_flush, r3_rx_pop, r3_tx_push, r3_pipe_cfg,
                 r3_cfg_addr, r3_cfg_wdata[31:4], r3_run_ctrl, r3_irq_att}) n_sib = n_sib + 1;
            if ((reg_addr == 8'h04) && (((reg_rdata ^ r3_reg_rdata) & {4'hF, ~req_set}) != 8'd0)) n_sib = n_sib + 1;
            if ((mem_addr == 16'h3943) && (((mem_rdata ^ r3_mem_rdata) & {4'hF, ~req_set}) != 8'd0)) n_sib = n_sib + 1;
        end
    end
    // pulse counters on the strobe / write-enable outputs
    integer n_blk [0:3];
    integer n_pm, n_sr [0:3], n_ff [0:2], n_pop [0:2], n_push [0:2];
    reg [31:0] push_data [0:2];
    always @(posedge clk) begin
        for (bi = 0; bi < 4; bi = bi + 1) begin
            if (blk_we[bi]) n_blk[bi] = n_blk[bi] + 1;
            if (soft_rst[bi]) n_sr[bi] = n_sr[bi] + 1;
        end
        for (bi = 0; bi < 3; bi = bi + 1) begin
            if (fifo_flush[bi]) n_ff[bi] = n_ff[bi] + 1;
            if (rx_pop[bi]) n_pop[bi] = n_pop[bi] + 1;
            if (tx_push[bi]) begin n_push[bi] = n_push[bi] + 1; push_data[bi] = cfg_wdata; end
        end
        if (pm_we) n_pm = n_pm + 1;
    end
    task clear_counts; begin
        for (bi = 0; bi < 4; bi = bi + 1) begin n_blk[bi] = 0; n_sr[bi] = 0; end
        for (bi = 0; bi < 3; bi = bi + 1) begin n_ff[bi] = 0; n_pop[bi] = 0; n_push[bi] = 0; end
        n_pm = 0;
    end endtask

    // ---- errors ----
    integer errors, nchk = 0;
    task fail; input [8*80-1:0] id; input [127:0] got; input [127:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end
    endtask
    task expect; input [8*80-1:0] id; input [127:0] got; input [127:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask

    // ---- host-link-like access tasks: one byte write = one-clock mem_we, then 7 idle clocks (the host link's minimum
    //      spacing at N = 1 is 8 clocks per byte) ----
    task bwr; input [15:0] a; input [7:0] b;
        begin
            mem_addr = a; mem_wdata = b; mem_we = 1'b1; tick; mem_we = 1'b0; repeat (7) tick;
        end
    endtask
    task wwr; input [11:0] wa; input [31:0] w;   // little-endian word at waddr wa
        begin
            bwr({2'b00, wa, 2'd0}, w[7:0]); bwr({2'b00, wa, 2'd1}, w[15:8]);
            bwr({2'b00, wa, 2'd2}, w[23:16]); bwr({2'b00, wa, 2'd3}, w[31:24]);
        end
    endtask
    task rwr; input [7:0] a; input [7:0] d;      // REG_WRITE: reg_we pulse, data on mem_wdata
        begin
            reg_addr = a; mem_wdata = d; reg_we = 1'b1; tick; reg_we = 1'b0; repeat (7) tick;
        end
    endtask
    task rreg; input [7:0] a; output [7:0] v; begin reg_addr = a; #1 v = reg_rdata; end endtask
    task rword; input [11:0] wa; output [31:0] w; integer l;   // read 4 bytes through mem_rdata
        begin
            for (l = 0; l < 4; l = l + 1) begin mem_addr = {2'b00, wa, l[1:0]}; #1 w[l*8 +: 8] = mem_rdata; end
        end
    endtask

    // a second bridge with every stage dropped (WDR_STAGES = 0): each block's wdr is then cfg_wdata itself
    wire [31:0] d2_cfg_wdata, d2_e0, d2_e1, d2_e2, d2_bx;
    wire [19:0] d2_pm;
    gp_cfg_bridge #(.WDR_MODE(MODE), .WDR_STAGES(5'b00000)) dut2 (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(), .irq_att(),
        .cfg_addr(), .cfg_wdata(d2_cfg_wdata), .blk_we(), .pm_we(), .cfg_clr(),
        .e0_wdr(d2_e0), .e1_wdr(d2_e1), .e2_wdr(d2_e2), .bx_wdr(d2_bx), .pm_wdr(d2_pm),
        .run_ctrl(), .blk_run(), .soft_rst(), .fifo_flush(), .rx_pop(), .tx_push(), .pipe_cfg(),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(busy), .pi(pi), .bx_bo(bx_bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(e_rxsr)
    );

    integer clkrun, k, nx, t0, c0, ntick, dec_t, i, L;
    reg [11:0] wa_t;
    reg [31:0] w, e0l, e0f, r;

    // ---- CB14 helpers: clock-exact requests ----
    task park; begin mem_addr = 16'h3943; reg_addr = 8'h04; mem_wdata = 8'h00; end endtask   // 0xE50 byte 3, REG 0x04
    task reg_pulse; input [7:0] a; input [7:0] d;       // reg_we in this clock only; returns in the next clock
        begin reg_addr = a; mem_wdata = d; reg_we = 1'b1; tick; reg_we = 1'b0; park; end
    endtask
    task e21_req; input [3:0] v;                        // 0xE21 word {.., soft_rst = v}; returns in the clock after the commit
        begin
            strip = req_set;
            bwr(16'h3884, {4'd0, v}); bwr(16'h3885, 8'd0); bwr(16'h3886, 8'd0);
            mem_addr = 16'h3887; mem_wdata = 8'd0; mem_we = 1'b1; tick; mem_we = 1'b0; park;
            strip = 4'd0;
        end
    endtask
    function integer exp_len; input integer b; input integer len;   // clocks with run low (requirement text)
        begin
            exp_len = SPEC_MIN;
            if ((b != 2) && (len + 2 > SPEC_MIN)) exp_len = len + 2;   // busy 1 from the 2nd low clock for len clocks
        end
    endfunction
    // one soft reset of running block b: path p (0 = 0xE21, 1 = REG_WRITE 0x04), stand-in busy length len, run register
    // value runv (bit b set, siblings random); a second request d2 clocks after the commit (< 0: none); a host stop of b
    // ds clocks after the commit (< 0: none)
    task seq_case; input integer b; input integer p; input integer len; input [3:0] runv; input integer d2;
        input integer ds;
        integer t, sr0, nl0, kx;
        reg [3:0] rv;
        reg [7:0] rb8;
        begin
            sb_len[b] = len; rv = runv;
            rwr(8'h03, {4'd0, rv}); park;
            sr0 = n_sr[b]; nl0 = nlow[b]; kx = exp_len(b, len);
            req_set = 4'd1 << b;
            if (p == 0) e21_req(4'd1 << b);
            else begin strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0; end
            for (t = 1; t <= 120; t = t + 1) begin
                if (t == 1) expect("CB14 seq: clock after the commit: run output low, no strobe yet",
                                   {b[3:0], p[3:0], blk_run[b], soft_rst[b], reg_rdata[b]}, {b[3:0], p[3:0], 3'b001});
                if (t == 2) expect("CB14 seq: strobe after one full clock with run low",
                                   {b[3:0], p[3:0], blk_run[b], soft_rst[b]}, {b[3:0], p[3:0], 2'b01});
                if (t == 3) expect("CB14 seq: one-clock strobe", {b[3:0], p[3:0], soft_rst[b]}, {b[3:0], p[3:0], 1'b0});
                if (t == d2) begin strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0; end
                else if (t == ds) begin rv = rv & ~(4'd1 << b); reg_pulse(8'h03, {4'd0, rv}); end
                else tick;
            end
            expect("CB14 seq: exactly one strobe", {b[3:0], p[3:0], n_sr[b] - sr0}, {b[3:0], p[3:0], 32'd1});
            if (ds < 0) begin
                expect("CB14 seq: one low period", {b[3:0], p[3:0], nlow[b] - nl0}, {b[3:0], p[3:0], 32'd1});
                expect("CB14 seq: run low max(4, busy end) clocks", {b[3:0], len[7:0], last_low[b]},
                       {b[3:0], len[7:0], kx});
                expect("CB14 seq: run_ctrl register 1 throughout", {b[3:0], last_reg1[b]}, {b[3:0], 1'b1});
                expect("CB14 seq: block runs again from a cleared state", {b[3:0], blk_run[b], rcnt[b]},
                       {b[3:0], 1'b1, hi_since[b][15:0]});
            end else begin
                expect("CB14 seq: host stop wins, block ends stopped", {b[3:0], ds[7:0], nlow[b] - nl0, blk_run[b],
                       run_ctrl[b]}, {b[3:0], ds[7:0], 32'd0, 2'b00});
            end
            rreg(8'h04, rb8);
            expect("CB14 seq: busy read-back 0 after the sequence", {b[3:0], rb8[b]}, {b[3:0], 1'b0});
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
    endtask
    // ---- CB16 helpers; expected values from the host rule for soft resets and
    //      the sequencer description: run low for max(4, busy end) clocks, a request during a sequence absorbed ----
    // B: running block b, request, host stop in clock ds after the commit, host restart in clock dr (ds < dr, both inside
    //    the sequence): run output low for the whole sequence (until busy has fallen), one strobe, block runs at the end
    task cb16_b; input integer b; input integer len; input integer ds; input integer dr;
        integer t, sr0, nl0, kx;
        begin
            sb_len[b] = len; kx = exp_len(b, len);
            rwr(8'h03, 8'd1 << b); park;
            sr0 = n_sr[b]; nl0 = nlow[b];
            req_set = 4'd1 << b; strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0;
            for (t = 1; t <= kx + 20; t = t + 1) begin
                if (t == ds)      reg_pulse(8'h03, 8'd0);
                else if (t == dr) reg_pulse(8'h03, 8'd1 << b);
                else              tick;
            end
            expect("CB16 B stop + restart in a sequence: one low period of max(4, busy end) clocks",
                   {b[3:0], len[7:0], ds[7:0], dr[7:0], nlow[b] - nl0, last_low[b]},
                   {b[3:0], len[7:0], ds[7:0], dr[7:0], 32'd1, kx});
            expect("CB16 B stop + restart in a sequence: one strobe, block runs at the end",
                   {b[3:0], len[7:0], ds[7:0], dr[7:0], n_sr[b] - sr0, blk_run[b], run_ctrl[b]},
                   {b[3:0], len[7:0], ds[7:0], dr[7:0], 32'd1, 2'b11});
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
    endtask
    // C: running block b, a second request in the release clock (late = 0: absorbed) or one clock later (late = 1: a new
    //    sequence; run output high for exactly that one clock between the two)
    task cb16_c; input integer b; input integer len; input integer late;
        integer t, sr0, nl0, kx, d2;
        reg r1, r2;
        begin
            sb_len[b] = len; kx = exp_len(b, len); d2 = kx + late;
            rwr(8'h03, 8'd1 << b); park;
            sr0 = n_sr[b]; nl0 = nlow[b];
            req_set = 4'd1 << b; strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0;
            r1 = 1'bx; r2 = 1'bx;
            for (t = 1; t <= 2 * kx + 30; t = t + 1) begin
                if (t == kx + 1) r1 = blk_run[b];
                if (t == kx + 2) r2 = blk_run[b];
                if (t == d2) begin strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0; end
                else tick;
            end
            if (late == 0) begin
                expect("CB16 C request in the release clock: absorbed (1 strobe, 1 low period)",
                       {b[3:0], len[7:0], n_sr[b] - sr0, nlow[b] - nl0, last_low[b], r1, r2, blk_run[b]},
                       {b[3:0], len[7:0], 32'd1, 32'd1, kx, 3'b111});
            end else begin
                expect("CB16 C request 1 clock after the release: new sequence (2 strobes, 1 high clock)",
                       {b[3:0], len[7:0], n_sr[b] - sr0, nlow[b] - nl0, last_low[b], r1, r2, blk_run[b]},
                       {b[3:0], len[7:0], 32'd2, 32'd2, kx, 3'b101});
            end
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
    endtask
    // E: busy stuck at 1 holds a running block in its sequence, also across a host stop + start, until busy falls
    task cb16_e; input integer b;
        integer sr0, nl0;
        reg r1, r2;
        begin
            sb_len[b] = 7'd0;
            rwr(8'h03, 8'd1 << b); park;
            sr0 = n_sr[b]; nl0 = nlow[b];
            req_set = 4'd1 << b; strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0;
            busy[b] = 1'b1;                                   // stuck from the first clock of the sequence
            repeat (500) tick;
            expect("CB16 E busy stuck at 1: run output still low after 500 clocks",
                   {b[3:0], nlow[b] - nl0, blk_run[b]}, {b[3:0], 32'd0, 1'b0});
            reg_pulse(8'h03, 8'd0); repeat (5) tick; reg_pulse(8'h03, 8'd1 << b); repeat (20) tick;
            expect("CB16 E busy stuck at 1: a host stop + start does not release the block",
                   {b[3:0], nlow[b] - nl0, blk_run[b], run_ctrl[b]}, {b[3:0], 32'd0, 2'b01});
            busy[b] = 1'b0;                                   // busy falls in this clock
            r1 = blk_run[b]; tick; r2 = blk_run[b];
            expect("CB16 E busy falls: released in the next clock, one strobe in all",
                   {b[3:0], r1, r2, n_sr[b] - sr0}, {b[3:0], 2'b01, 32'd1});
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
    endtask
    // RB: running block b, request, host stop in clock ds (stays stopped): the busy read-back (0xE50 byte 3 and REG 0x04)
    //     is 1 in every clock of the sequence, also in the clocks after the stop in which busy itself is 0, and 0 after it
    task cb16_rb; input integer b; input integer len; input integer ds;
        integer t, kx, nbad;
        begin
            sb_len[b] = len; kx = exp_len(b, len); nbad = 0;
            rwr(8'h03, 8'd1 << b); park;
            req_set = 4'd1 << b; strip = req_set; reg_pulse(8'h04, 8'd1 << b); strip = 4'd0;
            for (t = 1; t <= kx + 10; t = t + 1) begin
                #1;                                           // after park: let the read mux settle
                if (mem_rdata[b] !== (t <= kx)) nbad = nbad + 1;                          // 0xE50 byte 3 busy field
                if ((reg_addr == 8'h04) && (reg_rdata[b] !== (t <= kx))) nbad = nbad + 1;  // REG 0x04
                if (t == ds) reg_pulse(8'h03, 8'd0);
                else         tick;
            end
            expect("CB16 RB busy read-back 1 in each sequence clock after a host stop, 0 after",
                   {b[3:0], len[7:0], ds[7:0], nbad}, {b[3:0], len[7:0], ds[7:0], 32'd0});
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
    endtask
    reg [7:0]  b;
    always @(posedge clk) ntick = ntick + 1;

    initial begin
        errors = 0; ntick = 0; clear_counts;
`ifdef CLKRUN
        clkrun = 1;
`else
        clkrun = 0;
`endif
        $display("tb_cfg_bridge: WDR_MODE=%0d, clock %0s during reset", MODE, clkrun ? "running" : "stopped");

        // ---- CB1 power-on: async-reset outputs are safe with the clock stopped; one clock clears every latch word ----
        #1 rst_n = 1'b0; clk = 1'b0;
        if (clkrun) begin repeat (3) tick; end else begin #30; end
        expect("CB1 run_ctrl 0 during reset", run_ctrl, 4'd0);
        expect("CB1 cfg_clr 1 during reset", cfg_clr, 1'b1);
        expect("CB1 no write enable during reset", {blk_we, pm_we}, 5'd0);
        expect("CB1 no strobe during reset", {soft_rst, fifo_flush, rx_pop, tx_push}, 13'd0);
        expect("CB1 pipe_cfg resets to 0", pipe_cfg, 6'd0);
        expect("CB1 staged data 0 during reset", {e0_wdr, e1_wdr, e2_wdr, bx_wdr, pm_wdr} == 148'd0, 1'b1);
        nx = 0;
        for (k = 0; k < 128; k = k + 1) if (lat_q[k] === 1'bx) nx = nx + 1;
        $display("INFO CB1 unknown stand-in latch bits before the first clock: %0d of 128", nx);
        if (!clkrun) expect("CB1 stand-in latches start unknown", nx, 128);
        #3 rst_n = 1'b1; #2;
        expect("CB1 cfg_clr high until the first clock edge", cfg_clr, 1'b1);
        tick;
        expect("CB1 cfg_clr low after the first clock", cfg_clr, 1'b0);
        expect("CB1 E0 latch word 0", lat_q[31:0], 32'd0);
        expect("CB1 E1 latch word 0", lat_q[63:32], 32'd0);
        expect("CB1 E2 latch word 0", lat_q[95:64], 32'd0);
        expect("CB1 bx latch word 0", lat_q[127:96], 32'd0);
        expect("CB1 pinmat latch word 0", pm_q, 20'd0);
        expect("CB1 bypass word 0 after the sweep (stored inverted: every input bypasses the filter)", pmb_q, 14'd0);
        expect("CB1 flop words 0", ff_q == 128'd0, 1'b1);
        expect("CB1 irq_att 0 after reset with all TX FIFOs empty (irq_mask resets to 0)", irq_att, 1'b0);
        rreg(8'h02, b); expect("CB1 REG 0x02 irq_mask reads 0 after reset", b, 8'h00);
        rreg(8'h03, b); expect("CB1 REG 0x03 run_ctrl reads 0 after reset", b, 8'h00);
        repeat (4) tick;

        // ---- CB2 word assembly (little-endian, byte 3 commits) and block decode ----
        clear_counts;
        wwr(12'h010, 32'h11223344);
        expect("CB2 E0 latch word", lat_q[31:0], 32'h11223344);
        expect("CB2 one commit to E0", n_blk[0], 1);
        wwr(12'h011, 32'h55667788);
        expect("CB2 E0 flop word", ff_q[31:0], 32'h55667788);
        expect("CB2 E0 latch word kept", lat_q[31:0], 32'h11223344);
        wwr(12'h012, 32'hFFFFFFFF);
        expect("CB2 other E0 offset leaves both words", {lat_q[31:0], ff_q[31:0]}, {32'h11223344, 32'h55667788});
        wwr(12'h410, 32'hA1A2A3A4);
        expect("CB2 E1 latch word", lat_q[63:32], 32'hA1A2A3A4);
        wwr(12'h810, 32'hB1B2B3B4);
        expect("CB2 E2 latch word", lat_q[95:64], 32'hB1B2B3B4);
        wwr(12'hC10, 32'hC1C2C3C4);
        expect("CB2 bx latch word", lat_q[127:96], 32'hC1C2C3C4);
        wwr(12'hE00, 32'hFFF5A5A5);
        expect("CB2 pinmat latch word (20 bits)", pm_q, 20'h5A5A5);
        expect("CB2 commit counts E0,E1,E2,bx", {n_blk[0][7:0], n_blk[1][7:0], n_blk[2][7:0], n_blk[3][7:0]},
               {8'd3, 8'd1, 8'd1, 8'd1});
        expect("CB2 one pinmat commit", n_pm, 1);
        expect("CB2 dropped stage: e0_wdr is cfg_wdata", d2_e0, d2_cfg_wdata);
        expect("CB2 dropped stage: bx_wdr is cfg_wdata", d2_bx, d2_cfg_wdata);
        expect("CB2 dropped stage: pm_wdr is cfg_wdata[19:0]", d2_pm, d2_cfg_wdata[19:0]);

        // ---- CB10 partial words: lanes 0..2 are staged, lane 3 commits with whatever is staged ----
        clear_counts;
        bwr(16'h0040, 8'hAA); bwr(16'h0041, 8'hBB); bwr(16'h0042, 8'hCC);
        expect("CB10 no commit without byte 3", n_blk[0], 0);
        bwr(16'h0043, 8'hDD);
        expect("CB10 commit on byte 3", lat_q[31:0], 32'hDDCCBBAA);
        bwr(16'h0043, 8'hEE);
        expect("CB10 lone byte 3 reuses staged lanes", lat_q[31:0], 32'hEECCBBAA);

        // ---- CB15 a committed word is consumed before the next word's lanes arrive: at the fastest byte spacing (8 clocks) the
        //      lanes 0..2 of the next word do not disturb the latch word, the flop word or the TX push data of the commit before ----
        clear_counts;
        wwr(12'h010, 32'h13572468);                                // the E0 latch word of the stand-in
        bwr(16'h0050, 8'hF0); bwr(16'h0051, 8'hF1); bwr(16'h0052, 8'hF2);
        expect("CB15 E0 latch word kept while the next word's lanes arrive", lat_q[31:0], 32'h13572468);
        expect("CB15 one E0 write only", n_blk[0], 1);
        wwr(12'hE30, 32'hA5C3_5A3C);                               // TX push 0
        bwr(16'h3A00, 8'h11); bwr(16'h3A01, 8'h22); bwr(16'h3A02, 8'h33);
        expect("CB15 TX push data of the push before the lanes", push_data[0], 32'hA5C35A3C);
        expect("CB15 E0 latch word still kept", lat_q[31:0], 32'h13572468);
        bwr(16'h3A03, 8'h44);                                      // byte 3 commits (waddr 0xE80: no block, no strobe)
        expect("CB15 the lanes written one by one form the word", cfg_wdata, 32'h44332211);
        expect("CB15 E0 latch word still kept after that commit", lat_q[31:0], 32'h13572468);
        wwr(12'h010, 32'hEECCBBAA);                                // back to the word CB9 expects

        // ---- CB9 byte addresses with mem_addr[15:14] != 0 are ignored ----
        clear_counts;
        bwr(16'h4040, 8'h01); bwr(16'h4041, 8'h02); bwr(16'h4042, 8'h03); bwr(16'h4043, 8'h04);
        bwr(16'hF888, 8'h01); bwr(16'hF889, 8'h00); bwr(16'hF88A, 8'h00); bwr(16'hF88B, 8'h00);
        expect("CB9 no commit above 0x3FFF", n_blk[0] + n_blk[1] + n_blk[2] + n_blk[3] + n_pm, 0);
        expect("CB9 E0 word unchanged", lat_q[31:0], 32'hEECCBBAA);
        expect("CB9 byte writes above 0x3FFF do not touch the command word", cfg_wdata, 32'hEECCBBAA);
        expect("CB9 run_ctrl untouched by 0xF888 (alias of 0xE22 if bits 15:14 were dropped)", run_ctrl, 4'd0);

        // ---- CB3 one run_ctrl, three write paths, two read paths ----
        wwr(12'hE22, 32'hFFFFFFF5);
        expect("CB3 0xE22 write -> run_ctrl", run_ctrl, 4'h5);
        rreg(8'h03, b); expect("CB3 REG_READ 0x03 after 0xE22", b, 8'h05);
        rword(12'hE50, w); expect("CB3 0xE50[31:28] after 0xE22", w[31:28], 4'h5);
        rwr(8'h03, 8'h0A);
        expect("CB3 REG_WRITE 0x03 -> run_ctrl", run_ctrl, 4'hA);
        rreg(8'h03, b); expect("CB3 REG_READ 0x03 after REG_WRITE", b, 8'h0A);
        rword(12'hE50, w); expect("CB3 0xE50[31:28] after REG_WRITE", w[31:28], 4'hA);
        clear_counts;
        wwr(12'h24C, 32'h00000001);                       // E0 alias, set
        expect("CB3 (E0,0x24C)=1 -> run_ctrl[0]", run_ctrl, 4'hB);
        wwr(12'h64C, 32'hFFFFFFFE);                       // E1 alias, clear (only bit 0 counts)
        expect("CB3 (E1,0x24C)=0 -> run_ctrl[1]", run_ctrl, 4'h9);
        wwr(12'hA4C, 32'h00000001);                       // E2 alias, set
        expect("CB3 (E2,0x24C)=1 -> run_ctrl[2]", run_ctrl, 4'hD);
        rreg(8'h03, b); expect("CB3 REG_READ 0x03 after aliases", b, 8'h0D);
        rword(12'hE50, w); expect("CB3 0xE50[31:28] after aliases", w[31:28], 4'hD);
        expect("CB3 alias writes never reach an engine config port", n_blk[0] + n_blk[1] + n_blk[2] + n_blk[3], 0);
        rwr(8'h03, 8'hF3);
        expect("CB3 REG_WRITE 0x03 takes bits 3:0 only", run_ctrl, 4'h3);
        rwr(8'h03, 8'h00);

        // ---- CB4 static write gating by !run_ctrl[b] and sibling isolation ----
        rwr(8'h03, 8'h01);                                // E0 runs
        e0l = lat_q[31:0]; e0f = ff_q[31:0];
        t0 = ntick; c0 = rcnt[0];
        clear_counts;
        wwr(12'h010, 32'h0BAD0BAD); wwr(12'h011, 32'h0BAD0BAD);
        expect("CB4 write to running E0: no write enable", n_blk[0], 0);
        expect("CB4 write to running E0: latch word unchanged", lat_q[31:0], e0l);
        expect("CB4 write to running E0: flop word unchanged", ff_q[31:0], e0f);
        wwr(12'h410, 32'h5EB11A60);                      // stopped sibling E1: written
        wwr(12'h411, 32'h5EB11A61);
        expect("CB4 write to stopped E1 lands (latch)", lat_q[63:32], 32'h5EB11A60);
        expect("CB4 write to stopped E1 lands (flop)", ff_q[63:32], 32'h5EB11A61);
        wwr(12'hE21, 32'h00000002);                       // soft reset E1 while E0 runs
        rwr(8'h04, 8'h0C);                                // soft reset E2 and bx through REG_WRITE 0x04
        wwr(12'hC10, 32'h00C0FFEE);                       // stopped bx: written
        expect("CB4 soft_rst pulses E0,E1,E2,bx", {n_sr[0][3:0], n_sr[1][3:0], n_sr[2][3:0], n_sr[3][3:0]},
               {4'd0, 4'd1, 4'd1, 4'd1});
        expect("CB4 E0 still running", run_ctrl[0], 1'b1);
        expect("CB4 E0 counter never interrupted", rcnt[0] - c0, ntick - t0);
        expect("CB4 E0 words untouched by sibling traffic", {lat_q[31:0], ff_q[31:0]}, {e0l, e0f});
        expect("CB4 bx written while stopped", lat_q[127:96], 32'h00C0FFEE);
        rwr(8'h03, 8'h08);                                // bx runs, engines stopped
        clear_counts;
        wwr(12'hC10, 32'h0BAD0BAD);
        expect("CB4 write to running bx: no write enable", n_blk[3], 0);
        expect("CB4 write to running bx: word unchanged", lat_q[127:96], 32'h00C0FFEE);
        wwr(12'h010, 32'h600D0E00);
        expect("CB4 stopped E0 written while bx runs", lat_q[31:0], 32'h600D0E00);
        rwr(8'h03, 8'h0F);                                // everything runs: pin matrix words are not gated
        wwr(12'hE00, 32'h000ABCDE);
        expect("CB4 pin matrix written while all blocks run", pm_q, 20'hABCDE);
        rwr(8'h03, 8'h00);

        // ---- CB5 strobes are one-clock pulses; pipe_cfg persists ----
        clear_counts;
        wwr(12'hE21, {10'd0, 6'h2D, 1'b0, 3'b101, 1'b0, 3'b011, 4'd0, 4'b1001});
        expect("CB5 soft_rst pulses", {n_sr[3][3:0], n_sr[2][3:0], n_sr[1][3:0], n_sr[0][3:0]}, 16'h1001);
        expect("CB5 fifo_flush pulses", {n_ff[2][3:0], n_ff[1][3:0], n_ff[0][3:0]}, 12'h011);
        expect("CB5 rx_pop pulses", {n_pop[2][3:0], n_pop[1][3:0], n_pop[0][3:0]}, 12'h101);
        expect("CB5 pipe_cfg written", pipe_cfg, 6'h2D);
        expect("CB5 strobes idle afterwards", {soft_rst, fifo_flush, rx_pop}, 10'd0);
        clear_counts;
        rwr(8'h05, 8'hFA);
        expect("CB5 REG_WRITE 0x05 pops rx1 only", {n_pop[2][3:0], n_pop[1][3:0], n_pop[0][3:0]}, 12'h010);
        expect("CB5 pipe_cfg kept", pipe_cfg, 6'h2D);
        rwr(8'h04, 8'h06);
        expect("CB5 REG_WRITE 0x04 soft resets E1,E2", {n_sr[3][3:0], n_sr[2][3:0], n_sr[1][3:0], n_sr[0][3:0]},
               16'h0110);
        clear_counts;
        wwr(12'hE30, 32'h0000E030); wwr(12'hE31, 32'hCAFEF00D); wwr(12'hE32, 32'h0000E032); wwr(12'hE33, 32'h0000E033);
        expect("CB5 one TX push each, none for 0xE33", {n_push[2][3:0], n_push[1][3:0], n_push[0][3:0]}, 12'h111);
        expect("CB5 TX push data E0", push_data[0], 32'h0000E030);
        expect("CB5 TX push data E1", push_data[1], 32'hCAFEF00D);
        expect("CB5 TX push data E2", push_data[2], 32'h0000E032);
        expect("CB5 TX push data held after the push", cfg_wdata, 32'h0000E033);

        // ---- CB6 glitch-filter bypass word: a pin-matrix write (pm_we, cfg_addr 0x20) whose data bits 13:0 are staged inverted ----
        clear_counts;
        wwr(12'hE20, 32'hFFFF1234);
        expect("CB6 0xE20 is one pin-matrix write", n_pm, 1);
        expect("CB6 0xE20 cfg_addr", cfg_addr, 10'h220);
        expect("CB6 0xE20 stored inverted (filter-enable word)", pmb_q, 14'h2DCB);
        wwr(12'hE00, 32'hFFFF1234);
        expect("CB6 0xE00 data not inverted", pm_q[13:0], 14'h1234);
        expect("CB6 0xE00 does not touch the bypass word", pmb_q, 14'h2DCB);
        wwr(12'hE20, 32'h00000000);
        expect("CB6 0xE20 all filters on: stored all ones", pmb_q, 14'h3FFF);
        wwr(12'hE20, 32'h00003FFF);
        expect("CB6 0xE20 all bypass: stored 0", pmb_q, 14'h0000);

        // ---- CB7 readback through mem_rdata and reg_rdata ----
        rwr(8'h03, 8'h06);
        rx_head = {32'hC2C2C2C2, 32'hB1B1B1B1, 32'hA0A0A0A0};
        tx_cnt = {3'd2, 3'd1, 3'd4}; rx_cnt = {3'd0, 3'd3, 3'd1};
        rx_ovf = 3'b010; tx_ovf = 3'b100; busy = 4'b1010; tx_full = 3'b001; tx_empty = 3'b100;
        pi = 14'h2A5C; bx_bo = 8'h9E; e_lfsr = {16'hC0DE, 16'hBEEF, 16'h1234};
        e_flag0 = 3'b101; e_fail = 3'b011;
        e_rxsr = {32'h33333333, 32'h22222222, 32'h11111111};
        rword(12'hE40, w); expect("CB7 0xE40 RX0 head", w, 32'hA0A0A0A0);
        rword(12'hE41, w); expect("CB7 0xE41 RX1 head", w, 32'hB1B1B1B1);
        rword(12'hE42, w); expect("CB7 0xE42 RX2 head", w, 32'hC2C2C2C2);
        rword(12'hE50, w);
        // 0xE50 layout (no count crosses a byte):
        // byte e = {rx_ovf[e], tx_ovf[e], rx_cnt[e], tx_cnt[e]} for e = 0..2, byte 3 = {run_ctrl, busy}
        expect("CB7 0xE50 status word", w, {4'h6, 4'hA, 1'b0, 1'b1, 3'd0, 3'd2, 1'b1, 1'b0, 3'd3, 3'd1, 1'b0, 1'b0, 3'd1, 3'd4});
        rword(12'hE51, w); expect("CB7 0xE51 pins and bo", w, {2'b00, 14'h2A5C, 8'h00, 8'h9E});
        rword(12'hE52, w); expect("CB7 0xE52 E0 lfsr/flag/fail", w, {14'd0, 1'b1, 1'b1, 16'h1234});
        rword(12'hE53, w); expect("CB7 0xE53 E1 lfsr/flag/fail", w, {14'd0, 1'b1, 1'b0, 16'hBEEF});
        rword(12'hE54, w); expect("CB7 0xE54 E2 lfsr/flag/fail", w, {14'd0, 1'b0, 1'b1, 16'hC0DE});
        rword(12'hE55, w); expect("CB7 0xE55 E0 rx_sr", w, 32'h11111111);
        rword(12'hE56, w); expect("CB7 0xE56 E1 rx_sr", w, 32'h22222222);
        rword(12'hE57, w); expect("CB7 0xE57 E2 rx_sr", w, 32'h33333333);
        for (k = 12'hE43; k <= 12'hE4F; k = k + 1) begin
            rword(k[11:0], w); expect("CB7 unmapped 0xE43..0xE4F reads 0", w, 32'd0);
        end
        rword(12'hE58, w); expect("CB7 0xE58 reads 0", w, 32'd0);
        rword(12'h010, w); expect("CB7 config words are write-only (0)", w, 32'd0);
        rword(12'hE22, w); expect("CB7 0xE22 is write-only (0)", w, 32'd0);
        mem_addr = 16'h7940; #1 expect("CB7 0x7940 (bits 15:14 set) reads 0", mem_rdata, 8'h00);
        rwr(8'h02, 8'h5A);
        rreg(8'h02, b); expect("CB7 REG 0x02 irq_mask", b, 8'h5A);
        rreg(8'h03, b); expect("CB7 REG 0x03 run_ctrl", b, 8'h06);
        rreg(8'h04, b); expect("CB7 REG 0x04 busy_vec", b, 8'h0A);
        rreg(8'h05, b); expect("CB7 REG 0x05 fifo_stat {rx_nonempty,tx_full}", b, {2'b00, 3'b011, 3'b001});
        rreg(8'h06, b); expect("CB7 REG 0x06 bx_bo", b, 8'h9E);
        rreg(8'h07, b); expect("CB7 REG 0x07 ovf {tx_ovf,rx_ovf}", b, {2'b00, 3'b100, 3'b010});
        rreg(8'h08, b); expect("CB7 REG 0x08 not bridged (0)", b, 8'h00);
        rwr(8'h06, 8'hFF); rwr(8'h07, 8'hFF);             // read-only registers: writes change nothing
        rreg(8'h06, b); expect("CB7 REG 0x06 read-only", b, 8'h9E);
        rreg(8'h02, b); expect("CB7 irq_mask kept", b, 8'h5A);

        // ---- CB8 HOST_IRQ attention: irq_mask & {any flag0, any ovf, tx_empty[2:0], rx_nonempty[2:0]} ----
        rwr(8'h02, 8'h00); #1 expect("CB8 mask 0: no attention", irq_att, 1'b0);
        rwr(8'h02, 8'h01); #1 expect("CB8 rx0 non-empty", irq_att, 1'b1);
        rwr(8'h02, 8'h04); #1 expect("CB8 rx2 empty", irq_att, 1'b0);
        rwr(8'h02, 8'h20); #1 expect("CB8 tx2 empty", irq_att, 1'b1);
        rwr(8'h02, 8'h08); #1 expect("CB8 tx0 not empty", irq_att, 1'b0);
        rwr(8'h02, 8'h40); #1 expect("CB8 overflow", irq_att, 1'b1);
        rx_ovf = 3'd0; tx_ovf = 3'd0; #1 expect("CB8 no overflow", irq_att, 1'b0);
        rwr(8'h02, 8'h80); #1 expect("CB8 flag0", irq_att, 1'b1);
        e_flag0 = 3'd0; #1 expect("CB8 no flag0", irq_att, 1'b0);
        rwr(8'h02, 8'h00);

        // ---- CB11 decode boundaries (address map): which write enable a word commit fires, and the cfg_addr it carries ----
        rwr(8'h03, 8'h00);
        for (k = 0; k < 22; k = k + 1) begin
            case (k)
                0:  begin wa_t = 12'h000; dec_t = 0; end      // first E0 word
                1:  begin wa_t = 12'h3FF; dec_t = 0; end      // last E0 word
                2:  begin wa_t = 12'h400; dec_t = 1; end
                3:  begin wa_t = 12'h7FF; dec_t = 1; end
                4:  begin wa_t = 12'h800; dec_t = 2; end
                5:  begin wa_t = 12'hBFF; dec_t = 2; end      // last E2 word
                6:  begin wa_t = 12'hC00; dec_t = 3; end      // first bx_block word
                7:  begin wa_t = 12'hDFF; dec_t = 3; end      // last bx_block word
                8:  begin wa_t = 12'hE00; dec_t = 4; end      // first pin-matrix word
                9:  begin wa_t = 12'hE0F; dec_t = 4; end
                10: begin wa_t = 12'hE10; dec_t = 4; end      // first output-pad word
                11: begin wa_t = 12'hE17; dec_t = 4; end
                12: begin wa_t = 12'hE18; dec_t = 4; end
                13: begin wa_t = 12'hE1D; dec_t = 4; end      // last output-pad word
                14: begin wa_t = 12'hE1E; dec_t = 4; end
                15: begin wa_t = 12'hE1F; dec_t = 4; end      // last word of the pin-matrix range
                16: begin wa_t = 12'hE20; dec_t = 4; end      // glitch-filter bypass word: a pin-matrix write
                17: begin wa_t = 12'hE30; dec_t = 5; end      // TX push E0: no write enable
                18: begin wa_t = 12'hE3F; dec_t = 5; end
                19: begin wa_t = 12'hE40; dec_t = 5; end
                20: begin wa_t = 12'hE4C; dec_t = 5; end      // [9:0] = 0x24C but not an engine: no alias
                default: begin wa_t = 12'hFFF; dec_t = 5; end
            endcase
            clear_counts;
            if (wa_t == 12'hE20) w = 32'h00003FFF; else w = 32'hFFFFFFFF;
            wwr(wa_t, w);
            expect("CB11 boundary: {waddr, E0, E1, E2, bx, pm} write enables",
                   {wa_t, n_blk[0][3:0], n_blk[1][3:0], n_blk[2][3:0], n_blk[3][3:0], n_pm[3:0]},
                   {wa_t, (dec_t == 0) ? 4'd1 : 4'd0, (dec_t == 1) ? 4'd1 : 4'd0, (dec_t == 2) ? 4'd1 : 4'd0,
                    (dec_t == 3) ? 4'd1 : 4'd0, (dec_t == 4) ? 4'd1 : 4'd0});
            if (dec_t < 5) expect("CB11 boundary: cfg_addr = waddr[9:0]", {wa_t, cfg_addr}, {wa_t, wa_t[9:0]});
            expect("CB11 boundary: run_ctrl untouched", {wa_t, run_ctrl}, {wa_t, 4'd0});
        end

        // ---- CB12 a single 1 walked through REG_WRITE 0x03, 0x04, 0x05 ----
        for (k = 0; k < 8; k = k + 1) begin
            rwr(8'h03, 8'd1 << k);
            expect("CB12 REG_WRITE 0x03 walking 1 -> run_ctrl", {k[7:0], run_ctrl}, {k[7:0], 4'hF & (4'd1 << k)});
            rreg(8'h03, b); expect("CB12 REG_READ 0x03 walking 1", {k[7:0], b}, {k[7:0], 8'h0F & (8'd1 << k)});
        end
        rwr(8'h03, 8'h00);
        for (k = 0; k < 8; k = k + 1) begin
            clear_counts;
            rwr(8'h04, 8'd1 << k);
            expect("CB12 REG_WRITE 0x04 walking 1 -> soft_rst pulses {bx, E2, E1, E0}",
                   {k[7:0], n_sr[3][3:0], n_sr[2][3:0], n_sr[1][3:0], n_sr[0][3:0]},
                   {k[7:0], (k == 3) ? 4'd1 : 4'd0, (k == 2) ? 4'd1 : 4'd0, (k == 1) ? 4'd1 : 4'd0, (k == 0) ? 4'd1 : 4'd0});
            expect("CB12 REG_WRITE 0x04 walking 1: no pop, flush, push", {k[7:0], n_pop[0] + n_pop[1] + n_pop[2] +
                   n_ff[0] + n_ff[1] + n_ff[2] + n_push[0] + n_push[1] + n_push[2]}, {k[7:0], 32'd0});
        end
        for (k = 0; k < 8; k = k + 1) begin
            clear_counts;
            rwr(8'h05, 8'd1 << k);
            expect("CB12 REG_WRITE 0x05 walking 1 -> rx_pop pulses {2, 1, 0}",
                   {k[7:0], n_pop[2][3:0], n_pop[1][3:0], n_pop[0][3:0]},
                   {k[7:0], (k == 2) ? 4'd1 : 4'd0, (k == 1) ? 4'd1 : 4'd0, (k == 0) ? 4'd1 : 4'd0});
            expect("CB12 REG_WRITE 0x05 walking 1: no soft reset, flush, push", {k[7:0], n_sr[0] + n_sr[1] + n_sr[2] +
                   n_sr[3] + n_ff[0] + n_ff[1] + n_ff[2] + n_push[0] + n_push[1] + n_push[2]}, {k[7:0], 32'd0});
        end
        for (k = 0; k < 8; k = k + 1) begin
            rwr(8'h02, 8'd1 << k);
            rreg(8'h02, b); expect("CB12 REG 0x02 irq_mask walking 1", {k[7:0], b}, {k[7:0], 8'd1 << k});
        end
        rwr(8'h02, 8'h00);

        // ---- CB13 run_ctrl alias only at engine offset 0x24C: neighbouring and other-page offsets are config words ----
        rwr(8'h03, 8'h00);
        for (k = 0; k < 15; k = k + 1) begin
            case (k)
                0:  wa_t = 12'h04C;  1:  wa_t = 12'h14C;  2:  wa_t = 12'h34C;
                3:  wa_t = 12'h44C;  4:  wa_t = 12'h54C;  5:  wa_t = 12'h74C;
                6:  wa_t = 12'h84C;  7:  wa_t = 12'h94C;  8:  wa_t = 12'hB4C;
                9:  wa_t = 12'h248;  10: wa_t = 12'h24D;  11: wa_t = 12'h24E;
                12: wa_t = 12'h24F;  13: wa_t = 12'h64D;  default: wa_t = 12'hA0C;
            endcase
            clear_counts;
            wwr(wa_t, 32'hFFFFFFFF);
            expect("CB13 not the alias: run_ctrl unchanged", {wa_t, run_ctrl}, {wa_t, 4'd0});
            expect("CB13 not the alias: one write enable to its engine",
                   {wa_t, n_blk[0][3:0], n_blk[1][3:0], n_blk[2][3:0], n_blk[3][3:0]},
                   {wa_t, (wa_t[11:10] == 2'd0) ? 4'd1 : 4'd0, (wa_t[11:10] == 2'd1) ? 4'd1 : 4'd0,
                    (wa_t[11:10] == 2'd2) ? 4'd1 : 4'd0, 4'd0});
            expect("CB13 not the alias: cfg_addr = offset", {wa_t, cfg_addr}, {wa_t, wa_t[9:0]});
        end

        // ---- CB14 soft reset: a request outside a sequence takes effect. Stopped block: one strobe in the
        //      cycle after the commit. Running block: run output low, strobe after one full clock low, run low >= 4 clocks and
        //      then until busy = 0; register bit stays 1, busy read-back 1 throughout, siblings untouched ----
        rwr(8'h03, 8'h00); repeat (80) tick;
        for (k = 0; k < 4; k = k + 1) sb_len[k] = 7'd0;
        busy = 4'd0; park;
        sb_on = 1'b1;
        for (k = 0; k < 4; k = k + 1) begin               // S1 stopped block, both paths
            for (i = 0; i < 2; i = i + 1) begin
                c0 = n_sr[k]; nx = nlow[k];
                if (i == 0) e21_req(4'd1 << k); else reg_pulse(8'h04, 8'd1 << k);
                expect("CB14 S1 stopped block: strobe in the cycle after the commit", {k[3:0], i[3:0], soft_rst},
                       {k[3:0], i[3:0], 4'd1 << k});
                tick;
                expect("CB14 S1 stopped block: one-clock strobe", {k[3:0], i[3:0], soft_rst}, {k[3:0], i[3:0], 4'd0});
                repeat (10) tick;
                expect("CB14 S1 stopped block: one strobe, run output stays 0", {k[3:0], i[3:0], n_sr[k] - c0,
                       nlow[k] - nx, blk_run}, {k[3:0], i[3:0], 32'd1, 32'd0, 4'd0});
            end
        end
        for (k = 0; k < 4; k = k + 1) begin               // S2 running block, both paths, random busy, random siblings
            for (i = 0; i < 6; i = i + 1) begin
                r = $random;
                seq_case(k, i % 2, (k == 2) ? 0 : (i == 0 ? 0 : (i == 1 ? 60 : r[31:8] % 61)), r[3:0] | (4'd1 << k), -1, -1);
            end
        end
        for (k = 0; k < 4; k = k + 1) begin               // S3 second request during the sequence: absorbed
            for (i = 0; i < 4; i = i + 1) begin
                r = $random;
                L = (k == 2) ? 0 : r[31:8] % 61;
                seq_case(k, i % 2, L, 4'd1 << k, 1 + r[7:0] % (exp_len(k, L) - 1), -1);
            end
        end
        for (k = 0; k < 4; k = k + 1) begin               // S4 host stop during the sequence: strobe fires, block ends stopped
            for (i = 0; i < 4; i = i + 1) begin
                r = $random;
                L = (k == 2) ? 0 : r[31:8] % 61;
                seq_case(k, i % 2, L, 4'd1 << k, -1, (i == 0) ? 1 : 1 + r[7:0] % exp_len(k, L));
            end
        end
        for (i = 0; i < 2; i = i + 1) begin               // S5 mixed: E0, E2 run, E1, bx stopped; one request for all four
            r = $random;
            sb_len[0] = r[5:0] % 61; sb_len[3] = 7'd0;
            rwr(8'h03, 8'h05); park;
            c0 = n_sr[0]; t0 = n_sr[1]; nx = n_sr[2]; dec_t = n_sr[3];
            req_set = 4'hF;
            if (i == 0) e21_req(4'hF); else begin strip = 4'hF; reg_pulse(8'h04, 8'h0F); strip = 4'd0; end
            expect("CB14 S5 mixed: stopped E1, bx strobe at once, running E0, E2 not yet", soft_rst, 4'b1010);
            expect("CB14 S5 mixed: E0, E2 run outputs low", blk_run, 4'b0000);
            tick;
            expect("CB14 S5 mixed: E0, E2 strobe after one clock low", soft_rst, 4'b0101);
            repeat (100) tick;
            expect("CB14 S5 mixed: one strobe each", {n_sr[0] - c0, n_sr[1] - t0, n_sr[2] - nx, n_sr[3] - dec_t},
                   {32'd1, 32'd1, 32'd1, 32'd1});
            expect("CB14 S5 mixed: E0 run low max(4, L + 2), E2 run low 4",
                   {last_low[0], last_low[2]}, {exp_len(0, sb_len[0]), exp_len(2, 0)});
            expect("CB14 S5 mixed: E0, E2 run again, E1, bx stopped", blk_run, 4'b0101);
            req_set = 4'd0;
            rwr(8'h03, 8'h00); repeat (80) tick;
        end
        for (k = 0; k < 4; k = k + 1) begin               // S6 configuration writes refused and run_ctrl read-back 1 meanwhile
            if (k != 2) begin
                sb_len[k] = 7'd60;
                rwr(8'h03, 8'd1 << k); park;
                req_set = 4'd1 << k; c0 = n_blk[k];
                strip = req_set; reg_pulse(8'h04, 8'd1 << k); strip = 4'd0;
                wwr({k[1:0], 10'h011}, 32'h0BAD0BAD);
                expect("CB14 S6 config write during a sequence refused", {k[3:0], n_blk[k] - c0}, {k[3:0], 32'd0});
                expect("CB14 S6 still in the sequence (busy 60)", {k[3:0], blk_run[k]}, {k[3:0], 1'b0});
                rreg(8'h03, b); expect("CB14 S6 REG 0x03 read-back 1 during the sequence", {k[3:0], b}, {k[3:0], 8'd1 << k});
                rreg(8'h04, b); expect("CB14 S6 REG 0x04 busy read-back 1 during the sequence", {k[3:0], b[k]},
                                       {k[3:0], 1'b1});
                repeat (60) tick;
                expect("CB14 S6 released", {k[3:0], blk_run[k]}, {k[3:0], 1'b1});
                req_set = 4'd0;
                rwr(8'h03, 8'h00); repeat (80) tick;
            end
        end
        for (k = 0; k < 4; k = k + 1) begin               // S7 rst_n during a sequence clears it
            for (i = 0; i < 3; i = i + 1) begin
                r = $random;
                sb_len[k] = (k == 2) ? 7'd0 : 7'd20;
                rwr(8'h03, 8'd1 << k); park;
                req_set = 4'd1 << k; strip = req_set; reg_pulse(8'h04, 8'd1 << k); strip = 4'd0;
                repeat (r[2:0] % (2 + 2 * i)) tick;
                #1 rst_n = 1'b0; #2 rst_n = 1'b1;
                c0 = n_sr[k];
                tick; tick;
                expect("CB14 S7 after rst_n: no strobe, run output 0", {k[3:0], n_sr[k] - c0, blk_run, run_ctrl},
                       {k[3:0], 32'd0, 4'd0, 4'd0});
                reg_pulse(8'h03, 8'd1 << k);
                expect("CB14 S7 after rst_n: run output follows the register at once", {k[3:0], blk_run},
                       {k[3:0], 4'd1 << k});
                repeat (12) tick;
                expect("CB14 S7 after rst_n: no left-over sequence", {k[3:0], n_sr[k] - c0, blk_run},
                       {k[3:0], 32'd0, 4'd1 << k});
                req_set = 4'd0;
                rwr(8'h03, 8'h00); repeat (80) tick;
            end
        end
        // ---- CB16: stop + restart inside a sequence, a request in the release clock and one
        //      clock later, busy stuck at 1, busy read-back after a host stop; the CB14 monitors keep running ----
        for (k = 0; k < 4; k = k + 1) begin               // B
            for (i = 0; i < 4; i = i + 1) begin
                r = $random;
                if (k == 2) begin
                    L = 0; nx = 1; t0 = 2 + r[0];             // E2: sequence of 4 clocks, stop in clock 1, restart in 2 or 3
                end else begin
                    L = 20 + r[31:8] % 41;                    // busy 20..60 clocks: sequence of L + 2 clocks
                    nx = 1 + r[7:0] % 10;                     // stop in clock 1..10
                    t0 = nx + 4 + r[15:8] % (L - nx - 4);     // restart 4 or more clocks later, before the sequence ends
                end
                cb16_b(k, L, nx, t0);
            end
        end
        for (k = 0; k < 4; k = k + 1) begin               // C
            for (i = 0; i < 4; i = i + 1) begin
                r = $random;
                L = (k == 2) ? 0 : ((i < 2) ? 0 : r[31:8] % 61);
                cb16_c(k, L, i % 2);
            end
        end
        for (k = 0; k < 4; k = k + 1) cb16_e(k);           // E
        for (k = 0; k < 4; k = k + 1) begin               // RB
            for (i = 0; i < 3; i = i + 1) begin
                r = $random;
                L = (k == 2) ? 0 : ((i == 0) ? 0 : r[31:8] % 61);
                cb16_rb(k, L, 1 + r[7:0] % (exp_len(k, L) - 1));
            end
        end
        sb_on = 1'b0;
        expect("CB14 monitor: no strobe with the run output high in that clock or the one before", n_m1, 0);
        expect("CB14 monitor: run output never high while the block is busy", n_m2, 0);
        expect("CB14 monitor: busy and run_ctrl read-back 1 in every sequence clock", n_m4, 0);
        expect("CB14 monitor: siblings identical to a bridge without the reset", n_sib, 0);
        $display("INFO CB14 monitor: %0d clocks compared with the reference bridge, %0d sequence clocks watched",
                 n_sibchk, n_seqclk);

        // ---- CB15 fifo_stat rx_nonempty for every count value of every RX FIFO ----
        rx_cnt = 9'd0; tx_full = 3'd0;
        for (k = 0; k < 24; k = k + 1) begin
            rx_cnt = 9'd0; rx_cnt[(k / 8) * 3 +: 3] = k % 8;
            rreg(8'h05, b);
            expect("CB15 REG 0x05 rx_nonempty bit per FIFO and count", {k[7:0], b},
                   {k[7:0], 2'b00, (k / 8 == 2) && (k % 8 != 0), (k / 8 == 1) && (k % 8 != 0),
                    (k / 8 == 0) && (k % 8 != 0), 3'b000});
        end
        rx_cnt = 9'd0;

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
