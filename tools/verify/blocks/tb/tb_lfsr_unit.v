`timescale 1ns/1ps
`default_nettype none
// tb_lfsr_unit.v - self-checking testbench for lfsr_unit (16-bit programmable-width LFSR / CRC engine, widths 1..16).
// Reads the ports of the unit only. The reference is written here from the rule in the header of src/lfsr_unit.v:
//   MSB-first: fb = reg[w-1] ^ bit; reg = (reg << 1) & mask; if fb, reg = reg ^ (poly & mask)
//   LSB-first: fb = reg[0]   ^ bit; reg = reg >> 1;          if fb, reg = reg ^ (poly & mask)
//   load_init: reg = init & mask (priority over bit_en); width 0: no shift; residue_eq = ((reg ^ xorout) & mask) == 0;
//   valid_flag = width in 1..16.
// A width above 16 is not a width of this unit: the unit works as width 16 (checked in T4).
// Checks: T1 catalogue CRCs over "123456789" (CRC RevEng catalogue values quoted in the header of src/lfsr_unit.v, and
//         CRC-16/ARC = 0xBB3D), T2 every width 0..16 in both directions against the reference with random poly / init /
//         xorout / data / enable, T3 load_init priority and the asynchronous reset, T4 widths 17..63 work as width 16.
module tb_lfsr_unit;
    reg         clk = 1'b0, rst_n = 1'b1;
    reg  [5:0]  cfg_width = 6'd0;
    reg  [15:0] cfg_poly = 16'd0, cfg_init = 16'd0, cfg_xorout = 16'd0;
    reg         cfg_msb_first = 1'b0, load_init = 1'b0, data_bit_in = 1'b0, bit_en = 1'b0;
    wire        residue_eq, valid_flag;
    wire [15:0] lreg;

    lfsr_unit dut (
        .clk(clk), .rst_n(rst_n), .cfg_width(cfg_width), .cfg_poly(cfg_poly), .cfg_init(cfg_init),
        .cfg_xorout(cfg_xorout), .cfg_msb_first(cfg_msb_first), .load_init(load_init), .data_bit_in(data_bit_in),
        .bit_en(bit_en), .residue_eq(residue_eq), .\reg (lreg), .valid_flag(valid_flag)
    );

    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask   // returns 1 ns after the falling edge

    integer errors = 0, nchk = 0;
    task expect; input [8*60-1:0] id; input [31:0] got; input [31:0] exp;
        begin nchk = nchk + 1; if (got !== exp) begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end end
    endtask

    // ---- reference model ----
    reg [15:0] m_reg;
    function [15:0] m_mask; input integer w;
        begin if (w >= 16) m_mask = 16'hFFFF; else m_mask = (16'd1 << w) - 16'd1; end
    endfunction
    task m_step; input integer w; input msb; input [15:0] poly; input b;
        reg [15:0] k; reg fb; reg [15:0] nx;
        begin
            k = m_mask(w);
            if (w != 0) begin
                if (msb) begin fb = m_reg[w - 1] ^ b; nx = (m_reg << 1) & k; end
                else     begin fb = m_reg[0] ^ b;     nx = m_reg >> 1; end
                if (fb) nx = nx ^ (poly & k);
                m_reg = nx;
            end
        end
    endtask

    // ---- helpers ----
    task cfg; input integer w; input msb; input [15:0] poly; input [15:0] init; input [15:0] xo;
        begin cfg_width = w; cfg_msb_first = msb; cfg_poly = poly; cfg_init = init; cfg_xorout = xo; #1; end
    endtask
    task load; begin load_init = 1'b1; bit_en = 1'b0; tick; load_init = 1'b0; end endtask
    task feed; input b; begin data_bit_in = b; bit_en = 1'b1; tick; bit_en = 1'b0; end endtask
    reg [8*9-1:0] msg = "123456789";
    integer ci, cb;
    task feed_msg; input msb_bits;      // message bytes, bits MSB-first (msb_bits = 1) or LSB-first
        begin
            for (ci = 8; ci >= 0; ci = ci - 1)
                for (cb = 0; cb < 8; cb = cb + 1) begin
                    if (msb_bits) feed(msg[ci * 8 + 7 - cb]);
                    else          feed(msg[ci * 8 + cb]);
                end
        end
    endtask

    integer w, d, i, n, seed;
    reg [31:0] r;
    reg        b;
    initial begin
        // ---- T1 catalogue values (reset first: the register starts at 0) ----
        #1 rst_n = 1'b0; #4 rst_n = 1'b1;
        expect("T0 reg 0 after reset", lreg, 32'd0);
        cfg(8, 1, 16'h0007, 16'h0000, 16'h0000);  load; feed_msg(1);   // CRC-8/SMBUS
        expect("T1 CRC-8/SMBUS 0xF4", lreg, 32'hF4);
        cfg(16, 1, 16'h1021, 16'hFFFF, 16'h0000); load; feed_msg(1);   // CRC-16/CCITT-FALSE
        expect("T1 CRC-16/CCITT-FALSE 0x29B1", lreg, 32'h29B1);
        cfg(15, 1, 16'hC599, 16'h0000, 16'h0000); load; feed_msg(1);   // CRC-15/CAN (x^15 bit of the poly masked off)
        expect("T1 CRC-15/CAN 0x059E", lreg, 32'h059E);
        cfg(5, 0, 16'h0014, 16'h001F, 16'h001F);  load; feed_msg(0);   // CRC-5/USB, reflected poly, xorout 0x1F
        expect("T1 CRC-5/USB 0x19 after xorout", lreg ^ 32'h1F, 32'h19);
        cfg(16, 0, 16'hA001, 16'h0000, 16'h0000); load; feed_msg(0);   // CRC-16/ARC
        expect("T1 CRC-16/ARC 0xBB3D", lreg, 32'hBB3D);
        cfg(16, 0, 16'hA001, 16'h0000, 16'hBB3D);
        expect("T1 residue_eq when reg == xorout", residue_eq, 1'b1);
        cfg(16, 0, 16'hA001, 16'h0000, 16'hBB3C);
        expect("T1 residue_eq 0 when reg != xorout", residue_eq, 1'b0);

        // ---- T2 every width, both directions, random configuration and data ----
        seed = 1;
        for (w = 0; w <= 16; w = w + 1) begin
            for (d = 0; d < 2; d = d + 1) begin
                r = $random(seed);
                cfg(w, d, r[15:0], r[31:16], 16'd0);
                r = $random(seed); cfg_xorout = r[15:0];
                expect("T2 valid_flag", valid_flag, (w != 0) ? 1'b1 : 1'b0);
                load;
                m_reg = cfg_init & m_mask(w);
                expect("T2 load_init", {w[7:0], d[3:0], lreg[15:0]}, {w[7:0], d[3:0], m_reg});
                for (i = 0; i < 300; i = i + 1) begin
                    r = $random(seed);
                    data_bit_in = r[0]; bit_en = r[1] | r[2];
                    if (r[7:3] == 5'd0) begin cfg_xorout = m_reg; end                        // forces a residue hit
                    if (r[12:8] == 5'd0) begin r = $random(seed); cfg_xorout = r[15:0]; end
                    if (bit_en) m_step(w, d, cfg_poly, data_bit_in);
                    tick; bit_en = 1'b0;
                    expect("T2 reg", {w[7:0], d[3:0], lreg[15:0]}, {w[7:0], d[3:0], m_reg});
                    expect("T2 residue_eq", {w[7:0], d[3:0], residue_eq}, {w[7:0], d[3:0],
                           (((m_reg ^ cfg_xorout) & m_mask(w)) == 16'd0) ? 1'b1 : 1'b0});
                end
            end
        end

        // ---- T3 load_init wins over bit_en; asynchronous reset clears the register ----
        cfg(12, 1, 16'h080F, 16'h0A5A, 16'd0);
        load_init = 1'b1; bit_en = 1'b1; data_bit_in = 1'b1; tick; load_init = 1'b0; bit_en = 1'b0;
        expect("T3 load_init has priority over bit_en", lreg, 32'h0A5A);
        #1 rst_n = 1'b0; #1;
        expect("T3 asynchronous reset", lreg, 32'd0);
        #3 rst_n = 1'b1;
        cfg(0, 1, 16'hFFFF, 16'hFFFF, 16'd0); load; feed(1); feed(0);
        expect("T3 width 0: init loads 0 and the register never shifts", lreg, 32'd0);
        cfg(9, 0, 16'h0110, 16'h01AB, 16'd0); load;
        cfg(0, 0, 16'h0110, 16'h01AB, 16'd0); feed(1); feed(0);
        expect("T3 width set to 0 after a load: the register holds", lreg, 32'h01AB);

        // ---- T4 a width above 16 works as width 16 ----
        for (w = 17; w < 64; w = w + 1) begin
            r = $random(seed);
            cfg(w, w[0], r[15:0], r[31:16], 16'd0);
            expect("T4 valid_flag 0 above width 16", valid_flag, 1'b0);
            load;
            m_reg = cfg_init;
            for (i = 0; i < 40; i = i + 1) begin
                r = $random(seed);
                m_step(16, w[0], cfg_poly, r[0]);
                feed(r[0]);
                expect("T4 reg as width 16", {w[7:0], lreg[15:0]}, {w[7:0], m_reg});
            end
        end

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
`default_nettype wire
