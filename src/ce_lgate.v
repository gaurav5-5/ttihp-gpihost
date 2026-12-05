`default_nettype none
// ce_lgate: the clock gate of ONE latch word.
// Real chip (yosys defines SYNTHESIS): the library integrated clock gate sg13cmos5l_lgcp_1, instantiated by hand.
// Simulation and lint: the same function, an enable latch that is transparent while clk is low, ANDed with clk.
//   - en is sampled while clk is low (second half of the write cycle n); the gated clock then passes the HIGH phase of cycle n+1
//     (first half), so the word's latches are transparent for the first half of cycle n+1 and closed from the falling edge.
//   - a change of en while clk is high cannot write (the enable latch is closed): a decode glitch in the first half of a cycle
//     does nothing. This is why the latch gates are NOT driven from decode logic directly.
module ce_lgate (
    input  wire clk,
    input  wire en,
    output wire gclk
);
`ifdef SYNTHESIS
    sg13cmos5l_lgcp_1 u_icg (.GCLK(gclk), .CLK(clk), .GATE(en));
`else
    reg en_l;
    /* verilator lint_off LATCH */
    always @* begin
        if (!clk) begin
            en_l = en;
        end
    end
    /* verilator lint_on LATCH */
    assign gclk = clk & en_l;
`endif
endmodule
`default_nettype wire
