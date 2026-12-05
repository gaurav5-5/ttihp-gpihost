`default_nettype none
// ce_wcfg: one W-bit configuration word (or cache word), as flip-flops or as latches behind one clock gate.
//   LAT = 0  flip-flops with a load enable and reset (exactly ce_wreg): d is used, dq and clr are not.
//   LAT = 1  latches: ONE clock gate (ce_lgate) per word, enable = we | clr; the data is dq, which the caller registers ONCE for
//            all its words (dq must be the value of d registered at the clock edge that ends the cycle in which we is high).
//            clr = 1 writes the word (the caller then holds dq at 0): the power-on clear sweep, the latch's substitute for reset.
//            The new value is visible in the cycle after the one in which we was high, as with LAT = 0.
/* verilator lint_off UNUSEDSIGNAL */   // LAT = 0 does not read dq and clr, LAT = 1 does not read d, rst_n
module ce_wcfg #(
    parameter W   = 8,
    parameter LAT = 0
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         we,
    input  wire         clr,
    input  wire [W-1:0] d,
    input  wire [W-1:0] dq,
    output wire [W-1:0] q
);
    generate
        if (LAT == 0) begin : g_ff
            ce_wreg #(.W(W)) u (.clk(clk), .rst_n(rst_n), .we(we), .d(d), .q(q));
        end else begin : g_lat
            wire gclk;
            ce_lgate u_g (.clk(clk), .en(we | clr), .gclk(gclk));
            ce_lword #(.W(W)) u_w (.g(gclk), .d(dq), .q(q));
        end
    endgenerate
endmodule
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
