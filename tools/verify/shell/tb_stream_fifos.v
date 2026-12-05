// tb_stream_fifos.v - self-checking testbench for gp_stream_fifos. -D FD=4|2.
// Host side driven like gp_cfg_bridge drives it: tx_push / rx_pop / fifo_flush are one-clock flip-flop strobes,
// host_wdata is loaded at the same edge as tx_push and held (the bridge holds it >= 32 clocks; here >= 2).
// Engine side driven like ce_core: rx_push and rx_word in the same cycle; tx_pull consumes tx_word of the same cycle.
// Reference: a queue model written from the FIFO description of the design (every rx_push fills the
// engine's own RX FIFO, piped or not; a piped engine's word also goes
// to the destination TX FIFO(s); a dropped word sets the sticky flag of the FIFO that dropped it; host push into a piped
// TX FIFO is rejected and sets tx_ovf; flush clears both FIFOs of that engine and both flags; push into a full FIFO is
// accepted when a pop/pull happens in the same cycle). Checks read ports only.
`timescale 1ns/1ps
`ifndef FD
`define FD 4
`endif
module tb_stream_fifos;
    localparam FD = `FD;

    reg clk = 1'b0, rst_n = 1'b1;   // rst_n falls at 1 ns: a real edge for the asynchronous resets
    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask

    // ---- host-side strobes as flip-flops (bridge model) ----
    reg  [2:0]  push_n = 3'd0, pop_n = 3'd0, flush_n = 3'd0;
    reg  [5:0]  pipe_n = 6'd0;          // pipe_cfg is a bridge flip-flop too: it changes at a rising edge
    reg  [31:0] hd_n = 32'd0;
    reg  [2:0]  tx_push, rx_pop, fifo_flush;
    reg  [5:0]  pipe_cfg;
    reg  [31:0] host_wdata;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_push <= 3'd0; rx_pop <= 3'd0; fifo_flush <= 3'd0; host_wdata <= 32'd0; pipe_cfg <= 6'd0;
        end else begin
            tx_push <= push_n; rx_pop <= pop_n; fifo_flush <= flush_n; pipe_cfg <= pipe_n;
            if (push_n != 3'd0) host_wdata <= hd_n;
        end
    end
    // ---- engine side ----
    reg  [2:0]  eng_rx_push = 3'd0, eng_tx_pull = 3'd0;
    reg  [95:0] eng_rx_word = 96'd0;
    wire [95:0] eng_tx_word, rx_head;
    wire [2:0]  eng_fifo_ready, tx_full, tx_empty, rx_ovf, tx_ovf;
    wire [8:0]  tx_cnt, rx_cnt;

    gp_stream_fifos #(.FD(FD)) dut (
        .clk(clk), .rst_n(rst_n),
        .tx_push(tx_push), .host_wdata(host_wdata), .rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),
        .eng_rx_push(eng_rx_push), .eng_rx_word(eng_rx_word), .eng_tx_pull(eng_tx_pull), .eng_tx_word(eng_tx_word),
        .eng_fifo_ready(eng_fifo_ready),
        .rx_head(rx_head), .tx_cnt(tx_cnt), .rx_cnt(rx_cnt), .tx_full(tx_full), .tx_empty(tx_empty),
        .rx_ovf(rx_ovf), .tx_ovf(tx_ovf)
    );

    // ---- reference model: q[f*8 + k], f = 0..2 TX0..TX2, 3..5 RX0..RX2 ----
    reg [31:0] q [0:47];
    integer    n [0:5];
    reg [2:0]  m_rxovf, m_txovf;
    integer    errors, pulled_bad, nchk = 0;
    task q_push; input integer f; input [31:0] w; begin q[f * 8 + n[f]] = w; n[f] = n[f] + 1; end endtask
    task q_pop; input integer f; integer k;
        begin for (k = 0; k < 7; k = k + 1) q[f * 8 + k] = q[f * 8 + k + 1]; n[f] = n[f] - 1; end
    endtask
    integer me, md, msrc;
    reg     mpush, mpop;
    reg [31:0] mdata;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (me = 0; me < 6; me = me + 1) n[me] = 0;
            m_rxovf = 3'd0; m_txovf = 3'd0;
        end else begin
            // engine pulls: the word consumed is the head of this cycle
            for (me = 0; me < 3; me = me + 1)
                if (eng_tx_pull[me] && n[me] != 0 && eng_tx_word[me * 32 +: 32] !== q[me * 8]) begin
                    pulled_bad = pulled_bad + 1;
                    $display("FAIL SFm pulled word E%0d (got=%h exp=%h) t=%0t", me, eng_tx_word[me * 32 +: 32], q[me * 8], $time);
                end
            // TX FIFOs
            for (md = 0; md < 3; md = md + 1) begin
                msrc = pipe_cfg[md * 2 +: 2];
                if (msrc == 0) begin mpush = tx_push[md]; mdata = host_wdata; end
                else begin
                    mpush = eng_rx_push[msrc - 1]; mdata = eng_rx_word[(msrc - 1) * 32 +: 32];
                    if (tx_push[md] && !fifo_flush[md]) m_txovf[md] = 1'b1;    // host push into a piped FIFO
                end
                mpop = eng_tx_pull[md] && n[md] != 0;
                if (fifo_flush[md]) begin n[md] = 0; m_txovf[md] = 1'b0; end
                else begin
                    if (mpush && n[md] == FD && !mpop) m_txovf[md] = 1'b1;
                    if (mpop) q_pop(md);
                    if (mpush && n[md] < FD) q_push(md, mdata);
                end
            end
            // RX FIFOs
            for (me = 0; me < 3; me = me + 1) begin
                mpush = eng_rx_push[me];                         // rx_push always fills the own RX FIFO
                mpop = rx_pop[me] && n[3 + me] != 0;
                if (fifo_flush[me]) begin n[3 + me] = 0; m_rxovf[me] = 1'b0; end
                else begin
                    if (mpush && n[3 + me] == FD && !mpop) m_rxovf[me] = 1'b1;
                    if (mpop) q_pop(3 + me);
                    if (mpush && n[3 + me] < FD) q_push(3 + me, eng_rx_word[me * 32 +: 32]);
                end
            end
        end
    end

    task fail; input [8*64-1:0] id; input [127:0] got; input [127:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end
    endtask
    task expect; input [8*64-1:0] id; input [127:0] got; input [127:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask
    task cmp_model; input [8*32-1:0] id; integer f; reg [31:0] h;
        begin
            for (f = 0; f < 3; f = f + 1) begin
                expect({id, ": tx count"}, {f[3:0], tx_cnt[f * 3 +: 3]}, {f[3:0], n[f][2:0]});
                expect({id, ": rx count"}, {f[3:0], rx_cnt[f * 3 +: 3]}, {f[3:0], n[3 + f][2:0]});
                expect({id, ": tx empty"}, {f[3:0], tx_empty[f]}, {f[3:0], n[f] == 0});
                expect({id, ": fifo_ready"}, {f[3:0], eng_fifo_ready[f]}, {f[3:0], n[f] != 0});
                expect({id, ": tx full"}, {f[3:0], tx_full[f]}, {f[3:0], n[f] == FD});
                if (n[f] != 0) expect({id, ": tx head"}, {f[3:0], eng_tx_word[f * 32 +: 32]}, {f[3:0], q[f * 8]});
                if (n[3 + f] != 0) h = q[(3 + f) * 8]; else h = 32'd0;
                expect({id, ": rx head (0 if empty)"}, {f[3:0], rx_head[f * 32 +: 32]}, {f[3:0], h});
            end
            expect({id, ": rx_ovf"}, rx_ovf, m_rxovf);
            expect({id, ": tx_ovf"}, tx_ovf, m_txovf);
        end
    endtask

    // ---- one-cycle actions ----
    task host_push; input integer f; input [31:0] w;   // strobe in the next cycle, data held 2 cycles
        begin push_n[f] = 1'b1; hd_n = w; tick; push_n = 3'd0; tick; end
    endtask
    task host_pop; input integer f; begin pop_n[f] = 1'b1; tick; pop_n = 3'd0; tick; end endtask
    task host_flush; input integer f; begin flush_n[f] = 1'b1; tick; flush_n = 3'd0; tick; end endtask
    task eng_push; input integer e; input [31:0] w;
        begin eng_rx_push[e] = 1'b1; eng_rx_word[e * 32 +: 32] = w; tick; eng_rx_push[e] = 1'b0;
              eng_rx_word[e * 32 +: 32] = ~w; end
    endtask
    task eng_pull; input integer e; begin eng_tx_pull[e] = 1'b1; tick; eng_tx_pull[e] = 1'b0; end endtask

    integer i, k, f;
    reg [31:0] r;
    reg        last_push;
    initial begin
        errors = 0; pulled_bad = 0;
        $display("tb_stream_fifos: FD=%0d", FD);

        // ---- SF0 reset (clock stopped): every FIFO empty, flags clear ----
        #1 rst_n = 1'b0; #20;
        expect("SF0 counts 0 in reset", {tx_cnt, rx_cnt}, 18'd0);
        expect("SF0 flags 0 in reset", {rx_ovf, tx_ovf, eng_fifo_ready, tx_full}, 12'd0);
        expect("SF0 tx_empty in reset", tx_empty, 3'b111);
        expect("SF0 rx heads 0 in reset", rx_head, 96'd0);
        #3 rst_n = 1'b1; #2; tick;
        cmp_model("SF0");

        // ---- SF1 TX: order, full, overflow drops the word and sets the sticky flag ----
        for (k = 0; k < FD; k = k + 1) begin host_push(0, 32'hA0000000 + k); cmp_model("SF1 push"); end
        expect("SF1 TX0 full", tx_full[0], 1'b1);
        host_push(0, 32'hDEADDEAD);
        cmp_model("SF1 overflow");
        expect("SF1 tx_ovf[0] set", tx_ovf, 3'b001);
        for (k = 0; k < FD; k = k + 1) begin eng_pull(0); cmp_model("SF1 pull"); end
        expect("SF1 TX0 empty after pulls", eng_fifo_ready[0], 1'b0);
        expect("SF1 tx_ovf[0] still set (sticky)", tx_ovf[0], 1'b1);
        // ---- SF2 flush clears the flag ----
        host_flush(0);
        cmp_model("SF2 flush");
        expect("SF2 tx_ovf[0] cleared by flush", tx_ovf[0], 1'b0);

        // ---- SF3 RX head is non-destructive; rx_pop removes; empty head reads 0 ----
        eng_push(1, 32'h11111111); eng_push(1, 32'h22222222);
        for (k = 0; k < 5; k = k + 1) begin
            tick; expect("SF3 head stays while not popped", rx_head[63:32], 32'h11111111);
        end
        host_pop(1); expect("SF3 head after one pop", rx_head[63:32], 32'h22222222);
        host_pop(1); expect("SF3 empty head reads 0", rx_head[63:32], 32'h00000000);
        host_pop(1); cmp_model("SF3 pop on empty");
        expect("SF3 pop on empty sets no flag", rx_ovf, 3'b000);

        // ---- SF4 RX overflow is sticky until flush ----
        for (k = 0; k <= FD; k = k + 1) eng_push(2, 32'h30000000 + k);
        tick; cmp_model("SF4 overflow");
        expect("SF4 rx_ovf[2] set", rx_ovf, 3'b100);
        expect("SF4 head is the first word", rx_head[95:64], 32'h30000000);
        host_pop(2); cmp_model("SF4 pop keeps flag");
        expect("SF4 rx_ovf[2] still set after pop", rx_ovf[2], 1'b1);
        host_flush(2); cmp_model("SF4 flush");
        expect("SF4 flush clears RX2 and its flag", {rx_ovf[2], rx_cnt[8:6]}, 4'd0);

        // ---- SF5 push and pop in the same cycle on a full FIFO: accepted, no overflow ----
        for (k = 0; k < FD; k = k + 1) eng_push(0, 32'h50000000 + k);
        pop_n[0] = 1'b1; tick; pop_n[0] = 1'b0;                  // rx_pop[0] is high in the coming cycle
        eng_rx_push[0] = 1'b1; eng_rx_word[31:0] = 32'h5000FFFF; tick; eng_rx_push[0] = 1'b0;
        tick; cmp_model("SF5 RX full push+pop");
        expect("SF5 RX no overflow", rx_ovf[0], 1'b0);
        for (k = 0; k < FD; k = k + 1) host_push(1, 32'h51000000 + k);
        push_n[1] = 1'b1; hd_n = 32'h5100FFFF; tick; push_n[1] = 1'b0;   // tx_push[1] high in the coming cycle
        eng_tx_pull[1] = 1'b1; tick; eng_tx_pull[1] = 1'b0; tick;
        cmp_model("SF5 TX full push+pull");
        expect("SF5 TX no overflow", tx_ovf[1], 1'b0);
        for (k = 0; k < FD; k = k + 1) begin eng_pull(1); host_pop(0); cmp_model("SF5 drain"); end

        // ---- SF6 engine pushes and pulls on consecutive clocks ----
        eng_rx_push[1] = 1'b1;
        for (k = 0; k < FD; k = k + 1) begin eng_rx_word[63:32] = 32'h60000000 + k * 32'h01010101; tick; end
        eng_rx_push[1] = 1'b0; eng_rx_word[63:32] = 32'h0; tick;
        cmp_model("SF6 consecutive pushes");
        for (k = 0; k < FD; k = k + 1) begin host_pop(1); cmp_model("SF6 pop"); end
        for (k = 0; k < FD; k = k + 1) host_push(2, 32'h62000000 + k);
        eng_tx_pull[2] = 1'b1; repeat (FD) tick; eng_tx_pull[2] = 1'b0; tick;
        cmp_model("SF6 consecutive pulls");

        // ---- SF7 router: E0 RX pushes go to TX2 and to E0's own RX FIFO; full FIFOs drop and flag;
        //      host push into a piped TX FIFO is rejected and flagged ----
        pipe_n = 6'b01_00_00; tick;
        for (k = 0; k < FD; k = k + 1) begin eng_push(0, 32'h70000000 + k); cmp_model("SF7 piped push"); end
        expect("SF7 RX0 also receives the piped words", rx_cnt[2:0], FD);
        expect("SF7 RX0 head is the first piped word", rx_head[31:0], 32'h70000000);
        expect("SF7 TX2 holds the piped words", tx_cnt[8:6], FD);
        eng_push(0, 32'h7FFFFFFF); tick;
        cmp_model("SF7 destination full");
        expect("SF7 both full: tx_ovf[2] and rx_ovf[0] set", {tx_ovf, rx_ovf}, 6'b100_001);
        host_flush(2); host_flush(0); cmp_model("SF7 flush");
        host_push(2, 32'hBAD0BAD0); cmp_model("SF7 host push into piped TX2");
        expect("SF7 host push into piped TX2: rejected, flagged", {tx_ovf[2], tx_cnt[8:6]}, {1'b1, 3'd0});
        host_flush(2);
        eng_push(0, 32'h71111111); eng_push(0, 32'h72222222);
        eng_pull(2); cmp_model("SF7 E2 pull 1"); eng_pull(2); cmp_model("SF7 E2 pull 2");
        // ---- SF8 broadcast: E0 into TX1 and TX2 ----
        pipe_n = 6'b01_01_00; tick;
        host_flush(0);
        eng_push(0, 32'h80808080); tick;
        cmp_model("SF8 broadcast");
        expect("SF8 TX1 and TX2 both got the word", {tx_cnt[8:6], tx_cnt[5:3]}, {3'd1, 3'd1});
        expect("SF8 RX0 got the word too", {rx_cnt[2:0], rx_head[31:0]}, {3'd1, 32'h80808080});
        pipe_n = 6'b00_00_00; tick;
        host_flush(0); host_flush(1); host_flush(2);

        // ---- SF9 flush of engine 1 empties TX1 and RX1 only and clears only their flags ----
        for (f = 0; f < 3; f = f + 1) begin host_push(f, 32'h90000000 + f); eng_push(f, 32'h91000000 + f); end
        for (k = 0; k < FD; k = k + 1) eng_push(0, 32'h92000000 + k);        // RX0 overflows
        for (k = 0; k < FD; k = k + 1) host_push(1, 32'h93000000 + k);       // TX1 overflows
        tick; cmp_model("SF9 before flush");
        expect("SF9 flags set", {tx_ovf, rx_ovf}, 6'b010_001);
        host_flush(1);
        cmp_model("SF9 after flush of engine 1");
        expect("SF9 only TX1/RX1 emptied", {tx_cnt[5:3], rx_cnt[5:3]}, 6'd0);
        expect("SF9 only engine 1 flag cleared", {tx_ovf, rx_ovf}, 6'b000_001);
        host_flush(0); host_flush(2);

        // ---- SF10 random traffic against the model ----
        last_push = 1'b0;
        for (i = 0; i < 20000; i = i + 1) begin
            r = $random;
            push_n = 3'd0; pop_n = 3'd0; flush_n = 3'd0;
            if (!last_push && r[1:0] == 2'd0) begin push_n[r[3:2] % 3] = 1'b1; hd_n = $random; end
            last_push = (push_n != 3'd0);
            if (r[6:4] == 3'd0) pop_n = $random;
            if (r[15:9] == 7'd0) flush_n[r[17:16] % 3] = 1'b1;
            eng_rx_push = $random & $random;
            eng_rx_word = {$random, $random, $random};
            eng_tx_pull = $random & $random & $random;
            if (r[25:20] == 6'd0) pipe_n = $random;      // the router changes at a rising edge, also right after pushes
            tick;
            cmp_model("SF10 random");
        end
        push_n = 3'd0; pop_n = 3'd0; flush_n = 3'd0; eng_rx_push = 3'd0; eng_tx_pull = 3'd0;
        tick; tick;
        expect("SFm every pulled word matched the model", pulled_bad, 0);

        if (errors == 0 && pulled_bad == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else                                $display("RESULT: FAIL (%0d errors)", errors + pulled_bad);
        $finish;
    end
endmodule
