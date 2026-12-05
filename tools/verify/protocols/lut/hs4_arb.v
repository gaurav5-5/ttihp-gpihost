`default_nettype none
// hs4_arb.v (bx_block glue): 4-way token-ring arbiter with a request / grant handshake. A one-hot token
// moves one position per clock past requesters that do not request, and stops at one that does; gnt[i] (from a
// flip-flop) is token[i] AND req[i]. A requester holds req until it sees gnt and while it uses the resource;
// dropping req passes the token on, so service is round robin and a grant reaches any requester within 4 clocks.
module hs4_arb (
    input  wire       clk,
    input  wire       rst_n,
    input  wire [3:0] req,
    output reg  [3:0] gnt
);
    reg  [3:0] tok;
    wire [3:0] tok_prev = {tok[2:0], tok[3]};
    wire [3:0] req_prev = {req[2:0], req[3]};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tok <= 4'b0001;
            gnt <= 4'd0;
        end else begin
            tok <= (tok_prev & ~req_prev) | (tok & req);
            gnt <= tok & req;
        end
    end
endmodule
`default_nettype wire
