`default_nettype none
// ce_slotmem: REFERENCE MODEL for the block tests, not part of the chip: the frame (slot) table of one engine as a
// flip-flop array.
// 2**SA slots, each a (32 + SA)-bit word (fields: see ce_core.v header).
// Written through the configuration port: low 32 bits at cfg_addr = slot, high SA bits at 0x100 + slot.
// Read is combinational (an SA-bit multiplexer tree per bit). In the real design this array is a
// 512x32 SRAM macro with a registered read and a prefetch; that part is NOT modelled here.
module ce_slotmem #(
    parameter SA = 6
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              cfg_we,
    input  wire [9:0]        cfg_addr,
    input  wire [31:0]       cfg_wdata,
    input  wire [SA-1:0]     rd_addr,
    output wire [31+SA:0]    rd_word
);

    localparam N = 1 << SA;

    wire [32*N-1:0] lo_flat;
    wire [SA*N-1:0] hi_flat;

    genvar gi;
    generate
        for (gi = 0; gi < N; gi = gi + 1) begin : g_slot
            localparam [9:0] ALO = gi;
            localparam [9:0] AHI = 10'h100 + gi;
            ce_wreg #(.W(32)) u_lo (
                .clk(clk), .rst_n(rst_n),
                .we(cfg_we && (cfg_addr == ALO)),
                .d(cfg_wdata),
                .q(lo_flat[gi*32 +: 32])
            );
            ce_wreg #(.W(SA)) u_hi (
                .clk(clk), .rst_n(rst_n),
                .we(cfg_we && (cfg_addr == AHI)),
                .d(cfg_wdata[SA-1:0]),
                .q(hi_flat[gi*SA +: SA])
            );
        end
    endgenerate

    assign rd_word = {hi_flat[rd_addr*SA +: SA], lo_flat[rd_addr*32 +: 32]};

endmodule
`default_nettype wire
