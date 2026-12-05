// match_row.v - N-bit ternary match, combinational, no storage.
//   match = ~|((data ^ value) & mask)
// mask bit = 1 -> corresponding data bit must equal value bit.
// mask bit = 0 -> don't care. mask == 0 -> match is always 1.
// N is a synthesis parameter (16 and 24 are synthesized).
module match_row #(
    parameter N = 16
) (
    input  wire [N-1:0] data,
    input  wire [N-1:0] value,
    input  wire [N-1:0] mask,
    output wire         match
);

    assign match = ~|((data ^ value) & mask);

endmodule
