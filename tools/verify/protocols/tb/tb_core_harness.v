`timescale 1ns/1ps
`default_nettype none
// tb_core_harness.v (replay harness): plays one protocol scenario on core_harness (the real blocks of rtl/) and writes
// what the chip did, for gen_vectors.py to compare with the Python chip model and the protocol reference checks.
//   Settings are plusargs (one compiled image serves every scenario): +OPS= +STIM= +OUT= +FIFO= (file paths),
//   +NCLK= (clocks to record), +WIRED= (hex), +DRAIN= (clocks, 0 = only at the end), +HALF= (half period in ps).
//   Files:
//     OPS   host operations before the run, one per line:  W aaaa dd (byte write), R aa dd (register write),
//           I n (idle n clocks), B (wait until register 0x04 busy reads 0), G (start: the cycle after the last R is clock 0)
//     STIM  one line per clock k: ext_uio (hex 2) ui_in (hex 2, bits 5:0 used)   [the external drivers in cycle k]
//     OUT   one line per clock k: uio_in uio_out uio_oe pin_out (hex), pads as seen after edge k (uio_in = cycle k)
//     FIFO  one line per RX word read by the host: engine word clock
//   WIRED (hex 8 bits): uio pads that are a wired-AND bus with a pull-up: level = ext & (oe ? out : 1);
//           other uio pads: level = oe ? out : ext.
//   DRAIN (clocks): every DRAIN clocks during the run the host reads one word of each non-empty RX FIFO through
//           the status word 0xE50 and the head word 0xE40 + e, and pops it with register 0x05 (0 = only at the end).
//   NCLK  number of clocks to record. HALF half clock period in ps (only scales the time axis).
// Ends with one RESULT line: PASS means the files were played to the end (the comparison is done in Python).
module tb_core_harness;
    reg clk = 1'b0;
    integer half_ps = 10000;
    always #(half_ps * 1.0e-3) clk = !clk;
    integer nclk = 0;
    integer drain = 0;
    reg [7:0] wired = 8'h00;
    reg [8*512-1:0] f_ops, f_stim, f_out, f_fifo;
    reg         rst_n = 1'b0;
    reg         mem_we = 1'b0;
    reg  [15:0] mem_addr = 16'd0;
    reg  [7:0]  mem_wdata = 8'd0;
    wire [7:0]  mem_rdata;
    reg         reg_we = 1'b0;
    reg  [7:0]  reg_addr = 8'd0;
    wire [7:0]  reg_rdata;
    reg  [7:0]  uio_in = 8'hFF;
    wire [7:0]  uio_out, uio_oe;
    reg  [5:0]  pin_in = 6'd0;
    wire [5:0]  pin_out;

    core_harness dut (
        .clk(clk), .rst_n(rst_n), .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata),
        .uio_in(uio_in), .uio_out(uio_out), .uio_oe(uio_oe), .pin_in(pin_in), .pin_out(pin_out));

    // ---- part 1: pad model
    reg  [7:0] ext_uio = 8'hFF;
    reg  [5:0] ext_ui  = 6'd0;
    task apply_pads;
        integer p;
        begin
            for (p = 0; p < 8; p = p + 1) begin
                if (wired[p]) begin
                    uio_in[p] = ext_uio[p] & (uio_oe[p] ? uio_out[p] : 1'b1);
                end else begin
                    uio_in[p] = uio_oe[p] ? uio_out[p] : ext_uio[p];
                end
            end
            pin_in = ext_ui;
        end
    endtask

    // ---- part 2: host operations
    integer errors = 0;
    integer fo, ff, fs, fh, rc, n, k, e, i;
    reg [8*4-1:0] op;
    reg [31:0] a1, a2, w;
    task host_idle(input integer cnt);
        integer c;
        begin
            for (c = 0; c < cnt; c = c + 1) begin
                @(negedge clk);
                apply_pads;
            end
        end
    endtask
    task host_byte(input [15:0] addr, input [7:0] data);
        begin
            @(negedge clk);
            apply_pads;
            mem_we = 1'b1; mem_addr = addr; mem_wdata = data;
            @(negedge clk);
            apply_pads;
            mem_we = 1'b0;
        end
    endtask
    task host_reg(input [7:0] addr, input [7:0] data);
        begin
            @(negedge clk);
            apply_pads;
            reg_we = 1'b1; reg_addr = addr; mem_wdata = data;
            @(negedge clk);
            apply_pads;
            reg_we = 1'b0;
        end
    endtask
    // read one byte through the bridge's combinational read port (in the current cycle, no clock needed)
    task host_rd(input [15:0] addr, output [7:0] data);
        begin
            mem_addr = addr;
            #1;
            data = mem_rdata;
        end
    endtask
    task host_rd_word(input [15:0] addr, output [31:0] word);
        reg [7:0] b0, b1, b2, b3;
        begin
            host_rd(addr, b0); host_rd(addr + 16'd1, b1); host_rd(addr + 16'd2, b2); host_rd(addr + 16'd3, b3);
            word = {b3, b2, b1, b0};
        end
    endtask
    task wait_not_busy;
        integer c;
        begin
            c = 0;
            reg_addr = 8'h04;
            #1;
            while ((reg_rdata[3:0] != 4'd0) && (c < 20000)) begin
                @(negedge clk);
                apply_pads;
                reg_addr = 8'h04;
                #1;
                c = c + 1;
            end
            if (c >= 20000) begin
                $display("FAIL busy did not fall within 20000 clocks");
                errors = errors + 1;
            end
        end
    endtask
    // drain: read one word of each non-empty RX FIFO (status first, host rule 1) and request the pop of all of them
    // through register 0x05. Reads are combinational (no clock); the pop strobe is reg_we in the current cycle and is
    // cleared by the caller at the next negedge, so a drain does not take clocks away from the recording.
    reg [31:0] st, hw;
    reg [7:0]  popm;
    task drain_req(input integer clk_no);
        begin
            host_rd_word(16'h3940, st);
            popm = 8'd0;
            for (e = 0; e < 3; e = e + 1) begin
                if (((st >> (8 * e + 3)) & 32'h7) != 32'd0) begin
                    host_rd_word(16'h3900 + 4 * e, hw);
                    $fdisplay(ff, "%0d %08x %0d", e, hw, clk_no);
                    popm = popm | (8'd1 << e);
                end
            end
            if (popm != 8'd0) begin
                reg_we = 1'b1; reg_addr = 8'h05; mem_wdata = popm;
            end
        end
    endtask

    // ---- part 3: main sequence
    initial begin
        rc = $value$plusargs("HALF=%d", half_ps);
        rc = $value$plusargs("NCLK=%d", nclk);
        rc = $value$plusargs("DRAIN=%d", drain);
        rc = $value$plusargs("WIRED=%h", wired);
        rc = $value$plusargs("OPS=%s", f_ops);
        rc = $value$plusargs("STIM=%s", f_stim);
        rc = $value$plusargs("OUT=%s", f_out);
        rc = $value$plusargs("FIFO=%s", f_fifo);
        fo = $fopen(f_out, "w");
        ff = $fopen(f_fifo, "w");
        fs = $fopen(f_stim, "r");
        fh = $fopen(f_ops, "r");
        if ((fo == 0) || (ff == 0) || (fs == 0) || (fh == 0)) begin
            $display("RESULT: FAIL (cannot open files)");
            $finish;
        end
        // idle pad levels during reset and configuration = the first stimulus line
        rc = $fscanf(fs, "%h %h\n", a1, a2);
        ext_uio = a1[7:0];
        ext_ui  = a2[5:0];
        apply_pads;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (4) @(negedge clk);
        // host operations
        rc = $fscanf(fh, "%s", op);
        while (rc == 1 && op != "G") begin
            if (op == "W") begin
                rc = $fscanf(fh, "%h %h\n", a1, a2);
                host_byte(a1[15:0], a2[7:0]);
                host_idle(2);
            end else if (op == "R") begin
                rc = $fscanf(fh, "%h %h\n", a1, a2);
                host_reg(a1[7:0], a2[7:0]);
            end else if (op == "I") begin
                rc = $fscanf(fh, "%d\n", a1);
                host_idle(a1);
            end else if (op == "B") begin
                wait_not_busy;
            end else begin
                $display("FAIL unknown op %s", op);
                errors = errors + 1;
            end
            rc = $fscanf(fh, "%s", op);
        end
        // the last R (run) was sampled at the edge before this cycle: this cycle is clock 0
        for (k = 0; k < nclk; k = k + 1) begin
            if (k > 0) begin
                rc = $fscanf(fs, "%h %h\n", a1, a2);
                if (rc != 2) begin
                    $display("FAIL stimulus file ended at clock %0d", k);
                    errors = errors + 1;
                    k = nclk;
                end
                ext_uio = a1[7:0];
                ext_ui  = a2[5:0];
            end
            apply_pads;
            @(negedge clk);
            reg_we = 1'b0;
            // outputs after edge k (and the pad level of cycle k, kept before apply_pads changes it)
            $fdisplay(fo, "%02x %02x %02x %02x", uio_in, uio_out, uio_oe, pin_out);
            if ((drain != 0) && ((k % drain) == (drain - 1))) begin
                drain_req(k);
            end
        end
        // final drain: everything left in the RX FIFOs (one word per FIFO per 4 clocks)
        for (i = 0; i < 6; i = i + 1) begin
            drain_req(nclk);
            @(negedge clk);
            apply_pads;
            reg_we = 1'b0;
            repeat (3) @(negedge clk);
        end
        host_rd_word(16'h3940, st);
        reg_addr = 8'h07;
        #1;
        $fdisplay(ff, "S %08x %02x", st, reg_rdata);
        $fclose(fo);
        $fclose(ff);
        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
        end
        $finish;
    end
endmodule
`default_nettype wire
