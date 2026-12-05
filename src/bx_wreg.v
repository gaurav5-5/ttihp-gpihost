`default_nettype none
// bx_wreg: W-bit configuration word of the BX block (bx_block). All configuration storage of the block is in this one module.
//   STORE = 0  flip-flops with a load enable and asynchronous reset to 0 (ce_wreg: dfrbpq_1 + mux2_1 per bit); data d, which is
//              taken at the clock edge that ends the cycle in which we is high. dq and clr are not read.
//   STORE = 1  latches: one clock gate per word (ce_lgate), enable we | clr, one latch per bit (ce_lword); data dq. dq must be
//              the chip shell's staged write data (wdr_in: stable over the high phase of the cycle after the write cycle and at
//              its falling edge). clr = 1 opens the gate as a write does: the power-on clear sweep (caller holds dq at 0).
//              d and rst_n are not read.
// The new value is visible in the cycle after the one in which we was high, for both STORE values.
// The two bodies are ce_wcfg with LAT = STORE, reused unchanged.
module bx_wreg #(
    parameter W     = 8,
    parameter STORE = 0
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         we,
    input  wire         clr,
    input  wire [W-1:0] d,
    input  wire [W-1:0] dq,
    output wire [W-1:0] q
);

    ce_wcfg #(.W(W), .LAT(STORE)) u_w (.clk(clk), .rst_n(rst_n), .we(we), .clr(clr), .d(d), .dq(dq), .q(q));

endmodule
`default_nettype wire
