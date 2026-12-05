`default_nettype none
// ce_wreg: W-bit configuration register, asynchronous active-low reset, synchronous write enable.
// One flip-flop plus one load multiplexer per bit (dfrbpq_1 + mux2_1 in the library).
module ce_wreg #(
    parameter W = 8
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         we,
    input  wire [W-1:0] d,
    output reg  [W-1:0] q
);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q <= {W{1'b0}};
        end else begin
            if (we) begin
                q <= d;
            end
        end
    end

endmodule
`default_nettype wire
