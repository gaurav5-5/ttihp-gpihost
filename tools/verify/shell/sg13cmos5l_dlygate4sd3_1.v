`default_nettype none
// sg13cmos5l_dlygate4sd3_1.v - SIMULATION ONLY behavioural model of the one library cell the shell instantiates by hand.
// Synthesis never reads this file: synth_area.sh reads the liberty (read_liberty -lib), so gp_wdr_stage keeps a real
// sg13cmos5l_dlygate4sd3_1 instance there. Pin names match the PDK model
// (libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v line 1633: "module sg13cmos5l_dlygate4sd3_1 (X, A").
// Zero delay on purpose: in RTL simulation the hold race at the falling edge is resolved by event order (the latch gate
// falls in the active region, wdr_neg changes in the NBA region). The real cell's delay matters only after CTS.
module sg13cmos5l_dlygate4sd3_1 (
    output wire X,
    input  wire A
);
    assign X = A;
endmodule
`default_nettype wire
