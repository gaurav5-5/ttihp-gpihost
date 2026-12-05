// crc8: serial CRC-8 (poly 0x07), one bit per clock when en, clear on init
module crc8 (input wire clk, input wire rst_n, input wire din, input wire en, input wire init, output reg [7:0] crc);
    wire fb = crc[7] ^ din;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) crc <= 8'd0;
        else if (init) crc <= 8'd0;
        else if (en) crc <= {crc[6:0], 1'b0} ^ (fb ? 8'h07 : 8'h00);
    end
endmodule
