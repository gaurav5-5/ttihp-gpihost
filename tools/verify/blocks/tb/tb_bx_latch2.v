`timescale 1ns/1ps
`default_nettype none
// tb_bx_latch2: second test of the generated bx_block (STORE = 1, LCLR = 1), ports only. Compile with -D K8 for the 8-lane block.
//   T1  LCLR: with no write at all, every word reads 0 after reset (bo === 0 with bx_run = 1 for both output selects,
//       peer_sel === 0). Without the clear the latch words are X and bo is X.
//   T2  writes in back-to-back cycles as the shell issues them (cfg_we high for several cycles, address and data change every
//       cycle; cfg_wdata = wdr_pos, wdr_in = wdr_neg staged on the falling edge).
//   T3  rise of pi[0] through lane 0 (select 14 for K = 16, 8 for K = 8): a one-cycle pulse on bo[0].
//   T4  soft_rst clears prev: with pi[0] held at 1, a soft_rst makes rise of pi[0] 1 again for one cycle.
//   T5  fall of pi[0] (select 22 / 12) and an engine net through lane 1 (K = 16: select 30 = eng[0];
//       K = 8: select 16 = eng[4], engine 0 flag0, the generator's documented choice).
//   T6  q holds its value while bx_run = 0 (bo masked), and shows it again when bx_run returns to 1.
//   T8  output select 1 (the second cell of each output class) on outputs 0 and 1.
//   T7  combinational chaining across levels within one clock: cell 4 (level 1) reads l of cell 0 on pin 1 entry 0
//       (table-derived: arch.json cells[4].pins[1][0] = ['l', 0]); bo[1] = q of cell 4 = pi[0] after ONE clock.
// Selector values for lanes come from the external-net order of arch.json ("ext"); the pin-entry values (8 = first lane
// entry = lane p on pin p, cell 4 pin 1 entry 0 = l[0]) come from the generator's table (arch.json).
module tb_bx_latch2;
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
        if (!rst_n) begin
            wdr_neg <= 32'd0;
        end else begin
            wdr_neg <= wdr_pos;
        end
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

`ifdef K8
    localparam [31:0] SEL_RISE0 = 32'd8;
    localparam [31:0] SEL_FALL0 = 32'd12;
    localparam [31:0] SEL_ENG   = 32'd16;
    localparam integer ENG_BIT  = 4;
`else
    localparam [31:0] SEL_RISE0 = 32'd14;
    localparam [31:0] SEL_FALL0 = 32'd22;
    localparam [31:0] SEL_ENG   = 32'd30;
    localparam integer ENG_BIT  = 0;
