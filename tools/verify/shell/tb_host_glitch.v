// tb_host_glitch.v - FRM_N timing test of gp_host_link: glitches inside a frame, orphan frames, the hold-off before a
// frame start, and the margin of the FRM_N rise at the normal end of a frame. Port-level only: the host drives FRM/DIN
// from a per-clock waveform; answers are decoded from DOUT/IRQ; memory and register strobes are read on the ports of
// gp_host_link.
//
// Specification tested (the oracle is written from it, not from the RTL):
//   H = max(N, 4) clocks.
//   R1 A frame ends when FRM_N is high. A byte whose last bit is sampled while the chip sees FRM_N high is dropped; the link
//      goes idle with no answer, no IRQ and no write from that byte. Bit j (0-based) of a frame whose FRM_N fell at clock 0
//      is presented from clock N*(1+j); it is accepted if FRM_N rises at clock s >= N*(1+j) + floor(N/2) + 1 (both lines
//      pass equal 2-flop synchronisers and the sample point is floor(N/2) clocks into the bit).
//   R2 A frame start (FRM_N falls) is taken only if the link is idle and FRM_N was high for at least H clocks. Otherwise the
//      fall is ignored and so is the whole frame that follows, until FRM_N falls again after a high of at least H clocks;
//      it is never taken up in the middle.
//   R3 So a high glitch of g < H clocks inside a frame abandons the frame and the host's remaining bytes are ignored;
//      bytes accepted before the glitch stay committed. A glitch of g >= H clocks abandons the frame and a
//      new frame starts at its end: the host's remaining bits are parsed as a new frame (residual case, only measured here).
//   R4 An orphan (FRM_N low shorter than the first sample, e.g. a low glitch on idle FRM_N) is silent: no answer, no IRQ,
//      no write; the next frame is taken after a high of H clocks.
//   R5 At the normal end of a frame FRM_N must stay low until the last bit has been presented for floor(N/2)+1 clocks.
//   R6 After reset (hi_cnt resets to 0). Host rule: keep FRM_N high for at least 4 clocks after rst_n rises before the first
//      frame, and never hold FRM_N low across the release of reset. MEASURED boundary (section S5), counted like S3: h = the
//      number of clock edges at which the FRM_N pin is sampled high between the release and the first low sample, the first
//      edge after the release being edge 1 (rst_n rises at a falling clock edge, the pin is high before it). Taken iff
//      h >= 2; h = 1 is refused entirely; so a host that waits 4 clocks is safe with 2 clocks of margin. Why 2 and not 4 as in
//      S3: the chip counts clocks at which its synchronised FRM_N (frm_s) is high, and frm_s is 1 from the release (reset
//      value), so the two synchroniser clocks count before the pin has been seen; after a low sample (S3) they do not
//      (h >= H = max(N,4) is needed there). The test asserts: h = 1 refused, h = 2 and more taken, and 4 or more clocks
//      (the rule) taken. If FRM_N is low at the release no frame starts (the synchronisers start at 1, which would show a
//      false fall 2 clocks later; the counter refuses it): nothing is written, no answer, until FRM_N has been high and
//      falls again after the rule above (section S7, every clock of a running frame).
// Sections: S5 hold-off after reset (R6, boundary), S7 FRM_N low at the release of reset (frame running). S6 hold-off after a CRC error and frame start during an answer. S1 glitch and continue (N 1,2,4,8, g 1,2,H-1; residual g >= H counted), S2 orphan then frame, S3 hold-off,
// S4 end-of-frame margin. -D FASTFAIL stops at the first failing case. -D QUICK thins S1 (every 3rd clock). +SEC=n runs only section n.
`timescale 1ns/1ps
module tb_host_glitch;
    reg clk = 1'b0, rst_n = 1'b0, pin_frm = 1'b1, pin_din = 1'b0;
    always #5 clk = ~clk;
    wire        pin_dout, pin_irq, mem_we, mem_re, reg_we;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata, reg_addr;
    gp_host_link hl (
        .clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din), .pin_dout(pin_dout), .pin_irq(pin_irq),
        .mem_we(mem_we), .mem_re(mem_re), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_addr[7:0] ^ 8'h5A),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(8'h77), .irq_att(1'b0)
    );

    // ---- recorder (ports only) ----
    integer pc = 0, nw, nrw, nre, nirq, errors = 0, ncase = 0, nbad = 0;
    reg     dring [0:65535];
    integer irq_pc [0:63];
    reg [15:0] w_a [0:4095]; reg [7:0] w_d [0:4095];
    reg [7:0]  rw_a [0:63];  reg [7:0] rw_d [0:63];
    reg irq_q = 1'b0;
    always @(posedge clk) begin
        pc = pc + 1;
        dring[pc % 65536] = pin_dout;
        if (pin_irq && !irq_q && nirq < 64) begin irq_pc[nirq] = pc; nirq = nirq + 1; end
        irq_q = pin_irq;
        if (mem_we && nw < 4096) begin w_a[nw] = mem_addr; w_d[nw] = mem_wdata; nw = nw + 1; end
        if (reg_we && nrw < 64) begin rw_a[nrw] = reg_addr; rw_d[nrw] = mem_wdata; nrw = nrw + 1; end
        if (mem_re) nre = nre + 1;
    end
    task clr; begin nw = 0; nrw = 0; nre = 0; nirq = 0; end endtask

    // decode one single-byte answer that ended with IRQ number i (lead 0, 8 bits LSB first, trail 0; IRQ one slot after the
    // last byte); returns dec_ok = framing good, dec_b = the byte. K bytes back to back are decoded with dec_k.
    integer N, dec_ok;
    reg [7:0] dec_b [0:15];
    task dec_k; input integer i; input integer K;
        integer T1, j, bi, s, e, offs;
        begin
            dec_ok = 1;
            if (i >= nirq) dec_ok = 0;
            else begin
                T1 = (irq_pc[i] - 1) - 10 * K * N;
                offs = 1 + (N - 1) / 2;
                for (j = 0; j < K; j = j + 1) begin
                    s = 10 * j;      e = T1 + s * N + offs; if (dring[e % 65536] !== 1'b0) dec_ok = 0;
                    for (bi = 0; bi < 8; bi = bi + 1) begin
                        s = 10 * j + 1 + bi; e = T1 + s * N + offs; dec_b[j][bi] = dring[e % 65536];
                    end
                    s = 10 * j + 9;  e = T1 + s * N + offs; if (dring[e % 65536] !== 1'b0) dec_ok = 0;
                end
            end
        end
    endtask

    // ---- waveform builder / player ----
    integer wl = 0;
    reg wf [0:262143];
    reg wd [0:262143];
    task w_put; input f; input d; input integer n; integer q;
        begin for (q = 0; q < n; q = q + 1) begin wf[wl] = f; wd[wl] = d; wl = wl + 1; end end
    endtask
    reg [7:0] fb [0:255]; integer fbn;
    reg [15:0] crc;
    task crc_feed; input [7:0] bt; integer q;
        begin
            crc = crc ^ {bt, 8'h00};
            for (q = 0; q < 8; q = q + 1) begin
                if (crc[15]) crc = (crc << 1) ^ 16'h1021; else crc = crc << 1;
            end
        end
    endtask
    // FRM low, one idle bit period, nb bits of fb, then bit nb for ph clocks; FRM stays low (caller adds the rise)
    task w_part; input integer nb; input integer ph; integer q;
        begin
            w_put(1'b0, 1'b0, N);
            for (q = 0; q < nb; q = q + 1) w_put(1'b0, fb[q / 8][q % 8], N);
            if (ph > 0) w_put(1'b0, (nb < 8 * fbn) ? fb[nb / 8][nb % 8] : 1'b0, ph);
        end
    endtask
    task w_frame; begin w_part(8 * fbn, 0); end endtask
    integer rel_at = -1;      // play: raise rst_n at the negedge of waveform entry rel_at (-1: never)
    task play; integer q;
        begin
            for (q = 0; q < wl; q = q + 1) @(negedge clk) begin pin_frm <= wf[q]; pin_din <= wd[q]; if (q == rel_at) rst_n <= 1'b1; end
            @(negedge clk) begin pin_frm <= 1'b1; pin_din <= 1'b0; end
            wl = 0;
        end
    endtask

    // ---- frames ----
    reg [7:0] ld [0:255];
    task f_regw; input [7:0] a; input [7:0] d;
        begin fb[0] = 8'h01; fb[1] = a; fb[2] = d; fbn = 3; if (a >= 8'h02) begin fb[3] = ~(a ^ d); fbn = 4; end end
    endtask
    task f_regr; input [7:0] a; begin fb[0] = 8'h02; fb[1] = a; fbn = 2; end endtask
    task f_bload; input [15:0] a; input integer len; integer q;
        begin
            fb[0] = 8'h10; fb[1] = a[7:0]; fb[2] = a[15:8]; fb[3] = len[7:0]; fb[4] = len[15:8];
            for (q = 0; q < len; q = q + 1) fb[5 + q] = ld[q];
            crc = 16'hFFFF; for (q = 0; q < 5 + len; q = q + 1) crc_feed(fb[q]);
            fb[5 + len] = crc[15:8]; fb[6 + len] = crc[7:0]; fbn = 7 + len;
        end
    endtask
    task f_bread; input [15:0] a; input integer len; integer q;
        begin
            fb[0] = 8'h11; fb[1] = a[7:0]; fb[2] = a[15:8]; fb[3] = len[7:0]; fb[4] = len[15:8];
            crc = 16'hFFFF; for (q = 0; q < 5; q = q + 1) crc_feed(fb[q]);
            fb[5] = crc[15:8]; fb[6] = crc[7:0]; fbn = 7;
        end
    endtask

    task bad; input [8*72-1:0] msg; input integer got; input integer exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", msg, got, exp); end
    endtask
    task ex; input [8*72-1:0] msg; input integer got; input integer exp;
        begin if (got !== exp) bad(msg, got, exp); end
    endtask

    integer H;
    task set_h; begin H = (N < 4) ? 4 : N; end endtask
    task settle; begin repeat (20 * N + 40) @(posedge clk); end endtask
    task reset_to; input integer nv;
        begin
            rst_n = 1'b0; pin_frm = 1'b1; pin_din = 1'b0; repeat (4) @(posedge clk); rst_n = 1'b1; repeat (8) @(posedge clk);
            N = 4; wl = 0;
            if (nv != 4) begin f_regw(8'h00, nv); w_frame; play; N = nv; settle; end
            N = nv; set_h; clr; wl = 0;
        end
    endtask

    // the two follow-up frames at the end of a case: BLOCK_LOAD 2 bytes at 0x0300 (A5), REG_READ 0x00 (N)
    task w_follow; begin
        w_put(1'b1, 1'b0, 16 * N + 8);
        ld[0] = 8'h5A; ld[1] = 8'hC3; f_bload(16'h0300, 2); w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
        f_regr(8'h00); w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
    end endtask
    // check the two follow-ups: writes w_a[from], w_a[from+1], and the last two answers A5 and N; returns nothing
    task chk_follow; input [8*40-1:0] tag; input integer from; input integer irq_from;
        begin
            ex({tag, ": follow-up 1 addr 0"}, w_a[from], 16'h0300);
            ex({tag, ": follow-up 1 addr 1"}, w_a[from + 1], 16'h0301);
            ex({tag, ": follow-up 1 data 0"}, w_d[from], 8'h5A);
            ex({tag, ": follow-up 1 data 1"}, w_d[from + 1], 8'hC3);
            dec_k(irq_from, 1); ex({tag, ": follow-up 1 answer framing"}, dec_ok, 1); ex({tag, ": follow-up 1 answer A5"}, dec_b[0], 8'hA5);
            dec_k(irq_from + 1, 1); ex({tag, ": follow-up 2 answer framing"}, dec_ok, 1); ex({tag, ": follow-up 2 answer = divider"}, dec_b[0], N);
        end
    endtask

    integer nn, gg, pp, s, q, A, expw, good, e0, foreign, ndiv, ncl, i, j, kd, ll, hh, hx;
    integer res_n [0:7]; integer res_cnt;
    reg [8*40-1:0] tag;
    integer z_s, z_p, z_pre, z_len, z_k, z_last, z_first;
    reg [7:0] emb [0:15];
    integer pmin, secsel, c_w, c_nw, c_rw, c_dv, c_an;
    reg [7:0] pl [0:11];
    always @(posedge clk) if (errors > 400) begin $display("RESULT: FAIL (%0d errors, stopped)", errors); $finish; end

    initial begin
        N = 4; clr; nirq = 0;
        if (!$value$plusargs("SEC=%d", secsel)) secsel = 0;
        rst_n = 1'b0; repeat (8) @(posedge clk); rst_n = 1'b1; repeat (4) @(posedge clk);

        // ============ S1: a high glitch of g clocks at every clock of the frame, the host keeps sending ============
        // payload 1 embeds "10 00 03 01 00 EE" (a BLOCK_LOAD of 1 byte at 0x0300) at offset 6, payload 2 embeds "01 00 07"
        // (REG_WRITE divider := 7). g < H: the whole rest of the frame must be ignored. g >= H: counted, not asserted.
        for (i = 0; i < 4; i = i + 1) if (secsel == 0 || secsel == 1) begin
            nn = (i == 0) ? 1 : (i == 1) ? 2 : (i == 2) ? 4 : 8;
            reset_to(nn); set_h; pmin = N / 2 + 1;
            for (pp = 1; pp <= 2; pp = pp + 1) begin
                for (j = 0; j < 6; j = j + 1) begin
                    gg = (j == 0) ? 1 : (j == 1) ? 2 : (j == 2) ? H - 1 : (j == 3) ? H : (j == 4) ? H + 1 : 2 * H;
                    if ((j == 1 && gg == 1) || (j == 2 && (H - 1 == 1 || H - 1 == 2))) gg = -1;
                    if (gg > 0) begin
                        ncl = 0; foreign = 0; ndiv = 0; e0 = errors; c_w = 0; c_nw = 0; c_rw = 0; c_dv = 0; c_an = 0;
                        for (s = 1; s <= 97 * N; s = s + 1) begin
`ifdef QUICK
                            if ((s % 3) == 0 || s < 3)
