`default_nettype none
// ce_slotlat: the slot table of the fast engine E2, kept in latch words inside the engine instead
// of the shared SRAM macro. 2**SA slots (SA = 5: 32), each a (32 + SA)-bit word. Minimum slot length: 1 clock.
//
// How it reaches 1-clock slots without a long path from the latches into the core:
//   The core (ce_core) exports o_slot_nxt — the exact SA-bit value its own slot register will hold AFTER the coming clock
//   edge (0 while !c_run or soft_rst; rtgt on rhit; w_next on etrans; else slot) — and drives c_slot_nxt directly here.
//   This module decodes c_slot_nxt once through a 2**SA : 1 AND-OR selector over the latch array and loads cur_q at that
//   same clock edge, avoiding duplicate 16:1 row-target decoding on E2's critical path.
//   While the engine is stopped (c_slot_nxt = 0), cur_q reloads from slot 0 in every clock, so a host write to slot 0 is
//   in cur_q before the engine can be started.
//
// Configuration port (same addresses as ce_slotmem): low 32 bits of slot i at cfg_addr = i, high SA bits at 0x100 + i.
//   Every word is a latch word (ce_wcfg LAT = 1: one clock gate per word). The data is wdr_in, the chip shell's staged
//   write data: stable over the high phase of the clock after the write cycle and at its falling edge. cfg_we arrives
//   already gated by "engine stopped"; this module does not gate it again.
//   LCLR = 1: all words are opened in the first clock after reset (one flip-flop, nclr); the shell holds wdr_in at 0 in
//   that clock, so every slot reads 0 after reset. LCLR = 0: no sweep, words are undefined until written.
// busy is 0 always: a latch write is never queued (the port exists so that the module can stand where ce_slotsram stands).
module ce_slotlat #(
    parameter SA   = 5,
    parameter LCLR = 1
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire [SA-1:0]     c_slot_nxt,
    output wire [31+SA:0]    c_word,
    input  wire              cfg_we,
    input  wire [9:0]        cfg_addr,
    input  wire [31:0]       wdr_in,
    output wire              busy
);

    localparam N  = 1 << SA;
    localparam WW = 32 + SA;

    // ---- part 1: power-on clear sweep (the gate of every word is open in the first clock after reset)
    wire cfg_clr;
    generate
        if (LCLR != 0) begin : g_c
            reg nclr;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    nclr <= 1'b0;
                end else begin
                    nclr <= 1'b1;
                end
            end
            assign cfg_clr = !nclr;
        end else begin : g_nc
            assign cfg_clr = 1'b0;
        end
    endgenerate

    // ---- part 2: the latch words (two per slot: low 32 bits, high SA bits = default next slot)
    wire [WW*N-1:0] word_flat;
    genvar gi;
    generate
        for (gi = 0; gi < N; gi = gi + 1) begin : g_slot
            localparam [9:0] ALO = gi;
            localparam [9:0] AHI = 10'h100 + gi;
            ce_wcfg #(.W(32), .LAT(1)) u_lo (
                .clk(clk), .rst_n(rst_n),
                .we(cfg_we && (cfg_addr == ALO)), .clr(cfg_clr),
                .d(32'd0), .dq(wdr_in),
                .q(word_flat[gi*WW +: 32])
            );
            ce_wcfg #(.W(SA), .LAT(1)) u_hi (
                .clk(clk), .rst_n(rst_n),
                .we(cfg_we && (cfg_addr == AHI)), .clr(cfg_clr),
                .d({SA{1'b0}}), .dq(wdr_in[SA-1:0]),
                .q(word_flat[gi*WW + 32 +: SA])
            );
        end
    endgenerate

    // ---- part 3: 2**SA : 1 decoded AND-OR read selector + cur_q
    reg [WW-1:0] cur_q;

    integer n;
    reg [WW-1:0] rd_word;
    always @* begin
        rd_word = {WW{1'b0}};
        for (n = 0; n < N; n = n + 1) begin
            if (c_slot_nxt == n[SA-1:0]) begin
                rd_word = rd_word | word_flat[n*WW +: WW];
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur_q <= {WW{1'b0}};
        end else begin
            cur_q <= rd_word;
        end
    end
    assign c_word = cur_q;

    assign busy = 1'b0;

endmodule
`default_nettype wire
