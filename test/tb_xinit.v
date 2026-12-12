`timescale 1ns/1ps
`default_nettype none
// tb_xinit.v: Dual-mode power-on pad-safety and latch-overwrite completeness testbench for tt_um_gaurav5_5_gpihost.
//
// Modes (selected via -D TB_LCLR=1 or -D TB_LCLR=0):
//   1. Stopped-clock power-on pad safety (both modes):
//      With `clk` held static low, all latches at power-up X, and `sram0` pre-filled with non-zero words,
//      asserting `rst_n = 0` must hold `uio_oe == 8'h00`, `uio_out == 8'h00`, and `uo_out == 8'h00` before
//      any clock edge occurs.
//   2. Non-zero latch & SRAM poison + hardware reset + full bitstream load:
//      Writes non-zero poison patterns across E0, E2, bx_block, and gp_pinmat over the serial host link,
//      pulses `rst_n` low->high, and then loads `smoke.trace` through the physical Tiny Tapeout pins
//      (respecting the >= max(N, 4) clock HOST_FRM_N high hold-off and decoding every 0xA5 answer byte):
//        - TB_LCLR = 1: verifies the first-clock `cfg_clr` sweep zeroes latch configuration words after reset,
//          followed by clean program execution.
//        - TB_LCLR = 0: verifies `cfg_clr` is disabled (poison persists across `rst_n`), and proves that the
//          full-block `BLOCK_LOAD` frames of `smoke.trace` overwrite every active word without relying on `cfg_clr`.
//      Optional negative self-check (-D TB_SKIP_OVERWRITE=1 with -D TB_LCLR=0): skips the bx_block load frame after
//      poisoning to confirm the testbench detects un-overwritten poisoned latches.

`ifndef TB_LCLR
`define TB_LCLR 1
`endif

`ifndef TRACE_FILE
`define TRACE_FILE "test/smoke.trace"
`endif