`endif

    integer errors = 0;
    integer i;
    integer n1;

    task chk(input [255:0] id, input [7:0] got, input [7:0] exp);
        begin
            if (got !== exp) begin
                $display("FAIL %0s (got=%b exp=%b) at %0t", id, got, exp, $time);
                errors = errors + 1;
            end
        end
    endtask

    // one write cycle; consecutive calls give back-to-back writes, as the shell issues a burst
    task wr(input [9:0] addr, input [31:0] data);
        begin
            @(posedge clk);
            cfg_we   <= 1'b1;
            cfg_addr <= addr;
            wdr_pos  <= data;
        end
    endtask

    task wr_end;
        begin
            @(posedge clk);
            cfg_we <= 1'b0;
            @(posedge clk);
        end
    endtask

    // count the cycles in which bo[b] is 1 over n clocks
    task count_ones(input integer b, input integer n);
        begin
            n1 = 0;
            for (i = 0; i < n; i = i + 1) begin
                @(posedge clk);
                #1;
                if (bo[b] === 1'b1) begin
                    n1 = n1 + 1;
                end
            end
        end
    endtask

    initial begin
        #200000;
        $display("FAIL watchdog: simulation did not finish");
        $display("RESULT: FAIL (%0d errors)", errors + 1);
        $finish;
    end

    initial begin
        rst_n = 1'b0;
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk);

        // ---- T1: no write at all; run and look at every output, with both output selects
        #1;
        chk("T1 peer_sel after clear", {2'b00, peer_sel}, 8'h00);
        @(posedge clk);
        bx_run <= 1'b1;
        repeat (3) @(posedge clk);
        #1;
        chk("T1 bo with out select 0", bo, 8'h00);
        @(posedge clk);
        bx_run <= 1'b0;
        for (i = 0; i < 8; i = i + 1) begin
            wr(10'h120 + i, 32'd1);
        end
        wr_end;
        bx_run <= 1'b1;
        repeat (3) @(posedge clk);
        #1;
        chk("T1 bo with out select 1", bo, 8'h00);
        @(posedge clk);
        bx_run <= 1'b0;

        // ---- T2 + T3: back-to-back burst; cell 0 = in0 (pin 0 entry 8 = lane 0), lane 0 = rise of pi[0], output 0 select 0
        wr(10'h000, {12'd0, 4'd8, 16'hAAAA});
        wr(10'h100, SEL_RISE0);
        wr(10'h120, 32'd0);
        wr(10'h130, 32'h0000_0015);
        wr_end;
        #1;
        chk("T2 peer_sel burst", {2'b00, peer_sel}, 8'h15);
        @(posedge clk);
        bx_run <= 1'b1;
        pi[0]  <= 1'b0;
        repeat (2) @(posedge clk);
        pi[0]  <= 1'b1;
        count_ones(0, 6);
        chk("T3 rise of pi0 gives exactly one cycle on bo[0]", n1[7:0], 8'd1);

        // ---- T4: pi[0] stays 1; soft_rst clears prev, so rise is 1 again for one cycle
        count_ones(0, 3);
        chk("T4 steady pi0 gives no rise", n1[7:0], 8'd0);
        @(posedge clk);
        soft_rst <= 1'b1;
        @(posedge clk);
        soft_rst <= 1'b0;
        #1;
        chk("T4 soft_rst clears q", {7'd0, bo[0]}, 8'd0);
        count_ones(0, 4);
        chk("T4 rise after soft_rst cleared prev", n1[7:0], 8'd1);

        // ---- T5: fall of pi[0] on lane 0; engine net on lane 1 via cell 0 = in1 (pin 1 entry 8 = lane 1)
        @(posedge clk);
        bx_run <= 1'b0;
        wr(10'h100, SEL_FALL0);
        wr_end;
        bx_run <= 1'b1;
        repeat (2) @(posedge clk);
        pi[0] <= 1'b0;
        count_ones(0, 6);
        chk("T5 fall of pi0 gives exactly one cycle on bo[0]", n1[7:0], 8'd1);
        @(posedge clk);
        bx_run <= 1'b0;
        wr(10'h101, SEL_ENG);
        wr(10'h000, {8'd0, 4'd8, 4'd0, 16'hCCCC});
        wr_end;
        bx_run <= 1'b1;
        eng[ENG_BIT] <= 1'b1;
        repeat (2) @(posedge clk);
        #1;
        chk("T5 engine net high", {7'd0, bo[0]}, 8'd1);
        eng[ENG_BIT] <= 1'b0;
        repeat (2) @(posedge clk);
        #1;
        chk("T5 engine net low", {7'd0, bo[0]}, 8'd0);

        // ---- T6: q = 1 holds while bx_run = 0 although its input goes to 0
        eng[ENG_BIT] <= 1'b1;
        repeat (2) @(posedge clk);
        bx_run <= 1'b0;
        eng[ENG_BIT] <= 1'b0;
        #1;
        chk("T6 bo masked while stopped", bo, 8'h00);
        repeat (3) @(posedge clk);
        bx_run <= 1'b1;
        #1;
        chk("T6 q held its value while stopped", {7'd0, bo[0]}, 8'd1);
        @(posedge clk);
        #1;
        chk("T6 q loads again after restart", {7'd0, bo[0]}, 8'd0);

        // ---- T7: cell 0 = lane 0 = pi[0] (select 0); cell 4 = in1 with pin 1 entry 0 (l of cell 0); output 1 select 0 = cell 4
        @(posedge clk);
        bx_run <= 1'b0;
        wr(10'h100, 32'd0);
        wr(10'h000, {12'd0, 4'd8, 16'hAAAA});
        wr(10'h004, {8'd0, 4'd0, 4'd0, 16'hCCCC});
        wr(10'h121, 32'd0);
        wr_end;
        pi[0]  <= 1'b0;
        bx_run <= 1'b1;
        repeat (2) @(posedge clk);
        pi[0] <= 1'b1;
        @(posedge clk);
        #1;
        chk("T7 bo[1] = pi0 after one clock through two levels", {7'd0, bo[1]}, 8'd1);
        pi[0] <= 1'b0;
        @(posedge clk);
        #1;
        chk("T7 bo[1] follows pi0 low after one clock", {7'd0, bo[1]}, 8'd0);

        // ---- T8: output select 1 = second cell of the class (class (col * D + lvl) mod 8, cell i = lvl * 4 + col):
        //      output 0 select 1 = cell 2 (lvl 0, col 2, class 8); output 1 select 1 = cell 6 (lvl 1, col 2, class 9).
        //      cell 0 = constant 0 (so cell 4 = l0 = 0), cell 2 = pi0, cell 6 = !pi0 (both through lane 0 on pin 0 entry 8).
        @(posedge clk);
        bx_run <= 1'b0;
        wr(10'h000, 32'd0);
        wr(10'h002, {12'd0, 4'd8, 16'hAAAA});
        wr(10'h006, {12'd0, 4'd8, 16'h5555});
        wr(10'h120, 32'd1);
        wr(10'h121, 32'd1);
        wr_end;
        bx_run <= 1'b1;
        pi[0]  <= 1'b1;
        repeat (2) @(posedge clk);
        #1;
        chk("T8 out select 1, pi0 = 1", {6'd0, bo[1:0]}, 8'b01);
        pi[0] <= 1'b0;
        repeat (2) @(posedge clk);
        #1;
        chk("T8 out select 1, pi0 = 0", {6'd0, bo[1:0]}, 8'b10);

        if (errors == 0) begin
            $display("RESULT: PASS (0 errors)");
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
        end
        $finish;
    end
endmodule
`default_nettype wire
