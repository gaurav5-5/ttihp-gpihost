// tb_host_link.v - self-checking TB for host_link (100 MHz clk).
`timescale 1ns/1ps
module tb_host_link;
    reg clk = 0, rst_n = 0, pin_frm = 1, pin_din = 0;
    wire pin_dout, pin_irq, mem_we;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata;

    host_link dut(.clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din),
                  .pin_dout(pin_dout), .pin_irq(pin_irq),
                  .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata));
    always #5 clk = ~clk;

    // ---- memory model + write counter ----
    reg [7:0] mem [0:65535];
    integer wr_count;
    integer irq_count;
    always @(posedge clk) begin
        if (mem_we) begin mem[mem_addr] <= mem_wdata; wr_count <= wr_count + 1; end
        if (pin_irq) irq_count <= irq_count + 1;
    end


    // ---- CRC-16/CCITT-FALSE independent implementation ----
    reg [15:0] crc_acc;
    task crc_reset; begin crc_acc = 16'hFFFF; end endtask
    task crc_feed;
        input [7:0] b;
        integer i; reg [15:0] v;
        begin
            v = crc_acc ^ {b, 8'h00};
            for (i = 0; i < 8; i = i + 1)
                v = v[15] ? ((v << 1) ^ 16'h1021) : (v << 1);
            crc_acc = v;
        end
    endtask

    integer errors;
    task chk;
        input cond; input [8*64-1:0] msg;
        begin
            if (cond) $display("[PASS] %0s", msg);
            else begin $display("[FAIL] %0s", msg); errors = errors + 1; end
        end
    endtask

    // ---- BFM ----
    integer N;  // bit period in clocks
    task tick_clk; integer k; begin for (k = 0; k < N; k = k + 1) @(posedge clk); end endtask
    task settle; begin repeat (20*N + 40) @(posedge clk); end endtask
    task frm_fall; begin @(negedge clk) pin_frm <= 1'b0; end endtask
    task frm_rise; begin @(negedge clk) pin_frm <= 1'b1; end endtask
    task idle_bit; begin tick_clk; end endtask
    task send_byte;
        input [7:0] b;
        integer i;
        begin
            for (i = 0; i < 8; i = i + 1) begin
                @(negedge clk) pin_din <= b[i];
                tick_clk;
            end
        end
    endtask

    // White-box response check: wait for RESP entry, compare the response byte,
    // drain until the IRQ pulse (RESP end), and confirm DOUT toggled.
    task expect_response;
        input [7:0] expected; input [255:0] tag;
        integer t;
        reg saw_toggle;
        reg prev_dout;
        begin
            t = 0; saw_toggle = 1'b0; prev_dout = pin_dout;
            while ((dut.state !== 3'd6) && t < 6000) begin @(posedge clk); t = t + 1; end   // t is incremented: otherwise, a missing response hung the run instead of failing
            if (dut.state !== 3'd6) begin
                $display("[FAIL] %0s (no RESP seen)", tag);
                errors = errors + 1;
            end else begin
                chk(dut.resp === expected, tag);
                for (t = 0; t < 400; t = t + 1) begin
                    @(posedge clk);
                    if (pin_dout !== prev_dout) saw_toggle = 1'b1;
                    prev_dout = pin_dout;
                    if (pin_irq) t = 400;
                end
                if (expected !== 8'h00) chk(saw_toggle, "response toggled DOUT");
            end
        end
    endtask

    integer i;
    initial begin
        for (i = 0; i < 65536; i = i + 1) mem[i] = 8'h00;
        errors = 0; wr_count = 0; irq_count = 0; N = 4;
        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1; repeat (4) @(posedge clk);
        $display("T1 reset");
        chk(pin_dout === 1'b0 && pin_irq === 1'b0, "outputs idle after reset");

        // ---- T2: divider write (RESP runs at the NEW divider) + readback ----
        $display("T2 divider write/read");
        N = 4;
        frm_fall; tick_clk;
        send_byte(8'h01); send_byte(8'h00); send_byte(8'h10);   // N := 16
        frm_rise; expect_response(8'hA5, "divider write acked");
        N = 16;
        frm_fall; tick_clk;
        send_byte(8'h02); send_byte(8'h00);
        frm_rise; expect_response(8'h10, "divider reads back 16");

        // ---- T3: 64-byte block load ----
        $display("T3 64-byte block load");
        wr_count = 0;
        frm_fall; tick_clk;
        send_byte(8'h10);
        send_byte(8'h00); send_byte(8'h00);
        send_byte(8'h40); send_byte(8'h00);
        crc_reset;
        crc_feed(8'h10); crc_feed(8'h00); crc_feed(8'h00); crc_feed(8'h40); crc_feed(8'h00);
        for (i = 0; i < 64; i = i + 1) begin send_byte(8'hA0 + i[7:0]); crc_feed(8'hA0 + i[7:0]); end
        send_byte(crc_acc[15:8]); send_byte(crc_acc[7:0]);
        frm_rise; expect_response(8'hA5, "block load 64B ack");
        chk(wr_count == 64, "64 bytes written");
        chk(mem[16'h0000] == 8'hA0 && mem[16'h003F] == 8'hDF, "first/last byte correct");
        frm_fall; tick_clk;
        send_byte(8'h02); send_byte(8'h01);
        frm_rise; expect_response(8'h01, "status = last_ok");

        // ---- T4: 2048-byte block load ----
        $display("T4 2048-byte block load");
        wr_count = 0;
        frm_fall; tick_clk;
        send_byte(8'h10);
        send_byte(8'h00); send_byte(8'h80);
        send_byte(8'h00); send_byte(8'h08);
        crc_reset;
        crc_feed(8'h10); crc_feed(8'h00); crc_feed(8'h80); crc_feed(8'h00); crc_feed(8'h08);
        for (i = 0; i < 2048; i = i + 1) begin send_byte(i[7:0]); crc_feed(i[7:0]); end
        send_byte(crc_acc[15:8]); send_byte(crc_acc[7:0]);
        frm_rise; expect_response(8'hA5, "block load 2048B ack");
        chk(wr_count == 2048, "2048 bytes written");
        chk(mem[16'h8000] == 8'h00 && mem[16'h87FF] == 8'hFF, "boundary bytes ok");

        // ---- T5: corrupted CRC -> 0x3C, status shows crc_err ----
        $display("T5 corrupted CRC rejected");
        wr_count = 0;
        frm_fall; tick_clk;
        send_byte(8'h10);
        send_byte(8'h10); send_byte(8'h00); send_byte(8'h04); send_byte(8'h00);
        crc_reset;
        crc_feed(8'h10); crc_feed(8'h10); crc_feed(8'h00); crc_feed(8'h04); crc_feed(8'h00);
        for (i = 0; i < 4; i = i + 1) begin send_byte(8'h5A); crc_feed(8'h5A); end
        crc_acc = crc_acc ^ 16'h0001;
        send_byte(crc_acc[15:8]); send_byte(crc_acc[7:0]);
        frm_rise; expect_response(8'h3C, "bad CRC rejected with 0x3C");
        frm_fall; tick_clk;
        send_byte(8'h02); send_byte(8'h01);
        frm_rise; expect_response(8'h02, "status = crc_err");

        // ---- T6: orphan FRM (one bit period low, no data bit) is abandoned: no answer, status unchanged, no memory writes ----
        $display("T6 orphan FRM is abandoned");
        settle;                                  // the answer to the previous frame must be finished (its IRQ pulse is counted below)
        wr_count = 0; irq_count = 0;
        frm_fall; tick_clk; frm_rise;           // FRM low for one bit period, DIN held low: no data bit is ever sampled
        settle;
        chk(irq_count == 0 && pin_dout === 1'b0 && dut.state === 3'd0, "orphan FRM abandoned: no answer, link idle");
        frm_fall; tick_clk; send_byte(8'h02); send_byte(8'h01);
        frm_rise; expect_response(8'h01, "status still 0x01 after orphan");
        chk(wr_count == 0, "no memory writes after orphan FRM");

        // ---- T7: back-to-back frames; read divider twice ----
        $display("T7 back-to-back frames");
        frm_fall; tick_clk; send_byte(8'h01); send_byte(8'h00); send_byte(8'h20); // divider := 32
        frm_rise; expect_response(8'hA5, "divider write acked");
        N = 32;
        frm_fall; tick_clk; send_byte(8'h02); send_byte(8'h00);
        frm_rise; expect_response(8'h20, "divider reads back 32");
        frm_fall; tick_clk; send_byte(8'h01); send_byte(8'h00); send_byte(8'h04);
        frm_rise; expect_response(8'hA5, "divider restored to 4");
        N = 4;

        // ---- T8: all-zeros BLOCK_LOAD completes, CRC fails -> 0x3C ----
        $display("T8 all-zeros frame fails CRC");
        frm_fall; tick_clk;
        send_byte(8'h10);
        send_byte(8'h00); send_byte(8'h00); send_byte(8'h00); send_byte(8'h00);
        send_byte(8'h00); send_byte(8'h00);
        frm_rise; expect_response(8'h3C, "zero frame rejected with 0x3C");
        frm_fall; tick_clk; send_byte(8'h02); send_byte(8'h01); frm_rise;
        expect_response(8'h02, "status = crc_err");

        // ---- T9: zero-length block load with valid CRC -> A5 ----
        $display("T9 zero-length block load");
        frm_fall; tick_clk;
        send_byte(8'h10); send_byte(8'h00); send_byte(8'h01); send_byte(8'h00); send_byte(8'h00);
        crc_reset; crc_feed(8'h10); crc_feed(8'h00); crc_feed(8'h01); crc_feed(8'h00); crc_feed(8'h00);
        send_byte(crc_acc[15:8]); send_byte(crc_acc[7:0]);
        frm_rise; expect_response(8'hA5, "zero-length load ack");
        frm_fall; tick_clk; send_byte(8'h02); send_byte(8'h01); frm_rise;
        expect_response(8'h01, "status = last_ok after zero-length load");

        // ---- T10: bad opcode -> F0, then readback proves framing survived ----
        $display("T10 bad opcode");
        frm_fall; tick_clk; send_byte(8'h77); frm_rise;
        expect_response(8'hF0, "bad opcode rejected with 0xF0");
        frm_fall; tick_clk; send_byte(8'h02); send_byte(8'h00); frm_rise;
        expect_response(8'h04, "divider still 4 after bad opcode");

        $display("RESULT: %0d errors", errors);
        $finish;
    end
endmodule
