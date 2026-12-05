// host_bfm.vh - host bus-functional model of the GPIHost host link, shared by the pin-level testbenches
// (tb_host_readback.v, tb_host_race.v). Included inside the testbench module. The module must declare:
//   reg clk, pin_frm, pin_din; wire pin_dout, pin_irq, irq_att, mem_re, mem_we.
// Frames go out on FRM/DIN only, answers are decoded from DOUT/IRQ only (black box). CRC-16/CCITT-FALSE written from
// the protocol description. reg_write adds the check byte for addresses >= 0x02, reg_write_chk sends any check
// byte. The base host-link files (host_model.py,
// tb_host_link.v, tb_host_link_cosim.v) are unchanged and never use this file.
    // ---- pin recorder: DOUT value seen by the host at every rising edge, IRQ edges, mem_re / mem_we counts ----
    reg     dring [0:65535];
    integer pc, irqs, irq_pc, irq_len, n_re, n_we;
    reg     irq_prev;
    always @(posedge clk) begin
        pc = pc + 1;
        dring[pc % 65536] = pin_dout;
        if (pin_irq && !irq_prev) begin irqs = irqs + 1; irq_pc = pc; irq_len = 0; end
        if (pin_irq) irq_len = irq_len + 1;
        irq_prev = pin_irq;
        if (mem_re) n_re = n_re + 1;
        if (mem_we) n_we = n_we + 1;
    end

    integer errors, nchk = 0;
    task fail; input [8*72-1:0] id; input [127:0] got; input [127:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end
    endtask
    task expect; input [8*72-1:0] id; input [127:0] got; input [127:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask

    // ---- CRC-16/CCITT-FALSE, written from the protocol description ----
    reg [15:0] crc;
    task crc_feed; input [7:0] bt; integer q;
        begin
            crc = crc ^ {bt, 8'h00};
            for (q = 0; q < 8; q = q + 1) begin
                if (crc[15]) crc = (crc << 1) ^ 16'h1021;
                else         crc = crc << 1;
            end
        end
    endtask

    // ---- host BFM: frame out on FRM/DIN, answer in from DOUT ----
    integer    N;
    reg [7:0]  fb [0:255];  integer fbn;      // frame bytes to send
    reg [7:0]  rb [0:255];                    // decoded answer bytes
    task tick_n; integer q; begin for (q = 0; q < N; q = q + 1) @(posedge clk); end endtask
    task send_frame; integer q, bi;
        begin
            @(negedge clk) pin_frm <= 1'b0;
            tick_n;                                            // one idle bit period
            for (q = 0; q < fbn; q = q + 1)
                for (bi = 0; bi < 8; bi = bi + 1) begin
                    @(negedge clk) pin_din <= fb[q][bi];
                    tick_n;
                end
            @(negedge clk) begin pin_frm <= 1'b1; pin_din <= 1'b0; end
        end
    endtask
    // wait for the IRQ that ends the answer, then decode K bytes backwards from it.
    // Slot s (0-based from the first slot) is set at edge T1 + s*N and seen by the host at edges T1+s*N+1 .. T1+(s+1)*N.
    integer frame_ok;
    task get_answer; input integer K; input [8*40-1:0] id;
        integer t, irq0, T1, j, bi, s, e, offs;
        begin
            irq0 = irqs; t = 0;
            while (irqs == irq0 && t < 200000) begin @(posedge clk); t = t + 1; end
            frame_ok = 1;
            if (irqs == irq0) begin
                fail({id, ": no IRQ"}, 0, 1); frame_ok = 0;
            end else begin
                @(posedge clk); @(posedge clk);
                if (irq_len != 1 && !irq_att) fail({id, ": IRQ pulse length"}, irq_len, 1);
                T1 = (irq_pc - 1) - 10 * K * N;
                offs = 1 + (N - 1) / 2;
                for (j = 0; j < K; j = j + 1) begin
                    s = 10 * j;     e = T1 + s * N + offs;
                    if (dring[e % 65536] !== 1'b0) begin fail({id, ": lead slot not 0"}, j, 0); frame_ok = 0; end
                    for (bi = 0; bi < 8; bi = bi + 1) begin
                        s = 10 * j + 1 + bi; e = T1 + s * N + offs;
                        rb[j][bi] = dring[e % 65536];
                    end
                    s = 10 * j + 9; e = T1 + s * N + offs;
                    if (dring[e % 65536] !== 1'b0) begin fail({id, ": trail slot not 0"}, j, 0); frame_ok = 0; end
                end
                // the slot before the first one must be idle 0 as well
                e = T1 - N + offs;
                if (dring[e % 65536] !== 1'b0) begin fail({id, ": DOUT not idle before the answer"}, 1, 0); frame_ok = 0; end
            end
        end
    endtask

    // ---- transactions ----
    task idle_gap; begin repeat (3 * N + 6) @(posedge clk); end endtask
    // REG_WRITE: addresses 0x00 and 0x01 keep the 3-byte frame 01 addr data; every address from
    // 0x02 up carries a check byte ~(addr ^ data) after the data byte, and the write happens only if it matches
    task reg_write; input [7:0] a; input [7:0] d;
        begin
            fb[0] = 8'h01; fb[1] = a; fb[2] = d; fbn = 3;
            if (a >= 8'h02) begin fb[3] = ~(a ^ d); fbn = 4; end
            send_frame; get_answer(1, "REG_WRITE");
            expect("REG_WRITE answered A5", rb[0], 8'hA5);
            idle_gap;
        end
    endtask
    // a checked REG_WRITE frame with any check byte; the answer byte is left in rb[0] (frame_ok says if it decoded)
    task reg_write_chk; input [7:0] a; input [7:0] d; input [7:0] c;
        begin
            fb[0] = 8'h01; fb[1] = a; fb[2] = d; fb[3] = c; fbn = 4;
            send_frame; get_answer(1, "REG_WRITE checked");
            idle_gap;
        end
    endtask
    // REG_WRITE 0x00 (divider): the answer already runs at the new bit period, so decode it with the new N
    task set_div; input [7:0] d;
        begin
            fb[0] = 8'h01; fb[1] = 8'h00; fb[2] = d; fbn = 3;
            send_frame; N = d; get_answer(1, "REG_WRITE 0x00");
            expect("REG_WRITE 0x00 answered A5", rb[0], 8'hA5);
            idle_gap;
        end
    endtask
    task reg_read; input [7:0] a; output [7:0] v;
        begin
            fb[0] = 8'h02; fb[1] = a; fbn = 2;
            send_frame; get_answer(1, "REG_READ"); v = rb[0];
            idle_gap;
        end
    endtask
    reg [7:0] ld [0:255];
    task block_load; input [15:0] a; input integer len; integer q;
        begin
            fb[0] = 8'h10; fb[1] = a[7:0]; fb[2] = a[15:8]; fb[3] = len[7:0]; fb[4] = len[15:8];
            for (q = 0; q < len; q = q + 1) fb[5 + q] = ld[q];
            crc = 16'hFFFF;
            for (q = 0; q < 5 + len; q = q + 1) crc_feed(fb[q]);
            fb[5 + len] = crc[15:8]; fb[6 + len] = crc[7:0]; fbn = 7 + len;
            send_frame; get_answer(1, "BLOCK_LOAD");
            expect("BLOCK_LOAD answered A5", rb[0], 8'hA5);
            idle_gap;
        end
    endtask
    // BLOCK_READ: rb[0..len-1] = data. corrupt >= 0 flips that decoded bit (line noise on HOST_DOUT) before the host's
    // own CRC check. ok = framing good, CRC residue 0 over data + CRC bytes, last byte A5.
    integer rd_ok;
    task block_read; input [15:0] a; input integer len; input integer corrupt;
        integer q, re0, we0;
        begin
            fb[0] = 8'h11; fb[1] = a[7:0]; fb[2] = a[15:8]; fb[3] = len[7:0]; fb[4] = len[15:8];
            crc = 16'hFFFF;
            for (q = 0; q < 5; q = q + 1) crc_feed(fb[q]);
            fb[5] = crc[15:8]; fb[6] = crc[7:0]; fbn = 7;
            re0 = n_re; we0 = n_we;
            send_frame; get_answer(len + 3, "BLOCK_READ");
            if (corrupt >= 0) rb[corrupt / 8][corrupt % 8] = ~rb[corrupt / 8][corrupt % 8];
            crc = 16'hFFFF;
            for (q = 0; q < len + 2; q = q + 1) crc_feed(rb[q]);
            rd_ok = frame_ok && (crc == 16'h0000) && (rb[len + 2] == 8'hA5);
            expect("BLOCK_READ: one mem_re per data byte", n_re - re0, len);
            expect("BLOCK_READ: no memory write", n_we - we0, 0);
            idle_gap;
        end
    endtask
    task block_read_badcrc; input [15:0] a; input integer len;
        integer q, re0, we0;
        begin
            fb[0] = 8'h11; fb[1] = a[7:0]; fb[2] = a[15:8]; fb[3] = len[7:0]; fb[4] = len[15:8];
            crc = 16'hFFFF;
            for (q = 0; q < 5; q = q + 1) crc_feed(fb[q]);
            crc = crc ^ 16'h0100;                            // one bit wrong in crc_hi
            fb[5] = crc[15:8]; fb[6] = crc[7:0]; fbn = 7;
            re0 = n_re; we0 = n_we;
            send_frame; get_answer(1, "BLOCK_READ bad CRC");
            expect("BLOCK_READ bad header CRC answered 3C", rb[0], 8'h3C);
            expect("BLOCK_READ bad header CRC: mem_re never pulsed", n_re - re0, 0);
            expect("BLOCK_READ bad header CRC: no memory write", n_we - we0, 0);
            idle_gap;
        end
    endtask

