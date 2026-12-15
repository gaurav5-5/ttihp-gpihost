`default_nettype none
// gp_pinmat.v - pad conditioning and the generic pin matrix.
//   Inputs  (14 pads, p = {ui_in[5:0], uio_in[7:0]}): 2-flop synchroniser s1, s2 (reset 0), history h0, h1, and a
//           3-sample spike filter filt (1 on {h1, h0, s2} = 111, 0 on 000, else hold). pi[p] = bypass[p] ? s2 : filt.
//           bypass is a 14-bit latch word at cfg_addr 0x20 (waddr 0xE20, host word[13:0], reset value all ones). The latch
//           stores its INVERSE, filt_en = ~bypass: the bridge inverts the data of a write to 0xE20 (gp_cfg_bridge pm_d), so
//           the power-on clear, which writes 0, leaves every input bypassing the filter.
//           A 1- or 2-clock spike never reaches filt (formal: tb/pinmat_od.sby).
//   Engine inputs: e_s[4e+i] = pool[in_sel[e][5i+4:5i]], pool = {bo[7:0], 1'b1, 1'b0, pi[13:0]} (24 nets), index >= 24
//           gives 0. in_sel: three 20-bit latch words at cfg_addr 0x00..0x02 (waddr 0xE00..0xE02).
//   Outputs (14 pads): mux_d = src[out_sel], src = {1'b1, 1'b0, bo[7:0], eng_d[11:0]} (22 nets), index >= 22 gives 0;
//           eng_d / eng_oe = e_pout_d / e_poe_d (FAST_PAD = 1, combinational next-cycle engine pins: 1 clock to the pad)
//           or e_pout / e_poe (FAST_PAD = 0, registered: 2 clocks).
//           uio pad p (cfg_addr 0x10 + p): latch {cfg_od = [7], out_sel = [4:0]}, flop oe_mode = [6:5] (reset 0):
//             0 off, 1 on, 2 eng_oe[out_sel] (off when out_sel >= 12: no engine selected), 3 bo[4 + (p & 3)]
//             uio_out[p] <= !cfg_od[p] && mux_d;   uio_oe[p] <= mux_oe && !(cfg_od[p] && mux_d)
//           uo pad q (cfg_addr 0x18 + q, pin_out[q] = uo_out[q]): latch out_sel = [4:0], flop uo_en = [6] (reset 0):
//             pin_out[q] <= uo_en[q] && mux_d
//           The pad flops are asynchronously reset to 0 and drive the ports directly (no logic after the flop).
//   Configuration: latch words (ce_wcfg LAT = 1) take cfg_wdr (the staged latch data from gp_cfg_bridge) and are cleared
//           by cfg_clr in the first clock; the oe_mode / uo_en flops take cfg_wdata at the end of the write cycle.
//   The selectors are indexed selects on purpose: an unknown select (an uncleared latch in simulation) gives an unknown
//   result instead of hiding it behind a default.
module gp_pinmat #(
    parameter FAST_PAD = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  uio_in,
    input  wire [5:0]  pin_in,
    output reg  [7:0]  uio_out,
    output reg  [7:0]  uio_oe,
    output reg  [5:0]  pin_out,
    input  wire        cfg_we,
    input  wire [5:0]  cfg_addr,
    input  wire [31:0] cfg_wdata,
    input  wire [19:0] cfg_wdr,
    input  wire        cfg_clr,
    input  wire [11:0] e_pout_d,
    input  wire [11:0] e_poe_d,
    input  wire [11:0] e_pout,
    input  wire [11:0] e_poe,
    input  wire [7:0]  bo,
    output wire [13:0] pi,
    output wire [11:0] e_s
);
    // ---- input slice ----
    reg [13:0] s1, s2, h0, h1, filt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1 <= 14'd0; s2 <= 14'd0; h0 <= 14'd0; h1 <= 14'd0; filt <= 14'd0;
        end else begin
            s1   <= {pin_in, uio_in};
            s2   <= s1;
            h0   <= s2;
            h1   <= h0;
            filt <= (h1 & h0 & s2) | (filt & (h1 | h0 | s2));
        end
    end
    wire [13:0] filt_en;                    // ~bypass, a latch word at cfg_addr 0x20 (data cfg_wdr[13:0] is already inverted)
    assign pi = (~filt_en & s2) | (filt_en & filt);
    // ---- configuration words ----
    wire [59:0] in_sel;                     // {E2, E1, E0} x 4 x 5 bits
    wire [47:0] uio_cfg;                    // per uio pad {cfg_od, out_sel[4:0]}
    wire [29:0] uo_sel;                     // per uo pad out_sel[4:0]
    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : g_in
            ce_wcfg #(.W(20), .LAT(1)) u_in (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == g)), .clr(cfg_clr),
                                             .d(20'd0), .dq(cfg_wdr), .q(in_sel[g * 20 +: 20]));
        end
        ce_wcfg #(.W(14), .LAT(1)) u_byp (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == 32)), .clr(cfg_clr),
                                          .d(14'd0), .dq(cfg_wdr[13:0]), .q(filt_en));
        for (g = 0; g < 8; g = g + 1) begin : g_uio
            ce_wcfg #(.W(6), .LAT(1)) u_cfg (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == 16 + g)),
                                             .clr(cfg_clr), .d(6'd0), .dq({cfg_wdr[7], cfg_wdr[4:0]}),
                                             .q(uio_cfg[g * 6 +: 6]));
        end
        for (g = 0; g < 6; g = g + 1) begin : g_uo
            ce_wcfg #(.W(5), .LAT(1)) u_cfg (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == 24 + g)),
                                             .clr(cfg_clr), .d(5'd0), .dq(cfg_wdr[4:0]), .q(uo_sel[g * 5 +: 5]));
        end
    endgenerate
    // power-on safe enables: asynchronously reset flip-flops
    reg [15:0] oe_mode;                     // per uio pad
    reg [5:0]  uo_en;
    integer i;
    integer k;   // loop variable of the clocked block only: sharing i with the combinational block made two processes drive i
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            oe_mode <= 16'd0;
            uo_en   <= 6'd0;
        end else if (cfg_we) begin
            for (k = 0; k < 8; k = k + 1) begin
                if ((cfg_addr[5:3] == 3'b010) && (cfg_addr[2:0] == k[2:0])) begin     // 0x10 + i
                    oe_mode[k * 2 +: 2] <= cfg_wdata[6:5];
                end
            end
            for (k = 0; k < 6; k = k + 1) begin
                if ((cfg_addr[5:3] == 3'b011) && (cfg_addr[2:0] == k[2:0])) begin     // 0x18 + i
                    uo_en[k] <= cfg_wdata[6];
                end
            end
        end
    end

    // ---- engine inputs: 24-net pool, indexed select ----
    wire [31:0] pool = {8'd0, bo, 1'b1, 1'b0, pi};
    generate
        for (g = 0; g < 12; g = g + 1) begin : g_es
            assign e_s[g] = pool[in_sel[g * 5 +: 5]];
        end
    endgenerate
    // ---- output slice ----
    wire [11:0] eng_d, eng_oe;
    generate
        if (FAST_PAD != 0) begin : g_fast
            assign eng_d  = e_pout_d;
            assign eng_oe = e_poe_d;
            wire unused_slow = &{1'b0, e_pout, e_poe};
        end else begin : g_slow
            assign eng_d  = e_pout;
            assign eng_oe = e_poe;
            wire unused_fast = &{1'b0, e_pout_d, e_poe_d};
        end
    endgenerate
    wire [31:0] src    = {10'd0, 1'b1, 1'b0, bo, eng_d};
    wire [31:0] src_oe = {20'd0, eng_oe};
    reg  [7:0]  od, mux_oe;
    reg  [13:0] mux_d;
    always @* begin
        for (i = 0; i < 8; i = i + 1) begin
            od[i]    = uio_cfg[i * 6 + 5];
            mux_d[i] = src[uio_cfg[i * 6 +: 5]];
            case (oe_mode[i * 2 +: 2])
                2'd0:    mux_oe[i] = 1'b0;
                2'd1:    mux_oe[i] = 1'b1;
                2'd2:    mux_oe[i] = src_oe[uio_cfg[i * 6 +: 5]];
                default: mux_oe[i] = bo[4 + (i % 4)];
            endcase
        end
        for (i = 0; i < 6; i = i + 1) begin
            mux_d[8 + i] = src[uo_sel[i * 5 +: 5]];
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uio_out <= 8'd0;
            uio_oe  <= 8'd0;
            pin_out <= 6'd0;
        end else begin
            uio_out <= ~od & mux_d[7:0];
            uio_oe  <= mux_oe & ~(od & mux_d[7:0]);
            pin_out <= uo_en & mux_d[13:8];
        end
    end
    wire unused_wdata = &{1'b0, cfg_wdata[31:7], cfg_wdata[4:0]};

`ifdef FORMAL
    // open drain: a uio pad whose cfg_od was 1 at the rising edge that loaded the pad flops drives no 1
    // until the next rising edge (uio_out = 0, hence uio_out & uio_oe = 0). Proven by tb/pinmat_od.sby (k-induction).
    reg [7:0] f_od_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f_od_q <= 8'd0;
        end else begin
            f_od_q <= od;
        end
    end
    always @* begin
        assert (!(|(f_od_q & uio_out)));
        assert (!(|(f_od_q & uio_out & uio_oe)));
    end
    // non-vacuity: open drain set as sampled, the pad pulls low; open drain set, the pad is released
    always @* begin
        if (rst_n) begin
            cover (f_od_q[0] && uio_oe[0] && !uio_out[0]);
            cover (f_od_q[0] && !uio_oe[0]);
        end
    end
    // spike filter: with the filter on for pad p now and at the last rising edge (filt_en is the inverse of the bypass word),
    // pi[p] changes only after the pad was sampled at the new level at 3 consecutive rising edges (the 3rd, 4th and 5th
    // before the change, the 2-flop synchroniser accounting for the first two). So a 1- or 2-clock spike never reaches pi.
    // The pad samples of the last five rising edges are s1 (newest), s2, h0, h1 and f_h2.
    reg [13:0] f_h2, f_pi_q, f_en_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f_h2 <= 14'd0; f_pi_q <= 14'd0; f_en_q <= 14'd0;
        end else begin
            f_h2 <= h1; f_pi_q <= pi; f_en_q <= filt_en;
        end
    end
    integer f_p;
    always @* begin
        if (rst_n) begin
            for (f_p = 0; f_p < 14; f_p = f_p + 1) begin
                if (filt_en[f_p] && f_en_q[f_p] && (pi[f_p] != f_pi_q[f_p])) begin
                    assert (h0[f_p] == pi[f_p] && h1[f_p] == pi[f_p] && f_h2[f_p] == pi[f_p]);
                end
            end
            // non-vacuity: the filter does pass a 3-sample pulse (rise and fall) on pad 0
            cover (filt_en[0] && f_en_q[0] && pi[0] && !f_pi_q[0]);
            cover (filt_en[0] && f_en_q[0] && !pi[0] && h0[0] && !h1[0] && !f_h2[0]);
        end
    end
`endif
endmodule
`default_nettype wire
