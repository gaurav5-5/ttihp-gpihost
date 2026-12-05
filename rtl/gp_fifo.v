`default_nettype none
// gp_fifo.v - one W-bit, FD-entry FIFO in latch words (dlhq_1 + lgcp_1, async-reset pointers).
//   push / pop / flush are sampled at the rising edge that ends the cycle in which they are high (cycle 0):
//     wr = push & (!full | pop) & !flush      rd = pop & !empty      flush has priority over both
//   A push into a full FIFO with a pop in the same cycle is accepted. A push into a full FIFO without a pop is dropped
//   (drop = 1 in that cycle: the caller keeps the sticky flag).
//   Entry write: the entry's clock gate (ce_lgate) samples its enable in cycle 0 and is open in the high phase of cycle 1:
//   d must be the word to store, stable from the rising edge that ends cycle 0 to the falling edge in cycle 1 (the caller
//   registers it at that edge, or holds it). count and the pointers change at the end of cycle 0, so the new entry is
//   visible at head in cycle 1 (through the open latch) and stable from the falling edge on.
//   head = entry at the read pointer (unknown while empty: the caller masks it); FD must be a power of 2 (2 or 4 here).
module gp_fifo #(
    parameter W  = 32,
    parameter FD = 4
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         push,
    input  wire         pop,
    input  wire         flush,
    input  wire [W-1:0] d,
    output wire [W-1:0] head,
    output wire [2:0]   count,
    output wire         full,
    output wire         empty,
    output wire         drop
);
    localparam AW = $clog2(FD);
    localparam [AW:0] FULL = FD[AW:0];

    // ---- pointers and count (asynchronous reset) ----
    reg [AW-1:0] wptr, rptr;
    reg [AW:0]   cnt;
    assign full  = (cnt == FULL);
    assign empty = !(|cnt);
    wire rd = pop && !empty && !flush;
    wire wr = push && (!full || rd) && !flush;
    assign drop  = push && full && !pop && !flush;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wptr <= {AW{1'b0}}; rptr <= {AW{1'b0}}; cnt <= {(AW + 1){1'b0}};
        end else if (flush) begin
            wptr <= {AW{1'b0}}; rptr <= {AW{1'b0}}; cnt <= {(AW + 1){1'b0}};
        end else begin
            if (wr) begin
                wptr <= wptr + 1'b1;
            end
            if (rd) begin
                rptr <= rptr + 1'b1;
            end
            if (wr && !rd) begin
                cnt <= cnt + 1'b1;
            end else if (rd && !wr) begin
                cnt <= cnt - 1'b1;
            end
        end
    end
    generate
        if (AW == 2) begin : g_cnt4
            assign count = cnt;
        end else begin : g_cnt2
            assign count = {{(2 - AW){1'b0}}, cnt};
        end
    endgenerate

    // ---- latch entries: one clock gate per entry, enable = this entry is written in this cycle ----
    wire [FD*W-1:0] ents;
    genvar j;
    generate
        for (j = 0; j < FD; j = j + 1) begin : g_ent
            localparam [AW-1:0] J = j;
            wire gclk;
            ce_lgate u_g (.clk(clk), .en(wr && (wptr == J)), .gclk(gclk));
            ce_lword #(.W(W)) u_w (.g(gclk), .d(d), .q(ents[j * W +: W]));
        end
    endgenerate
    assign head = ents[rptr * W +: W];
endmodule
`default_nettype wire
