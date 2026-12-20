// tx_invert.v: glue logic for the LUT block. One flip-flop that holds the
// inverse of the UART TX line of E0, for a line driver that wants the
// opposite polarity. The LUT block needs the ports clk and rst_n, and every
// output must be a flip-flop that resets to 0.
module tx_invert (
    input  wire clk,
    input  wire rst_n,
    input  wire tx,
    output reg  tx_n
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_n <= 1'b0;
        end else begin
            tx_n <= ~tx;
        end
    end
endmodule
