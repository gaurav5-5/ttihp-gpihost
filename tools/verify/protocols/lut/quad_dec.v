`default_nettype none
// quad_dec.v (bx_block glue): quadrature decoder for an incremental encoder. a, b = the two channels
// (already synchronised by the pin matrix). step = one-clock pulse per edge of a or b, dir = 1 when a leads b,
// pos = 3-bit position counter (up when dir = 1). All outputs come from flip-flops.
module quad_dec (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       a,
    input  wire       b,
    output reg        step,
    output reg        dir,
    output reg  [2:0] pos
);
    reg a_q, b_q;
    wire ch = (a ^ a_q) | (b ^ b_q);
    wire up = a ^ b_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_q  <= 1'b0;
            b_q  <= 1'b0;
            step <= 1'b0;
            dir  <= 1'b0;
            pos  <= 3'd0;
        end else begin
            a_q  <= a;
            b_q  <= b;
            step <= ch;
            if (ch) begin
                dir <= up;
                if (up) begin
                    pos <= pos + 3'd1;
                end else begin
                    pos <= pos - 3'd1;
                end
            end
        end
    end
endmodule
`default_nettype wire
