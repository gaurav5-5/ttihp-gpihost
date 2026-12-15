// tb_pinmat.v - self-checking testbench for gp_pinmat. -D FAST_PAD=0|1.
// Configuration is written the way gp_cfg_bridge writes it: cfg_we / cfg_addr / cfg_wdata are flip-flops loaded at the
// edge that starts the write cycle, latch data comes through a real gp_wdr_stage (WDR_MODE = 1), cfg_clr is high from
// reset to the first clock. Checks read gp_pinmat ports only. The reference model (m_*) is written from the documented
// pin-matrix word layouts and these rules (out_sel >= 22 -> 0, in_sel >= 24 -> 0, oe_mode 2 with a non-engine
// source -> output disabled).
`timescale 1ns/1ps
`ifndef FAST_PAD
`define FAST_PAD 1
`endif
module tb_pinmat;
    localparam FAST = `FAST_PAD;

    reg clk = 1'b0, rst_n = 1'b1;   // rst_n falls at 1 ns: a real edge for the asynchronous resets
    task tick; begin #5 clk = 1'b1; #5 clk = 1'b0; #1; end endtask   // returns 1 ns after the falling edge

    // ---- stimulus ----
    reg  [7:0]  uio_in = 8'd0;
    reg  [5:0]  pin_in = 6'd0;
    reg  [13:0] bypass = 14'h3FFF;   // the model's glitch-filter bypass word (the DUT's is a latch word at cfg_addr 0x20)
    reg  [11:0] pout_d = 12'd0, poe_d = 12'd0, pout = 12'd0, poe = 12'd0;
    reg  [7:0]  bo = 8'd0;
    wire [7:0]  uio_out, uio_oe;
    wire [5:0]  pin_out;
    wire [13:0] pi;
    wire [11:0] e_s;

    // ---- bridge front model: registered write port, staged latch data, sweep ----
    reg         w_next = 1'b0;
    reg  [5:0]  a_next = 6'd0;
    reg  [31:0] d_next = 32'd0;
    reg         cfg_we, nclr;
    reg  [5:0]  cfg_addr;
    reg  [31:0] cfg_wdata;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_we <= 1'b0; cfg_addr <= 6'd0; cfg_wdata <= 32'd0; nclr <= 1'b0;
        end else begin
            nclr   <= 1'b1;
            cfg_we <= w_next && nclr;
            if (w_next && nclr) begin cfg_addr <= a_next; cfg_wdata <= d_next; end
        end
    end
    wire        cfg_clr = !nclr;
    wire [19:0] cfg_wdr;
    // the bridge inverts bits 13:0 of a write to 0xE20 (cfg_addr 0x20): the pin matrix stores the bypass word inverted
    gp_wdr_stage #(.W(20), .WDR_MODE(1)) u_st (.clk(clk), .rst_n(rst_n), .d({cfg_wdata[19:14], cfg_wdata[13:0] ^ {14{cfg_addr[5]}}}),
                                               .q(cfg_wdr));

    gp_pinmat #(.FAST_PAD(FAST)) dut (
        .clk(clk), .rst_n(rst_n),
        .uio_in(uio_in), .pin_in(pin_in), .uio_out(uio_out), .uio_oe(uio_oe), .pin_out(pin_out),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .cfg_wdr(cfg_wdr),
        .cfg_clr(cfg_clr),
        .e_pout_d(pout_d), .e_poe_d(poe_d), .e_pout(pout), .e_poe(poe), .bo(bo),
        .pi(pi), .e_s(e_s)
    );

    // ---- reference model (documented layout) ----
    reg  [13:0] m_s1, m_s2, m_h0, m_h1, m_f;
    reg  [19:0] m_insel [0:2];
    reg  [4:0]  m_osel [0:13];
    reg  [7:0]  m_od;
    reg  [7:0]  m_od_used = 8'd0;   // cfg_od as the pad flops sampled it at the last rising edge
    reg  [1:0]  m_oem [0:7];
    reg  [5:0]  m_uoen;
    reg  [7:0]  m_uio_out, m_uio_oe;
    reg  [5:0]  m_uo;
    wire [13:0] m_pi = (bypass & m_s2) | (~bypass & m_f);
    wire [23:0] m_pool = {bo, 1'b1, 1'b0, m_pi};
    wire [11:0] m_eng_d  = FAST ? pout_d : pout;
    wire [11:0] m_eng_oe = FAST ? poe_d : poe;
    wire [21:0] m_src = {1'b1, 1'b0, bo, m_eng_d};
    function m_sel_in; input [4:0] s; begin if (s < 5'd24) m_sel_in = m_pool[s]; else m_sel_in = 1'b0; end endfunction
    function m_mux_d; input [4:0] s; begin if (s < 5'd22) m_mux_d = m_src[s]; else m_mux_d = 1'b0; end endfunction
    function m_mux_oe; input integer p;
        begin
            case (m_oem[p])
                2'd0: m_mux_oe = 1'b0;
                2'd1: m_mux_oe = 1'b1;
                2'd2: if (m_osel[p] < 5'd12) m_mux_oe = m_eng_oe[m_osel[p]]; else m_mux_oe = 1'b0;
                default: m_mux_oe = bo[4 + (p & 3)];
            endcase
        end
    endfunction
    reg [11:0] m_es;
    integer me, mi, mp;
    task calc_es;
        begin
            for (me = 0; me < 3; me = me + 1)
                for (mi = 0; mi < 4; mi = mi + 1)
                    m_es[me * 4 + mi] = m_sel_in(m_insel[me][mi * 5 +: 5]);
        end
    endtask
    reg [13:0] pad;
    reg        md;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_s1 = 0; m_s2 = 0; m_h0 = 0; m_h1 = 0; m_f = 0;
            m_uio_out = 0; m_uio_oe = 0; m_uo = 0; m_od = 0; m_uoen = 0;
            for (mp = 0; mp < 8; mp = mp + 1) m_oem[mp] = 2'd0;
            for (mp = 0; mp < 14; mp = mp + 1) m_osel[mp] = 5'd0;   // cleared by the sweep in the first clock
            for (mp = 0; mp < 3; mp = mp + 1) m_insel[mp] = 20'd0;
            bypass = 14'h3FFF;                                      // cleared by the sweep in the first clock
        end else begin
            // pads from the current configuration (blocking: the order below is the order of evaluation)
            m_od_used = m_od;
            for (mp = 0; mp < 8; mp = mp + 1) begin
                md = m_mux_d(m_osel[mp]);
                m_uio_out[mp] = !m_od[mp] && md;
                m_uio_oe[mp]  = m_mux_oe(mp) && !(m_od[mp] && md);
            end
            for (mp = 0; mp < 6; mp = mp + 1) m_uo[mp] = m_uoen[mp] && m_mux_d(m_osel[8 + mp]);
            // input slices
            for (mp = 0; mp < 14; mp = mp + 1) begin
                if (m_h1[mp] && m_h0[mp] && m_s2[mp]) m_f[mp] = 1'b1;
                else if (!m_h1[mp] && !m_h0[mp] && !m_s2[mp]) m_f[mp] = 1'b0;
            end
            m_h1 = m_h0; m_h0 = m_s2; m_s2 = m_s1; m_s1 = {pin_in, uio_in};
            // configuration written in the cycle that ends here
            if (cfg_we) begin
                if (cfg_addr == 6'h20) bypass = cfg_wdata[13:0];
                if (cfg_addr <= 6'd2) m_insel[cfg_addr] = cfg_wdr;
                if (cfg_addr >= 5'h10 && cfg_addr <= 5'h17) begin
                    m_osel[cfg_addr - 5'h10] = cfg_wdr[4:0];
                    m_od[cfg_addr - 5'h10]   = cfg_wdr[7];
                    m_oem[cfg_addr - 5'h10]  = cfg_wdata[6:5];
                end
                if (cfg_addr >= 5'h18 && cfg_addr <= 5'h1D) begin
                    m_osel[cfg_addr - 5'h10]  = cfg_wdr[4:0];
                    m_uoen[cfg_addr - 5'h18]  = cfg_wdata[6];
                end
            end
        end
    end

    // ---- checking ----
    integer errors, nchk = 0;
    task fail; input [8*72-1:0] id; input [63:0] got; input [63:0] exp;
        begin errors = errors + 1; $display("FAIL %0s (got=%0h exp=%0h)", id, got, exp); end
    endtask
    task expect; input [8*72-1:0] id; input [63:0] got; input [63:0] exp;
        begin nchk = nchk + 1; if (got !== exp) fail(id, got, exp); end
    endtask
    task cmp_model; input [8*40-1:0] id;
        begin
            calc_es;
            expect({id, ": pi"}, pi, m_pi);
            expect({id, ": e_s"}, e_s, m_es);
            expect({id, ": uio_out"}, uio_out, m_uio_out);
            expect({id, ": uio_oe"}, uio_oe, m_uio_oe);
            expect({id, ": uo_out[5:0]"}, pin_out, m_uo);
        end
    endtask
    // config write: one write cycle, then one clock for the latch to take it
    task pwr; input [5:0] a; input [31:0] d;
        begin w_next = 1'b1; a_next = a; d_next = d; tick; w_next = 1'b0; tick; end
    endtask

    // ---- source drivers: exactly one output source (inv = 0) or all but one (inv = 1) at 1; the engine signal type that
    //      FAST_PAD does NOT select always carries the opposite value, so a wrong FAST_PAD choice is seen ----
    task set_src; input integer s; input inv; reg [21:0] v;
        begin
            v = 22'd0;
            if (s < 20) v[s] = 1'b1;
            if (inv) v = ~v;
            if (FAST) begin pout_d = v[11:0]; pout = ~v[11:0]; end
            else      begin pout = v[11:0];   pout_d = ~v[11:0]; end
            bo = v[19:12];
        end
    endtask
    function exp_src; input integer s; input inv;
        begin
            if (s < 20)       exp_src = !inv;
            else if (s == 21) exp_src = 1'b1;
            else              exp_src = 1'b0;     // 20 = constant 0; 22..31 = no source
        end
    endfunction
    task set_pool; input integer s; input inv; reg [23:0] v;
        begin
            v = 24'd0;
            if (s < 14 || (s >= 16 && s < 24)) v[s] = 1'b1;
            if (inv) v = ~v;
            uio_in = v[7:0]; pin_in = v[13:8]; bo = v[23:16];
        end
    endtask
    function exp_pool; input integer s; input inv;
        begin
            if (s < 14 || (s >= 16 && s < 24)) exp_pool = !inv;
            else if (s == 15)                  exp_pool = 1'b1;
            else                               exp_pool = 1'b0;   // 14 = constant 0; 24..31 = no source
        end
    endfunction

    integer i, k, p, s, inv, e, nx, nhi, nod;
    reg [19:0] w;
    reg [11:0] ex;
    reg [31:0] r;
    reg        v, o;
    initial begin
        errors = 0;
        $display("tb_pinmat: FAST_PAD=%0d", FAST);

        // ---- PM1 reset with the clock stopped: pads high-Z / 0 whatever the engines, bo and pads do ----
        pout_d = 12'hFFF; poe_d = 12'hFFF; pout = 12'hFFF; poe = 12'hFFF; bo = 8'hFF; uio_in = 8'hFF; pin_in = 6'h3F;
        #1 rst_n = 1'b0; #30;
        expect("PM1 uio_oe 0 in reset, clock stopped", uio_oe, 8'h00);
        expect("PM1 uo_out[5:0] 0 in reset, clock stopped", pin_out, 6'h00);
        expect("PM1 uio_out 0 in reset, clock stopped", uio_out, 8'h00);
        nx = 0;
        for (k = 0; k < 12; k = k + 1) if (e_s[k] === 1'bx) nx = nx + 1;
        $display("INFO PM1 engine inputs unknown before the sweep (in_sel latches unknown): %0d of 12", nx);
        expect("PM1 in_sel latches start unknown", nx, 12);
        pout_d = 12'h000; poe_d = 12'h000; #5; pout_d = 12'hFFF; poe_d = 12'hFFF; #5;
        expect("PM1 outputs stay 0 while inputs toggle in reset", {uio_oe, uio_out, pin_out}, 22'd0);
        #3 rst_n = 1'b1; #2;
        tick;                                                   // the sweep clock

        // ---- PM2 the sweep cleared every latch word: in_sel = 0 (all engine inputs = pi[0]),
        //      out_sel = 0 and cfg_od = 0 on uio (uio_out follows source 0 = E0 signal 0) ----
        pout_d = 12'd0; pout = 12'd0; poe_d = 12'd0; poe = 12'd0; bo = 8'd0; uio_in = 8'h00; pin_in = 6'h00;
        tick; tick; tick;
        expect("PM2 e_s = pi[0] = 0", e_s, 12'h000);
        expect("PM2 uio_out follows source 0 = 0", uio_out, 8'h00);
        uio_in = 8'h01; tick; tick;
        expect("PM2 in_sel cleared: every engine input = pi[0] = 1", e_s, 12'hFFF);
        uio_in = 8'hFE; pin_in = 6'h3F; tick; tick;
        expect("PM2 in_sel cleared: every engine input = pi[0] = 0", e_s, 12'h000);
        pout_d = 12'h001; pout = 12'h001; tick;
        expect("PM2 out_sel/cfg_od cleared: uio_out = E0 signal 0 = 1", uio_out, 8'hFF);
        expect("PM2 oe_mode reset 0", uio_oe, 8'h00);
        expect("PM2 uo_en reset 0", pin_out, 6'h00);
        pout_d = 12'h000; pout = 12'h000; tick;
        expect("PM2 uio_out = 0", uio_out, 8'h00);
        cmp_model("PM2");

        // ---- PM3 input slices: bypass = 2-clock sync; filter = 3 equal samples, 5-clock latency ----
        uio_in = 8'h00; pin_in = 6'h00; repeat (6) tick;
        uio_in[3] = 1'b1; tick;
        expect("PM3 bypass: pi[3] 0 after 1 clock", pi[3], 1'b0);
        tick;
        expect("PM3 bypass: pi[3] 1 after 2 clocks", pi[3], 1'b1);
        uio_in[3] = 1'b0; uio_in[4] = 1'b1; tick; uio_in[4] = 1'b0;
        tick; expect("PM3 bypass: 1-clock spike on ch4 passes (2 clocks later)", pi[4], 1'b1);
        tick; expect("PM3 bypass: 1-clock spike on ch4 lasts 1 clock", pi[4], 1'b0);
        pwr(6'h20, {18'd0, 14'h3FFF & ~14'h0808});              // filter on ch 3 (uio_in[3]) and ch 11 (ui_in[3])
        repeat (8) tick;
        expect("PM3 filter: idle low", {pi[11], pi[3]}, 2'b00);
        for (k = 1; k <= 2; k = k + 1) begin                    // 1- and 2-clock spikes are rejected
            uio_in[3] = 1'b1; pin_in[3] = 1'b1; repeat (k) tick; uio_in[3] = 1'b0; pin_in[3] = 1'b0;
            nhi = 0;
            for (i = 0; i < 10; i = i + 1) begin tick; if (pi[3] || pi[11]) nhi = nhi + 1; end
            expect("PM3 filter: short high spike rejected", {k[7:0], nhi[7:0]}, {k[7:0], 8'd0});
        end
        uio_in[3] = 1'b1; tick; tick; tick; uio_in[3] = 1'b0;   // a 3-clock pulse passes
        tick;
        expect("PM3 filter: 3-clock pulse not yet out after 4 clocks", pi[3], 1'b0);
        tick;
        expect("PM3 filter: 3-clock pulse out after 5 clocks", pi[3], 1'b1);
        tick; tick;
        expect("PM3 filter: 3-clock pulse is 3 clocks long (still 1)", pi[3], 1'b1);
        tick;
        expect("PM3 filter: 3-clock pulse ends", pi[3], 1'b0);
        uio_in[3] = 1'b1; repeat (8) tick;
        expect("PM3 filter: steady high", pi[3], 1'b1);
        for (k = 1; k <= 2; k = k + 1) begin                    // 1- and 2-clock low glitches are rejected
            uio_in[3] = 1'b0; repeat (k) tick; uio_in[3] = 1'b1;
            nhi = 0;
            for (i = 0; i < 10; i = i + 1) begin tick; if (!pi[3]) nhi = nhi + 1; end
            expect("PM3 filter: short low glitch rejected", {k[7:0], nhi[7:0]}, {k[7:0], 8'd0});
        end
        uio_in[3] = 1'b0; repeat (8) tick;
        pwr(6'h20, 32'h00003FFF);
        cmp_model("PM3");

        // ---- PM4 in_sel: every engine input can take each of the 24 pool sources; 24..31 give 0 ----
        for (i = 0; i < 4; i = i + 1) begin
            for (s = 0; s < 32; s = s + 1) begin
                w = {4{5'd14}};
                w[i * 5 +: 5] = s;
                pwr(5'h00, {12'd0, w}); pwr(5'h01, {12'd0, w}); pwr(5'h02, {12'd0, w});
                for (inv = 0; inv < 2; inv = inv + 1) begin
                    set_pool(s, inv); tick; tick; tick;
                    ex = 12'd0;
                    for (e = 0; e < 3; e = e + 1) ex[e * 4 + i] = exp_pool(s, inv);
                    expect("PM4 in_sel field/source/inv -> e_s", {i[3:0], s[7:0], inv[3:0], e_s},
                           {i[3:0], s[7:0], inv[3:0], ex});
                end
            end
        end
        cmp_model("PM4");

        // ---- PM5 out_sel: every pad can take each of the 22 sources; 22..31 give 0 ----
        uio_in = 8'd0; pin_in = 6'd0;
        for (p = 0; p < 14; p = p + 1) begin
            for (s = 0; s < 32; s = s + 1) begin
                if (p < 8) pwr(5'h10 + p, s | (1 << 5));            // oe_mode 1 (always drive), push-pull
                else       pwr(5'h10 + p, s | (1 << 6));            // uo_en 1
                for (inv = 0; inv < 2; inv = inv + 1) begin
                    set_src(s, inv); tick;
                    if (p < 8) o = uio_out[p]; else o = pin_out[p - 8];
                    expect("PM5 pad/out_sel/inv -> output", {p[7:0], s[7:0], inv[3:0], 3'd0, o},
                           {p[7:0], s[7:0], inv[3:0], 3'd0, exp_src(s, inv)});
                    if (p < 8) expect("PM5 oe_mode 1 drives", uio_oe[p], 1'b1);
                end
            end
            pwr(5'h10 + p, 32'd0);
        end
        cmp_model("PM5");

        // ---- PM6 oe_mode: 0 off, 1 on, 2 engine poe of the selected signal (non-engine source: off), 3 bo[4 + p%4] ----
        for (p = 0; p < 8; p = p + 1) begin
            poe_d = 12'hFFF; poe = 12'hFFF; bo = 8'hFF;
            pwr(5'h10 + p, 32'd0 | (0 << 5)); tick;
            expect("PM6 oe_mode 0 is off", uio_oe[p], 1'b0);
            pwr(5'h10 + p, 32'd0 | (1 << 5)); poe_d = 12'd0; poe = 12'd0; bo = 8'd0; tick;
            expect("PM6 oe_mode 1 is on", uio_oe[p], 1'b1);
            for (s = 0; s < 12; s = s + 1) begin
                pwr(5'h10 + p, s | (2 << 5));
                for (inv = 0; inv < 2; inv = inv + 1) begin
                    if (FAST) begin poe_d = (12'd1 << s) ^ {12{inv[0]}}; poe = ~poe_d; end
                    else      begin poe = (12'd1 << s) ^ {12{inv[0]}};   poe_d = ~poe; end
                    tick;
                    expect("PM6 oe_mode 2 follows the selected engine poe", {p[7:0], s[7:0], inv[3:0], 3'd0, uio_oe[p]},
                           {p[7:0], s[7:0], inv[3:0], 3'd0, !inv[0]});
                end
            end
            poe_d = 12'hFFF; poe = 12'hFFF; bo = 8'hFF;
            for (s = 12; s < 32; s = s + 1) begin
                pwr(5'h10 + p, s | (2 << 5)); tick;
                expect("PM6 oe_mode 2 with a non-engine source is off (decision)", {p[7:0], s[7:0], 3'd0, uio_oe[p]},
                       {p[7:0], s[7:0], 3'd0, 1'b0});
            end
            pwr(5'h10 + p, 32'd0 | (3 << 5));
            bo = 8'd1 << (4 + (p & 3)); tick;
            expect("PM6 oe_mode 3 follows bo[4 + p%4] (1)", uio_oe[p], 1'b1);
            bo = ~(8'd1 << (4 + (p & 3))); tick;
            expect("PM6 oe_mode 3 follows bo[4 + p%4] (0)", uio_oe[p], 1'b0);
            pwr(5'h10 + p, 32'd0);
        end
        cmp_model("PM6");

        // ---- PM7 open drain: data is never driven high, at any instant, through data / oe_mode / cfg_od changes ----
        nhi = 0; nod = 0;
        for (p = 0; p < 8; p = p + 1) begin
            pwr(5'h10 + p, 32'd0 | (1 << 5));                       // push-pull, always drive, source E0 bit 0
            pout_d = 12'h001; pout = 12'h001; tick;
            if (uio_out[p] && uio_oe[p]) nhi = nhi + 1;              // non-vacuity: push-pull does drive high
            pwr(5'h10 + p, 32'd0 | (1 << 5) | (1 << 7));            // open drain
            for (i = 0; i < 24; i = i + 1) begin
                r = $random;
                v = r[0];
                pout_d[0] = v; pout[0] = v; poe_d[0] = r[1]; poe[0] = r[1]; bo = {8{r[2]}};
                if (i == 8)  begin w_next = 1'b1; a_next = 5'h10 + p; d_next = (2 << 5) | (1 << 7); end
                if (i == 16) begin w_next = 1'b1; a_next = 5'h10 + p; d_next = (3 << 5) | (1 << 7); end
                #5 clk = 1'b1; #1;
                if (uio_out[p] || (uio_out[p] && uio_oe[p])) nod = nod + 1;
                #3; if (uio_out[p]) nod = nod + 1;
                #1 clk = 1'b0; #1;
                w_next = 1'b0;
                if (uio_out[p]) nod = nod + 1;
                if (i < 8) expect("PM7 open drain with oe_mode 1: oe = !data", uio_oe[p], !v);
            end
            pwr(5'h10 + p, 32'd0);
        end
        expect("PM7 push-pull drove high on all 8 pads (non-vacuity)", nhi, 8);
        expect("PM7 open drain never drove uio_out high", nod, 0);
        cmp_model("PM7");

        // ---- PM8 uo_en gates the dedicated outputs ----
        pwr(5'h18, 21 | (0 << 6)); tick;
        expect("PM8 uo_en 0: output 0 with source constant 1", pin_out[0], 1'b0);
        pwr(5'h18, 21 | (1 << 6)); tick;
        expect("PM8 uo_en 1: output 1", pin_out[0], 1'b1);
        pwr(5'h18, 32'd0);
        cmp_model("PM8");

        // ---- PM9 random inputs and random configuration writes against the model; open-drain invariant ----
        nod = 0;
        for (i = 0; i < 6000; i = i + 1) begin
            r = $random;
            uio_in = uio_in ^ ($random & $random);                  // each pad bit flips with probability 1/4
            pin_in = pin_in ^ ($random & $random);
            pout_d = $random; poe_d = $random; pout = $random; poe = $random; bo = $random;
            w_next = (r[13:11] == 3'd0);
            k = r[20:16];
            if (k < 3) a_next = k; else if (k < 30) a_next = 5'h10 + (k % 14); else a_next = 5'h03 + 5'h1B * (k & 1);
            if (r[9:0] == 10'd0) begin w_next = 1'b1; a_next = 6'h20; end   // the bypass word
            if (r[9:5] == 5'd1) begin w_next = 1'b1; a_next = 6'h21 + (r[20:16] % 31); end   // 0x21..0x3F: no word there, nothing may change
            d_next = $random;
            if (r[23:21] != 3'd0) d_next[4:0] = d_next[4:0] % 22;  // mostly valid sources
            tick;
            cmp_model("PM9");
            if ((uio_out & uio_oe & m_od_used) != 8'd0) nod = nod + 1;
        end
        w_next = 1'b0;
        expect("PM9 open drain invariant: no pad with cfg_od set drove high", nod, 0);

        // ---- PM10 reset values of the synchroniser (s1, s2) and the filter (reset 0), pads held high: pi is 0
        //      during reset and after the first clock, 1 after the second (bypass); with the filter, 0 until the fifth ----
        uio_in = 8'hFF; pin_in = 6'h3F;
        #1 rst_n = 1'b0; #1;
        expect("PM10 bypass: pi 0 at reset, pads high", pi, 14'h0000);
        repeat (3) tick;
        expect("PM10 bypass: pi 0 during reset with the clock running", pi, 14'h0000);
        #2 rst_n = 1'b1; #2;
        tick; expect("PM10 bypass: pi 0 after the first clock", pi, 14'h0000);
        tick; expect("PM10 bypass: pi 1 after the second clock", pi, 14'h3FFF);
        #1 rst_n = 1'b0; #1;
        expect("PM10 filter: pi 0 at reset, pads high", pi, 14'h0000);
        repeat (3) tick;
        expect("PM10 filter: pi 0 during reset with the clock running", pi, 14'h0000);
        #2 rst_n = 1'b1; #2;
        // the filter can be switched on at the earliest by the first write after the sweep clock: the word is stored at clock 3
        // (the clear sweep leaves every input bypassing the filter until then). From there the filter state is its reset state:
        // pi is 0 at clocks 3 and 4 and 1 after the fifth clock.
        tick;                                                   // clock 1: the sweep
        pwr(6'h20, 32'h00000000);                               // clocks 2 and 3
        expect("PM10 filter: pi 0 at clock 3 (filter reset state)", pi, 14'h0000);
        tick; expect("PM10 filter: pi 0 at clock 4", pi, 14'h0000);
        tick; expect("PM10 filter: pi 1 after the fifth clock", pi, 14'h3FFF);

        if (errors == 0) $display("RESULT: PASS (0 errors, %0d checks)", nchk);
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
