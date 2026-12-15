// tb_shell_pm.v - gp_cfg_bridge with the real gp_pinmat behind it, wired as the chip top wires them:
//   pinmat.cfg_we = pm_we, .cfg_addr = cfg_addr[5:0], .cfg_wdata = cfg_wdata, .cfg_wdr = pm_wdr, .cfg_clr = cfg_clr,
//   bridge.pi = pinmat.pi; bo drives pinmat.bo and bridge.bx_bo. The glitch-filter bypass word 0xE20 is a latch word of the pin
//   matrix (cfg_addr 0x20, stored inverted): its reset value and every bit of a written word are checked through the spike
//   filter at the pads (SP1b, SP5, SP6).
// The host side is driven at the bridge's host-link ports (byte writes as gp_host_link makes them). Every pin-matrix word
// 0xE00..0xE1F is written and its effect read back at the pin matrix ports (e_s, uio_out, uio_oe, uo_out) and through
// the bridge (0xE51 pi). Writes to neighbouring control words (0xE20 bypass, 0xE30..0xE32 TX push, 0xE40.., 0xDFF) must
// not change the pin configuration. -D WDR_MODE=0|1, -D FAST_PAD=0|1.
// Reference: a word-level model written from the documented address map and word layouts, and these
// rules (in_sel >= 24 -> 0, out_sel >= 22 -> 0, oe_mode 2 with a non-engine source -> off).
`timescale 1ns/1ps
`ifndef WDR_MODE
`define WDR_MODE 1
`endif
`ifndef FAST_PAD
`define FAST_PAD 1
`endif
module tb_shell_pm;
    localparam MODE = `WDR_MODE;
    localparam FAST = `FAST_PAD;

    reg clk = 1'b0, rst_n = 1'b1;
    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask

    // ---- bridge host side ----
    reg        mem_we = 1'b0, reg_we = 1'b0;
    reg [15:0] mem_addr = 16'd0;
    reg [7:0]  mem_wdata = 8'd0, reg_addr = 8'd0;
    wire [7:0] mem_rdata, reg_rdata;
    // ---- pads and engines ----
    reg  [7:0]  uio_in = 8'd0, bo = 8'd0;
    reg  [5:0]  pin_in = 6'd0;
    reg  [11:0] eng_d = 12'd0, eng_oe = 12'd0;
    wire [7:0]  uio_out, uio_oe;
    wire [5:0]  pin_out;
    wire [13:0] pi;
    wire [11:0] e_s;
    // ---- bridge to pin matrix ----
    wire        pm_we, cfg_clr, irq_att;
    wire [9:0]  cfg_addr;
    wire [31:0] cfg_wdata;
    wire [19:0] pm_wdr;
    wire [3:0]  blk_we, run_ctrl, blk_run, soft_rst;
    wire [2:0]  fifo_flush, rx_pop, tx_push;
    wire [5:0]  pipe_cfg;

    gp_cfg_bridge #(.WDR_MODE(MODE)) br (
        .clk(clk), .rst_n(rst_n),
        .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(mem_rdata),
        .reg_we(reg_we), .reg_addr(reg_addr), .reg_rdata(reg_rdata), .irq_att(irq_att),
        .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .blk_we(blk_we), .pm_we(pm_we), .cfg_clr(cfg_clr),
        .e0_wdr(), .e1_wdr(), .e2_wdr(), .bx_wdr(), .pm_wdr(pm_wdr),
        .run_ctrl(run_ctrl), .blk_run(blk_run), .soft_rst(soft_rst), .fifo_flush(fifo_flush), .rx_pop(rx_pop),
        .tx_push(tx_push), .pipe_cfg(pipe_cfg),
        .rx_head(96'd0), .tx_cnt(9'd0), .rx_cnt(9'd0), .tx_full(3'd0), .tx_empty(3'b111), .rx_ovf(3'd0), .tx_ovf(3'd0),
        .busy(4'd0), .pi(pi), .bx_bo(bo), .e_lfsr(48'd0), .e_flag0(3'd0), .e_fail(3'd0), .e_rxsr(96'd0)
    );
    gp_pinmat #(.FAST_PAD(FAST)) pm (
        .clk(clk), .rst_n(rst_n),
        .uio_in(uio_in), .pin_in(pin_in), .uio_out(uio_out), .uio_oe(uio_oe), .pin_out(pin_out),
        .cfg_we(pm_we), .cfg_addr(cfg_addr[5:0]), .cfg_wdata(cfg_wdata),
        .cfg_wdr(pm_wdr), .cfg_clr(cfg_clr),
        .e_pout_d(eng_d), .e_poe_d(eng_oe), .e_pout(eng_d), .e_poe(eng_oe), .bo(bo),
        .pi(pi), .e_s(e_s)
    );

    // ---- checks ----
    integer errors = 0, nchk = 0;
    task fail; input [8*72-1:0] id; input [127:0] got; input [127:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end
    endtask
    task expect; input [8*72-1:0] id; input [127:0] got; input [127:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask

    // ---- host-side writes (byte writes 8 clocks apart, the host link's spacing at N = 1) ----
    task bwr; input [15:0] a; input [7:0] b;
        begin mem_addr = a; mem_wdata = b; mem_we = 1'b1; tick; mem_we = 1'b0; repeat (7) tick; end
    endtask
    task rword; input [11:0] wa; output [31:0] w; integer l;
        begin
            for (l = 0; l < 4; l = l + 1) begin mem_addr = {2'b00, wa, l[1:0]}; #1 w[l*8 +: 8] = mem_rdata; end
        end
    endtask

    // ---- word-level reference model (the documented behaviour / 5.4) ----
    reg [19:0] m_insel [0:2];
    reg [4:0]  m_osel [0:13];
    reg [7:0]  m_od;
    reg [1:0]  m_oem [0:7];
    reg [5:0]  m_uoen;
    reg [13:0] m_byp;
    task m_reset; integer q;
        begin
            for (q = 0; q < 3; q = q + 1) m_insel[q] = 20'd0;
            for (q = 0; q < 14; q = q + 1) m_osel[q] = 5'd0;
            for (q = 0; q < 8; q = q + 1) m_oem[q] = 2'd0;
            m_od = 8'd0; m_uoen = 6'd0; m_byp = 14'h3FFF;
        end
    endtask
    task m_write; input [11:0] wa; input [31:0] w;
        begin
            if (wa >= 12'hE00 && wa <= 12'hE02) m_insel[wa - 12'hE00] = w[19:0];
            if (wa >= 12'hE10 && wa <= 12'hE17) begin
                m_osel[wa - 12'hE10] = w[4:0]; m_od[wa - 12'hE10] = w[7]; m_oem[wa - 12'hE10] = w[6:5];
            end
            if (wa >= 12'hE18 && wa <= 12'hE1D) begin
                m_osel[wa - 12'hE10] = w[4:0]; m_uoen[wa - 12'hE18] = w[6];
            end
            if (wa == 12'hE20) m_byp = w[13:0];
        end
    endtask
    task wwr; input [11:0] wa; input [31:0] w;
        begin
            bwr({2'b00, wa, 2'd0}, w[7:0]); bwr({2'b00, wa, 2'd1}, w[15:8]);
            bwr({2'b00, wa, 2'd2}, w[23:16]); bwr({2'b00, wa, 2'd3}, w[31:24]);
            m_write(wa, w);
        end
    endtask

    // signature patterns: pattern pt gives net j the value bit (pt % 5) of j (inverted for pt >= 5), so 10 patterns
    // tell every select value apart (the constant nets and the "no source" values have their own signatures)
    function sig; input integer pt; input integer j; begin sig = j[pt % 5] ^ (pt >= 5); end endfunction
    reg [23:0] pool;
    reg [21:0] src;
    reg [11:0] es_exp;
    reg [7:0]  uo_exp, oe_exp;
    reg [5:0]  po_exp;
    reg        md, mo;
    integer    pt, j, p, e;
    reg [31:0] w51;
    task chk_all; input [8*24-1:0] id;
        begin
            // engine inputs: pool = {bo, 1, 0, pi}; pi = the pads (stable for 6 clocks: synchroniser and filter settled)
            for (pt = 0; pt < 10; pt = pt + 1) begin
                for (j = 0; j < 8; j = j + 1) uio_in[j] = sig(pt, j);
                for (j = 0; j < 6; j = j + 1) pin_in[j] = sig(pt, 8 + j);
                for (j = 0; j < 8; j = j + 1) bo[j] = sig(pt, 16 + j);
                repeat (6) tick;
                pool = {bo, 1'b1, 1'b0, pin_in, uio_in};
                for (e = 0; e < 3; e = e + 1)
                    for (j = 0; j < 4; j = j + 1) begin
                        if (m_insel[e][j * 5 +: 5] < 5'd24) es_exp[e * 4 + j] = pool[m_insel[e][j * 5 +: 5]];
                        else                                 es_exp[e * 4 + j] = 1'b0;
                    end
                expect({id, ": e_s"}, {pt[7:0], e_s}, {pt[7:0], es_exp});
                rword(12'hE51, w51);
                expect({id, ": pi through 0xE51"}, {pt[7:0], w51[29:16]}, {pt[7:0], pin_in, uio_in});
            end
            // pads: src = {1, 0, bo, eng_d}
            for (pt = 0; pt < 10; pt = pt + 1) begin
                for (j = 0; j < 12; j = j + 1) begin eng_d[j] = sig(pt, j); eng_oe[j] = sig(pt, j + 7); end
                for (j = 0; j < 8; j = j + 1) bo[j] = sig(pt, 12 + j);
                tick; tick;
                src = {1'b1, 1'b0, bo, eng_d};
                for (p = 0; p < 14; p = p + 1) begin
                    if (m_osel[p] < 5'd22) md = src[m_osel[p]]; else md = 1'b0;
                    if (p < 8) begin
                        case (m_oem[p])
                            2'd0: mo = 1'b0;
                            2'd1: mo = 1'b1;
                            2'd2: if (m_osel[p] < 5'd12) mo = eng_oe[m_osel[p]]; else mo = 1'b0;
                            default: mo = bo[4 + (p % 4)];
                        endcase
                        uo_exp[p] = !m_od[p] && md;
                        oe_exp[p] = mo && !(m_od[p] && md);
                    end else begin
                        po_exp[p - 8] = m_uoen[p - 8] && md;
                    end
                end
                expect({id, ": uio_out"}, {pt[7:0], uio_out}, {pt[7:0], uo_exp});
                expect({id, ": uio_oe"}, {pt[7:0], uio_oe}, {pt[7:0], oe_exp});
                expect({id, ": uo_out[5:0]"}, {pt[7:0], pin_out}, {pt[7:0], po_exp});
            end
        end
    endtask

    // spike on every pad at once: a 2-clock pulse after 8 low clocks; sc[p] = clocks in which pi[p] was high (2 when the pad
    // bypasses the filter, 0 when the filter is on)
    integer sc [0:13];
    task spike; integer t, q;
        begin
            uio_in = 8'h00; pin_in = 6'h00; repeat (8) tick;
            for (q = 0; q < 14; q = q + 1) sc[q] = 0;
            for (t = 0; t < 10; t = t + 1) begin
                if (t < 2) begin uio_in = 8'hFF; pin_in = 6'h3F; end else begin uio_in = 8'h00; pin_in = 6'h00; end
                tick;
                for (q = 0; q < 14; q = q + 1) if (pi[q]) sc[q] = sc[q] + 1;
            end
        end
    endtask
    task expect_spike; input [8*60-1:0] id; input [13:0] byp; integer q;
        begin
            spike;
            for (q = 0; q < 14; q = q + 1) begin
                if (byp[q]) expect({id, ": bypassed pad passes a 2-clock spike"}, {q[7:0], sc[q][7:0]}, {q[7:0], 8'd2});
                else        expect({id, ": filtered pad blocks a 2-clock spike"}, {q[7:0], sc[q][7:0]}, {q[7:0], 8'd0});
            end
        end
    endtask

    integer k, n_pmw;
    reg [11:0] wa;
    reg [31:0] w, r;
    always @(posedge clk) if (pm_we) n_pmw = n_pmw + 1;
    initial begin
        n_pmw = 0;
        $display("tb_shell_pm: WDR_MODE=%0d FAST_PAD=%0d", MODE, FAST);
        #1 rst_n = 1'b0; #20; #3 rst_n = 1'b1; #2;
        tick;                                             // the clear sweep clock
        m_reset;
        tick; tick;
        chk_all("SP1 after the sweep");
        expect_spike("SP1b reset value: every input bypasses the filter", 14'h3FFF);

        // ---- SP2 every pin-matrix word, in address order, each with all of its fields non-zero ----
        for (k = 12'hE00; k <= 12'hE1F; k = k + 1) begin
            wa = k[11:0];
            if (wa <= 12'hE02)
                w = {12'hFFF, 5'd23 - wa[4:0], 5'd16 + wa[4:0], 5'd9 + 5'd3 * wa[4:0], 5'd1 + wa[4:0]};
            else if (wa >= 12'hE10 && wa <= 12'hE17)
                w = {24'hA5A5A5, wa[0], wa[1:0] + 2'd1, 5'd1 + 5'd5 * wa[2:0]};
            else if (wa >= 12'hE18 && wa <= 12'hE1D)
                w = {25'h0AAAAAA, 1'b1, 1'b0, 5'd12 + 5'd2 * wa[2:0]};
            else
                w = 32'hFFFFFFFF;                          // 0xE03..0xE0F, 0xE1E, 0xE1F: no storage behind them
            wwr(wa, w);
            chk_all("SP2 word written");
        end
        expect("SP2 one pm_we per word 0xE00..0xE1F", n_pmw, 32);

        // ---- SP3 writes next to the pin-matrix range leave its configuration alone ----
        n_pmw = 0;
        wwr(12'hDFF, 32'h0000001F); wwr(12'hE20, 32'h00003FFF); wwr(12'hE30, 32'h00000010);
        wwr(12'hE31, 32'h00000011); wwr(12'hE32, 32'h00000012); wwr(12'hE3F, 32'h0000001F);
        wwr(12'hE40, 32'h00000000); wwr(12'hE50, 32'h00000018); wwr(12'hF00, 32'h00000000); wwr(12'hFE0, 32'h00000000);
        expect("SP3 outside 0xE00..0xE1F only 0xE20 (the bypass word) has a pm_we", n_pmw, 1);
        chk_all("SP3 neighbours written");

        // ---- SP4 random words to the pin-matrix range and its neighbours ----
        for (k = 0; k < 200; k = k + 1) begin
            r = $random;
            case (r[2:0])
                3'd0, 3'd1: wa = 12'hE00 + r[9:8] % 3;
                3'd2, 3'd3: wa = 12'hE10 + r[11:8];
                3'd4:       wa = 12'hE00 + r[12:8];
                3'd5:       wa = 12'hE20;
                3'd6:       wa = 12'hE30 + r[9:8] % 3;
                default:    wa = 12'hE18 + r[10:8] % 6;
            endcase
            w = $random;
            if (r[3]) w[4:0] = w[4:0] % 22;
            wwr(wa, w);
            chk_all("SP4 random word");
        end

        // ---- SP5 the filter through 0xE20: a 2-clock spike is removed on a filtered pad, passes on a bypassed one ----
        wwr(12'hE00, {12'd0, 5'd3, 5'd3, 5'd3, 5'd2});    // E0 inputs: pi[2] and pi[3]
        wwr(12'hE20, 32'h00003FF7);                       // pad 3 filtered, pad 2 bypassed
        uio_in = 8'h00; pin_in = 6'h00; repeat (8) tick;
        k = 0; j = 0;
        for (p = 0; p < 10; p = p + 1) begin
            uio_in[3] = (p < 2); uio_in[2] = (p < 2);
            tick;
            if (e_s[1]) k = k + 1;
            if (e_s[0]) j = j + 1;
        end
        expect("SP5 2-clock spike on a filtered pad never reaches the engine", k, 0);
        expect("SP5 2-clock spike on a bypassed pad reaches the engine for 2 clocks", j, 2);

        // ---- SP6 every bit of the bypass word through 0xE20, set and cleared, the 18 upper bits of the word random ----
        wwr(12'hE20, 32'h00003FFF); expect_spike("SP6 0x3FFF", 14'h3FFF);
        wwr(12'hE20, 32'hFFFC0000); expect_spike("SP6 0x0000", 14'h0000);
        for (k = 0; k < 14; k = k + 1) begin
            w = $random; w[13:0] = 14'd1 << k;
            wwr(12'hE20, w); expect_spike("SP6 walking 1", 14'd1 << k);
            w = $random; w[13:0] = ~(14'd1 << k);
            wwr(12'hE20, w); expect_spike("SP6 walking 0", ~(14'd1 << k));
        end
        for (k = 0; k < 10; k = k + 1) begin
            w = $random;
            wwr(12'hE20, w); expect_spike("SP6 random", w[13:0]);
        end
        // a write to another pin-matrix word leaves the bypass word alone
        wwr(12'hE20, 32'h00001234);
        wwr(12'hE00, 32'hFFFFFFFF); wwr(12'hE11, 32'hFFFFFFFF); wwr(12'hE1D, 32'hFFFFFFFF);
        expect_spike("SP6 after writes to other pin-matrix words", 14'h1234);

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
