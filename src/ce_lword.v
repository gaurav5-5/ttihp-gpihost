`default_nettype none
// ce_lword: W bits of storage as inferred latches (dlhq_1 after the PDK latch map), transparent while the gated clock g is high.
// No reset: the power-up value is unknown (see ce_wcfg for the power-on clear). The data d must be a FLIP-FLOP output
// (registered once at the edge that ends the write cycle) so that it is stable for the whole high phase and the falling edge.
// The assignment is non-blocking on purpose: in simulation the latch output then changes after every flip-flop that samples
// at the same clock edge has read the old value (a blocking latch could hand such a flip-flop the data register's old
// content, a race that depends on the order of the simulator's events). The synthesised latch is the same.
module ce_lword #(
    parameter W = 8
) (
    input  wire         g,
    input  wire [W-1:0] d,
    output reg  [W-1:0] q
);
    /* verilator lint_off LATCH */
    /* verilator lint_off COMBDLY */
    always @* begin
        if (g) begin
            q <= d;
        end
    end
    /* verilator lint_on COMBDLY */
    /* verilator lint_on LATCH */
endmodule
`default_nettype wire
