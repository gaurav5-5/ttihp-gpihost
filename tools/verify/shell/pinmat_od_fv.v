`default_nettype none
// pinmat_od_fv.v - formal harness for gp_pinmat (yowasp-sby, multiclock on: the latch clock gates use clk as data).
// Every input is free at every solver step (pads, engine outputs, bo, bypass, the configuration write port with its
// latch data and clear, and the asynchronous reset), so every transition of mux_d, oe_mode, out_sel, cfg_od and of the
// pads is covered. clk toggles at every solver step: one clock cycle = 2 steps.
// Properties:
//   (1) open drain, asserted INSIDE gp_pinmat under `ifdef FORMAL (its antecedent, cfg_od, is a latch inside the block):
//       for every uio pad whose cfg_od was 1 at the rising edge that loaded the pad flops, uio_out is 0 (hence
//       uio_out & uio_oe is 0) at every step until the next rising edge.
//   (2) spike filter, asserted INSIDE gp_pinmat under `ifdef FORMAL (the filter-enable word is a latch word inside the
//       block): with the filter on for pad p, pi[p] changes only after the pad was sampled at the new level at 3
//       consecutive rising edges (the 3rd, 4th and 5th before the change, the 2-flop synchroniser accounting for the
//       first two). So a 1- or 2-clock spike can never reach pi.
module pinmat_od_fv #(
    parameter FAST_PAD = 1
) (
    input wire        rst_n,
    input wire [7:0]  uio_in,
    input wire [5:0]  pin_in,
    input wire        cfg_we,
    input wire [5:0]  cfg_addr,
    input wire [31:0] cfg_wdata,
    input wire [19:0] cfg_wdr,
    input wire        cfg_clr,
    input wire [11:0] pout_d,
    input wire [11:0] poe_d,
    input wire [11:0] pout,
    input wire [11:0] poe,
    input wire [7:0]  bo
);
    reg clk = 1'b0;
    always @($global_clock) clk <= !clk;
    // the chip starts in reset (every flip-flop of interest is asynchronously reset); rst_n is free afterwards
    initial assume (!rst_n);

    wire [7:0]  uio_out, uio_oe;
    wire [5:0]  pin_out;
    wire [13:0] pi;
    wire [11:0] e_s;
    gp_pinmat #(.FAST_PAD(FAST_PAD)) dut (
        .clk(clk), .rst_n(rst_n),
        .uio_in(uio_in), .pin_in(pin_in), .uio_out(uio_out), .uio_oe(uio_oe), .pin_out(pin_out),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .cfg_wdr(cfg_wdr),
        .cfg_clr(cfg_clr),
        .e_pout_d(pout_d), .e_poe_d(poe_d), .e_pout(pout), .e_poe(poe), .bo(bo),
        .pi(pi), .e_s(e_s)
    );

    // non-vacuity: pad 0 drives low and high (these two need no cfg_od). The covers that need cfg_od = 1 as sampled (pull low,
    // release) and the covers of the spike filter are next to the assertions in gp_pinmat.v
    always @* begin
        if (rst_n) begin
            cover (uio_oe[0] && !uio_out[0]);
            cover (uio_oe[0] && uio_out[0]);
        end
    end
endmodule
`default_nettype wire
