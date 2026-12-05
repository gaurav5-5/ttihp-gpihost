`default_nettype none
// bx_cell: one cell of the BX block. A LUT4 followed by a flip-flop, two output nets: l (the LUT, combinational) and q
// (the flip-flop, registered). Each of the four LUT inputs picks one of 2**SW candidate nets (SW = 4: a 16:1 selector).
// Configuration word (width 16 + 4 * SW), one write per cell:
//   [15:0]  truth table, indexed {in3, in2, in1, in0}
//   [16 + SW*p +: SW]  entry chosen on pin p (p = 0..3)
// The configuration storage is bx_wreg (STORE = 0: flip-flops loaded from wdata; STORE = 1: latch word loaded from wdq, cleared
// by clr). Cleared value 0: LUT constant 0, entry 0 selected, so an unconfigured cell outputs 0 on l and q.
// Flip-flop q: asynchronous reset to 0; soft_rst (synchronous, one clock) clears it; otherwise it loads l only
// while run (bx_run) is 1 and holds its value while run is 0.
// Inputs run, soft_rst, clr and wdq: run gate, soft reset, power-on clear and the staged configuration data.
module bx_cell #(
    parameter SW    = 4,
    parameter STORE = 0
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 run,
    input  wire                 soft_rst,
    input  wire                 we,
    input  wire                 clr,
    input  wire [16+4*SW-1:0]   wdata,
    input  wire [16+4*SW-1:0]   wdq,
    input  wire [(1<<SW)-1:0]   c0,
    input  wire [(1<<SW)-1:0]   c1,
    input  wire [(1<<SW)-1:0]   c2,
    input  wire [(1<<SW)-1:0]   c3,
    output wire                 l,
    output reg                  q
);

    wire [16+4*SW-1:0] cfg;
    bx_wreg #(.W(16 + 4 * SW), .STORE(STORE)) u_cfg (.clk(clk), .rst_n(rst_n), .we(we), .clr(clr), .d(wdata), .dq(wdq), .q(cfg));

    wire [15:0]   tt = cfg[15:0];
    wire [SW-1:0] s0 = cfg[16 +: SW];
    wire [SW-1:0] s1 = cfg[16 + SW +: SW];
    wire [SW-1:0] s2 = cfg[16 + 2 * SW +: SW];
    wire [SW-1:0] s3 = cfg[16 + 3 * SW +: SW];

    wire i0 = c0[s0];
    wire i1 = c1[s1];
    wire i2 = c2[s2];
    wire i3 = c3[s3];

    assign l = tt[{i3, i2, i1, i0}];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q <= 1'b0;
        end else begin
            if (soft_rst) begin
                q <= 1'b0;
            end else if (run) begin
                q <= l;
            end
        end
    end

endmodule
`default_nettype wire
