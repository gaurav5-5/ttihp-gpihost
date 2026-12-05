// tb_host_readback.v - pin-level test of gp_host_link + gp_cfg_bridge + gp_stream_fifos as wired at the top level.
// The host is driven ONLY through HOST_FRM_N / HOST_DIN, the answer is decoded ONLY from HOST_DOUT / HOST_IRQ
// (black box: no dut.resp). Engines are stand-ins driving the FIFO and telemetry ports. mem_re / mem_we are observed
// on the wires between the host link and the bridge (ports of gp_host_link).
// Response framing checked here: every byte uses the 10-slot frame (lead 0, 8 data bits
// LSB first, trail 0), bytes back to back, IRQ one clock long one slot after the last byte.
// CRC: own implementation from the protocol description (CRC-16/CCITT-FALSE, poly 0x1021, init 0xFFFF, MSB first).
`timescale 1ns/1ps
module tb_host_readback;
    reg clk = 1'b0, rst_n = 1'b0, pin_frm = 1'b1, pin_din = 1'b0;
    always #5 clk = ~clk;

    // ---- engine / block stand-ins ----
    reg  [2:0]  eng_rx_push = 3'd0, eng_tx_pull = 3'd0;
    reg  [95:0] eng_rx_word = 96'd0, e_rxsr = 96'd0;
    reg  [3:0]  busy = 4'd0;
    reg  [13:0] pi = 14'd0;
    reg  [7:0]  bx_bo = 8'd0;
    reg  [47:0] e_lfsr = 48'd0;
    reg  [2:0]  e_flag0 = 3'd0, e_fail = 3'd0;

    wire        pin_dout, pin_irq, mem_we, mem_re, reg_we, irq_att, pm_we, cfg_clr;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata, mem_rdata, reg_addr, reg_rdata;
    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [3:0]  blk_we, run_ctrl, soft_rst;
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
        .run_ctrl(run_ctrl), .soft_rst(soft_rst), .fifo_flush(fifo_flush), .rx_pop(rx_pop), .tx_push(tx_push),
        .pipe_cfg(pipe_cfg), .cfg_filt_bypass(cfg_filt_bypass),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf), .busy(busy), .pi(pi), .bx_bo(bx_bo),
        .e_lfsr(e_lfsr), .e_flag0(e_flag0), .e_fail(e_fail), .e_rxsr(e_rxsr)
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

    // ---- reference model of what a read must return (documented register table + the 0xE50 layout) ----
    reg [31:0] rxq [0:23];         // 3 engines x 8 entries
    integer    rxn [0:2], txn [0:2];
    reg [2:0]  rxovf_m, txovf_m;
    reg [3:0]  run_m;
    function [31:0] exp_word; input [11:0] wa;
        begin
            exp_word = 32'd0;
            if (wa >= 12'hE40 && wa <= 12'hE42) begin
                if (rxn[wa - 12'hE40] != 0) exp_word = rxq[(wa - 12'hE40) * 8];
            end else if (wa == 12'hE50) begin
                // layout (no count crosses a byte):
                // byte e = {rx_ovf[e], tx_ovf[e], rx count e, tx count e}, byte 3 = {run_ctrl, busy}
                exp_word = {run_m, busy,
                            rxovf_m[2], txovf_m[2], rxn[2][2:0], txn[2][2:0],
                            rxovf_m[1], txovf_m[1], rxn[1][2:0], txn[1][2:0],
                            rxovf_m[0], txovf_m[0], rxn[0][2:0], txn[0][2:0]};
            end else if (wa == 12'hE51) begin
                exp_word = {2'b00, pi, 8'h00, bx_bo};
            end else if (wa >= 12'hE52 && wa <= 12'hE54) begin
                exp_word = {14'd0, e_fail[wa - 12'hE52], e_flag0[wa - 12'hE52], e_lfsr[(wa - 12'hE52) * 16 +: 16]};
            end else if (wa >= 12'hE55 && wa <= 12'hE57) begin
                exp_word = e_rxsr[(wa - 12'hE55) * 32 +: 32];
            end
        end
    endfunction
    function [7:0] exp_byte; input [15:0] a; reg [31:0] w;
        begin
            w = exp_word(a[13:2]);
            if (a[15:14] != 2'b00) exp_byte = 8'h00;
            else                   exp_byte = w[a[1:0] * 8 +: 8];
        end
    endfunction
    task check_read; input [15:0] a; input integer len; input [8*40-1:0] id; integer q;
        begin
            if (!rd_ok) fail({id, ": host CRC / A5 / framing"}, 0, 1);
            for (q = 0; q < len; q = q + 1) begin
                nchk = nchk + 1;
                if (rb[q] !== exp_byte(a + q)) fail({id, ": data byte"}, {a + q[15:0], rb[q]}, {a + q[15:0], exp_byte(a + q)});
            end
        end
    endtask
    // engine stand-in: one rx_push with its word in the same cycle
    task eng_push; input integer e; input [31:0] w; integer q;
        begin
            @(negedge clk) begin eng_rx_push[e] = 1'b1; eng_rx_word[e*32 +: 32] = w; end
            @(negedge clk) begin eng_rx_push[e] = 1'b0; eng_rx_word[e*32 +: 32] = ~w; end
            if (rxn[e] < 4) begin rxq[e * 8 + rxn[e]] = w; rxn[e] = rxn[e] + 1; end
            else rxovf_m[e] = 1'b1;
        end
    endtask
    task model_pop; input integer e; integer q;
        begin
            if (rxn[e] != 0) begin
                for (q = 0; q < 7; q = q + 1) rxq[e * 8 + q] = rxq[e * 8 + q + 1];
                rxn[e] = rxn[e] - 1;
            end
        end
    endtask

    integer i, k, q;
    // soft_rst strobes at the bridge port, and the HOST_IRQ monitor of HR15
    integer n_srp [0:3], srp0 [0:3];
    integer m8_on = 0, m8_t = 0, m8_fall = -1, m8_low = -1, m8_rise = -1, m8_rises = 0;
    reg     m8_prev = 1'b1;
    integer n_rwe = 0, n_pop = 0;               // reg_we pulses (host link port), rx_pop pulses of any FIFO (bridge port)
    initial for (q = 0; q < 4; q = q + 1) n_srp[q] = 0;
    always @(posedge clk) begin
        if (reg_we) n_rwe = n_rwe + 1;
        if (|rx_pop) n_pop = n_pop + 1;
        if (soft_rst[0]) n_srp[0] = n_srp[0] + 1;
        if (soft_rst[1]) n_srp[1] = n_srp[1] + 1;
        if (soft_rst[2]) n_srp[2] = n_srp[2] + 1;
        if (soft_rst[3]) n_srp[3] = n_srp[3] + 1;
        if (m8_on) begin
            m8_t = m8_t + 1;
            if (!pin_frm && (m8_fall < 0)) m8_fall = m8_t;
            if ((m8_fall >= 0) && (m8_low < 0) && !pin_irq) m8_low = m8_t;
            if ((m8_low >= 0) && pin_irq && !m8_prev) begin
                m8_rises = m8_rises + 1;
                if (m8_rise < 0) m8_rise = m8_t;
            end
            m8_prev = pin_irq;
        end
    end
    reg [7:0] b, ca;
    reg [3:0] run0;
    reg [15:0] d_rwe, d_pop, d_s0, d_s1, d_s2, d_s3;
    reg [23:0] fw;
    reg [8:0]  cnt0;
    reg [31:0] hd0;
    integer    n_skip, n_flip, rwe0, pop0, irq0p;
    integer    t_end, d00, d01;
    initial begin
        errors = 0; pc = 0; irqs = 0; irq_pc = 0; irq_len = 0; n_re = 0; n_we = 0; irq_prev = 1'b0; N = 4;
        for (i = 0; i < 3; i = i + 1) begin rxn[i] = 0; txn[i] = 0; end
        for (i = 0; i < 24; i = i + 1) rxq[i] = 32'd0;
        rxovf_m = 3'd0; txovf_m = 3'd0; run_m = 4'd0;
        rst_n = 1'b0; repeat (8) @(posedge clk); rst_n = 1'b1; repeat (4) @(posedge clk);

        // ---- HR1 the base registers through the whole stack ----
        reg_read(8'h00, b); expect("HR1 divider reads 4 after reset", b, 8'h04);
        reg_read(8'h01, b); expect("HR1 status last_ok", b, 8'h01);

        // ---- HR2 bridged registers 0x02..0x07 ----
        reg_write(8'h03, 8'h05); run_m = 4'h5;
        reg_read(8'h03, b); expect("HR2 REG 0x03 run_ctrl", b, 8'h05);
        busy = 4'h9; bx_bo = 8'h3C;
        reg_read(8'h04, b); expect("HR2 REG 0x04 busy_vec", b, 8'h09);
        reg_read(8'h06, b); expect("HR2 REG 0x06 bx_bo", b, 8'h3C);
        reg_read(8'h05, b); expect("HR2 REG 0x05 fifo_stat (all empty)", b, 8'h00);
        reg_read(8'h07, b); expect("HR2 REG 0x07 ovf_flags", b, 8'h00);
        reg_read(8'h08, b); expect("HR2 REG 0x08 reads 0", b, 8'h00);
        reg_write(8'h02, 8'h00);
        reg_read(8'h02, b); expect("HR2 REG 0x02 irq_mask", b, 8'h00);
        reg_write(8'h03, 8'h00); run_m = 4'h0;

        // ---- HR3 BLOCK_READ of the telemetry window ----
        pi = 14'h1A5B; e_lfsr = {16'hA1B2, 16'hC3D4, 16'hE5F6}; e_flag0 = 3'b010; e_fail = 3'b100;
        e_rxsr = {32'h76543210, 32'hFEDCBA98, 32'h13579BDF}; busy = 4'h6;
        block_read(16'h3940, 32, -1);
        check_read(16'h3940, 32, "HR3 telemetry 0xE50..0xE57");

        // ---- HR4 BLOCK_READ with a bad header CRC: 0x3C + IRQ, mem_re never pulsed ----
        block_read_badcrc(16'h3940, 8);
        reg_read(8'h01, b); expect("HR4 status shows crc_err", b, 8'h02);

        // ---- HR5 RX head read is non-destructive; only an explicit pop removes a word ----
        eng_push(0, 32'hC0FFEE01); eng_push(0, 32'hC0FFEE02); eng_push(0, 32'hC0FFEE03);
        block_read(16'h3900, 4, -1);
        check_read(16'h3900, 4, "HR5 first read of RX0 head");
        block_read(16'h3900, 4, 13);                       // bit 13 of the answer flipped on the wire
        if (rd_ok) fail("HR5 corrupted answer must fail the host CRC check", 1, 0);
        block_read(16'h3900, 4, -1);
        check_read(16'h3900, 4, "HR5 retry after line noise: same word");
        expect("HR5 retry returned word 1", {rb[3], rb[2], rb[1], rb[0]}, 32'hC0FFEE01);
        reg_read(8'h05, b); expect("HR5 fifo_stat rx0 non-empty", b, 8'h08);
        reg_write(8'h05, 8'h01); model_pop(0);            // pop through REG_WRITE 0x05
        block_read(16'h3900, 4, -1);
        check_read(16'h3900, 4, "HR5 after REG_WRITE 0x05 pop");
        expect("HR5 word 2 after first pop", {rb[3], rb[2], rb[1], rb[0]}, 32'hC0FFEE02);
        ld[0] = 8'h00; ld[1] = 8'h10; ld[2] = 8'h00; ld[3] = 8'h00;
        block_load(16'h3884, 4); model_pop(0);            // pop through 0xE21[12]
        block_read(16'h3900, 4, -1);
        check_read(16'h3900, 4, "HR5 after 0xE21 pop");
        expect("HR5 word 3 after second pop", {rb[3], rb[2], rb[1], rb[0]}, 32'hC0FFEE03);
        reg_write(8'h05, 8'h01); model_pop(0);
        block_read(16'h3900, 12, -1);
        check_read(16'h3900, 12, "HR5 empty heads read 0");

        // ---- HR6 zero length, non-readable address, unaligned start ----
        block_read(16'h3940, 0, -1);
        if (!rd_ok) fail("HR6 len 0: CRC / A5", 0, 1);
        expect("HR6 len 0 answers FF FF A5", {rb[0], rb[1], rb[2]}, 24'hFFFFA5);
        block_read(16'h0000, 3, -1);
        check_read(16'h0000, 3, "HR6 config space reads 0");
        block_read(16'h3941, 6, -1);
        check_read(16'h3941, 6, "HR6 unaligned 0x3941 len 6");

        // ---- HR7 the whole readable window at N = 1 ----
        eng_push(1, 32'h11110001); eng_push(1, 32'h11110002); eng_push(2, 32'h22220001);
        eng_push(0, 32'h00000A0A);
        set_div(8'h01);                                   // the answer to this write already runs at N = 1
        block_read(16'h3900, 96, -1);
        check_read(16'h3900, 96, "HR7 window 0x3900..0x395F at N=1");

        // ---- HR8 odd divider N = 7 ----
        set_div(8'h07);
        block_read(16'h3948, 12, -1);
        check_read(16'h3948, 12, "HR8 N=7");
        set_div(8'h04);
        reg_read(8'h00, b); expect("HR8 divider back to 4", b, 8'h04);

        // ---- HR11 BLOCK_LOAD to 0xE30 pushes the TX FIFO of E0 ----
        ld[0] = 8'h11; ld[1] = 8'h22; ld[2] = 8'h33; ld[3] = 8'h44;
        block_load(16'h38C0, 4); txn[0] = 1;
        expect("HR11 E0 fifo_ready after push", eng_fifo_ready, 3'b001);
        expect("HR11 E0 tx_word", eng_tx_word[31:0], 32'h44332211);
        block_read(16'h3940, 4, -1);
        check_read(16'h3940, 4, "HR11 0xE50 shows tx0 count 1");
        @(negedge clk) eng_tx_pull[0] = 1'b1; @(negedge clk) eng_tx_pull[0] = 1'b0; txn[0] = 0;
        @(posedge clk); #1 expect("HR11 E0 TX empty after pull", eng_fifo_ready, 3'b000);

        // ---- HR10 unknown opcode 0x12 still answers F0 ----
        fb[0] = 8'h12; fbn = 1; send_frame; get_answer(1, "opcode 0x12");
        expect("HR10 opcode 0x12 answered F0", rb[0], 8'hF0); idle_gap;

        // ---- HR9 HOST_IRQ attention level while idle (mask bit 0 = RX0 non-empty) ----
        reg_write(8'h02, 8'h01);
        repeat (20) @(posedge clk);
        expect("HR9 RX0 non-empty and masked: IRQ high while idle", pin_irq, 1'b1);
        reg_write(8'h05, 8'h01); model_pop(0);            // RX0 now empty
        q = 0;
        for (k = 0; k < 20; k = k + 1) begin @(posedge clk); if (pin_irq) q = q + 1; end
        expect("HR9 RX0 empty: IRQ low while idle", q, 0);
        reg_write(8'h02, 8'h00);

        // ---- HR12 a BLOCK_READ still works after all of the above, and status is clean ----
        block_read(16'h3904, 8, -1);
        check_read(16'h3904, 8, "HR12 RX1/RX2 heads");

        // ---- HR13 overflow flags through REG_READ 0x07 / 0x05 and 0xE50; the flush of engine 1 clears them ----
        eng_push(1, 32'h11110003); eng_push(1, 32'h11110004); eng_push(1, 32'h11110005);   // RX1 held 2: the 5th overflows
        reg_read(8'h07, b); expect("HR13 REG 0x07 ovf_flags after an RX1 overflow", b, {2'b00, txovf_m, rxovf_m});
        reg_read(8'h05, b); expect("HR13 REG 0x05 fifo_stat", b, {2'b00, rxn[2] != 0, rxn[1] != 0, rxn[0] != 0, 3'b000});
        block_read(16'h3940, 4, -1);
        check_read(16'h3940, 4, "HR13 0xE50 shows the overflow");
        ld[0] = 8'h00; ld[1] = 8'h02; ld[2] = 8'h00; ld[3] = 8'h00;
        block_load(16'h3884, 4);                           // 0xE21[9]: flush engine 1
        rxn[1] = 0; rxovf_m[1] = 1'b0; txn[1] = 0; txovf_m[1] = 1'b0;
        reg_read(8'h07, b); expect("HR13 REG 0x07 after the flush of engine 1", b, {2'b00, txovf_m, rxovf_m});
        block_read(16'h3940, 4, -1);
        check_read(16'h3940, 4, "HR13 0xE50 after the flush");

        // ---- HR14 REG 0x02 (irq_mask) written and read back at pin level, every bit ----
        for (k = 0; k < 8; k = k + 1) begin
            reg_write(8'h02, 8'd1 << k);
            reg_read(8'h02, b); expect("HR14 REG_READ 0x02 walking 1", {k[7:0], b}, {k[7:0], 8'd1 << k});
        end
        reg_write(8'h02, 8'h00);

        // ---- HR15 HOST_IRQ with attention set, across a frame: high while idle, drops during the frame, rises at
        //      the completion slot (the answer decodes from that edge), stays high afterwards ----
        reg_write(8'h02, 8'h08);                          // attention source: TX0 empty, which it is
        repeat (10) @(posedge clk);
        expect("HR15 attention: IRQ high while idle", pin_irq, 1'b1);
        m8_on = 1;
        fb[0] = 8'h02; fb[1] = 8'h02; fbn = 2;
        send_frame; get_answer(1, "HR15 REG_READ 0x02");
        expect("HR15 answer decoded backwards from the IRQ rise", {frame_ok[0], rb[0]}, {1'b1, 8'h08});
        repeat (20) @(posedge clk);
        m8_on = 0;
        expect("HR15 IRQ dropped during the frame", (m8_low >= 0) && (m8_low - m8_fall < 8 * N), 1'b1);
        expect("HR15 IRQ low from the drop to the completion slot (one rise)", m8_rises, 1);
        expect("HR15 IRQ high again after completion (attention persists)", pin_irq, 1'b1);
        $display("INFO HR15 HOST_IRQ fell %0d clocks after the first edge with HOST_FRM_N low, rose %0d clocks after it",
                 m8_low - m8_fall, m8_rise - m8_fall);
        reg_write(8'h02, 8'h00);

        // ---- HR16 a single 1 walked through REG_WRITE 0x03 (read back), 0x04 (soft_rst strobes at the bridge port,
        //      all blocks stopped), 0x05 (pops, seen in 0xE50 at pin level) ----
        for (k = 0; k < 8; k = k + 1) begin
            reg_write(8'h03, 8'd1 << k); run_m = 4'hF & (4'd1 << k);
            reg_read(8'h03, b); expect("HR16 REG_READ 0x03 after REG_WRITE 0x03 walking 1", {k[7:0], b}, {k[7:0], 4'd0, run_m});
        end
        reg_write(8'h03, 8'h00); run_m = 4'h0;
        for (k = 0; k < 8; k = k + 1) begin
            for (q = 0; q < 4; q = q + 1) srp0[q] = n_srp[q];
            reg_write(8'h04, 8'd1 << k);
            expect("HR16 REG_WRITE 0x04 walking 1 -> soft_rst strobes {bx, E2, E1, E0}",
                   {k[7:0], n_srp[3] - srp0[3], n_srp[2] - srp0[2], n_srp[1] - srp0[1], n_srp[0] - srp0[0]},
                   {k[7:0], (k == 3) ? 32'd1 : 32'd0, (k == 2) ? 32'd1 : 32'd0, (k == 1) ? 32'd1 : 32'd0, (k == 0) ? 32'd1 : 32'd0});
        end
        for (k = 0; k < 8; k = k + 1) begin
            for (q = 0; q < 3; q = q + 1) if (rxn[q] == 0) eng_push(q, 32'h5E000000 + 16 * k + q);
            reg_write(8'h05, 8'd1 << k);
            if (k < 3) model_pop(k);
            block_read(16'h3940, 4, -1);
            check_read(16'h3940, 4, "HR16 REG_WRITE 0x05 walking 1: 0xE50");
        end

        // ---- HR17 REG_WRITE check byte: 01 addr data ~(addr ^ data) for addr >= 0x02 ----
        // every single-bit flip of address (staying >= 0x02), data and check byte, for a pop, a soft reset and a run
        // write: answer 3C, REG 0x01 then reads crc_err = 1 / last_ok = 0, no reg_we, no strobe, no state change; the
        // good frame right after it works
        reg_write(8'h03, 8'h00); run_m = 4'h0;
        n_skip = 0; n_flip = 0;
        for (k = 0; k < 3; k = k + 1) begin
            ca = 8'h05 - k[7:0];                                         // 0x05 pop, 0x04 soft reset, 0x03 run
            for (q = 0; q < 24; q = q + 1) begin
                while (rxn[0] < 2) eng_push(0, 32'hC0DE0000 + 256 * k + q + 16 * rxn[0]);
                fw = {~(ca ^ 8'h01), 8'h01, ca} ^ (24'd1 << q);
                if (fw[7:0] < 8'h02) begin
                    n_skip = n_skip + 1;                                 // lands on 0x00 / 0x01: unchecked base frame
                end else begin
                    n_flip = n_flip + 1;
                    rwe0 = n_rwe; pop0 = n_pop; for (i = 0; i < 4; i = i + 1) srp0[i] = n_srp[i];
                    cnt0 = rx_cnt; hd0 = rx_head[31:0]; run0 = run_ctrl;
                    reg_write_chk(fw[7:0], fw[15:8], fw[23:16]);
                    expect("HR17 flipped frame answered 3C", {k[3:0], q[7:0], frame_ok[0], rb[0]}, {k[3:0], q[7:0], 1'b1, 8'h3C});
                    d_rwe = n_rwe - rwe0; d_pop = n_pop - pop0;
                    d_s0 = n_srp[0] - srp0[0]; d_s1 = n_srp[1] - srp0[1]; d_s2 = n_srp[2] - srp0[2]; d_s3 = n_srp[3] - srp0[3];
                    expect("HR17 flipped frame: no reg_we, no pop, no soft_rst",
                           {k[3:0], q[7:0], d_rwe, d_pop, d_s0, d_s1, d_s2, d_s3}, {k[3:0], q[7:0], 96'd0});
                    expect("HR17 flipped frame: rx_cnt, RX0 head, run_ctrl unchanged",
                           {k[3:0], q[7:0], rx_cnt, rx_head[31:0], run_ctrl}, {k[3:0], q[7:0], cnt0, hd0, run0});
                    reg_read(8'h01, b);
                    expect("HR17 REG 0x01 after a rejected frame: crc_err 1, last_ok 0", {k[3:0], q[7:0], b}, {k[3:0], q[7:0], 8'h02});
                    block_read(16'h3900, 4, -1); check_read(16'h3900, 4, "HR17 RX0 head after a rejected frame");
                    block_read(16'h3940, 4, -1); check_read(16'h3940, 4, "HR17 0xE50 after a rejected frame");
                    // the next frame: the good one
                    rwe0 = n_rwe; srp0[0] = n_srp[0];
                    reg_write(ca, 8'h01);
                    if (k == 0) model_pop(0);
                    if (k == 2) run_m = 4'h1;
                    expect("HR17 good frame after the rejected one: one reg_we, effect",
                           {k[3:0], q[7:0], n_rwe - rwe0, n_srp[0] - srp0[0], run_ctrl},
                           {k[3:0], q[7:0], 32'd1, (k == 1) ? 32'd1 : 32'd0, run_m});
                    block_read(16'h3940, 4, -1); check_read(16'h3940, 4, "HR17 0xE50 after the good frame");
                    if (k == 2) begin reg_write(8'h03, 8'h00); run_m = 4'h0; end
                    reg_read(8'h01, b);
                    expect("HR17 REG 0x01 after the good frame: last_ok 1", {k[3:0], q[7:0], b}, {k[3:0], q[7:0], 8'h01});
                end
            end
        end
        expect("HR17 flips tested / skipped (into 0x00/0x01)", {n_flip, n_skip}, {32'd69, 32'd3});
        // unserved addresses 0x08..0xFF also carry the check byte: A5 with a good one (nothing written), 3C with a bad one
        rwe0 = n_rwe;
        reg_write(8'h08, 8'h5A); reg_write(8'hFF, 8'h00);
        reg_write_chk(8'h80, 8'h11, ~(8'h80 ^ 8'h11) ^ 8'h40);
        expect("HR17 0x80 with a bad check byte answered 3C", {frame_ok[0], rb[0]}, {1'b1, 8'h3C});
        expect("HR17 unserved addresses: no reg_we", n_rwe - rwe0, 0);
        reg_read(8'h01, b); expect("HR17 REG 0x01 after the bad 0x80 frame", b, 8'h02);
        // 0x00 / 0x01 keep the base 3-byte frame (the base suite checks the timing); a flip of 0x04 into 0x00 is not caught:
        // the link takes 01 00 data as a divider write and ignores the 4th byte (known limit of the host rules)
        irq0p = irqs;
        fb[0] = 8'h01; fb[1] = 8'h00; fb[2] = 8'h02; fb[3] = ~(8'h04 ^ 8'h02); fbn = 4;
        send_frame; repeat (40 * N) @(posedge clk);
        irq0p = irqs - irq0p;
        N = 2; reg_read(8'h00, b);
        $display("PROBE HR17 frame 01 04 02 FB with address bit 2 flipped (01 00 02 FB): %0d answer IRQ, divider now reads %0d",
                 irq0p, b);
        set_div(8'd4);
        block_read(16'h3940, 4, -1); check_read(16'h3940, 4, "HR17 0xE50 at the end");

        // ---- HR18: REG_WRITE 0x01 keeps the 3-byte frame 01 01 data (no check byte):
        //      answer A5 at the timing of REG_WRITE 0x00, the other 3-byte write (answer delay from HOST_FRM_N
        //      rising, equal within one bit period: the answer slots follow the free-running bit tick); no reg_we; the
        //      divider unchanged; REG_READ 0x01 then shows last_ok 1, crc_err 0 (a rejected frame set crc_err just before)
        for (k = 0; k < 4; k = k + 1) begin
            ca = (k == 0) ? 8'h00 : ((k == 1) ? 8'h5A : ((k == 2) ? 8'hFE : 8'hFF));
            fb[0] = 8'h01; fb[1] = 8'h00; fb[2] = N[7:0]; fbn = 3;                 // reference: divider rewritten
            send_frame; t_end = pc; get_answer(1, "HR18 REG_WRITE 0x00"); d00 = irq_pc - t_end; idle_gap;
            expect("HR18 reference REG_WRITE 0x00 answered A5", {ca, frame_ok[0], rb[0]}, {ca, 1'b1, 8'hA5});
            reg_write_chk(8'h80, 8'h11, 8'h00);                                    // wrong check byte (0x6E)
            expect("HR18 a rejected checked frame before it: 3C", {ca, frame_ok[0], rb[0]}, {ca, 1'b1, 8'h3C});
            rwe0 = n_rwe;
            fb[0] = 8'h01; fb[1] = 8'h01; fb[2] = ca; fbn = 3;
            send_frame; t_end = pc; get_answer(1, "HR18 REG_WRITE 0x01"); d01 = irq_pc - t_end; idle_gap;
            $display("INFO HR18 N=%0d data %h: answer IRQ %0d clocks after FRM rising (REG_WRITE 0x00: %0d)", N, ca, d01, d00);
            expect("HR18 REG_WRITE 0x01 (3-byte base frame) answered A5", {ca, frame_ok[0], rb[0]}, {ca, 1'b1, 8'hA5});
            expect("HR18 REG_WRITE 0x01 answer at REG_WRITE 0x00 timing (+-N clocks)",
                   {ca, (d01 >= d00 - N) && (d01 <= d00 + N)}, {ca, 1'b1});
            expect("HR18 REG_WRITE 0x01: no reg_we", {ca, n_rwe - rwe0}, {ca, 32'd0});
            reg_read(8'h01, b); expect("HR18 REG_READ 0x01 after it: last_ok 1, crc_err 0", {ca, b}, {ca, 8'h01});
            reg_read(8'h00, b); expect("HR18 divider unchanged by REG_WRITE 0x01", {ca, b}, {ca, N[7:0]});
        end

        // ---- HR19: a divider just above 128 (129) and the largest (255): REG_READ of
        //      the divider and of a bridged register, and a BLOCK_READ, decoded at the pins ----
        for (k = 0; k < 2; k = k + 1) begin
            ca = (k == 0) ? 8'd129 : 8'd255;
            set_div(ca);
            reg_read(8'h00, b); expect("HR19 REG_READ 0x00 at N > 128 reads the divider", {ca, b}, {ca, ca});
            reg_read(8'h03, b); expect("HR19 REG_READ 0x03 (bridged) at N > 128", {ca, b}, {ca, 4'd0, run_m});
            block_read(16'h3940, 8, -1);
            if (k == 0) check_read(16'h3940, 8, "HR19 BLOCK_READ 0x3940 len 8 at N=129");
            else        check_read(16'h3940, 8, "HR19 BLOCK_READ 0x3940 len 8 at N=255");
        end
        // back to N = 4 in one write, recorded as a PROBE (not pass/fail): the A5 answer runs at the new N (10 slots of 4
        // clocks) and starts once the last bit is sampled, in its middle, about 127 clocks before the host raises
        // HOST_FRM_N; so it ends before the frame does (REG_WRITE 0x00 path); set_div cannot
        // decode it, because it waits for the IRQ only after the frame
        irq0p = irqs;
        fb[0] = 8'h01; fb[1] = 8'h00; fb[2] = 8'd4; fbn = 3;
        send_frame; irq0p = irqs - irq0p; N = 4; repeat (40 * N) @(posedge clk);
        $display("PROBE HR19 REG_WRITE 0x00 from N=255 to 4: %0d answer IRQ before HOST_FRM_N rose", irq0p);
        reg_read(8'h00, b); expect("HR19 divider back to 4", b, 8'h04);

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
    initial begin #50000000; $display("FAIL watchdog timeout"); $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
