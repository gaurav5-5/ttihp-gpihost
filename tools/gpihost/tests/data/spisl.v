// spisl: SPI mode 0 slave receive, 8 bits: shift on SCK rising, byte strobe when 8 bits are in (CS low)
module spisl (input wire clk, input wire rst_n, input wire sck_rise, input wire cs, input wire mosi, output reg [7:0] rx, output reg done);
    reg [2:0] n;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin rx <= 8'd0; n <= 3'd0; done <= 1'b0; end
        else begin
            done <= 1'b0;
            if (cs) n <= 3'd0;
            else if (sck_rise) begin
                rx <= {rx[6:0], mosi};
                n <= n + 3'd1;
                if (n == 3'd7) done <= 1'b1;
            end
        end
    end
endmodule
