`default_nettype none
// sg13cmos5l_dlygate4sd3_1.v: RTL-simulation model of the one library cell the design instantiates by hand
// (src/gp_wdr_stage.v). Pin names as in the PDK model (libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v).
// Zero delay: in RTL simulation the hold race at the falling clock edge is settled by event order; the cell's real
// delay matters only in the laid-out design. Gate-level simulation uses the PDK's own model instead of this file.
module sg13cmos5l_dlygate4sd3_1 (
    output wire X,
    input  wire A
);
    assign X = A;
endmodule
`default_nettype wire
