`default_nettype none
// crc8_glue.v (bx_block glue): serial CRC-8, polynomial x^8 + x^2 + x + 1 (0x07), MSB-first bit stream.
// din = the data bit, stb = one-clock strobe per bit (for example an engine's rx_push or a pin edge). crc is the
// running remainder (initial value 0: cleared by the bx_block soft reset). All outputs come from flip-flops.
module crc8_glue (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       din,
    input  wire       stb,
    output reg  [7:0] crc
);
    wire fb = crc[7] ^ din;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            crc <= 8'd0;
        end else if (stb) begin
            crc <= {crc[6:3], crc[2] , crc[1] ^ fb, crc[0] ^ fb, fb};
        end
    end
endmodule
`default_nettype wire
