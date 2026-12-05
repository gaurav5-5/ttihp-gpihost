// tb_host_race.v - the torn-read race against the host read rule (status first, then heads), at pin level.
// Stack as at the top level: gp_host_link + gp_cfg_bridge + gp_stream_fifos (FD = 4); the host BFM (host_bfm.vh) drives
// FRM/DIN and decodes DOUT/IRQ only. Engine stand-ins push random words at random clocks, also during frames.
// Truth comes from ports only: a word is in RX FIFO e if eng_rx_push[e] was accepted (count < 4, or a pop in the same
// clock: the documented behaviour FIFO rule); the word a pop removes is rx_head[e] in the clock of rx_pop[e].
//   Phase A (rule): status first (REG 0x05 or 0xE50), in an earlier frame; then read heads (BLOCK_READ 0x3900 + 4e,
//     4 bytes) and pop them (REG_WRITE 0x05) only for words the status showed present: one per FIFO shown non-empty by
//     REG 0x05, up to c for a FIFO shown with count c by 0xE50 (exact counts). Checks: every decoded word
//     is the next accepted word (no word that never existed), every pop removes the word the host read.
//   Phase B (rule broken: head read without a status read, pop if the word is not 0): must show torn words, or the race
//     was not exercised and the test proves nothing.
//   Phase C (torn 0xE50): 0xE50 read while engines push RX words and pull TX words, the host pushing one
//     TX word per FIFO after a status that showed it not full. A FIFO shown non-empty must be non-empty at the end of
//     that frame (the IRQ edge); no TX FIFO may overflow.
//   Exact counts: every RX and TX count read from 0xE50 must equal the
//     true count at some clock inside that frame (frame = HOST_FRM_N falling to the completion IRQ), in phases A and C
//     and in a sweep that changes each of the six counts between each pair of byte fetches (RX 3 -> 4, TX 4 -> 3).
//   0xE50 decode: current layout, byte e = {rx_ovf[e], tx_ovf[e], rx count e, tx count e}, byte 3 = {run_ctrl,
//     busy}. -D E50_OLD decodes the earlier layout {run_ctrl, busy, tx_ovf, rx_ovf, rx_cnt[8:0], tx_cnt[8:0]}: with a
//     bridge of that layout it must fail the exact-count check (RX2 and TX2 counts straddle a byte boundary there).
`timescale 1ns/1ps
module tb_host_race;
    // ---- part 1: clock, stack, engine stand-ins ----
    reg clk = 1'b0, rst_n = 1'b0, pin_frm = 1'b1, pin_din = 1'b0;
    always #5 clk = ~clk;
    reg  [2:0]  eng_rx_push = 3'd0, eng_tx_pull = 3'd0;
    reg  [95:0] eng_rx_word = 96'd0;
    wire        pin_dout, pin_irq, mem_we, mem_re, reg_we, irq_att, pm_we, cfg_clr;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata, mem_rdata, reg_addr, reg_rdata;
    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [3:0]  blk_we, run_ctrl, blk_run, soft_rst;
    wire [2:0]  fifo_flush, rx_pop, tx_push, tx_full, tx_empty, rx_ovf, tx_ovf, eng_fifo_ready;
    wire [5:0]  pipe_cfg;
    wire [13:0] cfg_filt_bypass;
    wire [95:0] rx_head, eng_tx_word;
    wire [8:0]  tx_cnt, rx_cnt;
    gp_host_link hl (
        .clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din), .pin_dout(pin_dout), .pin_irq(pin_irq),
        .mem_we(mem_we), .mem_re(mem_re), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att)
    );
    gp_cfg_bridge #(.WDR_MODE(1)) br (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(cfg_clr),
        .e0_wdr(), .e1_wdr(), .e2_wdr(), .bx_wdr(), .pm_wdr(),
        .run_ctrl(run_ctrl), .blk_run(blk_run), .soft_rst(soft_rst), .fifo_flush(fifo_flush), .rx_pop(rx_pop),
        .tx_push(tx_push), .pipe_cfg(pipe_cfg), .cfg_filt_bypass(cfg_filt_bypass),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(4'd0), .pi(14'd0), .bx_bo(8'd0),
        .e_lfsr(48'd0), .e_flag0(3'd0), .e_fail(3'd0), .e_rxsr(96'd0)
    );
    gp_stream_fifos #(.FD(4)) sf (
        .clk(clk), .rst_n(rst_n),
        .tx_push(tx_push), .host_wdata(cfg_wdata), .rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),
        .eng_rx_push(eng_rx_push), .eng_rx_word(eng_rx_word), .eng_tx_pull(eng_tx_pull), .eng_tx_word(eng_tx_word),
        .eng_fifo_ready(eng_fifo_ready),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf)
    );
    `include "host_bfm.vh"

    // engines: while eng_on, each engine pushes a fresh non-zero word with probability 1/rate in each clock (any clock,
    // frames included); words are {engine, sequence number} so every word is unique
    // man_push / man_pull: one push / pull requested by the probes, done at the next falling edge
    // while pull_on, each engine with a non-empty TX FIFO pulls a word with probability 1/pull_rate in each clock
    integer rate = 1500, eng_on = 0, wseq = 0, es, pull_on = 0, pull_rate = 1500;
    reg [2:0] man_push = 3'd0, man_pull = 3'd0;
    always @(negedge clk) begin
        eng_rx_push = 3'd0;
        eng_tx_pull = man_pull;
        man_pull = 3'd0;
        if (pull_on) begin
            for (es = 0; es < 3; es = es + 1) begin
                if (!eng_tx_pull[es] && eng_fifo_ready[es] && (($unsigned($random) % pull_rate) == 0)) eng_tx_pull[es] = 1'b1;
            end
        end
        for (es = 0; es < 3; es = es + 1) begin
            if (man_push[es]) begin
                eng_rx_push[es] = 1'b1;
                wseq = wseq + 1;
                eng_rx_word[es * 32 +: 32] = {es[3:0] + 4'hA, 4'h5, wseq[23:0]};
                man_push[es] = 1'b0;
            end
        end
        if (eng_on) begin
            for (es = 0; es < 3; es = es + 1) begin
                if (eng_rx_push[es]) begin
                    // a probe push is in this clock already
                end else if (($unsigned($random) % rate) == 0) begin
                    eng_rx_push[es] = 1'b1;
                    wseq = wseq + 1;
                    eng_rx_word[es * 32 +: 32] = {es[3:0] + 4'hA, 4'h5, wseq[23:0]};
                end else begin
                    eng_rx_word[es * 32 +: 32] = $random;   // rx_word is undefined when rx_push is 0
                end
            end
        end
    end
    // ---- part 2: truth from the ports ----
    localparam AQ = 16384;                      // accepted words per engine kept
    reg  [31:0] acc [0:3 * AQ - 1];
    integer     acc_n [0:2], pop_n [0:2];
    reg  [31:0] host_last [0:2];
    reg  [2:0]  host_valid = 3'd0;
    integer     ph = 0;                         // 1 = phase A (rule), 2 = phase B (rule broken), 3 = phase C
    integer     n_phantom = 0, n_unread_a = 0, n_unread_b = 0, n_popempty = 0, n_crcbad = 0, n_model = 0;
    integer     n_torn_b = 0, n_reads_a = 0, n_reads_b = 0, n_cviol = 0, n_cchk = 0, n_cexp = 0;
    integer     n_over [0:2];
    reg  [8:0]  cnt_at_irq, cnt_at_byte0;
    reg         first_re = 1'b0, irq_p = 1'b0, frm_p = 1'b1;
    // values each count held inside the frame, bit v = count v seen at a clock: 0..2 RX0..RX2, 3..5 TX0..TX2
    reg  [7:0]  fm [0:5], fm_done [0:5];
    reg         f_act = 1'b0;
    integer     em, fi;
    reg  [2:0]  cm;
    initial for (em = 0; em < 3; em = em + 1) begin acc_n[em] = 0; pop_n[em] = 0; n_over[em] = 0; end
    always @(posedge clk) begin
        for (em = 0; em < 3; em = em + 1) begin
            cm = rx_cnt[em * 3 +: 3];
            // the documented behaviour FIFO rule: a push is taken unless the FIFO is full with no pop in the same clock
            if (eng_rx_push[em] && ((cm < 3'd4) || rx_pop[em])) begin
                acc[em * AQ + (acc_n[em] % AQ)] = eng_rx_word[em * 32 +: 32];
                acc_n[em] = acc_n[em] + 1;
            end
            if (rx_pop[em]) begin
                if (cm == 3'd0) begin
                    n_popempty = n_popempty + 1;
                    $display("FAIL RC pop of empty RX%0d (phase %0d) t=%0t", em, ph, $time);
                end else begin
                    if (rx_head[em * 32 +: 32] !== acc[em * AQ + (pop_n[em] % AQ)]) n_model = n_model + 1;
                    if (!host_valid[em] || (rx_head[em * 32 +: 32] !== host_last[em])) begin
                        if (ph == 2) n_unread_b = n_unread_b + 1;
                        else begin
                            n_unread_a = n_unread_a + 1;
                            $display("FAIL RA pop of a word the host did not read: RX%0d head %h, host read %h, t=%0t",
                                     em, rx_head[em * 32 +: 32], host_last[em], $time);
                        end
                    end
                    pop_n[em] = pop_n[em] + 1;
                    host_valid[em] = 1'b0;
                end
            end
        end
        if (!pin_frm && frm_p) begin                               // a new frame: the next mem_re fetches byte 0
            first_re = 1'b1;
            f_act = 1'b1;
            for (fi = 0; fi < 6; fi = fi + 1) fm[fi] = 8'd0;
        end
        if (f_act) begin
            for (fi = 0; fi < 3; fi = fi + 1) begin
                fm[fi]     = fm[fi]     | (8'd1 << rx_cnt[3 * fi +: 3]);
                fm[3 + fi] = fm[3 + fi] | (8'd1 << tx_cnt[3 * fi +: 3]);
            end
        end
        if (mem_re && first_re) begin cnt_at_byte0 = rx_cnt; first_re = 1'b0; end
        if (pin_irq && !irq_p) begin                               // end of the frame (completion)
            cnt_at_irq = rx_cnt;
            if (f_act) begin
                for (fi = 0; fi < 6; fi = fi + 1) fm_done[fi] = fm[fi];
                f_act = 1'b0;
            end
        end
        frm_p = pin_frm;
        irq_p = pin_irq;
    end
    // ---- part 3: host behaviour ----
    task rgap; integer g; begin g = $unsigned($random) % (3 * N + 6); repeat (g) @(posedge clk); end endtask
    reg [31:0] wv;
    task read_head; input integer e; output [31:0] w;
        begin
            rgap;
            block_read(16'h3900 + 4 * e, 4, -1);
            if (!rd_ok) n_crcbad = n_crcbad + 1;
            w = {rb[3], rb[2], rb[1], rb[0]};
        end
    endtask
    task pop_one; input integer e; begin rgap; reg_write(8'h05, 8'd1 << e); end endtask
    // 0xE50 fields (see the header): RX / TX count of engine e
    function [2:0] d_rx; input [31:0] w; input integer e;
        begin
`ifdef E50_OLD
            d_rx = w[9 + 3 * e +: 3];
`else
            d_rx = w[8 * e + 3 +: 3];
`endif
        end
    endfunction
    function [2:0] d_tx; input [31:0] w; input integer e;
        begin
`ifdef E50_OLD
            d_tx = w[3 * e +: 3];
`else
            d_tx = w[8 * e +: 3];
`endif
        end
    endfunction
    // exact counts: every count read equals the true count at some clock inside that frame
    integer n_xchk = 0, n_xviol = 0, n_xmove_rx = 0, n_xmove_tx = 0, n_txpush = 0, tseq = 0;
    task check_x; input [31:0] s50; integer e; reg [2:0] v;
        begin
            for (e = 0; e < 6; e = e + 1) begin
                if (e < 3) v = d_rx(s50, e);
                else       v = d_tx(s50, e - 3);
                n_xchk = n_xchk + 1;
                if ((fm_done[e] & (fm_done[e] - 8'd1)) != 8'd0) begin
                    if (e < 3) n_xmove_rx = n_xmove_rx + 1;
                    else       n_xmove_tx = n_xmove_tx + 1;
                end
                if (!fm_done[e][v]) begin
                    n_xviol = n_xviol + 1;
                    $display("FAIL RX 0xE50 %0s%0d count read as %0d, a value it never held in the frame (held %b), t=%0t",
                             (e < 3) ? "RX" : "TX", e % 3, v, fm_done[e], $time);
                end
            end
        end
    endtask
    // one host push into TX FIFO d (BLOCK_LOAD to 0xE30 + d)
    task push_tx; input integer d;
        begin
            rgap;
            tseq = tseq + 1;
            ld[0] = tseq[7:0]; ld[1] = tseq[15:8]; ld[2] = 8'h7E; ld[3] = 8'hD0 + d[7:0];
            block_load(16'h38C0 + 4 * d, 4);
            n_txpush = n_txpush + 1;
        end
    endtask
    // a FIFO that 0xE50 shows non-empty is non-empty at the end of that frame
    task check_c; input [31:0] s50; integer e; reg [2:0] cd, ce;
        begin
            for (e = 0; e < 3; e = e + 1) begin
                cd = d_rx(s50, e); ce = cnt_at_irq[3 * e +: 3];
                n_cchk = n_cchk + 1;
                if ((cd != 3'd0) && (ce == 3'd0)) begin
                    n_cviol = n_cviol + 1;
                    $display("FAIL RC 0xE50 shows RX%0d count %0d, empty at the end of the frame, t=%0t", e, cd, $time);
                end
                if (cd > ce) n_over[e] = n_over[e] + 1;
                if (cnt_at_byte0[3 * e +: 3] != ce) n_cexp = n_cexp + 1;
            end
        end
    endtask
    // the host rule: status in an earlier frame; then read and pop only words the status showed present, and push only
    // into room it showed. REG 0x05 (flags): one word of each RX FIFO shown non-empty, one push into each TX FIFO shown
    // not full. 0xE50 (exact counts): up to c words of an RX FIFO shown with count c, up to 4 - c pushes
    // into a TX FIFO shown with count c. use50: 0 = REG 0x05, 1 = 0xE50, 2 = either at random. TX pushes only while tx_on
    integer tx_on = 0;
    task rule_iter; input integer use50; integer e, wn; reg [7:0] st; reg [31:0] s50; integer nrd [0:2], npu [0:2];
        begin
            rgap;
            if ((use50 == 0) || ((use50 == 2) && $random % 2)) begin
                reg_read(8'h05, st);
                for (e = 0; e < 3; e = e + 1) begin nrd[e] = st[3 + e]; npu[e] = !st[e]; end
            end else begin
                block_read(16'h3940, 4, -1);
                if (!rd_ok) n_crcbad = n_crcbad + 1;
                s50 = {rb[3], rb[2], rb[1], rb[0]};
                for (e = 0; e < 3; e = e + 1) begin nrd[e] = d_rx(s50, e); npu[e] = 4 - d_tx(s50, e); end
                check_c(s50);
                check_x(s50);
            end
            if (tx_on) begin
                for (e = 0; e < 3; e = e + 1) for (wn = 0; wn < npu[e]; wn = wn + 1) push_tx(e);
            end
            for (e = 0; e < 3; e = e + 1) begin
                for (wn = 0; wn < nrd[e]; wn = wn + 1) begin
                    read_head(e, wv);
                    n_reads_a = n_reads_a + 1;
                    if ((pop_n[e] >= acc_n[e]) || (wv !== acc[e * AQ + (pop_n[e] % AQ)])) begin
                        n_phantom = n_phantom + 1;
                        $display("FAIL RA host decoded RX%0d head %h, the head was %h (count %0d), t=%0t", e, wv,
                                 acc[e * AQ + (pop_n[e] % AQ)], acc_n[e] - pop_n[e], $time);
                    end
                    host_last[e] = wv; host_valid[e] = 1'b1;
                    pop_one(e);
                end
            end
        end
    endtask
    // the rule broken: read each head without a status read, pop when the word is not 0
    task broken_iter; integer e;
        begin
            for (e = 0; e < 3; e = e + 1) begin
                read_head(e, wv);
                n_reads_b = n_reads_b + 1;
                if ((wv !== 32'd0) && !((pop_n[e] < acc_n[e]) && (wv === acc[e * AQ + (pop_n[e] % AQ)]))) begin
                    n_torn_b = n_torn_b + 1;
                    if (n_torn_b <= 3) $display("INFO RB torn RX%0d read %h, head now %h", e, wv, rx_head[e * 32 +: 32]);
                end
                if (wv !== 32'd0) begin
                    host_last[e] = wv; host_valid[e] = 1'b1;
                    pop_one(e);
                end
            end
        end
    endtask
    task drain; reg [7:0] st; integer t;
        begin
            eng_on = 0; repeat (4) @(posedge clk);
            t = 0;
            reg_read(8'h05, st);
            while ((st[5:3] != 3'd0) && (t < 50)) begin
                rule_iter(0); reg_read(8'h05, st); t = t + 1;
            end
        end
    endtask
    // every TX FIFO emptied by engine pulls
    task tx_empty_all; integer d;
        begin
            for (d = 0; d < 3; d = d + 1) begin
                while (eng_fifo_ready[d]) begin man_pull[d] = 1'b1; repeat (3) @(posedge clk); end
            end
        end
    endtask
    // ---- part 4: main sequence ----
    integer it, k, e, re0, f, q, n_swp;
    reg [31:0] s50p;
    reg [2:0]  sv;
    initial begin
        errors = 0; pc = 0; irqs = 0; irq_pc = 0; irq_len = 0; n_re = 0; n_we = 0; irq_prev = 1'b0; N = 4;
        repeat (8) @(posedge clk); rst_n = 1'b1; repeat (4) @(posedge clk);

        // ---- phase A: the rule, at N = 4, 2, 1, 3, status from REG 0x05 or 0xE50 at random ----
        ph = 1; rate = 1500; eng_on = 1;
        for (k = 0; k < 4; k = k + 1) begin
            if (k == 1) set_div(8'd2);
            if (k == 2) set_div(8'd1);
            if (k == 3) set_div(8'd3);
            for (it = 0; it < 250; it = it + 1) rule_iter(2);
        end
        // ---- phase C: 0xE50 status only, engines push 5x faster and pull TX words, the host keeps TX fed by the rule ----
        ph = 3; rate = 300; pull_on = 1; tx_on = 1;
        for (it = 0; it < 400; it = it + 1) rule_iter(1);
        pull_on = 0; tx_on = 0;
        expect("RT TX rule (one push after a status showing not full): no TX overflow", tx_ovf, 3'b000);
        tx_empty_all;
        ph = 1; drain;
        for (e = 0; e < 3; e = e + 1)
            expect("RA every accepted word read and popped exactly once", {e[3:0], pop_n[e]}, {e[3:0], acc_n[e]});

        // ---- phase B: the rule broken (head read without a status read) ----
        ph = 2; rate = 1500; eng_on = 1;
        for (it = 0; it < 300; it = it + 1) broken_iter;
        ph = 1; drain;

        // ---- sweep: each of the six counts changes between two byte fetches of a 0xE50 read, at each of the three
        //      byte boundaries; RX 3 -> 4 by an engine push, TX 4 -> 3 by an engine pull (all three bits change) ----
        set_div(8'd4);
        n_swp = 0;
        for (f = 0; f < 6; f = f + 1) begin
            for (k = 0; k < 3; k = k + 1) begin
                if (f < 3) begin
                    for (q = 0; q < 3; q = q + 1) begin man_push[f] = 1'b1; repeat (3) @(posedge clk); end
                end else begin
                    for (q = 0; q < 4; q = q + 1) push_tx(f - 3);
                end
                re0 = n_re;
                fork
                    begin block_read(16'h3940, 4, -1); end
                    begin
                        wait (n_re - re0 == k + 1); @(posedge clk);             // after fetch k, before fetch k + 1
                        if (f < 3) man_push[f] = 1'b1;
                        else       man_pull[f - 3] = 1'b1;
                    end
                join
                if (!rd_ok) n_crcbad = n_crcbad + 1;
                s50p = {rb[3], rb[2], rb[1], rb[0]};
                check_x(s50p);
                n_swp = n_swp + 1;
                if (f < 3) sv = d_rx(s50p, f);
                else       sv = d_tx(s50p, f - 3);
                $display("INFO sweep %0s%0d changed between byte fetch %0d and %0d: read %0d, held %b",
                         (f < 3) ? "RX" : "TX", f % 3, k, k + 1, sv, fm_done[f]);
                if (f < 3) drain;
                else       tx_empty_all;
            end
        end
        expect("RX sweep: 18 reads, each with its count changed inside the frame", n_swp, 18);

        // ---- results ----
        $display("INFO phase A+C: %0d head reads, %0d 0xE50 count checks, %0d in which a count changed during the frame",
                 n_reads_a, n_cchk, n_cexp);
        $display("INFO phase A+C: 0xE50 count above the count at the end of the frame: RX0 %0d, RX1 %0d, RX2 %0d times",
                 n_over[0], n_over[1], n_over[2]);
        $display("INFO exact counts: %0d count reads, %0d of RX counts and %0d of TX counts that changed inside their frame, %0d TX pushes",
                 n_xchk, n_xmove_rx, n_xmove_tx, n_txpush);
        $display("INFO phase B: %0d head reads, %0d torn words, %0d pops of a word the host had not read",
                 n_reads_b, n_torn_b, n_unread_b);
        expect("RA rule: no decoded word that never existed", n_phantom, 0);
        expect("RA rule: no pop of a word the host did not read", n_unread_a, 0);
        expect("RA rule: no pop of an empty FIFO", n_popempty, 0);
        expect("RA rule: every answer passed the host CRC check", n_crcbad, 0);
        expect("RA truth model consistent (popped word = next accepted word)", n_model, 0);
        expect("RC torn 0xE50 never shows non-empty for a FIFO empty at the end of the frame", n_cviol, 0);
        expect("RC the race was present in phase C (a count changed during a 0xE50 read)", n_cexp > 0, 1'b1);
        expect("RX every 0xE50 count read equals the count at some clock of its frame", n_xviol, 0);
        expect("RX RX counts changed inside 0xE50 frames (race present)", n_xmove_rx > 0, 1'b1);
        expect("RX TX counts changed inside 0xE50 frames (race present)", n_xmove_tx > 0, 1'b1);
        expect("RB the race was exercised: torn words seen with the rule broken", n_torn_b > 0, 1'b1);
        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
    initial begin #400000000; $display("FAIL watchdog timeout"); $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
