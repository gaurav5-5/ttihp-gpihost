// selxor.v: two registered outputs from three pin inputs and one engine flag.
module selxor (
    input  wire clk,
    input  wire rst_n,
    input  wire a,
    input  wire b,
    input  wire sel,
    input  wire f,
    output reg  y,
    output reg  z
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y <= 1'b0;
            z <= 1'b0;
        end else begin
            y <= sel ? b : a;
            z <= (a ^ b) & f;
        end
    end
endmodule
