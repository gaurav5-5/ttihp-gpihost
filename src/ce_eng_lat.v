`default_nettype none
// ce_eng_lat: the fast engine E2 = ce_core (A1..A5, no table lookup) + ce_slotlat (2**SA latch slots). Wiring only, no logic.
// Uses ce_core.o_slot_nxt -> ce_slotlat.c_slot_nxt directly, so the slot table can prefetch the next slot's word.
module ce_eng_lat #(
    parameter SA      = 5,
    parameter LCLR    = 1,
    parameter FLOP_MV = 0
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              c_run_in,
    input  wire              soft_rst,
    input  wire [3:0]        s,
    output wire [3:0]        pout,
    output wire [3:0]        poe,
    output wire [3:0]        pout_d,
    output wire [3:0]        poe_d,
    input  wire              cfg_we,
    input  wire [9:0]        cfg_addr,
    input  wire [31:0]       cfg_wdata,
    input  wire [31:0]       wdr_in,
    input  wire              clr_in,
    input  wire              fifo_ready,
    input  wire [31:0]       tx_word,
    input  wire              peer_in,
    output wire              tx_pull,
    output wire              rx_push,
    output wire [31:0]       rx_word,
    output wire              flag0,
    output wire [15:0]       lfsr_val,
    output wire              o_fail,
    output wire              o_match2
);

    // ---- part 1: nets between the core and the slot table
    wire [SA-1:0]     slot_nxt;
    wire [31+SA:0]    sword;
    /* verilator lint_off UNUSEDSIGNAL */   // kept as named probe wires for testbenches / unused A6=0 & SRAM-only ports
    wire [SA-1:0]     slot;
    wire              rhit, etrans, tlu, busy, dbg;
    wire [3:0]        ridx;
    wire [7:0]        tlu_addr;
    wire [SA-1:0]     scan_tgt;
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- part 2: the slot table
    ce_slotlat #(.SA(SA), .LCLR(LCLR)) u_mem (
        .clk(clk), .rst_n(rst_n),
        .c_slot_nxt(slot_nxt), .c_word(sword),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .wdr_in(wdr_in), .clr_in(clr_in),
        .busy(busy)
    );

    // ---- part 3: the core
    ce_core #(.SA(SA), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0),
              .LC(1), .LCLR(LCLR), .WEXT(1), .FLOP_MV(FLOP_MV)) u_core (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(c_run_in), .soft_rst(soft_rst), .wdr_in(wdr_in), .clr_in(clr_in),
        .s(s), .pout(pout), .poe(poe), .pout_d(pout_d), .poe_d(poe_d),
        .slot_addr(slot), .slot_word(sword),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(tx_pull), .rx_push(rx_push), .rx_word(rx_word),
        .flag0(flag0), .lfsr_val(lfsr_val), .dbg_match2(dbg), .o_fail(o_fail), .o_match2(o_match2),
        .o_rhit(rhit), .o_etrans(etrans), .o_ridx(ridx), .i_scan_row(4'd0), .o_scan_tgt(scan_tgt), .o_slot_nxt(slot_nxt),
        .o_tlu(tlu), .o_tlu_addr(tlu_addr), .tlu_vld(1'b0), .tlu_word(32'd0)
    );

endmodule
`default_nettype wire
