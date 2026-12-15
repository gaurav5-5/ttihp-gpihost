`default_nettype none
// gp_stream_fifos.v - the six per-engine stream FIFOs and the inter-engine router.
//   TX FIFO d (host or a piped engine -> engine d) and RX FIFO e (engine e -> host), FD words of 32 bits each (gp_fifo).
//   Router: pipe_cfg[2d+1:2d] = pipe_src[d]: 0 = TX FIFO d is fed by host pushes (tx_push[d], host_wdata), s = 1..3 = it
//   is fed by engine s-1's rx_push / rx_word. Every rx_push also fills the engine's own RX FIFO, piped or not, so the host
//   can always read it; two destinations with the same source both receive the word.
//   Sticky flags (cleared only by fifo_flush[e], which also empties TX FIFO e and RX FIFO e):
//     rx_ovf[e]  RX FIFO e dropped a word (push while full without a pop in the same cycle)
//     tx_ovf[d]  TX FIFO d dropped a word (full), or the host pushed into TX FIFO d while it is piped (word rejected)
//   Engine side: eng_rx_push[e] with eng_rx_word[e] in the same cycle (ce_core rx_push / rx_word); eng_tx_pull[d] consumes
//   eng_tx_word[d] of the same cycle; eng_fifo_ready[d] = TX FIFO d not empty.
//   Host side: tx_push / rx_pop / fifo_flush are one-clock strobes from gp_cfg_bridge; host_wdata (cfg_wdata) must be held
//   in the cycle of tx_push and the next one (the bridge holds it until the next byte write of the host, >= 8 clocks later).
//   Latch data timing (gp_fifo): the engine words are captured in rxd_q at every edge (so at the edge that ends a push
//   cycle), and the source select of each TX FIFO in sel_q, so the entry written in the next cycle gets the
//   word that was pushed even if the engine's rx_word or pipe_cfg changes at that edge.
//   rx_head[e] = head of RX FIFO e, 0 while it is empty (read through 0xE40..0xE42, non-popping).
module gp_stream_fifos #(
    parameter FD = 4
) (
    input  wire        clk,
    input  wire        rst_n,
    // host side (gp_cfg_bridge)
    input  wire [2:0]  tx_push,
    input  wire [31:0] host_wdata,
    input  wire [2:0]  rx_pop,
    input  wire [2:0]  fifo_flush,
    input  wire [5:0]  pipe_cfg,
    // engine side
    input  wire [2:0]  eng_rx_push,
    input  wire [95:0] eng_rx_word,
    input  wire [2:0]  eng_tx_pull,
    output wire [95:0] eng_tx_word,
    output wire [2:0]  eng_fifo_ready,
    // status
    output wire [95:0] rx_head,
    output wire [8:0]  tx_cnt,
    output wire [8:0]  rx_cnt,
    output wire [2:0]  tx_full,
    output wire [2:0]  tx_empty,
    output reg  [2:0]  rx_ovf,
    output reg  [2:0]  tx_ovf
);
    // ---- capture registers: the engine words and the TX source selects of the cycle that just ended. Loaded at every
    //      edge (no enable): a FIFO entry takes rxd_q / sel_q only in the cycle right after its push edge ----
    reg [95:0] rxd_q;
    reg [5:0]  sel_q;
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rxd_q <= 96'd0;
            sel_q <= 6'd0;
        end else begin
            rxd_q <= eng_rx_word;
            sel_q <= pipe_cfg;
        end
    end

    // ---- router ----
    wire [2:0] rpush = eng_rx_push;                     // rx_push always fills the own RX FIFO
    reg  [2:0]  tpush, hrej;
    reg  [95:0] tdata;
    always @* begin
        for (i = 0; i < 3; i = i + 1) begin
            case (pipe_cfg[i * 2 +: 2])
                2'd0:    tpush[i] = tx_push[i];
                2'd1:    tpush[i] = eng_rx_push[0];
                2'd2:    tpush[i] = eng_rx_push[1];
                default: tpush[i] = eng_rx_push[2];
            endcase
            hrej[i] = tx_push[i] && (|pipe_cfg[i * 2 +: 2]);
            case (sel_q[i * 2 +: 2])
                2'd0:    tdata[i * 32 +: 32] = host_wdata;
                2'd1:    tdata[i * 32 +: 32] = rxd_q[31:0];
                2'd2:    tdata[i * 32 +: 32] = rxd_q[63:32];
                default: tdata[i * 32 +: 32] = rxd_q[95:64];
            endcase
        end
    end

    // ---- the six FIFOs ----
    wire [2:0]  tx_drop, rx_drop, rx_empty, rx_full_unused;
    wire [95:0] rx_h;
    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : g_eng
            gp_fifo #(.W(32), .FD(FD)) u_tx (
                .clk(clk), .rst_n(rst_n), .push(tpush[g]), .pop(eng_tx_pull[g]), .flush(fifo_flush[g]),
                .d(tdata[g * 32 +: 32]), .head(eng_tx_word[g * 32 +: 32]), .count(tx_cnt[g * 3 +: 3]),
                .full(tx_full[g]), .empty(tx_empty[g]), .drop(tx_drop[g]));
            gp_fifo #(.W(32), .FD(FD)) u_rx (
                .clk(clk), .rst_n(rst_n), .push(rpush[g]), .pop(rx_pop[g]), .flush(fifo_flush[g]),
                .d(rxd_q[g * 32 +: 32]), .head(rx_h[g * 32 +: 32]), .count(rx_cnt[g * 3 +: 3]),
                .full(rx_full_unused[g]), .empty(rx_empty[g]), .drop(rx_drop[g]));
            assign rx_head[g * 32 +: 32] = rx_h[g * 32 +: 32] & {32{!rx_empty[g]}};
        end
    endgenerate
    assign eng_fifo_ready = ~tx_empty;

    // ---- sticky flags ----
    integer k;   // own loop variable: i is driven by the combinational block above
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_ovf <= 3'd0;
            tx_ovf <= 3'd0;
        end else begin
            for (k = 0; k < 3; k = k + 1) begin
                if (fifo_flush[k]) begin
                    rx_ovf[k] <= 1'b0;
                    tx_ovf[k] <= 1'b0;
                end else begin
                    if (rx_drop[k]) begin
                        rx_ovf[k] <= 1'b1;
                    end
                    if (tx_drop[k] || hrej[k]) begin
                        tx_ovf[k] <= 1'b1;
                    end
                end
            end
        end
    end
endmodule
`default_nettype wire
