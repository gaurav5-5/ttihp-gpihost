// tb_wdr_stage.v - self-checking testbench for gp_wdr_stage in both modes, through four latch words (ce_wcfg LAT = 1).
//   -D WDR_MODE=0|1 selects the mode; -D CLKRUN runs the clock during reset (default: clock stopped during reset).
// The test drives the stage the way gp_cfg_bridge does: `pos` (= cfg_wdata, wdr_pos) and the word enables are
// flip-flops loaded at the rising edge that STARTS the write cycle; the stage output feeds the latch data of every word;
// clr is the bridge's sweep (high from reset until the first rising edge). Every check reads ports only
// (stage output q, word outputs q). Reference values come from the documented behaviour, not from the RTL.
`timescale 1ns/1ps
`ifndef WDR_MODE
`define WDR_MODE 1
`endif
module tb_wdr_stage;
    localparam MODE = `WDR_MODE;
    localparam K = 4;

    // ---- clock driven by hand so that it can be stopped: tick = rising edge, 5 ns, falling edge, 5 ns ----
    reg clk = 1'b0, rst_n = 1'b1;   // rst_n falls at 1 ns: a real edge for the asynchronous resets
    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask   // returns 1 ns after the falling edge

    // ---- bridge model: pos, enables and the clear sweep ----
    reg  [31:0]  pos_next;
    reg  [K-1:0] we_next;
    reg  [31:0]  pos;
    reg  [K-1:0] we;
    reg          nclr;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pos <= 32'd0; we <= {K{1'b0}}; nclr <= 1'b0;
        end else begin
            nclr <= 1'b1;
            if (nclr) begin
                pos <= pos_next;
                we  <= we_next;
            end else begin
                we  <= {K{1'b0}};
            end
        end
    end
    wire clr = !nclr;

    // ---- DUT and the latch words it feeds ----
    wire [31:0] wq;
    gp_wdr_stage #(.W(32), .WDR_MODE(MODE)) dut (.clk(clk), .rst_n(rst_n), .d(pos), .q(wq));
    wire [32*K-1:0] word_q;
    genvar gk;
    generate
        for (gk = 0; gk < K; gk = gk + 1) begin : g_w
            ce_wcfg #(.W(32), .LAT(1)) u (.clk(clk), .rst_n(rst_n), .we(we[gk]), .clr(clr), .d(32'd0), .dq(wq),
                                          .q(word_q[gk*32 +: 32]));
        end
    endgenerate

    // ---- checking ----
    integer errors;
    reg [31:0] ref_w [0:K-1];
    task fail; input [8*48-1:0] id; input [31:0] got; input [31:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%h exp=%h)", id, got, exp); end
    endtask
    integer nchk = 0;
    task chk; input [8*48-1:0] id; input [31:0] got; input [31:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask
    task check_words; input [8*48-1:0] id; integer k;
        begin
            for (k = 0; k < K; k = k + 1)
                chk(id, word_q[k*32 +: 32], ref_w[k]);
        end
    endtask

    // one write cycle: pos and the enables are loaded at the next rising edge (cycle 0 of the write);
    // the word takes the data in the high phase of the following cycle (ce_wcfg LAT = 1 contract)
    reg [K-1:0] pend_m;
    reg [31:0]  pend_d;
    task wr; input [K-1:0] m; input [31:0] dat;
        begin pos_next = dat; we_next = m; tick; end
    endtask
    task commit_pend; integer k;
        begin
            for (k = 0; k < K; k = k + 1) if (pend_m[k]) ref_w[k] = pend_d;
        end
    endtask

    integer clkrun, i, k, nx, seed;
    reg [31:0] r, p0, p1;
    initial begin
        errors = 0; seed = 7;
        pos_next = 32'd0; we_next = {K{1'b0}};
`ifdef CLKRUN
        clkrun = 1;
