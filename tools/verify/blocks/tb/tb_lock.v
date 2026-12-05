`timescale 1ns/1ps
// tb_lock.v: lock-step equality of the reference SRAM engine (A: lk_eng_ref) and the SRAM engine with the
// chip's ce_core behind a model of the chip shell (B: lk_eng_new), on PORTS only. Stimulus, compared ports and checks
// are those of the earlier lock-step test of the reference engine, for the programming and the run of ONE phase per
// seed. Changed against that test:
//   1. the two engine instances; one register stage on the bus in front of BOTH engines (the chip's bus is a registered
//      bus: it changes at a rising edge, the data only with a write); a soft_rst input tied to 0;
//   2. the comparison is switched off just before the stop of each phase: by design the chip's core goes to
//      slot 0 when it is stopped and the old core stays where it is, so the two must differ from the stop on. EVERY later
//      phase therefore starts with a reset (the earlier test: only phase 4), after which the comparison is switched on again;
//   3. after the stop, checks on engine B alone (T3, T4): the stopped engine presents slot 0 and slot 0's word once
//      busy is 0, and after a restart WITHOUT a new program it runs slot 0's word first. A copy of slot 0's word is
//      kept from the writes (m_lo0, m_hi0).
// Run several seeds (-D SEED=n): each seed is another set of random programs.
// -D TB_SRST=1 (T5): each run is ended by the shell's soft-reset sequence for a RUNNING engine
// instead of a stop: run input low while the run flip-flop stays 1; soft_rst for one clock in the second clock with run
// low (the slot table is then reading slot 0 again); run input high again in the clock after busy falls, not before 4
// clocks. A third engine C (lk_eng_new, the same bus, so the same program) has been left stopped since the hardware reset
// and gets its first start in the clock in which B is released. From there all 22 ports of B and C must be equal: the
// engine that was soft reset while running behaves like the same program started fresh from reset.
// Options: -D TB_WDR_POS=1 (rising-edge write-data stage), -D TB_FLOP_MV=1, -D TB_A6=1 (both engines with the table
// lookup A6: the row words then keep their bit 24 (side action 8) and each program also writes 16 random raw macro words
// in 128..191, the words that one engine leaves free; without TB_A6 the stimulus is tb_lock.v's, call for call). The text below is tb_lock.v's own header.
// tb_lock.v: lock-step equality of the flip-flop engine and the latch engine, on PORTS only.
// Two complete SRAM engines (lk_eng: ce_core + ce_slotsram + arbiter + PDK macro model, all five additions) get the same pins, the same
// host writes and the same reset. A = flip-flop words (LC = 0, LK = 0); B = latch configuration words and latch cache (LC = LKP, LK = LKP).
// Compared at every falling clock edge, 22 port signals of ce_core and ce_slotsram of each engine (pins, handshakes, rx word, lfsr, slot
// address and slot word, row-hit and transition strobes, row index, busy and the whole macro request).
// Stimulus (random, from the seed SEED): NPH phases; each phase writes a random program (slot words, characters, timing sets, reaction rows,
// programmable cells, run-length, match, LFSR, mode words: random fields, so every configuration word is written with random data several
// times), waits for busy = 0, writes run = 1, lets random pins toggle for 400 to 3000 clocks, writes run = 0. Phase 4 starts with a reset.
// Host rules of ce_slotsram are kept: the bus is held 14 clocks after every write, no slot or row write while running.
// Checks: T1 no port differs in any clock; T2 the engine ran (at least 5 slot changes); the activity totals over all seeds (pin changes, slot
// changes, row hits, pulls, pushes) are summed and checked by run_lock_seeds.sh, so that a quiet seed is not a vacuous pass.
`ifndef SEED
`define SEED 1
`endif
`ifndef NPH
`define NPH 8
`endif
`ifndef LKP
`define LKP 1
`endif
`ifdef TB_WDR_POS
  `define TB_WDR_MODE 0
`else
  `define TB_WDR_MODE 1
`endif
`ifndef TB_FLOP_MV
  `define TB_FLOP_MV 0
`endif
`ifdef TB_A6
  `define TB_A6P 1
  `define TB_ROWMASK 32'h01FFFFFF
`else
  `define TB_A6P 0
  `define TB_ROWMASK 32'h00FFFFFF
