`timescale 1ns/1ps
`default_nettype none
// tb_bx_latch: first test of the generated bx_block with latch configuration words: writes, power-on clear,
// and one XOR cell routed to an output.

module tb_bx_latch;
    reg clk = 1'b0;
    always #10 clk = ~clk;

    reg         rst_n    = 1'b0;
    reg         bx_run   = 1'b0;
    reg         soft_rst = 1'b0;
    reg         cfg_we   = 1'b0;
    reg  [9:0]  cfg_addr = 10'd0;
    reg  [31:0] wdr_pos  = 32'd0;
    reg  [31:0] wdr_neg  = 32'd0;
    reg  [13:0] pi       = 14'd0;
    reg  [29:0] eng      = 30'd0;

    always @(negedge clk or negedge rst_n) begin
        if (!rst_n) wdr_neg <= 32'd0;
        else        wdr_neg <= wdr_pos;
    end

    wire [7:0] bo;
    wire [5:0] peer_sel;
    // the shell's power-on clear (gp_cfg_bridge nclr): high from reset until the first clock edge; the blocks take it as clr_in
    reg  nclr_tb;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            nclr_tb <= 1'b0;
        end else begin
            nclr_tb <= 1'b1;
        end
    end
    wire clr_tb = !nclr_tb;

    bx_block u_dut (
        .clk(clk), .rst_n(rst_n),
        .bx_run(bx_run), .soft_rst(soft_rst),
        .cfg_we(cfg_we && !bx_run), .cfg_addr(cfg_addr), .cfg_wdata(wdr_pos), .wdr_in(wdr_neg), .clr_in(clr_tb),
        .pi(pi), .eng(eng),
        .bo(bo), .peer_sel(peer_sel)
    );

    integer errors = 0;

    task write_bx(input [9:0] addr, input [31:0] data);
        begin
            @(posedge clk);
            cfg_addr <= addr;
            wdr_pos  <= data;
            cfg_we   <= 1'b0;
            @(posedge clk);
            cfg_we   <= 1'b1;
            @(posedge clk);
            cfg_we   <= 1'b0;
        end
    endtask

    initial begin
        rst_n = 1'b0;
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk); // allow LCLR sweep

        if (bo !== 8'h00 || peer_sel !== 6'd0) begin
            $display("FAIL: post-reset bo=%h peer_sel=%b", bo, peer_sel);
            errors = errors + 1;
        end

        // Configure lane 0 = ext[0] (pi[0]), lane 1 = ext[1] (pi[1])
        write_bx(10'h100, 32'd0);
        write_bx(10'h101, 32'd1);
        // Configure peer_sel (0x130) = 6'b10_01_00 (0x24)
        write_bx(10'h130, 32'h0000_0024);

        // Configure cell 0 (lvl 0, col 0 -> class (0*4+0)%8 = 0, drives output 0 at osel_0=0):
        // In SW=4, pin 0 entries [0..7] are local, [8..15] are lane_vis[0] (lane 0 is first in lane_vis[0] -> sel 8);
        // pin 1 has lane 1 in lane_vis[1] (lanes [1,2,5,6,...] -> lane 1 is index 8 on pin 1!).
        // Truth table = XOR of in0 and in1 (in0 ^ in1 -> 0x6666).
        write_bx(10'd0, {4'd0, 4'd0, 4'd8, 4'd8, 16'h6666});
        write_bx(10'h120, 32'd0); // output 0 selects first cell of class 0 (cell 0)

        // Toggle pi while bx_run == 0: bo MUST stay 0 and cell q MUST stay 0!
        pi <= 14'b01;
        repeat (3) @(posedge clk);
        #1;
        if (bo !== 8'h00) begin
            $display("FAIL: bo toggled while bx_run=0 (bo=%h)", bo);
            errors = errors + 1;
        end

        if (peer_sel !== 6'h24) begin
            $display("FAIL: peer_sel=%h expected 24", peer_sel);
            errors = errors + 1;
        end

        // Enable bx_run = 1: first cycle q is still 0 (was frozen while bx_run=0!), next cycle q captures pi[0]^pi[1]=1!
        @(posedge clk);
        pi     <= 14'b01;
        bx_run <= 1'b1;
        #1;
        if (bo[0] !== 1'b0) begin
            $display("FAIL: q was corrupted during bx_run=0 config load! bo=%h", bo);
            errors = errors + 1;
        end
        @(posedge clk);
        #1;
        if (bo[0] !== 1'b1) begin
            $display("FAIL: XOR 1^0 expected bo[0]=1, got %b", bo[0]);
            errors = errors + 1;
        end

        pi <= 14'b11;
        @(posedge clk);
        #1;
        if (bo[0] !== 1'b0) begin
            $display("FAIL: XOR 1^1 expected bo[0]=0, got %b", bo[0]);
            errors = errors + 1;
        end

        pi <= 14'b10;
        @(posedge clk);
        #1;
        if (bo[0] !== 1'b1) begin
            $display("FAIL: XOR 0^1 expected bo[0]=1, got %b", bo[0]);
            errors = errors + 1;
        end

        // Attempt write while bx_run == 1 (must be ignored!)
        cfg_addr <= 10'd0;
        wdr_pos  <= 32'd0;
        @(posedge clk);
        cfg_we   <= 1'b1;
        @(posedge clk);
        cfg_we   <= 1'b0;
        @(posedge clk);
        #1;
        if (bo[0] !== 1'b1) begin
            $display("FAIL: write was not blocked while bx_run=1!");
            errors = errors + 1;
        end

        // Stop bx_run = 0 -> bo masked to 0; then soft_rst clears q so re-enabling starts at 0
        @(posedge clk);
        bx_run <= 1'b0;
        pi     <= 14'b00;
        #1;
        if (bo !== 8'h00) begin
            $display("FAIL: bo not masked when bx_run=0 (%h)", bo);
            errors = errors + 1;
        end
        @(posedge clk);
        soft_rst <= 1'b1;
        @(posedge clk);
        soft_rst <= 1'b0;
        bx_run   <= 1'b1;
        #1;
        if (bo[0] !== 1'b0) begin
            $display("FAIL: soft_rst did not clear q to 0 (%b)", bo[0]);
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
        end
        $finish;
    end
endmodule
`default_nettype wire
