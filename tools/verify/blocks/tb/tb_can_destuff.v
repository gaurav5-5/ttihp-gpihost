`timescale 1ns/1ps
`default_nettype none
// tb_can_destuff.v: verifies that reaction side action 3 (`clear`, act_clr) resets `runlen_unit`
// de-stuffing state between frames without breaking intra-frame CAN bit de-stuffing.
//
// Scenario (CAN mode: cfg_limit = 5, cfg_ones_only = 0, MSB-first):
//   - T1 (intra-frame stuffing): 9 wire bits `1,1,1,1,1, 0(stuff), 1,0,1` with no `clear` action ->
//     the stuffed `0` is removed, yielding 8 data bits `1111_1101` (0xFD).
//   - T2 (inter-frame `clear` after five trailing `1`s):
//     Frame A ends with five consecutive `1`s (`0101_1111` = 0x5F), pushes its RX word, and runs a
//     1-clock inter-frame slot that fires side action 3 (`clear`) before returning to the receive loop.
//     Frame B begins immediately with a dominant SOF `0` (`0101_0101` = 0x55). Because `clear` resets
//     `runlen_unit`, Frame B's leading `0` is preserved as data rather than dropped as a false stuff bit.

module tb_can_destuff;
    reg         clk       = 1'b0;
    always #5   clk       = ~clk;
    reg         rst_n     = 1'b0;
    reg         c_run     = 1'b0;
    reg         soft_rst  = 1'b0;
    reg  [3:0]  s         = 4'b0001;
    reg         cfg_we    = 1'b0;
    reg  [9:0]  cfg_addr  = 10'd0;
    reg  [31:0] cfg_wdata = 32'd0;
    reg  [31:0] wdr_neg   = 32'd0;

    wire [3:0]  pout, poe, pout_d, poe_d;
    wire        tx_pull, rx_push, flag0, o_fail, o_match2;
    wire [31:0] rx_word;
    wire [15:0] lfsr_val;

    always @(negedge clk or negedge rst_n) begin
        if (!rst_n) wdr_neg <= 32'd0;
        else        wdr_neg <= cfg_wdata;
    end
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

    ce_eng_lat #(.SA(5), .LCLR(1), .FLOP_MV(0)) dut (
        .clk(clk), .rst_n(rst_n),
        .c_run_in(c_run), .soft_rst(soft_rst),
        .s(s),
        .pout(pout), .poe(poe), .pout_d(pout_d), .poe_d(poe_d),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(wdr_neg), .clr_in(clr_tb),
        .fifo_ready(1'b0), .tx_word(32'd0), .peer_in(1'b0),
        .tx_pull(tx_pull), .rx_push(rx_push), .rx_word(rx_word),
        .flag0(flag0), .lfsr_val(lfsr_val),
        .o_fail(o_fail), .o_match2(o_match2)
    );

    task wr(input [9:0] a, input [31:0] d);
        begin
            @(posedge clk);
            cfg_we    <= 1'b1;
            cfg_addr  <= a;
            cfg_wdata <= d;
            @(posedge clk);
            cfg_we    <= 1'b0;
            @(posedge clk);
        end
    endtask

    function [31:0] mk_row(
        input [4:0] nxt,
        input       pol,
        input [3:0] cond,
        input       any_s,
        input [4:0] scope,
        input [2:0] act
    );
        begin
            mk_row = {10'd0, 2'd0, 1'b1, act, scope, any_s, cond, pol, nxt};
        end
    endfunction

    integer errors = 0;
    integer pushes = 0;
    reg [31:0] pushed_words [0:3];

    always @(posedge clk) begin
        if (c_run && rx_push) begin
            if (pushes < 4) pushed_words[pushes] <= rx_word;
            pushes <= pushes + 1;
        end
    end

    task send_bits(input integer n, input [15:0] bits_msb);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) begin
                s[0] <= bits_msb[n - 1 - i];
                repeat (2) @(posedge clk);
            end
        end
    endtask

    localparam [31:0] TSET_UNUSED_E = (32'd63 << 18) | (32'd63 << 12) | (32'd63 << 6);

    initial begin
        #1 rst_n = 1'b0;
        repeat (3) @(posedge clk);
        #1 rst_n = 1'b1;
        repeat (3) @(posedge clk);

        wr(10'h240, 32'h0000_1000);
        wr(10'h241, 32'd8);
        wr(10'h24A, 32'd5);
        wr(10'h220, TSET_UNUSED_E | 32'd1);
        wr(10'h221, TSET_UNUSED_E | 32'd0);
        wr(10'h200, 32'd0);
        wr(10'h201, 32'd6);

        wr(10'h000, (32'h1 << 31) | 32'd1);
        wr(10'h100, 32'd0);
        wr(10'h001, (32'd1 << 20));
        wr(10'h101, 32'd0);

        wr(10'h230, mk_row(5'd1, 1'b1, 4'd1, 1'b0, 5'd0, 3'd1));
        wr(10'h231, mk_row(5'd0, 1'b1, 4'd0, 1'b0, 5'd1, 3'd3));

        @(posedge clk); soft_rst <= 1'b1;
        @(posedge clk); soft_rst <= 1'b0;
        repeat (2) @(posedge clk);

        c_run <= 1'b1;
        send_bits(9, 16'b11111_0_101);
        s[0] <= 1'b1;
        @(posedge clk);

        send_bits(8, 16'b0101_1111);
        s[0] <= 1'b1;
        @(posedge clk);

        send_bits(8, 16'b0101_0101);
        c_run <= 1'b0;
        repeat (2) @(posedge clk);

        if (pushes < 1 || pushed_words[0][7:0] !== 8'hFD) begin
            $display("FAIL T1 intra-frame CAN stuff removal: pushes=%0d word0=%02x (exp fd)",
                     pushes, pushed_words[0][7:0]);
            errors = errors + 1;
        end
        if (pushes < 2 || pushed_words[1][7:0] !== 8'h5F) begin
            $display("FAIL T2a Frame A ending in five 1s: pushes=%0d word1=%02x (exp 5f)",
                     pushes, pushed_words[1][7:0]);
            errors = errors + 1;
        end
        if (pushes !== 3 || pushed_words[2][7:0] !== 8'h55) begin
            $display("FAIL T2b Frame B leading SOF 0 dropped after clear action: pushes=%0d word2=%02x cur_rx=%02x (exp pushes=3 word2=55)",
                     pushes, pushed_words[2][7:0], rx_word[7:0]);
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
            $finish_and_return(1);
        end
    end
endmodule
`default_nettype wire
