`default_nettype none
// ce_slotsram: the slot table of ONE engine in a SHARED SRAM macro (RM_IHPSG13_1P_256x32_c2_bm_bist), with the registers
// an SRAM needs. It replaces a flip-flop slot array; the core (ce_core) exports four signals for it.
//
// Two parameters:
//   LK = 1  the 16 x 38 cache of reaction-row target words AND the prefetch word nxt_q are latch words (ce_wcfg, LAT = 1): one clock
//           gate per 32-bit low word and per 6-bit high word (the two halves are written in different clocks), data registered once
//           (wq_lo, wq_hi, 38 flip-flops shared by all words). A word is written in the clock after the macro data is captured, as the
//           flip-flop version captures it: the visible timing of every word is the same (a flip-flop shows the data in the cycle after
//           the capture edge, a latch shows it from the start of the same cycle), so MINSLOT and the whole slot rule do not change.
//           No reset and no clear: a row is read only after the scan has filled it (the host waits for busy = 0).
//   AW = 8  macro address width (256x32); AW = 9: 512x32 (N = 4): low words at {0, EN, n}, next fields at {1, EN, 00, n[5:2]}.
//   SL = 48 (AW = 8, up to 4 engines): only slots 0..47 of an engine exist; the packed next fields of slots 0..47 (12 words) sit in
//           the engine's own 64-word block at {EN, 11, n[5:2]} (words 48..59 of the block), so 4 engines fit one 256x32 (240 of 256 words).
//           Slots 48..63 must not be used (their low words would overwrite the packed words). SL = 64: as before.
//
// MACRO LAYOUT (256 words x 32 bits, shared by up to 3 engines; engine number EN = 0..2)
//   low 32 bits of slot n      word {EN[1:0], n[5:0]}                 (A[7:6] = EN)       3 x 64 = 192 words
//   high 6 bits (next field)   word {2'b11, EN[1:0], n[5:2]}, group n[1:0] = bits [6g+5:6g]  (4 slots per word,
//                              written with the bit mask A_BM, no read-modify-write)       3 x 16 = 48 words
//   words used 240 of 256; bits used 3 x 64 x 38 = 7,296 of 8,192.
//
// REGISTERS (SA = 6, slot word = 38 bits)
//   cur_q    38  the word of the current slot. The core reads it as slot_word. Loaded in the clock in which the slot changes,
//                from nxt_q (default transition) or from the cache (a reaction row fired): same timing as the array.
//   nxt_q    38  the prefetched word of the default next slot (the next field of cur_q). Filled by two macro reads.
//   cache_q 608  16 x 38: the word of the target slot of each reaction row. Filled by a background scan (two reads per row).
//   address register jn 6 (+ jr 4, jt 2, st 3) of the job in flight; control flags pfp, scn, wpend, stale; scan pointer sp 5.
//   All in flip-flops with a load enable (67.13 um^2 per bit); latches would be smaller and need the latch recipe.
//
// WHAT THE CORE SEES: nothing changes while a slot lasts at least MINSLOT clocks (see below). There is no stall input.
//   A slot change (rhit or etrans) at edge t loads cur_q at t and starts a prefetch of the next default word: start (t+1),
//   lo read granted (t+2), lo captured (t+3), hi read granted (t+4), hi captured (t+5). A default transition may therefore
//   come at edge t+6 at the earliest: MINSLOT = 6 clocks when the port is free (measured in simulation). The port is shared:
//   writes and prefetches beat scan reads; among equal classes the lower engine number wins, so with N engines changing slot
//   in the same clock the last one waits up to 2 (N-1) more clocks [ESTIMATE, not measured].
//   Departures from the array engine: (1) a slot shorter than MINSLOT can hand over a stale word; (2) table words are loaded
//   while the engine is held (c_run = 0), the host waits for busy = 0 before it writes c_run; (3) the host keeps the command
//   register still for 8 clocks after a commit that writes a slot word (the write request reads cfg_addr and cfg_wdata until
//   the macro port grants it).
// Run input (so that the current-word scan restarts at slot 0):
//   c_scan_tgt, o_scan_row  the scan of the 16 row targets reads one row per job: o_scan_row is the row, c_scan_tgt its target
//           field, answered by the row-target selector of ce_core. The core uses that selector for its own row hits only while
//           c_run = 1 and answers the scan only while c_run = 0, so the scan must run while the engine is held: the host waits
//           for busy = 0 before it sets run (rule (2) above); a bridge restart sequence keeps run low until busy = 0.
//   c_run   the engine's run bit, as ce_core gets it. The core goes to slot 0 when it is stopped (c_run falls),
//           without a row hit or a default transition, so this module would keep the old slot's word in cur_q. Now the
//           clock in which c_run falls restarts the scan exactly as a slot write does: cur_q is read again from the core's
//           slot (0), then the prefetch word and the 16 row targets. busy is 1 until that is done; the host waits for
//           busy = 0 before it sets run again. With c_run tied to 1 the module behaves exactly as before.
//           Sequenced soft reset: gp_cfg_bridge drops c_run first, pulses soft_rst on clock 2,
//           and holds c_run low for >= 4 clocks and until busy = 0; any in-flight A6 lookup (lk_rq/lk_wt) aborts
//           cleanly when !c_run so stale lookup data never overwrites tx_sr after soft_rst.
module ce_slotsram #(
    parameter EN = 0,
    parameter LK = 0,
    parameter AW = 8,
    parameter SL = 64,
    parameter A6 = 0
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         c_run,
    // core side (ce_core ports)
    input  wire         c_rhit,
    input  wire         c_etrans,
    input  wire [3:0]   c_ridx,
    input  wire [5:0]   c_slot,
    input  wire [5:0]   c_scan_tgt,   // target field of the row o_scan_row, answered by the core's row-target selector
    output wire [3:0]   o_scan_row,   // the row whose target the scan reads now (the core answers only while c_run = 0)
    output wire [37:0]  c_word,
    // host configuration port, same address map as ce_slotmem and the core
    input  wire         cfg_we,
    input  wire [9:0]   cfg_addr,
    input  wire [31:0]  cfg_wdata,
    // request to the shared macro port (ce_sramarb)
    output wire         rq_hi,
    output wire         rq_lo,
    output reg          rq_we,
    output reg  [AW-1:0] rq_addr,
    output reg  [31:0]  rq_din,
    output reg  [31:0]  rq_bm,
    input  wire         rq_gnt,
    input  wire [31:0]  m_dout,
    output wire         busy,
    // A6: table lookup (tied off when A6 = 0)
    input  wire         c_tlu,
    input  wire [7:0]   c_tlu_addr,
    output wire         t_vld,
    output wire [31:0]  t_word
);

    localparam [2:0] S_IDLE = 3'd0;
    localparam [2:0] S_RLO  = 3'd1;
    localparam [2:0] S_WLO  = 3'd2;
    localparam [2:0] S_RHI  = 3'd3;
    localparam [2:0] S_WHI  = 3'd4;
    localparam [1:0] J_CUR  = 2'd0;
    localparam [1:0] J_NXT  = 2'd1;
    localparam [1:0] J_ROW  = 2'd2;
    localparam [1:0] ENG    = EN;

    reg [2:0]  st;
    reg [1:0]  jt;
    reg [3:0]  jr;
    reg [5:0]  jn;
    reg        pfp;
    reg        scn;
    reg        wpend;
    reg        stale;
    reg [4:0]  sp;
    reg [37:0] cur_q;

    assign c_word = cur_q;

    wire [37:0] nxt_q;
    wire [607:0] cache_q;

    // ---------------------------------------------------------------- host side: slot and row writes
    wire wr_lo   = cfg_we && (cfg_addr[9:6] == 4'h0);      // 0x000 .. 0x03F
    wire wr_hi   = cfg_we && (cfg_addr[9:6] == 4'h4);      // 0x100 .. 0x13F
    wire wr_row  = cfg_we && (cfg_addr[9:4] == 6'h23);     // 0x230 .. 0x23F (reaction rows: the targets change)
    wire wr_raw  = (A6 != 0) && cfg_we && (cfg_addr[9:8] == 2'b11);   // 0x300 .. 0x3FF: raw macro word (A6)
    reg  run_q;                                   // c_run one clock ago: finds the clock in which the engine is stopped
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run_q <= 1'b0;
        end else begin
            run_q <= c_run;
        end
    end
    wire resync  = run_q && !c_run;               // the core is going to slot 0 without a slot change strobe
    wire restart = wr_lo || wr_hi || wr_row || resync;      // a raw write (A6) does not restart the scan: the host rewrites a slot word after raw-writing slot words

    wire sch      = c_rhit || c_etrans;
    wire idle     = (st == S_IDLE);
    wire reqing   = (st == S_RLO) || (st == S_RHI);
    wire cap_lo   = (st == S_WLO);
    wire cap_hi   = (st == S_WHI);
    // A6 lookup: registered request, one read, answer in the clock after the grant
    reg        lk_rq;
    reg [7:0]  lk_a;
    reg        lk_wt;
    wire       lk_act = (A6 != 0) && c_run && lk_rq && !wpend;
    wire       lk_gnt = lk_act && rq_gnt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lk_rq <= 1'b0;
            lk_a  <= 8'd0;
            lk_wt <= 1'b0;
        end else begin
            if (A6 != 0) begin
                if (!c_run) begin
                    lk_rq <= 1'b0;
                    lk_wt <= 1'b0;
                end else begin
                    if (c_tlu) begin
                        lk_rq <= 1'b1;
                        lk_a  <= c_tlu_addr;
                    end else begin
                        if (lk_gnt) begin
                            lk_rq <= 1'b0;
                        end
                    end
                    lk_wt <= lk_gnt;
                end
            end
        end
    end
    assign t_vld  = lk_wt;
    assign t_word = m_dout;

    wire job_gnt  = rq_gnt && !wpend && reqing && !lk_act;
    wire wr_gnt   = rq_gnt && wpend;
    wire start_ok = idle && !wpend;

    assign rq_hi = wpend || lk_act || (reqing && (jt == J_NXT));
    assign rq_lo = !wpend && !lk_act && reqing && (jt != J_NXT);
    assign busy  = scn || pfp || wpend || !idle || ((A6 != 0) && (lk_rq || lk_wt));

    // ---------------------------------------------------------------- macro request: address, data, mask
    // address map: AW = 8 (256x32): low word {EN, n}, packed next fields {11, EN, n[5:2]}; AW = 9 (512x32): {0, EN, n}, {1, EN, 00, n[5:2]}
    wire [5:0] a_n6 = wpend ? cfg_addr[5:0] : jn;
    wire [3:0] a_n4 = a_n6[5:2];
    /* verilator lint_off UNUSEDSIGNAL */   // bit 8 is used only with AW = 9
    wire [8:0] a_lo = {1'b0, ENG, a_n6};
    wire [8:0] a_hi;
    /* verilator lint_on UNUSEDSIGNAL */
    generate
        if (AW == 8 && SL == 48) begin : g_a8s
            assign a_hi = {1'b0, ENG, 2'b11, a_n4};
        end else if (AW == 8) begin : g_a8
            assign a_hi = {1'b0, 2'b11, ENG, a_n4};
        end else begin : g_a9
            assign a_hi = {1'b1, ENG, 2'b00, a_n4};
        end
    endgenerate
    always @* begin
        rq_we   = wpend;
        rq_addr = a_lo[AW-1:0];
        rq_din  = 32'd0;
        rq_bm   = 32'd0;
        if (wpend) begin
            if ((A6 != 0) && (cfg_addr[9:8] == 2'b11)) begin
                rq_addr = cfg_addr[7:0];
                rq_din  = cfg_wdata;
                rq_bm   = 32'hFFFFFFFF;
            end else if (cfg_addr[8]) begin
                rq_addr = a_hi[AW-1:0];
                rq_din  = {8'd0, cfg_wdata[5:0], cfg_wdata[5:0], cfg_wdata[5:0], cfg_wdata[5:0]};
                case (cfg_addr[1:0])
                    2'd0:    rq_bm = 32'h0000003F;
                    2'd1:    rq_bm = 32'h00000FC0;
                    2'd2:    rq_bm = 32'h0003F000;
                    default: rq_bm = 32'h00FC0000;
                endcase
            end else begin
                rq_din  = cfg_wdata;
                rq_bm   = 32'hFFFFFFFF;
            end
        end else begin
            if (lk_act) begin
                rq_addr = lk_a;
            end else if (st == S_RHI) begin
                rq_addr = a_hi[AW-1:0];
            end
        end
    end

    // ---------------------------------------------------------------- read data capture
    reg [5:0] hi6;
    always @* begin
        case (jn[1:0])
            2'd0:    hi6 = m_dout[5:0];
            2'd1:    hi6 = m_dout[11:6];
            2'd2:    hi6 = m_dout[17:12];
            default: hi6 = m_dout[23:18];
        endcase
    end

    // Registered write data of the latch words (LK = 1): the macro data (lo 32 bits, and the 6 bits of the high group already
    // selected by jn[1:0]) is registered once per clock; every latch word takes its data from these 38 flip-flops.
    wire [31:0] wq_lo;
    wire [5:0]  wq_hi;
    generate
        if (LK != 0) begin : g_wq
            reg [31:0] wl;
            reg [5:0]  wh;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    wl <= 32'd0;
                    wh <= 6'd0;
                end else begin
                    wl <= m_dout;
                    wh <= hi6;
                end
            end
            assign wq_lo = wl;
            assign wq_hi = wh;
        end else begin : g_nowq
            assign wq_lo = 32'd0;
            assign wq_hi = 6'd0;
        end
    endgenerate

    // nxt_q and the cache rows are write-enabled words: flip-flop + load mux (LK = 0) or latches behind a clock gate (LK = 1)
    ce_wcfg #(.W(32), .LAT(LK)) u_nxt_lo (.clk(clk), .rst_n(rst_n), .we(cap_lo && (jt == J_NXT)), .clr(1'b0),
                                          .d(m_dout), .dq(wq_lo), .q(nxt_q[31:0]));
    ce_wcfg #(.W(6),  .LAT(LK)) u_nxt_hi (.clk(clk), .rst_n(rst_n), .we(cap_hi && (jt == J_NXT)), .clr(1'b0),
                                          .d(hi6),    .dq(wq_hi), .q(nxt_q[37:32]));

    genvar gr;
    generate
        for (gr = 0; gr < 16; gr = gr + 1) begin : g_cache
            localparam [3:0] RN = gr;
            ce_wcfg #(.W(32), .LAT(LK)) u_lo (.clk(clk), .rst_n(rst_n), .we(cap_lo && (jt == J_ROW) && (jr == RN)), .clr(1'b0),
                                              .d(m_dout), .dq(wq_lo), .q(cache_q[gr*38 +: 32]));
            ce_wcfg #(.W(6),  .LAT(LK)) u_hi (.clk(clk), .rst_n(rst_n), .we(cap_hi && (jt == J_ROW) && (jr == RN)), .clr(1'b0),
                                              .d(hi6),    .dq(wq_hi), .q(cache_q[gr*38 + 32 +: 6]));
        end
    endgenerate

    // 16:1 read of the cache by the row index (explicit case: a variable part select of 608 bits synthesises as a shifter)
    reg [37:0] cache_sel;
    always @* begin
        case (c_ridx)
        4'd0:  cache_sel = cache_q[0 +: 38];
        4'd1:  cache_sel = cache_q[38 +: 38];
        4'd2:  cache_sel = cache_q[76 +: 38];
        4'd3:  cache_sel = cache_q[114 +: 38];
        4'd4:  cache_sel = cache_q[152 +: 38];
        4'd5:  cache_sel = cache_q[190 +: 38];
        4'd6:  cache_sel = cache_q[228 +: 38];
        4'd7:  cache_sel = cache_q[266 +: 38];
        4'd8:  cache_sel = cache_q[304 +: 38];
        4'd9:  cache_sel = cache_q[342 +: 38];
        4'd10:  cache_sel = cache_q[380 +: 38];
        4'd11:  cache_sel = cache_q[418 +: 38];
        4'd12:  cache_sel = cache_q[456 +: 38];
        4'd13:  cache_sel = cache_q[494 +: 38];
        4'd14:  cache_sel = cache_q[532 +: 38];
        4'd15:  cache_sel = cache_q[570 +: 38];
            default: cache_sel = 38'd0;
        endcase
    end

    // ---------------------------------------------------------------- current word register
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur_q <= 38'd0;
        end else begin
            if (cap_lo && (jt == J_CUR)) begin
                cur_q[31:0] <= m_dout;
            end
            if (cap_hi && (jt == J_CUR)) begin
                cur_q[37:32] <= hi6;
            end
            if (c_rhit) begin
                cur_q <= cache_sel;
            end else begin
                if (c_etrans) begin
                    cur_q <= nxt_q;
                end
            end
        end
    end

    // ---------------------------------------------------------------- job sequencer
    wire [3:0] spr = sp[3:0] - 4'd1;     // row of the scan pointer (sp = 1 .. 16)
    assign o_scan_row = spr;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st    <= S_IDLE;
            jt    <= J_CUR;
            jr    <= 4'd0;
            jn    <= 6'd0;
            pfp   <= 1'b0;
            scn   <= 1'b0;
            wpend <= 1'b0;
            stale <= 1'b0;
            sp    <= 5'd0;
        end else begin
            // host write request
            if (wr_lo || wr_hi || wr_raw) begin
                wpend <= 1'b1;
            end else begin
                if (wr_gnt) begin
                    wpend <= 1'b0;
                end
            end
            // scan: any slot or row write starts it again; a job that was in flight when the write came belongs to the
            // old table: its completion must not move the scan pointer (stale)
            if (restart) begin
                scn   <= 1'b1;
                sp    <= 5'd0;
                stale <= 1'b1;
            end else begin
                if (start_ok && (pfp || scn)) begin
                    stale <= 1'b0;
                end
                if (!stale) begin
                    if (cap_hi && (jt == J_CUR)) begin
                        sp <= 5'd1;
                    end
                    if (cap_hi && (jt == J_ROW)) begin
                        if (jr == 4'd15) begin
                            scn <= 1'b0;
                        end else begin
                            sp <= sp + 5'd1;
                        end
                    end
                end
            end
            // prefetch request: a slot change, or the current word was just (re)loaded by the scan
            if (sch || (cap_hi && (jt == J_CUR))) begin
                pfp <= 1'b1;
            end else begin
                if (start_ok && pfp) begin
                    pfp <= 1'b0;
                end
            end
            // read sequence: request lo, capture lo, request hi, capture hi
            case (st)
                S_IDLE: begin
                    if (start_ok) begin
                        if (pfp) begin
                            jt <= J_NXT;
                            jn <= cur_q[37:32];
                            st <= S_RLO;
                        end else begin
                            if (scn) begin
                                st <= S_RLO;
                                if (sp == 5'd0) begin
                                    jt <= J_CUR;
                                    jn <= c_slot;
                                end else begin
                                    jt <= J_ROW;
                                    jr <= spr;
                                    jn <= c_scan_tgt;
                                end
                            end
                        end
                    end
                end
                S_RLO: begin
                    if (job_gnt) begin
                        st <= S_WLO;
                    end
                end
                S_WLO: begin
                    st <= S_RHI;
                end
                S_RHI: begin
                    if (job_gnt) begin
                        st <= S_WHI;
                    end
                end
                default: begin
                    st <= S_IDLE;
                end
            endcase
        end
    end

endmodule
`default_nettype wire
