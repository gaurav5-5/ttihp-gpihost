// lfsr_unit.v - programmable polynomial LFSR / CRC engine, a 16-bit register with a programmable width 1..16.
//
// Polynomial convention (read this first)
// ---------------------------------------
// cfg_poly bit i  <->  polynomial term x^i.  (Bit 0 = x^1 of a classic
// 1-based "x^1 + ... + x^0" listing; here we simply use 0-based powers,
// which is what CRC catalogues call the "poly" constant.)
// The implicit leading term x^W (W = cfg_width, 1..16) is NOT stored: cfg_poly is
// the remainder polynomial. Bits at positions >= cfg_width are IGNORED by
// the hardware (masked off), so the full CAN polynomial 0xC599 (which
// includes the x^15 bit) works unchanged for cfg_width = 15.
//
// Two feedback modes, selected by cfg_msb_first (an EXTRA port added to the
// original spec so both CRC directions are supported; see note at bottom):
//   cfg_msb_first = 1 (direct / MSB-first): classic MSB-first CRC engine.
//     cfg_poly = catalogue poly with the x^W term removed or kept - both work,
//     e.g. 0x07 (SMBUS), 0x1021 (CCITT-FALSE), 0xC599 (CAN, x^15 masked off),
//     (a 32-bit poly such as 0x04C11DB7 does not fit: the register is 16 bits). Feed message bits MSB-first.
//   cfg_msb_first = 0 (reflected / LSB-first): right-shifted Galois engine.
//     cfg_poly MUST be the bit-reversed catalogue poly (reverse of the W
//     polynomial bits): 0x14 for CRC-5/USB (reverse of 0x05 in 5 bits),
//     0xA001 for CRC-16/ARC. Feed message bits LSB-first.
//
//   Verified against the CRC RevEng catalogue (reveng.sourceforge.io) and
//   crccheck 1.5: CRC-8/SMBUS (0x07,init 0x00) = 0xF4, CRC-15/CAN (poly
//   0x4599 i.e. 0xC599 masked, init 0x0000) = 0x059E, CRC-16/CCITT-FALSE
//   (0x1021, init 0xFFFF) = 0x29B1, CRC-5/USB (ref 0x14, init 0x1F,
//   xorout 0x1F) = 0x19, all over "123456789" (tb_lfsr_unit.v checks these and CRC-16/ARC = 0xBB3D). The
//   32-bit catalogue entry CRC-32/ISO-HDLC of the earlier 32-bit version of this unit no longer fits.
//
// cfg_init: value loaded into the register by load_init (seed / CRC init).
// cfg_xorout: used ONLY in the residue compare:
//   residue_eq = ((reg ^ cfg_xorout) & width_mask) == 0
//   (combinational; see residue notes below - for CRC-5/USB and CRC-32/HDLC
//    the catalogue "residue" is 0x06 / 0xDEBB20E3 respectively, NOT xorout,
//    so for those, compare the raw `reg` output instead: feed the message
//    followed by the check field and compare against the catalogue residue.)
//
// valid_flag: combinational, 1 when cfg_width is in [1..16] (0 is rejected). A cfg_width above 16 (the port is 6 bits wide
// for the configuration word) is not a width of this unit: the register then works as width 16 and valid_flag is 0.
//
// reg: raw register contents, zero above cfg_width. The port is
// named "\reg" (escaped identifier, legal Verilog-2001 for the reserved word).
//
// Reset: asynchronous, active low. load_init has priority over bit_en.
module lfsr_unit (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [5:0]  cfg_width,
    input  wire [15:0] cfg_poly,
    input  wire [15:0] cfg_init,
    input  wire [15:0] cfg_xorout,
    input  wire        cfg_msb_first,
    input  wire        load_init,
    input  wire        data_bit_in,
    input  wire        bit_en,
    output wire        residue_eq,
    output wire [15:0] \reg ,
    output wire        valid_flag
);

    reg [15:0] sr;

    wire        wide  = |cfg_width[5:4];                   // 16..63: the register is 16 bits wide
    wire [3:0]  top   = wide ? 4'd15 : (cfg_width[3:0] - 4'd1);   // index of the register's top bit (width 0: unused)
    wire [15:0] kmask = wide ? 16'hFFFF : ((16'h1 << cfg_width[3:0]) - 16'h1);
    wire [15:0] poly  = cfg_poly & kmask;

    wire        fb_msb = sr[top] ^ data_bit_in;
    wire [15:0] next_msb = (sr << 1) & kmask;
    wire [15:0] next_msb_fb = fb_msb ? (next_msb ^ poly) : next_msb;

    wire        fb_lsb = sr[0] ^ data_bit_in;
    wire [15:0] next_lsb = sr >> 1;
    wire [15:0] next_lsb_fb = fb_lsb ? (next_lsb ^ poly) : next_lsb;

    wire [15:0] next_r = cfg_msb_first ? next_msb_fb : next_lsb_fb;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            sr <= 16'd0;
        else if (load_init)
            sr <= cfg_init & kmask;
        else if (bit_en && cfg_width != 6'd0)
            sr <= next_r;
    end

    assign \reg       = sr;
    assign residue_eq = ((sr ^ cfg_xorout) & kmask) == 16'd0;
    assign valid_flag = (cfg_width != 6'd0) && (cfg_width <= 6'd16);

endmodule
