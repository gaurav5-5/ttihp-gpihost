`default_nettype none
// ce_lutcell: one programmable condition cell of the engine.
// A 4-input look-up table whose four inputs each pick one of the 16 wires of the event bus.
// cfg[15:0]  truth table, indexed {in3, in2, in1, in0}
// cfg[19:16] wire selected for in0   cfg[23:20] in1   cfg[27:24] in2   cfg[31:28] in3
// Purely combinational. The 32 configuration bits live in a ce_wreg outside this module.
module ce_lutcell (
    input  wire [15:0] bus,
    input  wire [31:0] cfg,
    output wire        y
);

    wire in0 = bus[cfg[19:16]];
    wire in1 = bus[cfg[23:20]];
    wire in2 = bus[cfg[27:24]];
    wire in3 = bus[cfg[31:28]];
    wire [15:0] tt = cfg[15:0];

    assign y = tt[{in3, in2, in1, in0}];

endmodule
`default_nettype wire