`endif
module tb_lock;
    reg clk, rst_n;
    initial begin
        clk = 1'b0;
        forever #10 clk = ~clk;
    end
    reg        cfg_we;
    reg [9:0]  cfg_addr;
    reg [31:0] cfg_wdata;
    reg [3:0]  pin_in;
    reg        fifo_ready, peer_in;
    reg [31:0] tx_word;

    wire [3:0] a_pout, a_poe, b_pout, b_poe;
    wire a_pull, a_push, a_flag, a_dbg, b_pull, b_push, b_flag, b_dbg;
    wire [31:0] a_rx, b_rx;
    wire [15:0] a_lf, b_lf;
    wire [5:0] a_sa, b_sa;
    wire [37:0] a_sw, b_sw;
    wire a_rh, a_et, b_rh, b_et, a_busy, b_busy;
    wire [3:0] a_ri, b_ri;
    wire a_qh, a_ql, a_qw, b_qh, b_ql, b_qw;
    wire [7:0] a_qa, b_qa;
    wire [31:0] a_qd, a_qb, b_qd, b_qb;
    // the registered bus in front of both engines
    reg        soft_rst, hold;         // T5: the shell's soft-reset sequence (driven by the sequencer below)
    reg        srst_req, c_en, c_go;
    reg [3:0]  hcnt;
    reg        q_we;
    reg [9:0]  q_addr;
    reg [31:0] q_wdata;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q_we    <= 1'b0;
            q_addr  <= 10'd0;
            q_wdata <= 32'd0;
        end else begin
            q_we <= cfg_we;
            if (cfg_we) begin
                q_addr  <= cfg_addr;
                q_wdata <= cfg_wdata;
            end
        end
    end
    lk_eng_ref #(.A6(`TB_A6P), .LC(1), .LK(1)) eng_a (.clk(clk), .rst_n(rst_n), .pin_in(pin_in), .cfg_we(q_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in), .pout(a_pout), .poe(a_poe), .tx_pull(a_pull), .rx_push(a_push),
        .rx_word(a_rx), .flag0(a_flag), .lfsr_val(a_lf), .dbg_match2(a_dbg), .slot_addr(a_sa), .slot_word(a_sw), .rhit(a_rh), .etrans(a_et),
        .ridx(a_ri), .busy(a_busy), .rq_hi(a_qh), .rq_lo(a_ql), .rq_we(a_qw), .rq_addr(a_qa), .rq_din(a_qd), .rq_bm(a_qb));
    lk_eng_new #(.A6(`TB_A6P), .LK(1), .WDR_MODE(`TB_WDR_MODE), .FLOP_MV(`TB_FLOP_MV)) eng_b (.soft_rst(soft_rst), .run_hold(hold), .clk(clk), .rst_n(rst_n), .pin_in(pin_in), .cfg_we(q_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in), .pout(b_pout), .poe(b_poe), .tx_pull(b_pull), .rx_push(b_push),
        .rx_word(b_rx), .flag0(b_flag), .lfsr_val(b_lf), .dbg_match2(b_dbg), .slot_addr(b_sa), .slot_word(b_sw), .rhit(b_rh), .etrans(b_et),
        .ridx(b_ri), .busy(b_busy), .rq_hi(b_qh), .rq_lo(b_ql), .rq_we(b_qw), .rq_addr(b_qa), .rq_din(b_qd), .rq_bm(b_qb));

    // ---- T5 only: the sequencer and engine C
    // hold rises at the edge after srst_req. soft_rst is 1 in the second clock with hold = 1. hold falls at the edge that
    // ends the first clock in which busy is 0 (and C's run flip-flop is set), at the earliest after 4 clocks.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hold     <= 1'b0;
            hcnt     <= 4'd0;
            soft_rst <= 1'b0;
        end else begin
            soft_rst <= 1'b0;
            if (!hold) begin
                if (srst_req) begin
                    hold <= 1'b1;
                    hcnt <= 4'd0;
                end
            end else begin
                if (hcnt == 4'd0) begin
                    soft_rst <= 1'b1;
                end
                if (hcnt != 4'd15) begin
                    hcnt <= hcnt + 4'd1;
                end
                if (hcnt >= 4'd3 && !b_busy && c_go) begin
                    hold <= 1'b0;
                end
            end
        end
    end
    wire [185:0] vc;
    integer mism_c, clocks_c, n_slot_c, n_row_c, n_et_c, n_pull_c, n_push_c, n_pin_c, n_srst;
`ifdef TB_SRST
    wire [3:0] c_pout, c_poe;
    wire c_pull, c_push, c_flag, c_dbg;
    wire [31:0] c_rx;
    wire [15:0] c_lf;
    wire [5:0] c_sa;
    wire [37:0] c_sw;
    wire c_rh, c_et, c_busy;
    wire [3:0] c_ri;
    wire c_qh, c_ql, c_qw;
    wire [7:0] c_qa;
    wire [31:0] c_qd, c_qb;
    // C does not see a write to 0x24C until c_en is 1: it stays stopped through B's first run
    wire c_we = q_we && (c_en || q_addr != 10'h24C);
    // C is stopped when the soft reset comes. By default it gets the same pulse: spec 5.4 item 3 makes a soft reset load
    // the LFSR with its configured start value, where a hardware reset gives 0, so "fresh" means reset, program, soft
    // reset while stopped, first start. -D TB_CPLAIN=1: C gets no soft reset; the test then only requires that all ports
    // but lfsr_val are equal while the two LFSR values are equal or the program does not use the LFSR (it reports both counts).
`ifdef TB_CPLAIN
    wire c_srst = 1'b0;
`else
    wire c_srst = soft_rst;
`endif
    lk_eng_new #(.A6(`TB_A6P), .LK(1), .WDR_MODE(`TB_WDR_MODE), .FLOP_MV(`TB_FLOP_MV)) eng_c (.soft_rst(c_srst), .run_hold(hold), .clk(clk), .rst_n(rst_n), .pin_in(pin_in), .cfg_we(c_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in), .pout(c_pout), .poe(c_poe), .tx_pull(c_pull), .rx_push(c_push),
        .rx_word(c_rx), .flag0(c_flag), .lfsr_val(c_lf), .dbg_match2(c_dbg), .slot_addr(c_sa), .slot_word(c_sw), .rhit(c_rh), .etrans(c_et),
        .ridx(c_ri), .busy(c_busy), .rq_hi(c_qh), .rq_lo(c_ql), .rq_we(c_qw), .rq_addr(c_qa), .rq_din(c_qd), .rq_bm(c_qb));
    assign vc = {c_pout, c_poe, c_pull, c_push, c_rx, c_flag, c_lf, c_dbg, c_sa, c_sw, c_rh, c_et, c_ri, c_busy, c_qh, c_ql, c_qw, c_qa, c_qd, c_qb};
`else
    assign vc = 186'd0;
`endif
    reg armed_c;
    integer mism_o;                                        // clocks in which a port other than lfsr_val differs
    localparam [185:0] LFMASK = 186'hFFFF << 127;          // lfsr_val in the compared vector
    reg [5:0] prev_sa_c;
    reg [7:0] prev_pin_c;

    wire [185:0] va = {a_pout, a_poe, a_pull, a_push, a_rx, a_flag, a_lf, a_dbg, a_sa, a_sw, a_rh, a_et, a_ri, a_busy, a_qh, a_ql, a_qw, a_qa, a_qd, a_qb};
    wire [185:0] vb = {b_pout, b_poe, b_pull, b_push, b_rx, b_flag, b_lf, b_dbg, b_sa, b_sw, b_rh, b_et, b_ri, b_busy, b_qh, b_ql, b_qw, b_qa, b_qd, b_qb};

    integer mism, clocks, n_pin, n_pull, n_push, n_slot, n_row, n_et, n_x;
    reg [5:0] prev_sa;
    reg [7:0] prev_pin;
    reg armed;
    always @(negedge clk) begin
        if (armed) begin
            clocks = clocks + 1;
            if ((^va) === 1'bx) n_x = n_x + 1;
            if (va !== vb) begin
                mism = mism + 1;
                if (mism <= 5) begin
                    $display("MISMATCH at %0t: a=%0h b=%0h xor=%0h", $time, va, vb, va ^ vb);
                end
            end
            if ({a_pout, a_poe} !== prev_pin) begin
                n_pin = n_pin + 1;
            end
            prev_pin = {a_pout, a_poe};
            if (a_pull) n_pull = n_pull + 1;
            if (a_push) n_push = n_push + 1;
            if (a_sa !== prev_sa) n_slot = n_slot + 1;
            prev_sa = a_sa;
            if (a_rh) n_row = n_row + 1;
            if (a_et) n_et = n_et + 1;
        end
    end

    always @(negedge clk) begin
        if (armed_c) begin
            clocks_c = clocks_c + 1;
            if ((vb & ~LFMASK) !== (vc & ~LFMASK)) begin
                mism_o = mism_o + 1;
            end
            if (vb !== vc) begin
                mism_c = mism_c + 1;
                if (mism_c <= 5) begin
                    $display("T5 MISMATCH at %0t, %0d clocks after the release: b=%0h c=%0h xor=%0h", $time, clocks_c - 1, vb, vc, vb ^ vc);
                end
            end
            if ({b_pout, b_poe} !== prev_pin_c) n_pin_c = n_pin_c + 1;
            prev_pin_c = {b_pout, b_poe};
            if (b_pull) n_pull_c = n_pull_c + 1;
            if (b_push) n_push_c = n_push_c + 1;
            if (b_sa !== prev_sa_c) n_slot_c = n_slot_c + 1;
            prev_sa_c = b_sa;
            if (b_rh) n_row_c = n_row_c + 1;
            if (b_et) n_et_c = n_et_c + 1;
        end
    end

    // ---------------------------------------------------------------- host
    reg [31:0] m_lo0;
    reg [5:0]  m_hi0;
    reg [5:0]  stop_slot;
    integer seed;
    function integer rnd;           // 0 .. n-1
        input integer n;
        integer r;
        begin
            r = $random(seed);
            if (r < 0) r = -r;
            if (r < 0) r = 0;
            rnd = r % n;
        end
    endfunction
    task wr;
        input [9:0]  a;
        input [31:0] d;
        begin
            @(negedge clk);
            cfg_addr = a; cfg_wdata = d; cfg_we = 1'b1;
            if (a == 10'h000) m_lo0 = d;
            if (a == 10'h100) m_hi0 = d[5:0];
            @(negedge clk);
            cfg_we = 1'b0;
            repeat (14) @(negedge clk);
        end
    endtask
    function [31:0] r32;
        input dummy;
        begin
            r32 = {$random(seed)};
        end
    endfunction
    function integer slotno;            // mostly a small region 0..9 (so that the ring runs), sometimes any of the 64
        input dummy;
        begin
            if (rnd(8) == 0) begin
                slotno = rnd(64);
            end else begin
                slotno = rnd(10);
            end
        end
    endfunction
    task slot_rand;                     // a slot word (low and high part) with valid character numbers, a start condition and a next slot
        input integer n;
        reg [31:0] d;
        begin
            d = r32(0);
            d[4:0] = rnd(24); d[9:5] = rnd(24); d[14:10] = rnd(24); d[19:15] = rnd(24);
            d[22:20] = rnd(8);
            if (rnd(4) == 0) d[25:23] = rnd(4); else d[25:23] = 3'd0;
            d[30:26] = rnd(3); d[31] = 1'b0;
            if (n < 8 && rnd(8) != 0) begin       // mostly a ring over slots 0..7, so that the engine keeps walking
                wr(10'h100 + n, (n + 1) % 8);
            end else begin
                wr(10'h100 + n, {26'd0, slotno(0)});
            end
            wr(10'h000 + n, d);
        end
    endtask
    task ts_rand;
        input integer n;
        reg [31:0] d;
        begin
            d = r32(0);
            d[5:0] = rnd(9); d[11:6] = rnd(9); d[17:12] = rnd(9); d[23:18] = rnd(9);
            if (rnd(8) != 0) d[25:24] = 2'd0;
            wr(10'h220 + n, d & 32'h03FFFFFF);
        end
    endtask
    task rand_word;
        reg [31:0] d;
        integer k;
        begin
            k = rnd(100);
            d = r32(0);
            if (k < 18) begin
                slot_rand(slotno(0));
            end else if (k < 40) begin
                wr(10'h200 + rnd(24), d & 32'h00000FFF);
            end else if (k < 48) begin
                ts_rand(rnd(8));
            end else if (k < 66) begin         // reaction row: next, scope inside the small region, enable most of the time
                d[5:0] = slotno(0); d[17:12] = slotno(0); d[21] = (rnd(4) == 0);
                d[6] = (rnd(8) != 0); d[11] = (rnd(4) == 0);     // pol mostly 1, any rarely
                k = rnd(11);                                    // condition line: not the sticky ones (flag0, fail, error, peer)
                if (k > 9) k = 12;
                d[10:7] = k;
                wr(10'h230 + rnd(16), d & `TB_ROWMASK);
            end else if (k < 72) begin
                wr(10'h250 + rnd(6), d & r32(0) & r32(0));   // sparse look-up tables
            end else if (k < 74) begin
                d[12:0] = 13'd0; d[1:0] = rnd(4); d[12] = rnd(2);
                wr(10'h240, d);
            end else if (k < 76) begin
                wr(10'h241, {26'd0, d[2:0]});
            end else if (k < 83) begin
                wr(10'h242 + rnd(4), d);       // match 1 value / mask, match 2 value / mask
            end else if (k < 89) begin
                wr(10'h246 + rnd(3), {16'd0, d[15:0]});
            end else if (k < 92) begin
                wr(10'h249, {25'd0, d[6:0]});
            end else if (k < 96) begin
                wr(10'h24A, {27'd0, d[4:0]});
            end else begin
                wr(10'h24B, {30'd0, d[1:0]});
            end
        end
    endtask

    integer ph, i, nw, run_clocks, rate, w;
    integer errors;
    initial begin
        seed = `SEED;
        errors = 0; mism = 0; clocks = 0; n_pin = 0; n_pull = 0; n_push = 0; n_slot = 0; n_row = 0; n_et = 0; n_x = 0;
        prev_sa = 6'd0; prev_pin = 8'd0; armed = 1'b0;
        mism_c = 0; mism_o = 0; clocks_c = 0; n_slot_c = 0; n_row_c = 0; n_et_c = 0; n_pull_c = 0; n_push_c = 0; n_pin_c = 0; n_srst = 0;
        prev_sa_c = 6'd0; prev_pin_c = 8'd0; armed_c = 1'b0; srst_req = 1'b0; c_en = 1'b0; c_go = 1'b0;
        cfg_we = 1'b0; cfg_addr = 10'd0; cfg_wdata = 32'd0; pin_in = 4'd0; fifo_ready = 1'b0; peer_in = 1'b0; tx_word = 32'd0;
        cfg_wdata = 32'hA5C3_96F1;                      // garbage on the data bus while in reset and just after it (no write strobe)
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);
        cfg_wdata = 32'd0;
        @(negedge clk);
        armed = 1'b1;
        repeat (4) @(negedge clk);
        for (ph = 0; ph < `NPH; ph = ph + 1) begin
            if (ph > 0) begin
                @(negedge clk);
                cfg_wdata = 32'h5A3C_69E7;
                rst_n = 1'b0;
                repeat (3) @(negedge clk);
                rst_n = 1'b1;
                repeat (3) @(negedge clk);
                cfg_wdata = 32'd0;
                @(negedge clk);
                armed = 1'b1;
            end
`ifdef TB_A6
            for (i = 0; i < 16; i = i + 1) begin
                wr(10'h380 + rnd(64), r32(0));          // raw macro words 128..191 (the lookup table area)
            end
`endif
            // program: the ring region first (slots 0..9, all 8 timing sets), then random words of every kind
            for (i = 0; i < 10; i = i + 1) begin
                slot_rand(i);
            end
            for (i = 0; i < 8; i = i + 1) begin
                ts_rand(i);
            end
            nw = 24 + rnd(48);
            for (i = 0; i < nw; i = i + 1) begin
                rand_word;
            end
            // wait for busy = 0 on both
            w = 0;
            while ((a_busy || b_busy) && w < 3000) begin
                @(negedge clk);
                w = w + 1;
            end
            if (w >= 3000) begin
                errors = errors + 1;
                $display("FAIL busy did not fall");
            end
            repeat (6) @(negedge clk);
            wr(10'h24C, 32'd1);
            run_clocks = 400 + rnd(2600);
            rate = 2 + rnd(5);                         // pin toggle probability 1 / 2^rate
            for (i = 0; i < run_clocks; i = i + 1) begin
                @(negedge clk);
                if (rnd(1 << rate) == 0) pin_in = pin_in ^ (4'd1 << rnd(4));
                if (rnd(64) == 0) fifo_ready = !fifo_ready;
                if (rnd(64) == 0) peer_in = !peer_in;
                if (rnd(32) == 0) tx_word = r32(0);
            end
            armed = 1'b0;                              // from here the two engines differ by specification
            stop_slot = b_sa;
`ifdef TB_SRST
            // ---- T5: the shell's soft-reset sequence on the running engine B; C is started fresh at B's release
            @(negedge clk);
            srst_req = 1'b1;
            @(negedge clk);
            srst_req = 1'b0;
            @(negedge clk);                             // the second clock with run low: soft_rst is 1, the slot table scans
            if (hold !== 1'b1 || soft_rst !== 1'b1 || b_busy !== 1'b1) begin
                errors = errors + 1;
                $display("FAIL T5 precondition: second clock of the sequence must have hold=1 soft_rst=1 busy=1 (got hold=%b soft_rst=%b busy=%b)", hold, soft_rst, b_busy);
            end
            c_en = 1'b1;
            @(negedge clk);
            cfg_addr = 10'h24C; cfg_wdata = 32'd1; cfg_we = 1'b1;    // sets C's run flip-flop; B's is 1 already
            @(negedge clk);
            cfg_we = 1'b0;
            repeat (3) @(negedge clk);
            if (hold !== 1'b1 || b_busy !== 1'b1 || eng_c.run !== 1'b1 || eng_b.run !== 1'b1) begin
                errors = errors + 1;
                $display("FAIL T5 precondition: before the release hold=1 busy=1 and both run flip-flops 1 (got hold=%b busy=%b run_b=%b run_c=%b)", hold, b_busy, eng_b.run, eng_c.run);
            end
            c_go = 1'b1;
            w = 0;
            while (hold && w < 3000) begin
                @(negedge clk);
                if (rnd(1 << rate) == 0) pin_in = pin_in ^ (4'd1 << rnd(4));     // the pins keep moving during the sequence
                w = w + 1;
            end
            if (w >= 3000) begin
                errors = errors + 1;
                $display("FAIL T5 the sequence did not release the engine (busy did not fall)");
            end
            // this is the first clock with the run input high again
            n_srst = n_srst + 1;
            if (b_sa !== 6'd0 || b_sw !== {m_hi0, m_lo0}) begin
                errors = errors + 1;
                $display("FAIL T5 at the release engine B shows slot=%0d word=%h (got); slot 0 word=%h (exp); stopped in slot %0d", b_sa, b_sw, {m_hi0, m_lo0}, stop_slot);
            end
            if ({eng_b.u_core.g_rl.u_rl.state, eng_b.u_core.g_rl.u_rl.run_count, eng_b.u_core.g_rl.u_rl.last_bit} !==
                {eng_c.u_core.g_rl.u_rl.state, eng_c.u_core.g_rl.u_rl.run_count, eng_c.u_core.g_rl.u_rl.last_bit}) begin
                errors = errors + 1;
                $display("FAIL T5 at the release the run-length counter of engine B is not that of a fresh engine (got state=%b run_count=%0d last_bit=%b, exp state=%b run_count=%0d last_bit=%b)",
                         eng_b.u_core.g_rl.u_rl.state, eng_b.u_core.g_rl.u_rl.run_count, eng_b.u_core.g_rl.u_rl.last_bit,
                         eng_c.u_core.g_rl.u_rl.state, eng_c.u_core.g_rl.u_rl.run_count, eng_c.u_core.g_rl.u_rl.last_bit);
            end
            prev_sa_c = b_sa; prev_pin_c = {b_pout, b_poe};
            if (vb !== vc) begin
                mism_c = mism_c + 1;
                $display("T5 MISMATCH in the release clock: b=%0h c=%0h xor=%0h", vb, vc, vb ^ vc);
            end
            armed_c = 1'b1;
            run_clocks = 300 + rnd(1200);
            for (i = 0; i < run_clocks; i = i + 1) begin
                @(negedge clk);
                if (rnd(1 << rate) == 0) pin_in = pin_in ^ (4'd1 << rnd(4));
                if (rnd(64) == 0) fifo_ready = !fifo_ready;
                if (rnd(64) == 0) peer_in = !peer_in;
                if (rnd(32) == 0) tx_word = r32(0);
            end
            armed_c = 1'b0;
            c_go = 1'b0;
            wr(10'h24C, 32'd0);
            repeat (20) @(negedge clk);
            c_en = 1'b0;
`else
            wr(10'h24C, 32'd0);
            repeat (20) @(negedge clk);
            // ---- T3: the stopped engine B presents slot 0 and slot 0's word (after busy = 0), for 30 clocks
            w = 0;
            while (b_busy && w < 3000) begin
                @(negedge clk);
                w = w + 1;
            end
            if (w >= 3000) begin
                errors = errors + 1;
                $display("FAIL T3 busy did not fall after the stop");
            end
            for (i = 0; i < 30; i = i + 1) begin
                @(negedge clk);
                if (b_sa !== 6'd0 || b_sw !== {m_hi0, m_lo0}) begin
                    errors = errors + 1;
                    if (i < 2) begin
                        $display("FAIL T3 stopped in slot %0d: engine B shows slot=%0d word=%h (got); slot 0 word=%h (exp), clock %0d after busy=0", stop_slot, b_sa, b_sw, {m_hi0, m_lo0}, i);
                    end
                end
            end
            // ---- T4: restart with no new program: the first word the running engine B uses is slot 0's
            @(negedge clk);
            cfg_addr = 10'h24C; cfg_wdata = 32'd1; cfg_we = 1'b1;
            @(negedge clk);
            cfg_we = 1'b0;
            repeat (2) @(negedge clk);
            if (b_sa === 6'd0 && b_sw !== {m_hi0, m_lo0}) begin
                errors = errors + 1;
                $display("FAIL T4 restart: engine B runs slot 0 with word=%h (got), slot 0 word=%h (exp)", b_sw, {m_hi0, m_lo0});
            end
            wr(10'h24C, 32'd0);
            repeat (20) @(negedge clk);
`endif
        end
        repeat (20) @(negedge clk);
`ifdef TB_SRST
        $display("T5 soft reset of a running engine: %0d sequences; %0d clocks compared with a fresh start, %0d differ (%0d in a port other than lfsr_val); engine B after the release: %0d pin changes, %0d tx pulls, %0d rx pushes, %0d slot changes, %0d row hits, %0d default transitions",
                 n_srst, clocks_c, mism_c, mism_o, n_pin_c, n_pull_c, n_push_c, n_slot_c, n_row_c, n_et_c);
`ifdef TB_CPLAIN
        if (1'b0) begin
`else
        if (mism_c != 0) begin
`endif
            errors = errors + 1;
            $display("FAIL T5 after a soft reset while running the engine differs from the same program started fresh from reset");
        end
        if (n_slot_c < 5) begin
            errors = errors + 1;
            $display("FAIL T5 stimulus too quiet after the release (slot changes %0d)", n_slot_c);
        end
`endif
        $display("lock-step: %0d clocks compared, %0d differ; engine A: %0d pin changes, %0d tx pulls, %0d rx pushes, %0d slot changes, %0d row hits, %0d default transitions; %0d clocks with an X on a compared port (equal in both)", clocks, mism, n_pin, n_pull, n_push, n_slot, n_row, n_et, n_x);
        if (mism != 0) begin
            errors = errors + 1;
            $display("FAIL T1 ports differ");
        end
        if (n_slot < 5) begin                    // a dead run only; the activity totals over all seeds are checked by run_lock_seeds.sh
            errors = errors + 1;
            $display("FAIL T2 stimulus too quiet (pin changes %0d, slot changes %0d, row hits %0d, default transitions %0d)", n_pin, n_slot, n_row, n_et);
        end
        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
            $finish_and_return(1);
        end
    end
    initial begin
        #400000000;
        $display("FAIL watchdog");
        $display("RESULT: FAIL (watchdog)");
        $finish_and_return(1);
    end
endmodule
