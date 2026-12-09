// tb_host_abandon.v - abandoned-frame test of gp_host_link. The host raises HOST_FRM_N in the middle of a frame (between
// bytes, between bits, or inside a bit). Requirement: a frame ends when FRM_N is high. A byte whose last bit is sampled
// while the chip sees FRM_N high is dropped, the link goes back to idle with no answer and no completion IRQ. A frame start
// is taken only after FRM_N was high for at least H = max(N, 4) clocks: a following frame that starts earlier is ignored
// entirely (never picked up in the middle); one that starts after H or more clocks is received and answered as usual.
// Black box: the host drives FRM/DIN only, the answer is read from DOUT/IRQ, the memory / register strobes are observed on
// the ports of gp_host_link (mem_we, mem_addr, mem_wdata, mem_re, reg_we, reg_addr). Nothing inside the design is read.
// Oracle, from the frame format and the "sample in the middle of the bit" rule (not from the RTL text):
//   bit k of the frame is presented for ph clocks (ph = 0..N-1) when FRM_N rises. Bits 0..k-1 are accepted. Bit k is
//   accepted only if its sample point, floor(N/2) clocks after the first clock the chip can see the bit, comes before the
//   rise reaches the chip; both travel through 2-flop synchronisers, so that is ph >= floor(N/2) + 1 (pmin below).
//   A frame is complete when all its bits are accepted (then it is answered); otherwise it is abandoned. A frame cut before
//   its first bit is accepted (an orphan) is abandoned as well: silent (no answer F0; see tb_host_link.v T6).
// Frame kinds: 0 BLOCK_LOAD 12 bytes, 1 BLOCK_LOAD 1 byte, 2 REG_WRITE 0x04 (checked), 3 REG_READ 0x00, 4 REG_WRITE 0x00
// (divider, same value), 5 REG_READ 0x04 (bridged), 6 BLOCK_READ 4 bytes, 7 BLOCK_LOAD 40 bytes (more than 16 payload bytes
// remain at most abandon points). Dividers 4 (reset value), 1, 2, 3 in full; 5 and 8 with all kinds and a reduced list of bit
// positions and phases; 16 and 32 with kinds 0, 2, 3, 4, 5, 6, 7 and a reduced list of bit positions; 100 and 255 with kinds 0, 2, 3, 4, 5, 6, 7 and a reduced list of bit positions and phases (the thinning
// is in `sweep`). Holds of FRM_N high between the abandon and the following frame: 1, 2, H-1, H clocks and a long hold.
// Per case it checks: mem_we writes (count, address, data), mem_re and reg_we pulses equal the oracle, no answer bit and no
// IRQ for an abandoned frame, then the first following BLOCK_LOAD is taken only if the hold was >= H (and the frame was
// answered or not accordingly), a second following BLOCK_LOAD is always taken, and the divider is unchanged.
// -D FASTFAIL stops at the first failing case (used by run_mutants.sh).
`timescale 1ns/1ps
module tb_host_abandon;
    reg clk = 1'b0, rst_n = 1'b0, pin_frm = 1'b1, pin_din = 1'b0;
    always #5 clk = ~clk;

    wire        pin_dout, pin_irq, mem_we, mem_re, reg_we;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata, reg_addr;
    wire        irq_att = 1'b0;

    gp_host_link hl (
        .clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din), .pin_dout(pin_dout), .pin_irq(pin_irq),
        .mem_we(mem_we), .mem_re(mem_re), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(8'h00),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(8'h77), .irq_att(irq_att)
    );

    `include "host_bfm.vh"

    // ---- port-level logs ----
    integer     wcnt, rwcnt, dout_hi;
    reg [15:0]  wl_a [0:4095];
    reg [7:0]   wl_d [0:4095];
    reg [7:0]   rw_a [0:63];
    reg [7:0]   rw_d [0:63];
    reg         watch = 1'b0, follow = 1'b0, snap_ok = 1'b0;
    integer     snap_w, snap_rw, snap_irq, snap_dout, snap_re;
    always @(posedge clk) begin
        if (mem_we && wcnt < 4096) begin wl_a[wcnt] = mem_addr; wl_d[wcnt] = mem_wdata; wcnt = wcnt + 1; end
        if (reg_we && rwcnt < 64) begin rw_a[rwcnt] = reg_addr; rw_d[rwcnt] = mem_wdata; rwcnt = rwcnt + 1; end
        if (watch && pin_dout) dout_hi = dout_hi + 1;
    end
    // the snapshot is taken 6 clocks after the first following frame starts: a byte accepted just before the abandon
    // commits one clock after its sample and can land after FRM_N has already fallen again; the following frame's first
    // write is far later than that (5 header bytes)
    always @(negedge pin_frm) if (follow) begin
        follow = 1'b0;
        repeat (6) @(posedge clk);
        snap_w = wcnt; snap_rw = rwcnt; snap_irq = irqs; snap_dout = dout_hi; snap_re = n_re; watch = 1'b0; snap_ok = 1'b1;
    end

    // ---- frames ----
    integer kind, nbits, blen;
    integer H;
    task set_h; begin H = (N < 4) ? 4 : N; end endtask
    task build; input integer kd;
        integer q;
        begin
            kind = kd; blen = 0;
            case (kd)
                0, 1, 7: begin
                    blen = (kd == 0) ? 12 : (kd == 1) ? 1 : 40;
                    for (q = 0; q < blen; q = q + 1) ld[q] = 8'hA0 + q;
                    fb[0] = 8'h10; fb[1] = 8'h00; fb[2] = 8'h01; fb[3] = blen; fb[4] = 8'h00;
                    for (q = 0; q < blen; q = q + 1) fb[5 + q] = ld[q];
                    crc = 16'hFFFF;
                    for (q = 0; q < 5 + blen; q = q + 1) crc_feed(fb[q]);
                    fb[5 + blen] = crc[15:8]; fb[6 + blen] = crc[7:0]; fbn = 7 + blen;
                end
                2: begin fb[0] = 8'h01; fb[1] = 8'h04; fb[2] = 8'h0F; fb[3] = ~(8'h04 ^ 8'h0F); fbn = 4; end
                3: begin fb[0] = 8'h02; fb[1] = 8'h00; fbn = 2; end
                4: begin fb[0] = 8'h01; fb[1] = 8'h00; fb[2] = N; fbn = 3; end
                6: begin
                    fb[0] = 8'h11; fb[1] = 8'h00; fb[2] = 8'h0E; fb[3] = 8'h04; fb[4] = 8'h00;
                    crc = 16'hFFFF; for (q = 0; q < 5; q = q + 1) crc_feed(fb[q]);
                    fb[5] = crc[15:8]; fb[6] = crc[7:0]; fbn = 7;
                end
                default: begin fb[0] = 8'h02; fb[1] = 8'h04; fbn = 2; end
            endcase
            nbits = 8 * fbn;
        end
    endtask

    // send bits 0..k-1 of the frame, present bit k for ph clocks (ph = 0: not at all), then raise FRM_N and clear DIN
    task send_partial; input integer k; input integer ph;
        integer bt;
        begin
            @(negedge clk) pin_frm <= 1'b0;
            tick_n;
            for (bt = 0; bt < k && bt < nbits; bt = bt + 1) begin
                @(negedge clk) pin_din <= fb[bt / 8][bt % 8];
                tick_n;
            end
            if (ph != 0) begin
                @(negedge clk) pin_din <= (k < nbits) ? fb[k / 8][k % 8] : 1'b0;
                repeat (ph) @(posedge clk);
            end
            @(negedge clk) begin pin_frm <= 1'b1; pin_din <= 1'b0; end
        end
    endtask

    integer ncase = 0, nbad = 0, sv;
    integer accepted, acc_bytes, exp_w, exp_rw, exp_re, complete, e0, q2, pmin, taken;
    reg [7:0] rv;
    reg [8*34-1:0] tag;
    task run_case; input integer kd2; input integer k; input integer phs; input integer hd;
        integer irq_b, wait_clk, base;
        begin
            build(kd2);
            pmin = N / 2 + 1;
            accepted = k;
            if (phs >= pmin) accepted = k + 1;
            if (k >= nbits) accepted = nbits;
            if (accepted > nbits) accepted = nbits;
            acc_bytes = accepted / 8;
            complete = (accepted >= nbits);
            exp_w = 0; exp_rw = 0; exp_re = 0;
            if (kd2 == 0 || kd2 == 1 || kd2 == 7) begin
                exp_w = acc_bytes - 5; if (exp_w < 0) exp_w = 0; if (exp_w > blen) exp_w = blen;
            end
            if (kd2 == 2 && complete) exp_rw = 1;
            if (kd2 == 6 && complete) exp_re = 4;
            // a complete frame is answered: only the long hold makes sense then (the answer keeps FRM_N high anyway)
            if (!complete || hd > 3 * N) begin
                e0 = errors; wcnt = 0; rwcnt = 0; dout_hi = 0; irq_b = irqs; base = n_re;
                $swrite(tag, "kind %0d N %0d k %0d ph %0d hold %0d", kd2, N, k, phs, hd);
                send_partial(k, phs);
                watch = !complete; follow = 1'b1; snap_ok = 1'b0;
                wait_clk = (kd2 == 6) ? 100 * N + 8 : 24 * N + 8;
                if (complete) repeat (wait_clk) @(posedge clk);       // let the answer finish
                else if (hd > 1) repeat (hd - 1) @(negedge clk);
                taken = complete || (hd >= H);
                // first following frame: a 2-byte BLOCK_LOAD at 0x0300; taken only if FRM_N was high for >= H clocks
                ld[0] = 8'h5A; ld[1] = 8'hC3;
                fb[0] = 8'h10; fb[1] = 8'h00; fb[2] = 8'h03; fb[3] = 8'h02; fb[4] = 8'h00; fb[5] = ld[0]; fb[6] = ld[1];
                crc = 16'hFFFF;
                for (q2 = 0; q2 < 7; q2 = q2 + 1) crc_feed(fb[q2]);
                fb[7] = crc[15:8]; fb[8] = crc[7:0]; fbn = 9;
                send_frame;
                if (taken) begin
                    get_answer(1, "follow-up 1");
                    expect({tag, ": follow 1 answered A5"}, rb[0], 8'hA5);
                end
                idle_gap;
                // second following frame, always taken: 2 bytes at 0x0320
                ld[0] = 8'h11; ld[1] = 8'h22;
                fb[0] = 8'h10; fb[1] = 8'h20; fb[2] = 8'h03; fb[3] = 8'h02; fb[4] = 8'h00; fb[5] = ld[0]; fb[6] = ld[1];
                crc = 16'hFFFF;
                for (q2 = 0; q2 < 7; q2 = q2 + 1) crc_feed(fb[q2]);
                fb[7] = crc[15:8]; fb[8] = crc[7:0]; fbn = 9;
                send_frame; get_answer(1, "follow-up 2");
                expect({tag, ": follow 2 answered A5"}, rb[0], 8'hA5);
                idle_gap;
                // port-level results at the start of the first following frame
                expect({tag, ": snapshot taken"}, snap_ok, 1);
                expect({tag, ": mem_we count"}, snap_w, exp_w);
                for (q2 = 0; q2 < exp_w && q2 < snap_w; q2 = q2 + 1) begin
                    expect({tag, ": mem_we address"}, wl_a[q2], 16'h0100 + q2);
                    expect({tag, ": mem_we data"}, wl_d[q2], 8'hA0 + q2);
                end
                expect({tag, ": reg_we count"}, snap_rw, exp_rw);
                if (exp_rw == 1) begin expect({tag, ": reg_we address"}, rw_a[0], 8'h04); expect({tag, ": reg_we data"}, rw_d[0], 8'h0F); end
                expect({tag, ": mem_re count"}, snap_re - base, exp_re);
                expect({tag, ": IRQ only if answered"}, snap_irq - irq_b, complete);
                if (!complete) expect({tag, ": DOUT stays 0"}, snap_dout, 0);
                // the first following frame wrote its 2 bytes (only if taken), the second always
                expect({tag, ": follow mem_we count"}, wcnt - snap_w, (taken ? 4 : 2));
                if (wcnt - snap_w == (taken ? 4 : 2)) begin
                    if (taken) begin
                        expect({tag, ": follow 1 addr 0"}, wl_a[snap_w], 16'h0300);
                        expect({tag, ": follow 1 addr 1"}, wl_a[snap_w + 1], 16'h0301);
                        expect({tag, ": follow 1 data 0"}, wl_d[snap_w], 8'h5A);
                        expect({tag, ": follow 1 data 1"}, wl_d[snap_w + 1], 8'hC3);
                    end
                    expect({tag, ": follow 2 addr 0"}, wl_a[wcnt - 2], 16'h0320);
                    expect({tag, ": follow 2 addr 1"}, wl_a[wcnt - 1], 16'h0321);
                    expect({tag, ": follow 2 data 0"}, wl_d[wcnt - 2], 8'h11);
                    expect({tag, ": follow 2 data 1"}, wl_d[wcnt - 1], 8'h22);
                end
                reg_read(8'h00, rv);
                expect({tag, ": divider unchanged"}, rv, N);
                ncase = ncase + 1;
                if (errors != e0) begin
                    nbad = nbad + 1;
                    // recover a wedged link (the unfixed RTL) so that later cases run on a defined state
                    rst_n = 1'b0; repeat (4) @(posedge clk); rst_n = 1'b1; repeat (4) @(posedge clk);
                    pin_frm = 1'b1; pin_din = 1'b0;
                    sv = N; N = 4; set_div(sv);
                end
`ifdef FASTFAIL
                if (errors > 0) begin       // mutation runs: the first failing case is enough
`else
                if (errors > 300) begin
`endif
                    $display("RESULT: FAIL (%0d errors in %0d cases, stopped)", errors, ncase);
                    $finish;
                end
            end
        end
    endtask

    // sweep one divider value. mode 0: everything; 3 (N = 5, 8): all kinds, thinned k and phases; 1 (N = 16, 32): kinds 0, 2-7, thinned k; 2 (N = 100, 255): kinds 0, 2-7,
    // thinned k and phases. Thinned k: bit positions at byte boundaries, mid-byte, the first payload bytes and the tail.
    task sweep; input integer mode;
        integer kd3, k3, p3, lim, ok, ph_list;
        begin
            for (kd3 = 0; kd3 < 8; kd3 = kd3 + 1) begin
                ok = 1;
                if (mode == 1 && !(kd3 == 0 || kd3 == 2 || kd3 == 3 || kd3 == 4 || kd3 == 5 || kd3 == 6 || kd3 == 7)) ok = 0;
                if (mode == 2 && !(kd3 == 0 || kd3 == 2 || kd3 == 3 || kd3 == 4 || kd3 == 5 || kd3 == 6 || kd3 == 7)) ok = 0;
                if (ok) begin
                    build(kd3);
                    lim = nbits + 2;
                    if (kd3 == 0) lim = 152;
                    for (k3 = 0; k3 < lim; k3 = k3 + 1) begin
                        // positions: every bit up to 72 and the tail for the full sweeps; only boundaries and mid-byte for the thin ones
                        ok = 1;
                        if (kd3 == 0 && k3 > 72 && k3 < 128) ok = 0;
                        if (kd3 == 7 && k3 > 72 && k3 < nbits - 24) ok = 0;
                        if (mode != 0 && !((k3 % 8) == 0 || (k3 % 8) == 1 || (k3 % 8) == 7 || k3 == 4 ||
                                           (kd3 == 7 && k3 > 72 && ((k3 % 8) == 0 || k3 == nbits - 1)))) ok = 0;
                        if (mode == 2 && !(k3 == 0 || k3 == 1 || k3 == 7 || k3 == 8 || k3 == 39 || k3 == 40 || k3 == 41 ||
                                           k3 == 15 || k3 == 16 || k3 == 23 || k3 == 47 || k3 == 48 || k3 == 49 || k3 == 55 || k3 == 56 || k3 == 64 || k3 >= nbits - 9)) ok = 0;
                        if (ok) for (p3 = 0; p3 < N; p3 = p3 + 1) begin
                            // phases: all for the full sweeps, around the accept threshold for the thin ones
                            ph_list = 1;
                            if (mode != 0 && !(p3 == 0 || p3 == 1 || p3 == N / 2 - 1 || p3 == N / 2 || p3 == N / 2 + 1 || p3 == N / 2 + 2 || p3 == N - 1)) ph_list = 0;
                            if (mode == 2 && !(p3 == 0 || p3 == N / 2 || p3 == N / 2 + 1 || p3 == N - 1)) ph_list = 0;
                            if (ph_list) begin
                                // hold 1 and H always; the other holds at the phases around the threshold
                                run_case(kd3, k3, p3, 1);
                                run_case(kd3, k3, p3, H);
                                if (p3 == 0 || p3 == N / 2 || p3 == N / 2 + 1 || p3 == N - 1) begin
                                    run_case(kd3, k3, p3, 2);
                                    run_case(kd3, k3, p3, H - 1);
                                    run_case(kd3, k3, p3, 3 * N + 6);
                                end
                            end
                        end
                    end
                end
            end
        end
    endtask

    integer ni;
    reg [8:0] nlist [0:9];
    initial begin
        errors = 0; pc = 0; irqs = 0; irq_pc = 0; irq_len = 0; n_re = 0; n_we = 0; irq_prev = 1'b0; N = 4;
        wcnt = 0; rwcnt = 0; dout_hi = 0; snap_w = 0; snap_rw = 0; snap_irq = 0; snap_dout = 0; snap_re = 0;
        nlist[0] = 4; nlist[1] = 1; nlist[2] = 2; nlist[3] = 3; nlist[4] = 5; nlist[5] = 8;
        nlist[6] = 16; nlist[7] = 32; nlist[8] = 100; nlist[9] = 255;
        rst_n = 1'b0; repeat (8) @(posedge clk); rst_n = 1'b1; repeat (4) @(posedge clk);
        for (ni = 0; ni < 10; ni = ni + 1) begin
            if (ni != 0) set_div(nlist[ni]);       // 0 is the reset divider 4
            N = nlist[ni]; set_h;
            sweep((ni < 4) ? 0 : (ni < 6) ? 3 : (ni < 8) ? 1 : 2);
            $display("INFO N=%0d done, %0d cases so far, %0d with errors", N, ncase, nbad);
        end
        if (errors == 0) $display("RESULT: PASS (0 errors, %0d cases, %0d checks)", ncase, nchk);
        else             $display("RESULT: FAIL (%0d errors, %0d of %0d cases)", errors, nbad, ncase);
        $finish;
    end
    initial begin #20000000000; $display("FAIL watchdog timeout"); $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
