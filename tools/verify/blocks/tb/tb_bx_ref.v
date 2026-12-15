`timescale 1ns/1ps
// tb_bx_ref.v: the generated bx_block against the vectors of tb/bx_model.py (an independent model written from arch.json),
// with STORE=1 (latch words fed by gp_wdr_stage) or -D TB_STORE0=1 (flip-flop words).
`ifndef NV
`define NV 1
`endif
`ifdef TB_STORE0
`define BX_STORE 0
`else
`define BX_STORE 1
`endif
module tb_bx_ref;
    reg clk = 1'b0;
    always #10 clk = ~clk;
    reg rst_n = 1'b0;
    reg [127:0] v [0:`NV-1];
    reg        we = 1'b0, run = 1'b0, srst = 1'b0;
    reg [9:0]  addr = 10'd0;
    reg [31:0] wdata = 32'd0;
    reg [13:0] pi = 14'd0;
    reg [29:0] eng = 30'd0;
    wire [31:0] wdr_neg;
    gp_wdr_stage #(.W(32), .WDR_MODE(1)) u_wdr (.clk(clk), .rst_n(rst_n), .d(wdata), .q(wdr_neg));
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
    bx_block #(.STORE(`BX_STORE)) u_dut (
        .clk(clk), .rst_n(rst_n), .bx_run(run), .soft_rst(srst), .cfg_we(we && !run), .cfg_addr(addr),
        .cfg_wdata(wdata), .wdr_in(wdr_neg), .clr_in(clr_tb), .pi(pi), .eng(eng), .bo(bo), .peer_sel(peer_sel));
    integer t, errors = 0, nbo1 = 0;
    reg [127:0] w;
    initial begin
        $readmemh(`VEC, v);
        repeat (2) @(posedge clk);
        #3 rst_n = 1'b1;
        @(posedge clk);
        for (t = 0; t < `NV; t = t + 1) begin
            w = v[t];
            we <= w[0]; addr <= w[10:1]; wdata <= w[42:11]; run <= w[43]; srst <= w[44]; pi <= w[58:45]; eng <= w[88:59];
            @(negedge clk);
            #9;
            if (w[103]) begin
                if (bo !== w[96:89] || peer_sel !== w[102:97]) begin
                    errors = errors + 1;
                    if (errors <= 8)
                        $display("FAIL vector %0d bo/peer_sel (got=%h %h exp=%h %h)", t, bo, peer_sel, w[96:89], w[102:97]);
                end
                if (w[43] && (|bo)) nbo1 = nbo1 + 1;
            end
            @(posedge clk);
        end
        $display("INFO %0d vectors, %0d running clocks with some bo bit = 1", `NV, nbo1);
        if (errors == 0) $display("RESULT: PASS (0 errors)");
        else $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
