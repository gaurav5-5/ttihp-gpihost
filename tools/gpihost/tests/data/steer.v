// steer.v: two custom start conditions that a time-slice engine cannot build from its own four pins:
//   go0 : pin A low AND pin B rising AND engine 1 flag0 high      (pins and a flag of another engine; the engine sees none of them)
//   vp  : one-clock pulse when at least 2 of the 3 pins A, B, C are high and they were not before (a 2-of-3 vote, with memory)
// Both outputs are flip-flops, so they can steer an engine through its peer line (bo0 -> engine 0, bo1 -> engine 1).
module steer (
    input  wire clk,
    input  wire rst_n,
    input  wire a,        // ui5 level
    input  wire b,        // ui6 level
    input  wire c,        // ui7 level
    input  wire brise,    // ui6 rising flag
    input  wire f1,       // flag0 of engine 1
    output reg  go0,
    output reg  vp,
    output reg  vq
);
    wire v = (a & b) | (a & c) | (b & c);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            go0 <= 1'b0;
            vq  <= 1'b0;
            vp  <= 1'b0;
        end else begin
            go0 <= !a & brise & f1;
            vq  <= v;
            vp  <= v & !vq;
        end
    end
endmodule
