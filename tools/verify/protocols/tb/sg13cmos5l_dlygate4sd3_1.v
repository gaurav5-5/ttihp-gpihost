`default_nettype none
// sg13cmos5l_dlygate4sd3_1.v - simulation-only behavioural model of the one library delay cell that gp_wdr_stage.v
// instantiates by hand. Pin names match the PDK cell (X, A). Zero delay on purpose: in RTL simulation the hold race at
// the falling edge is resolved by event order; the real cell's delay matters only after clock-tree synthesis.
// Synthesis never reads this file.
module sg13cmos5l_dlygate4sd3_1 (
    output wire X,
    input  wire A
);
    assign X = A;
endmodule
`default_nettype wire
