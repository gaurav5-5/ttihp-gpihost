`default_nettype none
// gp_wdr_stage: the per-block latch write-data stage (one instance per latch block, all in
// gp_cfg_bridge). Input d is the bridge's wdr_pos (cfg_wdata): a flip-flop loaded at the rising edge that STARTS the
// write cycle (cycle 0) and held at least until the falling edge in the next cycle. Output q is the latch data (dq of
// ce_wcfg LAT = 1), which must be stable over the high phase of cycle 1 (latch gate open) and at its falling edge.
//   WDR_MODE = 1: q = falling-edge register wdr_neg (loaded in the middle of cycle 0, 10 ns before the gate opens at
//                 50 MHz, so no time borrowing) followed by one (* keep *) sg13cmos5l_dlygate4sd3_1 per bit
//                 (instance array u_wdr_dly): the root hold delay for the same-falling-edge hold check against the
//                 latch closing edge after CTS. The library has no falling-edge flip-flop: synthesis maps wdr_neg to
//                 dfrbpq_1 on an inverted clock.
//   WDR_MODE = 0: q = rising-edge register wdr_pos (loaded at the edge that ends cycle 0, i.e. the original ce_core
//                 posedge wdr; the latch borrows time).
// Both registers reset to 0 asynchronously; the bridge holds d at 0 through the first clock after reset (the clear
// sweep), so q is 0 while every gate is open in that clock. The delay cell is a real library instance in synthesis;
// simulation uses tb/sg13cmos5l_dlygate4sd3_1.v (behavioural, never read by synthesis) or the PDK model.
module gp_wdr_stage #(
    parameter W        = 32,
    parameter WDR_MODE = 1
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    generate
        if (WDR_MODE != 0) begin : g_neg
            reg [W-1:0] wdr_neg;
            always @(negedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    wdr_neg <= {W{1'b0}};
                end else begin
                    wdr_neg <= d;
                end
            end
            (* keep *) sg13cmos5l_dlygate4sd3_1 u_wdr_dly [W-1:0] (.A(wdr_neg), .X(q));
        end else begin : g_pos
            reg [W-1:0] wdr_pos;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    wdr_pos <= {W{1'b0}};
                end else begin
                    wdr_pos <= d;
                end
            end
            assign q = wdr_pos;
        end
    endgenerate
endmodule
`default_nettype wire