module tb_xinit;
    reg        clk    = 1'b0;
    reg        clk_en = 1'b0;
    always #10 if (clk_en) clk = ~clk;

    reg        rst_n  = 1'bx;
    reg  [7:0] ui_in  = 8'b0100_0000; // ui_in[6] = HOST_FRM_N idle high
    reg  [7:0] uio_in = 8'd0;
    wire [7:0] uo_out;
    wire [7:0] uio_out;
    wire [7:0] uio_oe;

    tt_um_gaurav5_5_gpihost #(
        .LCLR(`TB_LCLR)
    ) dut (
        .ui_in  (ui_in),
        .uo_out (uo_out),
        .uio_in (uio_in),
        .uio_out(uio_out),
        .uio_oe (uio_oe),
        .ena    (1'b1),
        .clk    (clk),
        .rst_n  (rst_n)
    );

    integer errors = 0;

    // CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF) for building poison BLOCK_LOAD frames
    function [15:0] crc16_step(input [15:0] crc_in, input [7:0] data_byte);
        integer bit_k;
        reg [15:0] c;
        begin
            c = crc_in ^ {data_byte, 8'h00};
            for (bit_k = 0; bit_k < 8; bit_k = bit_k + 1) begin
                if (c[15]) c = (c << 1) ^ 16'h1021;
                else       c = (c << 1);
            end
            crc16_step = c;
        end
    endfunction

    // Send an arbitrary frame at divider `div` (with >= max(div, 4) + 4 idle clocks of FRM_N=1 beforehand)
    // and sample HOST_DOUT (`uo_out[6]`) backward from HOST_IRQ (`uo_out[7]`) to verify the final answer byte.
    reg [0:16383] dout_hist;
    task send_frame_check_ack(
        input integer         div,
        input integer         nbytes,
        input [8*512-1:0]     fbytes,
        input [7:0]           exp_ack,
        input                 check_ack_val
    );
        integer b, i, w, hlen, k, idx_sample;
        reg [7:0] cur_b, got_ack;
        begin
            ui_in[6] = 1'b1;
            ui_in[7] = 1'b0;
            repeat ((div > 4 ? div : 4) + 4) @(posedge clk);

            hlen = 0;
            @(negedge clk);
            dout_hist[hlen] = uo_out[6];
            hlen = hlen + 1;

            ui_in[6] = 1'b0;
            ui_in[7] = 1'b0;
            for (w = 0; w < div; w = w + 1) begin
                @(negedge clk);
                dout_hist[hlen] = uo_out[6];
                hlen = hlen + 1;
            end
            for (b = 0; b < nbytes; b = b + 1) begin
                cur_b = fbytes[(nbytes - 1 - b)*8 +: 8];
                for (i = 0; i < 8; i = i + 1) begin
                    ui_in[7] = cur_b[i];
                    for (w = 0; w < div; w = w + 1) begin
                        @(negedge clk);
                        dout_hist[hlen] = uo_out[6];
                        hlen = hlen + 1;
                    end
                end
            end
            ui_in[6] = 1'b1;
            ui_in[7] = 1'b0;

            w = 0;
            got_ack = 8'h00;
            while (w < 4000) begin
                @(negedge clk);
                dout_hist[hlen] = uo_out[6];
                if (uo_out[7] === 1'b1) begin
                    for (k = 0; k < 8; k = k + 1) begin
                        idx_sample = hlen - (9 - k) * div + (div / 2);
                        if (idx_sample < 0 || (dout_hist[idx_sample] !== 1'b0 && dout_hist[idx_sample] !== 1'b1)) begin
                            $display("FAIL unresolvable HOST_DOUT sample at idx=%0d", idx_sample);
                            errors = errors + 1;
                        end else begin
                            got_ack[k] = dout_hist[idx_sample];
                        end
                    end
                    w = 9999;
                end else begin
                    hlen = hlen + 1;
                    w = w + 1;
                end
            end
            if (w != 9999) begin
                $display("FAIL timeout waiting for HOST_IRQ (nbytes=%0d)", nbytes);
                errors = errors + 1;
            end else if (check_ack_val && got_ack !== exp_ack) begin
                $display("FAIL unexpected HOST_DOUT answer 0x%02x (expected 0x%02x, nbytes=%0d)", got_ack, exp_ack, nbytes);
                errors = errors + 1;
            end
        end
    endtask

    // Write one 32-bit word via BLOCK_LOAD (opcode 0x10) at word address `waddr`
    task write_word_host(input integer div, input [13:0] waddr, input [31:0] wval);
        reg [15:0] baddr, crc;
        reg [8*11-1:0] pkt;
        reg [8*512-1:0] fbuf;
        integer bi;
        begin
            baddr = {waddr, 2'b00};
            pkt[87:80] = 8'h10;
            pkt[79:72] = baddr[7:0];
            pkt[71:64] = baddr[15:8];
            pkt[63:56] = 8'h04;
            pkt[55:48] = 8'h00;
            pkt[47:40] = wval[7:0];
            pkt[39:32] = wval[15:8];
            pkt[31:24] = wval[23:16];
            pkt[23:16] = wval[31:24];
            crc = 16'hFFFF;
            for (bi = 0; bi < 9; bi = bi + 1) begin
                crc = crc16_step(crc, pkt[(10 - bi)*8 +: 8]);
            end
            pkt[15:8] = crc[15:8];
            pkt[7:0]  = crc[7:0];
            fbuf = {512{8'h00}};
            fbuf[87:0] = pkt;
            send_frame_check_ack(div, 11, fbuf, 8'hA5, 1'b1);
        end
    endtask

    task set_div2;
        reg [8*512-1:0] fbuf;
        begin
            fbuf = {512{8'h00}};
            fbuf[23:0] = 24'h01_00_02; // REG_WRITE(0x00, 0x02), answered at new divider=2; wait via fixed delay + IRQ
            ui_in[6] = 1'b1;
            ui_in[7] = 1'b0;
            repeat (8) @(posedge clk);
            @(negedge clk);
            ui_in[6] = 1'b0;
            ui_in[7] = 1'b0;
            repeat (4) @(negedge clk);
            begin : send_div_bytes
                integer bi, bit_i, w;
                reg [7:0] bv;
                for (bi = 0; bi < 3; bi = bi + 1) begin
                    bv = fbuf[(2 - bi)*8 +: 8];
                    for (bit_i = 0; bit_i < 8; bit_i = bit_i + 1) begin
                        ui_in[7] = bv[bit_i];
                        repeat (4) @(negedge clk);
                    end
                end
                ui_in[6] = 1'b1;
                ui_in[7] = 1'b0;
                w = 0;
                while (uo_out[7] !== 1'b1 && w < 1000) begin
                    @(posedge clk);
                    w = w + 1;
                end
                if (w >= 1000) begin
                    $display("FAIL divider write did not pulse HOST_IRQ");
                    errors = errors + 1;
                end
                repeat (12) @(posedge clk);
            end
        end
    endtask

    integer sram_i, fd, rc, nb, idx, k, toggles, frame_no;
    reg [7:0] byte_val;
    reg [8*512-1:0] fbuf;
    reg prev_uo0;
    reg [15:0] frame_baddr;

    initial begin
        // Pre-fill SRAM macro with non-zero deterministic garbage before time 1 ns
        for (sram_i = 0; sram_i < 256; sram_i = sram_i + 1) begin
            dut.sram0.i_SRAM_1P_behavioral_bm_bist.memory[sram_i] = 32'hA5A5_5A5A ^ (sram_i * 32'h0101_0101);
        end
        dut.sram0.i_SRAM_1P_behavioral_bm_bist.dr_r = 32'hFFFF_FFFF;

        // ---- Stage 1: Stopped-clock power-on pad safety (clk_en == 0, 0 clock edges, latches == X, SRAM == non-zero)
        #1 rst_n = 1'b0;
        #1;
        if (clk !== 1'b0 || uio_oe !== 8'h00 || uio_out !== 8'h00 || uo_out !== 8'h00) begin
            $display("FAIL stopped-clock safety at 2 ns: uio_oe=%b uio_out=%b uo_out=%b", uio_oe, uio_out, uo_out);
            errors = errors + 1;
        end
        #15;
        if (clk !== 1'b0 || uio_oe !== 8'h00 || uio_out !== 8'h00 || uo_out !== 8'h00) begin
            $display("FAIL stopped-clock safety at 17 ns: uio_oe=%b uio_out=%b uo_out=%b", uio_oe, uio_out, uo_out);
            errors = errors + 1;
        end

        // ---- Stage 2: Start clock, release reset, poison latch blocks with non-zero words
        clk_en = 1'b1;
        repeat (4) @(posedge clk);
        #3 rst_n = 1'b1;
        repeat (8) @(posedge clk);
        set_div2();

        // Poison representative latch words across E0 (ctrl/cell), E2 (slot 1/char 2/ctrl), bx_block (cell 0, cell 1,
        // lane 0, osel_1, peer_sel), and gp_pinmat (in_sel[0], uio_cfg[0], uo_sel[1])
        write_word_host(2, 14'h0240, 32'h0000_1FFF); // E0 ctrl
        write_word_host(2, 14'h0250, 32'hFFFF_FFFF); // E0 lutcell 0
        write_word_host(2, 14'h0801, 32'hFFFF_FFFF); // E2 slot 1 low
        write_word_host(2, 14'h0A02, 32'h0000_0FFF); // E2 char 2
        write_word_host(2, 14'h0C00, 32'hFFFF_FFFF); // bx cell 0
        write_word_host(2, 14'h0C01, 32'hFFFF_FFFF); // bx cell 1
        write_word_host(2, 14'h0D00, 32'h0000_003F); // bx lane 0
        write_word_host(2, 14'h0D20, 32'h0000_0001); // bx osel 0 (selects alternate cell instead of cell 0)
        write_word_host(2, 14'h0D30, 32'h0000_003F); // bx peer_sel = 6'h3F
        write_word_host(2, 14'h0E00, 32'h000F_FFFF); // pinmat in_sel E0
        write_word_host(2, 14'h0E19, 32'h0000_0015); // pinmat uo_out[1] -> const 1 instead of bo1
        repeat (8) @(posedge clk);

        // Assert hardware reset with clock stopped again, verify stopped-clock pad safety while latches hold 1s,
        // then restart clock and release reset!
        clk_en = 1'b0;
        #2 clk = 1'b0;
        #2 rst_n = 1'b0;
        #5;
        if (uio_oe !== 8'h00 || uio_out !== 8'h00 || uo_out !== 8'h00) begin
            $display("FAIL post-poison stopped-clock safety: uio_oe=%b uio_out=%b uo_out=%b", uio_oe, uio_out, uo_out);
            errors = errors + 1;
        end
        clk_en = 1'b1;
        repeat (4) @(posedge clk);
        #3 rst_n = 1'b1;
        repeat (6) @(posedge clk);

        if (`TB_LCLR != 0) begin
            if (dut.u_bx.peer_sel !== 6'd0 || dut.u_pinmat.in_sel[19:0] !== 20'd0) begin
                $display("FAIL LCLR=1 did not clear poisoned latches: peer_sel=%b in_sel0=%h",
                         dut.u_bx.peer_sel, dut.u_pinmat.in_sel[19:0]);
                errors = errors + 1;
            end
        end else begin
            if (dut.u_bx.peer_sel !== 6'h3F) begin
                $display("FAIL LCLR=0 expected poisoned peer_sel=0x3F to persist across reset, got %b",
                         dut.u_bx.peer_sel);
                errors = errors + 1;
            end
        end

        // ---- Stage 3: Re-set divider=2 after reset and stream full `smoke.trace`
        set_div2();
        fd = $fopen(`TRACE_FILE, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %s", `TRACE_FILE);
            $finish_and_return(1);
        end
        frame_no = 0;
        while ($fscanf(fd, "%d", nb) == 1) begin
            fbuf = {512{8'h00}};
            for (idx = 0; idx < nb; idx = idx + 1) begin
                rc = $fscanf(fd, "%2x", byte_val);
                fbuf[(nb - 1 - idx)*8 +: 8] = byte_val;
            end
            // Byte address of BLOCK_LOAD frames (opcode 0x10) is in bytes 1..2 (little-endian)
            frame_baddr = {fbuf[(nb - 1 - 2)*8 +: 8], fbuf[(nb - 1 - 1)*8 +: 8]};
`ifdef TB_SKIP_OVERWRITE
            // Negative test hook: skip bx_block BLOCK_LOAD (byte addr 0x3000..0x37FF) so poisoned osel_1/cells persist
            if (fbuf[(nb - 1)*8 +: 8] == 8'h10 && frame_baddr >= 16'h3000 && frame_baddr < 16'h3800) begin
                frame_no = frame_no + 1;
            end else
`endif
            begin
                send_frame_check_ack(2, nb, fbuf, 8'hA5, 1'b1);
                repeat (120) @(posedge clk);
                frame_no = frame_no + 1;
            end
        end
        $fclose(fd);

        // ---- Stage 4: Verify E2 1-clock toggling on uo_out[0]
        toggles = 0;
        @(posedge clk); #1; prev_uo0 = uo_out[0];
        for (k = 0; k < 16; k = k + 1) begin
            @(posedge clk); #1;
            if ((uo_out[0] === 1'b0 || uo_out[0] === 1'b1) &&
                (prev_uo0 === 1'b0 || prev_uo0 === 1'b1) &&
                (uo_out[0] !== prev_uo0)) begin
                toggles = toggles + 1;
            end
            prev_uo0 = uo_out[0];
        end
        if (toggles != 16) begin
            $display("FAIL expected 16 1-clock toggles on uo_out[0] from E2, got %0d", toggles);
            errors = errors + 1;
        end

        // ---- Stage 5: Verify bx_block registered pass-through uio_in[0] -> uo_out[1]
        toggles = 0;
        for (k = 0; k < 8; k = k + 1) begin
            @(negedge clk);
            uio_in[0] = ~uio_in[0];
            repeat (4) @(posedge clk);
            #1;
            if (uo_out[1] === uio_in[0]) toggles = toggles + 1;
        end
        if (toggles != 8) begin
            $display("FAIL expected bx_block output uo_out[1] to match uio_in[0] 8/8 times, got %0d/8", toggles);
            errors = errors + 1;
        end

        // ---- Stage 6: Verify clean host_link status & E0 -> pipe_cfg -> E2 data transfer
        if (dut.u_link.crc_err !== 1'b0 || dut.u_link.last_ok !== 1'b1) begin
            $display("FAIL host_link status: crc_err=%b last_ok=%b", dut.u_link.crc_err, dut.u_link.last_ok);
            errors = errors + 1;
        end
        if (dut.u_fifos.rx_cnt[2:0] == 3'd0 || (dut.u_e2.u_core.tx_sr & 32'hF) !== 32'hF) begin
            $display("FAIL E0 -> pipe -> E2 transfer failed: rx_cnt=%0d e2_tx_sr=%08x",
                     dut.u_fifos.rx_cnt[2:0], dut.u_e2.u_core.tx_sr);
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors) [TB_LCLR=%0d]", `TB_LCLR);
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors) [TB_LCLR=%0d]", errors, `TB_LCLR);
            $finish_and_return(1);
        end
    end
endmodule
`default_nettype wire
