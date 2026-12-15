`timescale 1ns/1ps
// tb_e2_rand.v:
// Random-program lock-step test of the fast engine E2 (ce_eng_lat = ce_core + ce_slotlat, SA = 5) against
// ref/ce_core_ref.v (LC = 0, flip-flop words) + ref/ce_slotmem.v.
// Covers all 32 slots, all 16 reaction rows, 1-clock slots, ascending BLOCK_LOAD order, X-clean A6=0 tie-offs,
// direct o_slot_nxt -> c_slot_nxt wiring, AND sequenced soft_rst while running on E2.
`ifndef SEED
`define SEED 1
`endif
`ifndef NPH
`define NPH 6
`endif
`ifndef GAP
`define GAP 0
`endif
`ifndef TB_FLOP_MV
`define TB_FLOP_MV 0
`endif
`ifdef TB_WDR_POS
`define WDRM 0
`else
`define WDRM 1
`endif
module tb_e2_rand;
    reg clk = 1'b0;
    always #10 clk = ~clk;
    reg rst_n = 1'b0;

    // ---- registered host bus (changes at a rising edge, data only with a write)
    reg        h_we = 1'b0;
    reg [9:0]  h_addr = 10'd0;
    reg [31:0] h_data = 32'd0;
    reg        q_we;
    reg [9:0]  q_addr;
    reg [31:0] q_wdata;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q_we <= 1'b0; q_addr <= 10'd0; q_wdata <= 32'd0;
        end else begin
            q_we <= h_we;
            if (h_we) begin
                q_addr <= h_addr; q_wdata <= h_data;
            end
        end
    end

    reg [3:0]  s_in = 4'd0;
    reg        fifo_ready = 1'b0, peer_in = 1'b0;
    reg [31:0] tx_word = 32'd0;
    reg        srst_pulse = 1'b0;
    reg        run_hold = 1'b0;

    // ---- reference
    wire [4:0]  r_slot;
    wire [36:0] r_sword;
    wire [3:0]  r_pout, r_poe;
    wire        r_pull, r_push, r_flag, r_dbg, r_rhit, r_et, r_tlu;
    wire [31:0] r_rx;
    wire [15:0] r_lf;
    wire [3:0]  r_ridx;
    wire [79:0] r_rtgt;
    wire [7:0]  r_tlua;
    ce_slotmem #(.SA(5)) u_rmem (.clk(clk), .rst_n(rst_n), .cfg_we(q_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata),
                                 .rd_addr(r_slot), .rd_word(r_sword));
    ce_core_ref #(.SA(5), .A1(1), .A2(1), .A3(1), .A4(1), .A5(1), .LF16(0), .A6(0), .LC(0)) u_rcore (
        .clk(clk), .rst_n(rst_n), .s(s_in), .pout(r_pout), .poe(r_poe), .slot_addr(r_slot), .slot_word(r_sword),
        .cfg_we(q_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata), .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(r_pull), .rx_push(r_push), .rx_word(r_rx), .flag0(r_flag), .lfsr_val(r_lf), .dbg_match2(r_dbg),
        .o_rhit(r_rhit), .o_etrans(r_et), .o_ridx(r_ridx), .o_rtgt(r_rtgt), .o_tlu(r_tlu), .o_tlu_addr(r_tlua),
        .tlu_vld(1'b0), .tlu_word(32'd0));

    // ---- DUT with the shell's part
    reg run;
    wire is_run = (q_addr == 10'h24C);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) run <= 1'b0;
        else if (q_we && is_run) run <= q_wdata[0];
    end
    wire blk_we = q_we && !run && !is_run;
    wire blk_run = run && !run_hold;
    wire [31:0] wdr;
    gp_wdr_stage #(.W(32), .WDR_MODE(`WDRM)) u_wdr (.clk(clk), .rst_n(rst_n), .d(q_wdata), .q(wdr));
    wire [3:0]  d_pout, d_poe, d_pout_d, d_poe_d;
    wire        d_pull, d_push, d_flag, d_fail, d_m2;
    wire [31:0] d_rx;
    wire [15:0] d_lf;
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
    ce_eng_lat #(.SA(5), .LCLR(1), .FLOP_MV(`TB_FLOP_MV)) u_dut (
        .clk(clk), .rst_n(rst_n), .c_run_in(blk_run), .soft_rst(srst_pulse), .s(s_in),
        .pout(d_pout), .poe(d_poe), .pout_d(d_pout_d), .poe_d(d_poe_d),
        .cfg_we(blk_we), .cfg_addr(q_addr), .cfg_wdata(q_wdata), .wdr_in(wdr), .clr_in(clr_tb),
        .fifo_ready(fifo_ready), .tx_word(tx_word), .peer_in(peer_in),
        .tx_pull(d_pull), .rx_push(d_push), .rx_word(d_rx), .flag0(d_flag), .lfsr_val(d_lf),
        .o_fail(d_fail), .o_match2(d_m2));

    // ---- comparison
    integer errors = 0, mism = 0, clocks = 0;
    integer n_slotchg = 0, n_rhit = 0, n_push = 0, n_pull = 0, n_poutchg = 0;
    reg [31:0] slot_seen;
    reg [15:0] row_seen;
    reg [4:0]  last_slot;
    reg [3:0]  last_pout;
    reg [3:0]  exp_pout, exp_poe;
    reg        armed = 1'b0;
    always @(posedge clk) begin
        if (armed) begin
            #1;
            clocks = clocks + 1;
            if (d_pout !== exp_pout || d_poe !== exp_poe) begin
                mism = mism + 1;
                if (mism <= 5) $display("FAIL cmp %0t pout_d/poe_d (got=%b %b exp=%b %b)", $time, d_pout, d_poe, exp_pout, exp_poe);
            end
            if (u_dut.u_core.o_slot_nxt !== u_dut.u_mem.c_slot_nxt) begin
                mism = mism + 1;
                if (mism <= 5) $display("FAIL o_slot_nxt/c_slot_nxt mismatch");
            end
            if (u_dut.slot !== r_slot || u_dut.sword !== r_sword || d_pout !== r_pout || d_poe !== r_poe || d_rx !== r_rx ||
                d_push !== r_push || d_pull !== r_pull || d_flag !== r_flag || d_lf !== r_lf ||
                d_fail !== u_rcore.fail_q || d_m2 !== u_rcore.match2) begin
                mism = mism + 1;
                if (mism <= 5)
                    $display("FAIL cmp %0t slot %0d/%0d word %h/%h pout %b/%b poe %b/%b rx %h/%h push %b/%b pull %b/%b flag %b/%b lfsr %h/%h fail %b/%b m2 %b/%b",
                             $time, u_dut.slot, r_slot, u_dut.sword, r_sword, d_pout, r_pout, d_poe, r_poe, d_rx, r_rx,
                             d_push, r_push, d_pull, r_pull, d_flag, r_flag, d_lf, r_lf, d_fail, u_rcore.fail_q, d_m2, u_rcore.match2);
            end
            if (r_slot !== last_slot) n_slotchg = n_slotchg + 1;
            if (r_pout !== last_pout) n_poutchg = n_poutchg + 1;
            last_slot = r_slot; last_pout = r_pout;
            slot_seen[r_slot] = 1'b1;
            if (r_push) n_push = n_push + 1;
            if (r_pull) n_pull = n_pull + 1;
        end
    end
    always @(negedge clk) begin
        #9;
        exp_pout = d_pout_d;
        exp_poe  = d_poe_d;
        if (armed && r_rhit) begin
            row_seen[r_ridx] = 1'b1;
            n_rhit = n_rhit + 1;
        end
    end

    // ---- host
    integer seed;
    function integer rnd;
        input integer n;
        integer r;
        begin
            r = $random(seed);
            if (r < 0) r = -r;
            if (r < 0) r = 0;
            rnd = r % n;
        end
    endfunction
    task wr(input [9:0] a, input [31:0] d);
        begin
            h_we <= 1'b1; h_addr <= a; h_data <= d;
            @(posedge clk);
            h_we <= 1'b0;
            repeat (`GAP) @(posedge clk);
        end
    endtask
    function [31:0] row_word(input integer dummy);
        reg [31:0] d;
        begin
            d = 32'd0;
            d[4:0]   = rnd(32);
            d[5]     = (rnd(2) != 0);
            case (rnd(8))
                0: d[9:6] = 4'd2;
                1: d[9:6] = 4'd15;
                2: d[9:6] = 4'd10;
                3: d[9:6] = 4'd0;
                default: d[9:6] = rnd(16);
            endcase
            d[10]    = (rnd(2) == 0);
            d[15:11] = rnd(32);
            d[18:16] = rnd(8);
            d[19]    = (rnd(3) == 0);
            d[21:20] = (rnd(4) == 0) ? rnd(4) : 0;
            row_word = d;
        end
    endfunction

    integer ph, i, k;
    reg [31:0] d, sw0_lo;
    reg [4:0]  sw0_hi;
    reg [15:0] lf_init, lf_exp;
    integer    lf_w;
    initial begin
        seed = `SEED;
        slot_seen = 32'd0; row_seen = 16'd0; last_slot = 5'd0; last_pout = 4'd0;
        for (ph = 0; ph < `NPH; ph = ph + 1) begin
            armed = 1'b0;
            rst_n = 1'b0;
            repeat (3) @(posedge clk);
            #3 rst_n = 1'b1;
            repeat (3) @(posedge clk);
            // Check A6=0 tie-offs are X-clean at time 0 / after reset (a constant always @* never runs in Icarus)
            if (u_dut.u_core.tlu_byte !== 8'd0) begin
                errors = errors + 1;
                $display("FAIL tlu_byte X when A6=0: %b", u_dut.u_core.tlu_byte);
            end
            // one BLOCK_LOAD of the E2 window in ascending address order
            for (i = 0; i < 32; i = i + 1) begin
                d = $random(seed);
                d[4:0] = rnd(24); d[9:5] = rnd(24); d[14:10] = rnd(24); d[19:15] = rnd(24);
                d[22:20] = rnd(8);
                if (rnd(4) != 0) d[25:23] = 3'd0;
                d[30:26] = rnd(3); d[31] = 1'b0;
                if (i == 0) sw0_lo = d;
                wr(i[9:0], d);
            end
            for (i = 0; i < 32; i = i + 1) begin
                d = rnd(32);
                if (i == 0) sw0_hi = d[4:0];
                wr(10'h100 + i[9:0], d);
            end
            for (i = 0; i < 24; i = i + 1) begin
                wr(10'h200 + i[9:0], $random(seed) & 32'h0000_0FFF);
            end
            for (i = 0; i < 8; i = i + 1) begin
                d = 32'd0;
                if (rnd(4) != 0) begin
                    d[5:0] = 6'd0; d[11:6] = rnd(2) ? 6'd63 : 6'd0; d[17:12] = 6'd63; d[23:18] = 6'd63;
                end else begin
                    d[5:0] = rnd(4); d[11:6] = rnd(4); d[17:12] = rnd(4); d[23:18] = rnd(4);
                end
                wr(10'h220 + i[9:0], d);
            end
            for (i = 0; i < 16; i = i + 1) begin
                wr(10'h230 + i[9:0], row_word(0));
            end
            wr(10'h240, {19'd0, rnd(2) ? 1'b1 : 1'b0, 12'd0});
            wr(10'h241, rnd(12));
            wr(10'h242, $random(seed)); wr(10'h243, $random(seed) & $random(seed) & 32'h0000_00FF);
            wr(10'h244, $random(seed)); wr(10'h245, $random(seed) & $random(seed) & 32'h0000_000F);
            lf_init = $random(seed) & 16'hFFFF;
            wr(10'h246, $random(seed) & 32'hFFFF); wr(10'h247, {16'd0, lf_init}); wr(10'h248, $random(seed) & 32'hFFFF);
            lf_w = 1 + rnd(16);
            lf_exp = lf_init & ((32'h1 << lf_w) - 32'h1);
            d = lf_w; d[6] = (rnd(2) == 0);
            wr(10'h249, d);
            wr(10'h24A, rnd(32)); wr(10'h24B, rnd(4));
            for (i = 0; i < 6; i = i + 1) begin
                wr(10'h250 + i[9:0], $random(seed));
            end
            repeat (4) @(posedge clk);
            // start both at the same edge
            @(posedge clk);
            h_we <= 1'b1; h_addr <= 10'h24C; h_data <= 32'd1;
            @(posedge clk);
            h_we <= 1'b0;
            @(posedge clk);
            armed = 1'b1;
            for (k = 0; k < 1500; k = k + 1) begin
                @(negedge clk);
                if (rnd(3) == 0) s_in = s_in ^ (4'd1 << rnd(4));
                if (rnd(16) == 0) fifo_ready = !fifo_ready;
                if (rnd(8) == 0) peer_in = !peer_in;
                if (rnd(16) == 0) tx_word = $random(seed);
            end
            armed = 1'b0;
            // Exercise bridge sequenced soft-reset on running E2 (4 clocks run_hold=1, soft_rst on clock 2)
            @(posedge clk);
            run_hold <= 1'b1;
            @(posedge clk);
            srst_pulse <= 1'b1;
            @(posedge clk);
            srst_pulse <= 1'b0;
            repeat (2) @(posedge clk);
            #1;
            if (u_dut.slot !== 5'd0 || u_dut.sword !== {sw0_hi, sw0_lo} || d_pout !== 4'd0 || d_poe !== 4'd0 ||
                d_rx !== 32'd0 || d_flag !== 1'b0 || d_fail !== 1'b0 || d_lf !== lf_exp) begin
                errors = errors + 1;
                $display("FAIL E2 sequenced soft_rst state: slot=%0d word=%h pout=%b poe=%b rx=%h lf=%h/%h",
                         u_dut.slot, u_dut.sword, d_pout, d_poe, d_rx, d_lf, lf_exp);
            end
            run_hold <= 1'b0;
        end
        $display("INFO %0d clocks compared, %0d mismatching checks; slot changes %0d, row hits %0d, pushes %0d, pulls %0d, pout changes %0d",
                 clocks, mism, n_slotchg, n_rhit, n_push, n_pull, n_poutchg);
        $display("INFO slots visited %b, rows fired %b", slot_seen, row_seen);
        if (mism != 0) errors = errors + mism;
        if (slot_seen !== 32'hFFFF_FFFF) begin
            errors = errors + 1;
            $display("FAIL not every slot was visited: %b", slot_seen);
        end
        if (row_seen !== 16'hFFFF) begin
            errors = errors + 1;
            $display("FAIL not every row fired: %b", row_seen);
        end
        if (errors == 0) $display("RESULT: PASS (0 errors)");
        else $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
    initial begin
        #100000000;
        $display("RESULT: FAIL (watchdog)");
        $finish;
    end
endmodule
