// quad.v: a quadrature decoder with direction, a step pulse, an error flag and a 4-bit position counter.
// Forward sequence of (A,B) when A leads B: 00 -> 10 -> 11 -> 01 -> 00. Every legal transition changes exactly one of A and B.
//   step = exactly one of A, B changed since the last clock      dir = 1 for the forward sequence, 0 for the reverse
//   err  = both changed in one clock (not a legal transition)
// step, dir, err and the counter are flip-flops. The counter changes one clock after step and dir are visible.
module quad (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       a,
    input  wire       b,
    output reg        step,
    output reg        dir,
    output reg        err,
    output reg  [3:0] cnt
);
    reg ap, bp;
    wire da = a ^ ap;
    wire db = b ^ bp;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ap   <= 1'b0;
            bp   <= 1'b0;
            step <= 1'b0;
            dir  <= 1'b0;
            err  <= 1'b0;
            cnt  <= 4'd0;
        end else begin
            ap   <= a;
            bp   <= b;
            step <= da ^ db;
            dir  <= a ^ bp;
            err  <= da & db;
            if (step) begin
                if (dir) begin
                    cnt <= cnt + 4'd1;
                end else begin
                    cnt <= cnt - 4'd1;
                end
            end
        end
    end
endmodule