`endif
                            begin
                                for (q = 0; q < 12; q = q + 1) ld[q] = 8'hC0 + q;
                                if (pp == 1) begin ld[6] = 8'h10; ld[7] = 8'h00; ld[8] = 8'h03; ld[9] = 8'h01; ld[10] = 8'h00; ld[11] = 8'hEE; end
                                else         begin ld[6] = 8'h01; ld[7] = 8'h00; ld[8] = 8'h07; end
                                for (q = 0; q < 12; q = q + 1) pl[q] = ld[q];
                                f_bload(16'h0100, 12); w_frame;
                                for (q = 0; q < gg; q = q + 1) wf[s + q] = 1'b1;
                                w_follow; clr; play;
                                A = (s >= pmin) ? ((s - pmin) / N) : 0;
                                expw = A / 8 - 5; if (expw < 0) expw = 0; if (expw > 12) expw = 12;
                                $swrite(tag, "S1 N%0d p%0d g%0d s%0d", N, pp, gg, s);
                                ncl = ncl + 1;
                                if (gg < H) begin
                                    ex({tag, ": total writes"}, nw, expw + 2);
                                    for (q = 0; q < expw && q < nw; q = q + 1) begin
                                        ex({tag, ": write addr"}, w_a[q], 16'h0100 + q);
                                        ex({tag, ": write data"}, w_d[q], pl[q]);
                                    end
                                    ex({tag, ": reg_we"}, nrw, 0);
                                    ex({tag, ": mem_re"}, nre, 0);
                                    ex({tag, ": IRQ count (two follow-ups only)"}, nirq, 2);
                                    if (nw == expw + 2 && nirq == 2) chk_follow(tag, expw, 0);
                                    if (errors != e0) begin
                                        nbad = nbad + 1; e0 = errors;
                                        reset_to(N);
`ifdef FASTFAIL
                                        $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                                    end
                                end else begin
                                    good = 1;
                                    for (q = 0; q < expw && q < nw; q = q + 1) if (w_a[q] !== 16'h0100 + q || w_d[q] !== pl[q]) good = 0;
                                    if (nw < expw) good = 0;
                                    if (!good) c_w = c_w + 1;                       // a write the abandoned frame does not account for
                                    if (nw != expw + 2) c_nw = c_nw + 1;            // the two follow-up writes are not the only others
                                    if (nrw != 0) c_rw = c_rw + 1;                  // a register write strobe
                                    dec_k(nirq - 1, 1);
                                    if (!(dec_ok && dec_b[0] === N)) c_dv = c_dv + 1;   // last answer is not the divider: divider changed or link lost
                                    if (nirq != 2) c_an = c_an + 1;                 // extra or missing answers
                                    if (!good || nw != expw + 2 || nrw != 0 || nirq != 2 || !(dec_ok && dec_b[0] === N)) begin foreign = foreign + 1; reset_to(N); end
                                end
                            end
                        end
                        if (gg >= H) $display("INFO S1 residual N=%0d H=%0d payload=%0d glitch=%0d clocks: %0d positions: %0d differ from the abandoned-frame expectation; of these: write not accounted for %0d, other write count %0d, reg_we %0d, extra/missing answer %0d, divider/answer wrong %0d",
                                              N, H, pp, gg, ncl, foreign, c_w, c_nw, c_rw, c_an, c_dv);
                    end
                end
            end
            $display("INFO S1 N=%0d done, errors so far %0d", N, errors);
        end

        // ============ S2: a low glitch / orphan on idle FRM_N, then a real frame after a high gap of g clocks ============
        // g >= H: the frame is taken and answered; g < H: nothing at all happens (no write, no register, no answer).
        for (i = 0; i < 6; i = i + 1) if (secsel == 0 || secsel == 2) begin
            nn = (i == 0) ? 1 : (i == 1) ? 2 : (i == 2) ? 3 : (i == 3) ? 4 : (i == 4) ? 8 : 16;
            reset_to(nn); set_h;
            for (ll = 0; ll < 2; ll = ll + 1) for (j = 0; j < 10; j = j + 1) for (kd = 0; kd < 5; kd = kd + 1) begin
                gg = (j == 0) ? 1 : (j == 1) ? 2 : (j == 2) ? 3 : (j == 3) ? H - 1 : (j == 4) ? H : (j == 5) ? H + 1 :
                     (j == 6) ? 2 * N : (j == 7) ? 4 * N : (j == 8) ? 8 * N : 12 * N;
                e0 = errors; clr;
                w_put(1'b0, 1'b0, (ll == 0) ? 1 : N); w_put(1'b1, 1'b0, gg);
                case (kd)
                    0: f_regw(8'h00, N);
                    1: f_bread(16'h0E00, 4);
                    2: f_regr(8'h00);
                    3: begin ld[0] = 8'h5A; ld[1] = 8'hC3; f_bload(16'h0300, 2); end
                    default: f_regw(8'h04, 8'h0F);
                endcase
                w_frame; w_put(1'b1, 1'b0, ((kd == 1) ? 90 : 16) * N + 8);
                w_follow; play;
                $swrite(tag, "S2 N%0d L%0d g%0d kind%0d", N, (ll == 0) ? 1 : N, gg, kd);
                if (gg >= H) begin
                    case (kd)
                        0: begin ex({tag, ": answers"}, nirq, 3); dec_k(0, 1); ex({tag, ": A5"}, dec_b[0], 8'hA5); ex({tag, ": writes"}, nw, 2); chk_follow(tag, 0, 1); end
                        1: begin
                            ex({tag, ": answers"}, nirq, 3); ex({tag, ": mem_re"}, nre, 4); ex({tag, ": writes"}, nw, 2);
                            dec_k(0, 7); ex({tag, ": BLOCK_READ framing"}, dec_ok, 1);
                            ex({tag, ": data 0"}, dec_b[0], 8'h5A); ex({tag, ": data 1"}, dec_b[1], 8'h5B);
                            ex({tag, ": data 2"}, dec_b[2], 8'h58); ex({tag, ": data 3"}, dec_b[3], 8'h59); ex({tag, ": A5"}, dec_b[6], 8'hA5);
                            chk_follow(tag, 0, 1);
                        end
                        2: begin ex({tag, ": answers"}, nirq, 3); dec_k(0, 1); ex({tag, ": divider read"}, dec_b[0], N); ex({tag, ": writes"}, nw, 2); chk_follow(tag, 0, 1); end
                        3: begin ex({tag, ": answers"}, nirq, 3); dec_k(0, 1); ex({tag, ": A5"}, dec_b[0], 8'hA5); ex({tag, ": writes"}, nw, 4); chk_follow(tag, 2, 1);
                                 ex({tag, ": load addr 0"}, w_a[0], 16'h0300); ex({tag, ": load data 1"}, w_d[1], 8'hC3); end
                        default: begin ex({tag, ": answers"}, nirq, 3); dec_k(0, 1); ex({tag, ": A5"}, dec_b[0], 8'hA5); ex({tag, ": reg_we"}, nrw, 1);
                                 if (nrw > 0) begin ex({tag, ": reg addr"}, rw_a[0], 8'h04); ex({tag, ": reg data"}, rw_d[0], 8'h0F); end
                                 ex({tag, ": writes"}, nw, 2); chk_follow(tag, 0, 1); end
                    endcase
                end else begin
                    ex({tag, ": too early: answers"}, nirq, 2); ex({tag, ": too early: reg_we"}, nrw, 0);
                    ex({tag, ": too early: mem_re"}, nre, 0); ex({tag, ": too early: writes"}, nw, 2);
                    if (nw == 2 && nirq == 2) chk_follow(tag, 0, 0);
                end
                if (errors != e0) begin
                    nbad = nbad + 1; reset_to(N);
`ifdef FASTFAIL
                    $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                end
            end
            $display("INFO S2 N=%0d done, errors so far %0d", N, errors);
        end

        // ============ S3: the hold-off itself. A frame start after FRM_N was high for h clocks ============
        // a 1-clock low glitch (taken, then abandoned) makes the high time start at a known clock. h < H: the frame is
        // ignored; h >= H: it is answered. Frame kinds: REG_READ 0x00; REG_WRITE 0x00 := 7 (must not change the divider
        // when refused); BLOCK_LOAD 2 bytes (nothing at all may happen when refused).
        for (i = 0; i < 6; i = i + 1) if (secsel == 0 || secsel == 3) begin
            nn = (i == 0) ? 1 : (i == 1) ? 2 : (i == 2) ? 4 : (i == 3) ? 5 : (i == 4) ? 16 : 255;
            reset_to(nn); set_h;
            for (kd = 0; kd < 3; kd = kd + 1) for (j = 0; j < 8; j = j + 1) begin
                hh = (j == 0) ? 1 : (j == 1) ? 2 : (j == 2) ? H - 2 : (j == 3) ? H - 1 : (j == 4) ? H : (j == 5) ? H + 1 : (j == 6) ? H + 2 : 2 * H;
                if (hh >= 1 && !(kd == 1 && hh >= H)) begin
                    e0 = errors; clr;
                    w_put(1'b0, 1'b0, 1); w_put(1'b1, 1'b0, hh);
                    case (kd)
                        0: f_regr(8'h00);
                        1: f_regw(8'h00, 8'h07);
                        default: begin ld[0] = 8'h5A; ld[1] = 8'hC3; f_bload(16'h0300, 2); end
                    endcase
                    w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
                    f_regr(8'h00); w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
                    play;
                    $swrite(tag, "S3 N%0d h%0d kind%0d", N, hh, kd);
                    if (hh >= H) begin
                        if (kd == 0) begin ex({tag, ": answers"}, nirq, 2); dec_k(0, 1); ex({tag, ": answer"}, dec_b[0], N); end
                        else begin ex({tag, ": answers"}, nirq, 2); ex({tag, ": writes"}, nw, 2); end
                    end else begin
                        ex({tag, ": refused: answers"}, nirq, 1); ex({tag, ": refused: writes"}, nw, 0); ex({tag, ": refused: reg_we"}, nrw, 0);
                    end
                    dec_k(nirq - 1, 1); ex({tag, ": last answer framing"}, dec_ok, 1); ex({tag, ": last answer = divider"}, dec_b[0], N);
                    if (errors != e0) begin
                        nbad = nbad + 1; reset_to(N);
`ifdef FASTFAIL
                        $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                    end
                end
            end
            $display("INFO S3 N=%0d (H=%0d) done, errors so far %0d", N, H, errors);
        end

        // ============ S6: the hold-off applies after a frame with a bad CRC, and a frame start during an answer is ignored ============
        // (a) BLOCK_LOAD 1 byte with a wrong CRC (answer 0x3C), wait for the answer, then a 1-clock low glitch and h clocks high, then a
        //     REG_READ: refused for h < H, answered for h >= H (no exception after an error frame).
        // (b) REG_READ, then 2 bit periods later (the answer is in progress) a frame REG_WRITE 0x00 := 7 with FRM_N high for at least H
        //     clocks before it: the frame start is ignored (no divider change, one answer so far), the next frame is answered.
        for (i = 0; i < 4; i = i + 1) if (secsel == 0 || secsel == 6) begin
            nn = (i == 0) ? 1 : (i == 1) ? 2 : (i == 2) ? 4 : 16;
            reset_to(nn); set_h;
            for (j = 0; j < 3; j = j + 1) begin
                hh = (j == 0) ? 1 : (j == 1) ? H - 1 : H;
                e0 = errors; clr;
                ld[0] = 8'h5A; f_bload(16'h0300, 1); fb[fbn - 1] = fb[fbn - 1] ^ 8'h01;
                w_frame; w_put(1'b1, 1'b0, 24 * N + 8);
                w_put(1'b0, 1'b0, 1); w_put(1'b1, 1'b0, hh);
                f_regr(8'h00); w_frame; w_put(1'b1, 1'b0, 24 * N + 8);
                play;
                $swrite(tag, "S6a N%0d h%0d", N, hh);
                if (hh >= H) begin ex({tag, ": answers (3C, divider)"}, nirq, 2); end
                else begin ex({tag, ": refused: answers (3C only)"}, nirq, 1); end
                dec_k(nirq - 1, 1); ex({tag, ": last answer framing"}, dec_ok, 1);
                if (hh >= H) ex({tag, ": answer = divider"}, dec_b[0], N);
                if (errors != e0) begin
                    nbad = nbad + 1; reset_to(N);
`ifdef FASTFAIL
                    $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                end
            end
            for (j = 0; j < 4; j = j + 1) begin
                e0 = errors; clr;
                f_regr(8'h00); w_frame;
                w_put(1'b1, 1'b0, (j + 1) * N + H);
                f_regw(8'h00, 8'h07); w_frame; w_put(1'b1, 1'b0, 24 * N + 8);
                f_regr(8'h00); w_frame; w_put(1'b1, 1'b0, 24 * N + 8);
                play;
                $swrite(tag, "S6b N%0d wait%0d", N, (j + 1) * N + H);
                ex({tag, ": answers"}, nirq, 2); ex({tag, ": reg_we"}, nrw, 0);
                dec_k(nirq - 1, 1); ex({tag, ": last answer framing"}, dec_ok, 1); ex({tag, ": divider unchanged"}, dec_b[0], N);
                if (errors != e0) begin
                    nbad = nbad + 1; reset_to(N);
`ifdef FASTFAIL
                    $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                end
            end
            $display("INFO S6 N=%0d done, errors so far %0d", N, errors);
        end

        // ============ S4: the FRM_N rise at the normal end of a frame, swept against the last bit ============
        // the last bit is presented for h clocks (1..N), then FRM_N rises. Expected: answered iff h >= floor(N/2)+1.
        for (i = 0; i < 7; i = i + 1) if (secsel == 0 || secsel == 4) begin
            nn = (i == 0) ? 1 : (i == 1) ? 2 : (i == 2) ? 3 : (i == 3) ? 4 : (i == 4) ? 5 : (i == 5) ? 8 : 16;
            reset_to(nn); set_h; pmin = N / 2 + 1;
            for (kd = 0; kd < 3; kd = kd + 1) begin
                hx = 0;
                for (hh = 1; hh <= N; hh = hh + 1) begin
                    e0 = errors; clr;
                    case (kd)
                        0: f_regr(8'h00);
                        1: begin ld[0] = 8'h5A; ld[1] = 8'hC3; f_bload(16'h0300, 2); end
                        default: f_regw(8'h04, 8'h0F);
                    endcase
                    w_part(8 * fbn - 1, hh); w_put(1'b1, 1'b0, 16 * N + 8); play;
                    $swrite(tag, "S4 N%0d h%0d kind%0d", N, hh, kd);
                    if (hh >= pmin) begin
                        ex({tag, ": answered"}, nirq, 1);
                        if (nirq == 1) begin dec_k(0, 1); ex({tag, ": answer framing"}, dec_ok, 1); ex({tag, ": answer"}, dec_b[0], (kd == 0) ? N : 8'hA5); end
                        if (hx == 0) hx = hh;
                    end else begin
                        ex({tag, ": rise too early: no answer"}, nirq, 0);
                    end
                    ex({tag, ": payload writes"}, nw, (kd == 1) ? 2 : 0);
                    ex({tag, ": reg_we"}, nrw, (kd == 2 && hh >= pmin) ? 1 : 0);
                    if (errors != e0) begin
                        nbad = nbad + 1;
`ifdef FASTFAIL
                        $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                    end
                end
                $display("INFO S4 margin N=%0d kind=%0d: earliest rise that still gives the normal answer = %0d clocks into the last bit (of %0d); slack %0d clocks", N, kd, hx, N, N - hx);
            end
        end

        // ============ S5: hold-off after reset (R6). The divider is 4 after reset whatever it was (pre = 1: it was 16) ============
        // h = 1..8 clocks high after the release (see R6), frame kinds as in S3. Measured: taken iff h >= 2. INFO line: first h taken.
        for (z_pre = 0; z_pre < 2; z_pre = z_pre + 1) for (kd = 0; kd < 3; kd = kd + 1) if (secsel == 0 || secsel == 5) begin
            z_first = -1;
            for (j = 0; j < 8; j = j + 1) begin
                hh = j + 1;
                if (!(kd == 1 && hh >= 2)) begin
                    e0 = errors;
                    if (z_pre) reset_to(16); N = 4; set_h; wl = 0;
                    rst_n = 1'b0; pin_frm = 1'b1; pin_din = 1'b0; repeat (4) @(posedge clk);
                    @(negedge clk) rst_n = 1'b1; clr;
                    w_put(1'b1, 1'b0, hh - 1);
                    case (kd)
                        0: f_regr(8'h00);
                        1: f_regw(8'h00, 8'h07);
                        default: begin ld[0] = 8'h5A; ld[1] = 8'hC3; f_bload(16'h0300, 2); end
                    endcase
                    w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
                    f_regr(8'h00); w_frame; w_put(1'b1, 1'b0, 16 * N + 8);
                    play;
                    $swrite(tag, "S5 pre%0d h%0d kind%0d", z_pre, hh, kd);
                    if (nirq == 2 && z_first < 0) z_first = hh;
                    if (hh >= 2) begin
                        if (kd == 0) begin ex({tag, ": answers"}, nirq, 2); dec_k(0, 1); ex({tag, ": answer"}, dec_b[0], 4); end
                        else begin ex({tag, ": answers"}, nirq, 2); ex({tag, ": writes"}, nw, 2); end
                    end else begin
                        ex({tag, ": refused: answers"}, nirq, 1); ex({tag, ": refused: writes"}, nw, 0); ex({tag, ": refused: reg_we"}, nrw, 0);
                    end
                    dec_k(nirq - 1, 1); ex({tag, ": last answer framing"}, dec_ok, 1); ex({tag, ": last answer = divider"}, dec_b[0], 4);
                    if (errors != e0) begin
                        nbad = nbad + 1;
`ifdef FASTFAIL
                        $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                    end
                end
            end
            $display("INFO S5 pre%0d kind%0d: measured first h taken = %0d clocks high after the reset release", z_pre, kd, z_first);
        end

        // ============ S7: FRM_N low when rst_n is released: a BLOCK_LOAD of 16 bytes is running (N = 4, the reset divider) ============
        // z_p = 0: the payload embeds a complete BLOCK_LOAD (10 00 05 01 00 EE crc crc); z_p = 1: it embeds 01 00 07 (divider := 7).
        // rst_n rises at every clock of the frame and for 8 clocks after it. Expected: no write, no reg_we, no answer from the
        // running frame (the chip sees no frame start), and the two frames after it (BLOCK_LOAD 2 bytes, REG_READ 0) are taken:
        // exactly 2 writes, 2 answers, the last one the divider 4.
        for (z_p = 0; z_p < 2; z_p = z_p + 1) for (z_pre = 0; z_pre < 2; z_pre = z_pre + 1) if (secsel == 0 || secsel == 7) begin
            N = 4; set_h; ncl = 0; e0 = errors;
            for (q = 0; q < 16; q = q + 1) ld[q] = 8'hA0 + q;
            if (z_p == 0) begin
                ld[0] = 8'hEE; f_bload(16'h0500, 1);
                for (q = 0; q < 8; q = q + 1) emb[q] = fb[q];
                for (q = 0; q < 16; q = q + 1) ld[q] = 8'hA0 + q;
                for (q = 0; q < 8; q = q + 1) ld[2 + q] = emb[q];
            end else begin ld[2] = 8'h01; ld[3] = 8'h00; ld[4] = 8'h07; end
            f_bload(16'h0100, 16); z_len = 8 * fbn * N + N;
            for (z_s = 1; z_s <= z_len + 8; z_s = z_s + 1) if (!z_pre || (z_s % 5) == 0) begin
                if (z_pre) reset_to(16);
                N = 4; set_h; wl = 0;
                for (q = 0; q < 16; q = q + 1) ld[q] = 8'hA0 + q;
                if (z_p == 0) for (q = 0; q < 8; q = q + 1) ld[2 + q] = emb[q];
                else begin ld[2] = 8'h01; ld[3] = 8'h00; ld[4] = 8'h07; end
                f_bload(16'h0100, 16);
                rst_n = 1'b0; pin_frm = 1'b1; pin_din = 1'b0; repeat (4) @(posedge clk);
                w_frame; w_put(1'b1, 1'b0, 4);
                w_follow;
                clr; rel_at = z_s; play; rel_at = -1;
                $swrite(tag, "S7 payload%0d pre%0d release at clock %0d", z_p, z_pre, z_s);
                ncl = ncl + 1;
                ex({tag, ": total writes"}, nw, 2); ex({tag, ": reg_we"}, nrw, 0); ex({tag, ": answers"}, nirq, 2);
                if (nw >= 2) begin ex({tag, ": follow write 0"}, w_a[nw - 2], 16'h0300); ex({tag, ": follow write 1"}, w_a[nw - 1], 16'h0301); end
                dec_k(nirq - 1, 1); ex({tag, ": last answer framing"}, dec_ok, 1); ex({tag, ": last answer = divider"}, dec_b[0], 4);
                if (errors != e0) begin
                    nbad = nbad + 1; e0 = errors;
`ifdef FASTFAIL
                    $display("RESULT: FAIL (%0d errors, first failing case %0s)", errors, tag); $finish;
`endif
                end
            end
            $display("INFO S7 payload%0d pre%0d: %0d release points, errors so far %0d", z_p, z_pre, ncl, errors);
        end

        if (errors == 0) $display("RESULT: PASS (0 errors)");
        else             $display("RESULT: FAIL (%0d errors, %0d failing cases)", errors, nbad);
        $finish;
    end
    initial begin #4000000000; $display("FAIL watchdog"); $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