`else
        clkrun = 0;
`endif
        $display("tb_wdr_stage: WDR_MODE=%0d, clock %0s during reset", MODE, clkrun ? "running" : "stopped");

        // ---- T1 power-on: latches start unknown; stage output and enables are 0 during reset ----
        #1 rst_n = 1'b0; clk = 1'b0;
        if (clkrun) begin repeat (3) tick; end else begin #30; end
        nx = 0;
        for (k = 0; k < 32*K; k = k + 1) if (word_q[k] === 1'bx) nx = nx + 1;
        $display("INFO T1 unknown latch bits before the first clock: %0d of %0d", nx, 32*K);
        if (!clkrun) chk("T1 latches start unknown (stopped clock)", nx, 32*K);
        chk("T1 stage output 0 during reset", wq, 32'd0);
        #3 rst_n = 1'b1; #2;
        tick;                                            // the one clock of the sweep
        for (k = 0; k < K; k = k + 1) ref_w[k] = 32'd0;
        check_words("T1 every word 0 after the first clock");

        // ---- T2 one write per word, read back ----
        for (k = 0; k < K; k = k + 1) begin
            wr(1 << k, 32'hA5000000 | (k * 32'h00010101));
            wr(0, 32'hA5000000 | (k * 32'h00010101));
            ref_w[k] = 32'hA5000000 | (k * 32'h00010101);
            check_words("T2 single write");
        end

        // ---- T3 when the stage presents the data: mode 1 from the falling edge INSIDE the write cycle,
        //      mode 0 from the rising edge that ends it; both hold it until the next falling edge ----
        p0 = 32'h11112222; p1 = 32'h3333CCCC;
        wr(0, p0); wr(0, p0);                            // stage output settled at p0
        pos_next = p1; we_next = 4'b0001;
        #5 clk = 1'b1; #1;                               // rising edge: write cycle 0 starts, pos = p1
        chk("T3 at the start of the write cycle q is old", wq, p0);
        #4 clk = 1'b0; #1;                               // falling edge inside the write cycle
        if (MODE == 1) begin
            chk("T3 mode 1: q new from the falling edge of cycle 0", wq, p1);
        end else begin
            chk("T3 mode 0: q still old after the falling edge of cycle 0", wq, p0);
        end
        we_next = 4'b0000;
        #4 clk = 1'b1; #1;                               // rising edge: latch gate opens
        chk("T3 q new while the latch gate is open", wq, p1);
        #4 clk = 1'b0; #1;                               // falling edge: latch closes
        chk("T3 q held to the closing falling edge", wq, p1);
        #4;
        ref_w[0] = p1;
        check_words("T3 word 0 written");

        // ---- T4 back-to-back writes on consecutive clocks to four different words ----
        wr(4'b0001, 32'hDEAD0000); wr(4'b0010, 32'hBEEF0001); wr(4'b0100, 32'hCAFE0002); wr(4'b1000, 32'hF00D0003);
        wr(4'b0000, 32'h0BAD0BAD);
        ref_w[0] = 32'hDEAD0000; ref_w[1] = 32'hBEEF0001; ref_w[2] = 32'hCAFE0002; ref_w[3] = 32'hF00D0003;
        check_words("T4 back-to-back different words");

        // ---- T5 back-to-back writes on consecutive clocks to the same word: the second one wins ----
        wr(4'b0010, 32'h12345678); wr(4'b0010, 32'h9ABCDEF0); wr(4'b0000, 32'h00000000);
        ref_w[1] = 32'h9ABCDEF0;
        check_words("T5 back-to-back same word");

        // ---- T6 data changes every clock with no enable: no word changes ----
        for (i = 0; i < 20; i = i + 1) wr(4'b0000, $random(seed));
        check_words("T6 no enable, no change");

        // ---- T7 random: a write (or none) every clock, data changing every clock ----
        pend_m = 0; pend_d = 0;
        for (i = 0; i < 400; i = i + 1) begin
            r = $random(seed);
            if (r[2:0] < 3'd5) begin
                wr(4'b0001 << r[4:3], $random(seed));
            end else begin
                wr(4'b0000, $random(seed));
            end
            commit_pend;
            check_words("T7 random writes");
            pend_m = we_next; pend_d = pos_next;
        end
        wr(4'b0000, 32'd0);
        commit_pend;
        check_words("T7 random writes (final)");

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
