`default_nettype none
// ce_core: one engine of candidate C (time-slice / waveform-table engine), with the five C-plus
// additions of N1 behind parameters A1..A5. Everything except the slot table (ce_slotmem).
//
//
// ----------------------------------------------------------------------------------------------
// WHAT THE ENGINE IS (C's four tables)
//   4 logical signals, each with an input level s[i] (already synchronised), an output pout[i]
//   and an output enable poe[i], both flip-flops that drive the pad directly.
//   slot      one step of a frame (word from ce_slotmem), SA address bits, word = 32 + SA bits:
//               [4:0] ch0  [9:5] ch1  [14:10] ch2  [19:15] ch3   waveform character of signal i
//               [22:20] tset    timing set
//               [25:23] start   start condition: 0 = none (start at once), 1..7 = condition line
//               [30:26] rep     repeat count (extra repetitions)      [31] repmode: 1 = repeat forever
//               [31+SA:32] next default next slot
//   timing set (8): [5:0] period-1 (index of the last slice)  [11:6] E1  [17:12] E2  [23:18] E3
//               [25:24] ps. A slice lasts (pre+1) * {1,4,16,64} clocks (ps = 0..3); pre is global.
//               E0 is slice 0.
//   waveform character (24): [2:0] action at E0, [5:3] at E1, [8:6] at E2, [11:9] at E3.
//               actions: 0 hold, 1 drive 0, 2 drive 1, 3 drive data, 4 drive complement of data,
//               5 release, 6 sample (shift into RX), 7 compare level with data (sets fail)
//   reaction row (16): see the layout below. A row fires when it is enabled, its scope matches the
//               current slot (or any = 1), its condition line equals pol, and (A1) the time window
//               fits. Lowest row index wins. A taken row jumps to its target slot and runs a side
//               action. A row beats the default transition of the same clock.
// ----------------------------------------------------------------------------------------------
// CONDITION LINES ln[]  (reaction rows: 3-bit cond selects ln[7:0]; with A5 a 4-bit cond selects ln[15:0])
//   0 rep_done  one-clock pulse at the last clock of the last repetition of a slot
//   1 bitcnt    RX bit count == threshold         2 fifo_ready (input)      3 match (RX vs match 1)
//   4..7 programmable cells 0..3 (ce_lutcell over the event bus)
//   with A5: 8,9 programmable cells 4,5; 10 residue_eq (LFSR); 11 err_flag (A2); 12 match 2 (A4);
//            13 flag0; 14 fail; 15 peer_in
//   The start field of a slot uses ln[7:1] and code 0 = always.
// EVENT BUS (inputs of the programmable cells): 0..3 level, 4..7 rise, 8..11 fall of s[3:0],
//   12 match, 13 fail, 14 peer_in, 15 run-length hit (base counter; tied 0 with A2)
// SIDE ACTIONS (3 bits): 0 none, 1 push RX word, 2 pull TX word, 3 clear bit counter + run counter +
//   LFSR re-init (+ NRZI history with A2), 4 next slot's repeat count := RX[4:0], 5 raise flag0,
//   6 clear flag0, 7 (A4) re-seed LFSR only
// ----------------------------------------------------------------------------------------------
// Configuration port: cfg_we, cfg_addr[9:0], cfg_wdata[31:0]. Address map:
//   0x000+i slot i low 32 bits     0x100+i slot i high SA bits (ce_slotmem)
//   0x200+i waveform character i (i < 24)       0x220+i timing set i (i < 8)
//   0x230+i reaction row i (i < 16)             0x250+j condition cell j (j < 4, or 6 with A5)
//   0x240 ctrl   [11:0] pre, [12] msb_first
//   0x241 thr    [5:0] bit-count threshold
//   0x242 match1 value  0x243 match1 mask  0x244 match2 value  0x245 match2 mask (A4)
//   0x246 lfsr poly[15:0]  0x247 lfsr init[15:0]  0x248 lfsr residue[15:0]  0x249 lfsr [5:0] width (1..16; above 16 works as 16), [6] msb_first
//   0x24A run-length: base [2:0] limit; A2 [3:0] limit, [4] ones_only
//   0x24B mode: [0] nrzi_en (A2), [1] rx_src (A3: drive-data source is the newest RX bit)
//   0x24C run: [0] 1 = engine runs (0 holds it in slot 0)
//   Reaction row layout (RW = 2*SA + 12 bits): next [SA-1:0], pol [SA], cond [SA+4:SA+1],
//   any [SA+5], scope [2*SA+5:SA+6], action [2*SA+8:2*SA+6], en [2*SA+9], win [2*SA+11:2*SA+10] (A1:
//   0 any time, 1 before E1, 2 from E1 to E2, 3 after E2; "passed" = the E_k event has fired)
// ----------------------------------------------------------------------------------------------
// Run and reset interface of this version:
//   c_run_in   the run bit. It is the chip shell's run_ctrl flip-flop, used directly. The core has no run bit of its own and
//              does not decode address 0x24C. While c_run_in = 0 the sequencer is held at slot 0 (slot, started, pcnt, xcnt, sl,
//              p1, p2 and the pending "repeat count from RX" request are 0); rx_sr, the LFSR, flag0, fail and the pad
//              flip-flops keep their values for readback.
//   soft_rst   synchronous, one clock: every runtime flip-flop of the core goes to its reset value (pads released, shift
//              registers, counters, flags 0), the LFSR is loaded with its init word. Configuration words are not touched.
//              Also cleared: the run counter inside runlen_unit (its clr input; without it the first bits after a soft
//              reset could be dropped as stuff bits of a run from before).
//              Not cleared: the pin history sp (it follows the pins).
//   WEXT = 1   latch words take their data from wdr_in (the shell's staged write data: stable over the high phase of the
//              clock after the write cycle and at its falling edge). The shell holds wdr_in at 0 through the first clock
//              after reset, in which the LCLR sweep opens every word. WEXT = 0: the core registers cfg_wdata itself (as before).
//   FLOP_MV=1  the words in front of the deep match / LFSR cones (match values and masks, LFSR width) are flip-flops.
//   Row enable bits (bit O_EN of each reaction row) are always flip-flops, reset to 0.
//   pout_d, poe_d  the values pout and poe take at the next clock edge (combinational), for the one-flop pad path.
//   o_match2   the match 2 line (condition line 12), for every A5 (dbg_match2 is 0 when A5 = 1). 0 when A4 = 0.
//   o_fail     the fail flip-flop, for the telemetry window.
// ----------------------------------------------------------------------------------------------
module ce_core #(
    parameter SA = 6,
    parameter A1 = 0,
    parameter A2 = 0,
    parameter A3 = 0,
    parameter A4 = 0,
    parameter A5 = 0,
    parameter LF16 = 0,
    parameter LC   = 0,     // 1: configuration words in latches
    parameter LCLR = 1,     // 1: power-on clear sweep of the latch words; 0: run bit and row enables stay flip-flops
    parameter A6 = 0,       // table lookup addition; the row word has one more bit (side action 8)
    parameter WEXT    = 1,  // 1: latch write data comes from wdr_in; 0: registered here from cfg_wdata
    parameter FLOP_MV = 0   // 1: match values, match masks and LFSR width are flip-flop words
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              c_run_in,
    input  wire              soft_rst,
    input  wire [3:0]        s,
    output reg  [3:0]        pout,
    output reg  [3:0]        poe,
    output wire [3:0]        pout_d,
    output wire [3:0]        poe_d,
    output wire [SA-1:0]     slot_addr,
    input  wire [31+SA:0]    slot_word,
    input  wire              cfg_we,
    input  wire [9:0]        cfg_addr,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [31:0]       cfg_wdata,  // read by flip-flop words only (with LC = 1: the row enable bits, and FLOP_MV words)
    input  wire [31:0]       wdr_in,     // read by latch words only (LC = 1 and WEXT = 1)
    input  wire              clr_in,     // the chip's power-on clear (bridge cfg_clr), read only with LC = 1, WEXT = 1 and LCLR = 1
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire              fifo_ready,
    input  wire [31:0]       tx_word,
    input  wire              peer_in,
    output wire              tx_pull,
    output wire              rx_push,
    output wire [31:0]       rx_word,
    output wire              flag0,
    output wire [15:0]       lfsr_val,
    output wire              dbg_match2,
    output wire              o_fail,
    output wire              o_match2,   // match 2 (A4), combinational from rx_sr; the chip top registers it for the bx_block eng bus
    // for the SRAM slot table: which reaction row fired, and (scan port) the row target fields, read one row at a time
    output wire              o_rhit,
    output wire              o_etrans,
    output wire [3:0]        o_ridx,
    input  wire [3:0]        i_scan_row, // the slot table's background scan asks for the target of this row (used only while stopped)
    output wire [SA-1:0]     o_scan_tgt, // the target field of row i_scan_row, from the row-target selector of the core (valid while stopped)
    output wire [SA-1:0]     o_slot_nxt, // exact next-cycle value of slot register (drives ce_slotlat directly)
    // A6: table lookup request to the slot table's macro port (tied off when A6 = 0)
    output wire              o_tlu,
    output wire [7:0]        o_tlu_addr,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire              tlu_vld,    // unused when A6 = 0
    input  wire [31:0]       tlu_word    // unused when A6 = 0
    /* verilator lint_on UNUSEDSIGNAL */
);

    // Signals that only some parameter settings read (configuration decode, base run counter, cell outputs) are
    // reported as unused by the linter in the settings that do not read them. That is not a defect.
    /* verilator lint_off UNUSEDSIGNAL */
    localparam NPROG = 4 + 2 * A5;
    localparam RW    = 2 * SA + 12 + A6;
    localparam O_POL = SA;
    localparam O_CND = SA + 1;
    localparam O_ANY = SA + 5;
    localparam O_SCP = SA + 6;
    localparam O_ACT = 2 * SA + 6;
    localparam O_EN  = 2 * SA + 9;
    localparam O_WIN = 2 * SA + 10;
    localparam O_A3  = (A6 != 0) ? (2 * SA + 12) : 0;

    // ---------------------------------------------------------------- configuration storage
    // LC = 0: every configuration word is a flip-flop word (ce_wreg: flip-flop + load multiplexer), as in the original.
    // LC = 1: every word is a latch word behind its own clock gate (ce_wcfg -> ce_lgate + ce_lword; a reaction row, whose enable bit is a
    //   flip-flop, has one gate for its two latch parts). The write data is registered
    //   ONCE for all words (wdr) at the clock edge that ends the write cycle, so a word shows its new value in the cycle after
    //   the write, as with flip-flops (nothing in the engine, the host protocol or the slot rule changes).
    //   Latches have no reset. LCLR = 1: every gate is open in the first clock after reset while wdr = 0, so each word reads 0
    //   after reset exactly as the flip-flop version does (cost: one flip-flop, an OR per gate, an AND per data bit).
    //   LCLR = 0: no clear; the run bit and the 16 row-enable bits stay flip-flops (reset to 0), every other word is undefined
    //   until the host writes it.
    // WEXT = 1 takes the latch data from the port wdr_in and the clear sweep from the port clr_in (the shell's one nclr flip-flop).
    localparam MVLAT = (FLOP_MV != 0) ? 0 : LC;

    wire [31:0] wd_q;
    wire        cfg_clr;
    generate
        if ((LC != 0) && (WEXT != 0)) begin : g_front_ext
            assign wd_q = wdr_in;
            if (LCLR != 0) begin : g_c
                assign cfg_clr = clr_in;
            end else begin : g_nc
                assign cfg_clr = 1'b0;
            end
        end else if (LC != 0) begin : g_front
            reg [31:0] wdr;
            reg        nclr;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    wdr  <= 32'd0;
                    nclr <= 1'b0;
                end else begin
                    nclr <= 1'b1;
                    if (nclr || (LCLR == 0)) begin
                        wdr <= cfg_wdata;
                    end else begin
                        wdr <= 32'd0;
                    end
                end
            end
            assign wd_q = wdr;
            if (LCLR != 0) begin : g_c
                assign cfg_clr = !nclr;
            end else begin : g_nc
                assign cfg_clr = 1'b0;
            end
        end else begin : g_nofront
            assign wd_q    = 32'd0;
            assign cfg_clr = 1'b0;
        end
    endgenerate

    wire [24*12-1:0] chr_flat;
    wire [8*26-1:0]  ts_flat;
    wire [16*RW-1:0] row_flat;
    wire [32*NPROG-1:0] cell_flat;

    genvar gi;
    generate
        for (gi = 0; gi < 24; gi = gi + 1) begin : g_chr
            localparam [9:0] AD = 10'h200 + gi;
            ce_wcfg #(.W(12), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == AD)), .clr(cfg_clr),
                                           .d(cfg_wdata[11:0]), .dq(wd_q[11:0]), .q(chr_flat[gi*12 +: 12]));
        end
        for (gi = 0; gi < 8; gi = gi + 1) begin : g_ts
            localparam [9:0] AD = 10'h220 + gi;
            ce_wcfg #(.W(26), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == AD)), .clr(cfg_clr),
                                           .d(cfg_wdata[25:0]), .dq(wd_q[25:0]), .q(ts_flat[gi*26 +: 26]));
        end
        for (gi = 0; gi < 16; gi = gi + 1) begin : g_row
            localparam [9:0] AD = 10'h230 + gi;
            if (LC == 0) begin : g_w
                ce_wcfg #(.W(RW), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == AD)), .clr(cfg_clr),
                                               .d(cfg_wdata[RW-1:0]), .dq(wd_q[RW-1:0]), .q(row_flat[gi*RW +: RW]));
            end else begin : g_s
                // the enable bit of the row (bit O_EN) is a flip-flop (reset 0, loaded from cfg_wdata), the rest of the row is latches:
                // the two latch parts (below and above the enable bit) share ONE clock gate
                wire gclk;
                ce_lgate ug (.clk(clk), .en((cfg_we && (cfg_addr == AD)) | cfg_clr), .gclk(gclk));
                ce_lword #(.W(O_EN)) ul (.g(gclk), .d(wd_q[O_EN-1:0]), .q(row_flat[gi*RW +: O_EN]));
                ce_wcfg #(.W(1), .LAT(0)) ue (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == AD)), .clr(cfg_clr),
                                              .d(cfg_wdata[O_EN]), .dq(wd_q[O_EN]), .q(row_flat[gi*RW + O_EN]));
                ce_lword #(.W(RW-O_EN-1)) uh (.g(gclk), .d(wd_q[RW-1:O_EN+1]), .q(row_flat[gi*RW + O_EN + 1 +: RW-O_EN-1]));
            end
        end
        for (gi = 0; gi < NPROG; gi = gi + 1) begin : g_cell
            localparam [9:0] AD = 10'h250 + gi;
            ce_wcfg #(.W(32), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(cfg_we && (cfg_addr == AD)), .clr(cfg_clr),
                                           .d(cfg_wdata), .dq(wd_q), .q(cell_flat[gi*32 +: 32]));
        end
    endgenerate

    wire [11:0] c_pre;
    wire        c_msb;
    wire [5:0]  c_thr;
    wire [31:0] c_mv1, c_mm1;
    wire [15:0] c_poly, c_init, c_res;
    wire [5:0]  c_lwid;
    wire        c_lmsb;
    wire        c_run;
    wire [2:0]  c_rl3;

    wire we_ctrl = cfg_we && (cfg_addr == 10'h240);
    wire we_thr  = cfg_we && (cfg_addr == 10'h241);
    wire we_mv1  = cfg_we && (cfg_addr == 10'h242);
    wire we_mm1  = cfg_we && (cfg_addr == 10'h243);
    wire we_mv2  = cfg_we && (cfg_addr == 10'h244);
    wire we_mm2  = cfg_we && (cfg_addr == 10'h245);
    wire we_poly = cfg_we && (cfg_addr == 10'h246);
    wire we_init = cfg_we && (cfg_addr == 10'h247);
    wire we_res  = cfg_we && (cfg_addr == 10'h248);
    wire we_lwid = cfg_we && (cfg_addr == 10'h249);
    wire we_rlim = cfg_we && (cfg_addr == 10'h24A);
    wire we_mode = cfg_we && (cfg_addr == 10'h24B);
    wire we_tbase = cfg_we && (cfg_addr == 10'h24D);

    ce_wcfg #(.W(13), .LAT(LC)) u_ctrl (.clk(clk), .rst_n(rst_n), .we(we_ctrl), .clr(cfg_clr), .d(cfg_wdata[12:0]), .dq(wd_q[12:0]), .q({c_msb, c_pre}));
    ce_wcfg #(.W(6),  .LAT(LC)) u_thr  (.clk(clk), .rst_n(rst_n), .we(we_thr),  .clr(cfg_clr), .d(cfg_wdata[5:0]),  .dq(wd_q[5:0]),  .q(c_thr));
    ce_wcfg #(.W(32), .LAT(MVLAT)) u_mv1  (.clk(clk), .rst_n(rst_n), .we(we_mv1),  .clr(cfg_clr), .d(cfg_wdata),       .dq(wd_q),       .q(c_mv1));
    ce_wcfg #(.W(32), .LAT(MVLAT)) u_mm1  (.clk(clk), .rst_n(rst_n), .we(we_mm1),  .clr(cfg_clr), .d(cfg_wdata),       .dq(wd_q),       .q(c_mm1));
    ce_wcfg #(.W(16), .LAT(LC)) u_poly (.clk(clk), .rst_n(rst_n), .we(we_poly), .clr(cfg_clr), .d(cfg_wdata[15:0]), .dq(wd_q[15:0]), .q(c_poly));
    ce_wcfg #(.W(16), .LAT(LC)) u_init (.clk(clk), .rst_n(rst_n), .we(we_init), .clr(cfg_clr), .d(cfg_wdata[15:0]), .dq(wd_q[15:0]), .q(c_init));
    ce_wcfg #(.W(16), .LAT(LC)) u_res  (.clk(clk), .rst_n(rst_n), .we(we_res),  .clr(cfg_clr), .d(cfg_wdata[15:0]), .dq(wd_q[15:0]), .q(c_res));
    ce_wcfg #(.W(7),  .LAT(MVLAT)) u_lwid (.clk(clk), .rst_n(rst_n), .we(we_lwid), .clr(cfg_clr), .d(cfg_wdata[6:0]),  .dq(wd_q[6:0]),  .q({c_lmsb, c_lwid}));
    assign c_run = c_run_in;

    // A6: table base (macro word = {base, rx[7:2]}); a latch word like the others, cleared with them
    wire [1:0] c_tbase;
    generate
        if (A6 == 0) begin : g_notbase
            assign c_tbase = 2'd0;
        end else begin : g_tbase
            ce_wcfg #(.W(2), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(we_tbase), .clr(cfg_clr), .d(cfg_wdata[1:0]), .dq(wd_q[1:0]), .q(c_tbase));
        end
    endgenerate

    // optional configuration registers exist only when their addition is on
    wire [3:0] c_rl4;
    wire       c_ones;
    wire       c_nrzi;
    wire       c_rxsrc;
    wire [31:0] c_mv2, c_mm2;
    generate
        if (A2 == 0) begin : g_rl3
            ce_wcfg #(.W(3), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(we_rlim), .clr(cfg_clr), .d(cfg_wdata[2:0]), .dq(wd_q[2:0]), .q(c_rl3));
            assign c_rl4  = 4'd0;
            assign c_ones = 1'b0;
            assign c_nrzi = 1'b0;
        end else begin : g_rl4
            ce_wcfg #(.W(5), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(we_rlim), .clr(cfg_clr), .d(cfg_wdata[4:0]), .dq(wd_q[4:0]), .q({c_ones, c_rl4}));
            // the mode word 0x24B: nrzi_en [0] and, with A3, rx_src [1] are ONE word behind one clock gate
            if (A3 == 0) begin : g_mode1
                ce_wcfg #(.W(1), .LAT(LC)) un (.clk(clk), .rst_n(rst_n), .we(we_mode), .clr(cfg_clr), .d(cfg_wdata[0]), .dq(wd_q[0]), .q(c_nrzi));
                assign c_rxsrc = 1'b0;
            end else begin : g_mode2
                ce_wcfg #(.W(2), .LAT(LC)) un (.clk(clk), .rst_n(rst_n), .we(we_mode), .clr(cfg_clr), .d(cfg_wdata[1:0]), .dq(wd_q[1:0]), .q({c_rxsrc, c_nrzi}));
            end
            assign c_rl3 = 3'd0;
        end
        if ((A2 == 0) && (A3 == 0)) begin : g_nosrc
            assign c_rxsrc = 1'b0;
        end
        if ((A2 == 0) && (A3 != 0)) begin : g_src
            ce_wcfg #(.W(1), .LAT(LC)) u (.clk(clk), .rst_n(rst_n), .we(we_mode), .clr(cfg_clr), .d(cfg_wdata[1]), .dq(wd_q[1]), .q(c_rxsrc));
        end
        if (A4 == 0) begin : g_nom2
            assign c_mv2 = 32'd0;
            assign c_mm2 = 32'd0;
        end else begin : g_m2
            ce_wcfg #(.W(32), .LAT(MVLAT)) uv (.clk(clk), .rst_n(rst_n), .we(we_mv2), .clr(cfg_clr), .d(cfg_wdata), .dq(wd_q), .q(c_mv2));
            ce_wcfg #(.W(32), .LAT(MVLAT)) um (.clk(clk), .rst_n(rst_n), .we(we_mm2), .clr(cfg_clr), .d(cfg_wdata), .dq(wd_q), .q(c_mm2));
        end
    endgenerate

    // ---------------------------------------------------------------- sequencer state
    reg [SA-1:0] slot;
    reg          started;
    reg [11:0]   pcnt;
    reg [5:0]    xcnt;
    reg [5:0]    sl;
    reg [4:0]    rep;
    reg          rep_rx;
    reg          p1, p2;
    reg          fail_q;
    reg          flag_q;

    assign slot_addr = slot;
    assign flag0     = flag_q;

    // slot word fields
    wire [4:0]    w_ch0   = slot_word[4:0];
    wire [4:0]    w_ch1   = slot_word[9:5];
    wire [4:0]    w_ch2   = slot_word[14:10];
    wire [4:0]    w_ch3   = slot_word[19:15];
    wire [2:0]    w_tset  = slot_word[22:20];
    wire [2:0]    w_start = slot_word[25:23];
    wire [4:0]    w_rep   = slot_word[30:26];
    wire          w_rmode = slot_word[31];
    wire [SA-1:0] w_next  = slot_word[31+SA:32];

    // lean read: explicit case instead of a variable part select of a wide vector
    reg [25:0] ts_sel;
    always @* begin
        case (w_tset)
            3'd0: ts_sel = ts_flat[0 +: 26];
            3'd1: ts_sel = ts_flat[26 +: 26];
            3'd2: ts_sel = ts_flat[52 +: 26];
            3'd3: ts_sel = ts_flat[78 +: 26];
            3'd4: ts_sel = ts_flat[104 +: 26];
            3'd5: ts_sel = ts_flat[130 +: 26];
            3'd6: ts_sel = ts_flat[156 +: 26];
            3'd7: ts_sel = ts_flat[182 +: 26];
            default: ts_sel = 26'd0;
        endcase
    end
    wire [25:0] ts     = ts_sel;
    wire [5:0]  t_per  = ts[5:0];
    wire [5:0]  t_e1   = ts[11:6];
    wire [5:0]  t_e2   = ts[17:12];
    wire [5:0]  t_e3   = ts[23:18];
    wire [1:0]  t_ps   = ts[25:24];

    // ---------------------------------------------------------------- pins, event bus
    reg [3:0] sp;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sp <= 4'd0;
        end else begin
            sp <= s;
        end
    end
    wire [3:0] rise = s & ~sp;
    wire [3:0] fall = ~s & sp;

    // ---------------------------------------------------------------- datapath registers
    reg [31:0] rx_sr;
    reg [31:0] tx_sr;
    reg [5:0]  bcnt;
    reg [2:0]  run_cnt;
    reg        run_last;
    reg        nrzi_prev;

    assign rx_word = rx_sr;

    reg rx_newest;
    reg tx_bit;
    reg dbit;
    always @* begin
        if (c_msb) begin
            rx_newest = rx_sr[0];
            tx_bit    = tx_sr[31];
        end else begin
            rx_newest = rx_sr[31];
            tx_bit    = tx_sr[0];
        end
        dbit = tx_bit;
        if (A3 != 0) begin
            if (c_rxsrc) begin
                dbit = rx_newest;
            end
        end
    end

    wire match1;
    match_row #(.N(32)) u_m1 (.data(rx_sr), .value(c_mv1), .mask(c_mm1), .match(match1));
    wire match2;
    generate
        if (A4 == 0) begin : g_nomatch2
            assign match2 = 1'b0;
        end else begin : g_match2
            match_row #(.N(32)) u_m2 (.data(rx_sr), .value(c_mv2), .mask(c_mm2), .match(match2));
        end
    endgenerate

    wire run_hit = (c_rl3 != 3'd0) && (run_cnt == c_rl3);   // unused when A2 replaces the base run counter

    wire run_bus;
    generate
        if (A2 == 0) begin : g_runbus
            assign run_bus = run_hit;
        end else begin : g_norunbus
            assign run_bus = 1'b0;
        end
    endgenerate
    wire [15:0] bus = {run_bus, peer_in, fail_q, match1, fall, rise, s};

    // programmable cells
    wire [NPROG-1:0] cellout;
    generate
        for (gi = 0; gi < NPROG; gi = gi + 1) begin : g_lut
            ce_lutcell u (.bus(bus), .cfg(cell_flat[gi*32 +: 32]), .y(cellout[gi]));
        end
    endgenerate

    // ---------------------------------------------------------------- condition lines
    wire        rdone;
    wire        residue_eq;
    wire        err_flag;
    wire        bit_reached = (bcnt == c_thr);
    // lines 1..15 do not depend on rdone, so the start condition (lines 1..7) has no path from slot_end
    wire [15:1] lnx;
    assign lnx[1]   = bit_reached;
    assign lnx[2]   = fifo_ready;
    assign lnx[3]   = match1;
    assign lnx[7:4] = cellout[3:0];
    generate
        if (A5 == 0) begin : g_ln_base
            assign lnx[15:8] = 8'd0;
        end else begin : g_ln_a5
            assign lnx[8]  = cellout[4];
            assign lnx[9]  = cellout[5];
            assign lnx[10] = residue_eq;
            assign lnx[11] = err_flag;
            assign lnx[12] = match2;
            assign lnx[13] = flag_q;
            assign lnx[14] = fail_q;
            assign lnx[15] = peer_in;
        end
    endgenerate
    wire [15:0] ln = {lnx, rdone};
    wire [7:0] ln_start = {lnx[7:1], 1'b1};

    // ---------------------------------------------------------------- run, start, slice timing
    wire start_ok = ln_start[w_start];
    wire go       = c_run && (started || start_ok);

    reg [5:0] xm;
    always @* begin
        if (t_ps == 2'd0) begin
            xm = 6'd0;
        end else begin
            if (t_ps == 2'd1) begin
                xm = 6'd3;
            end else begin
                if (t_ps == 2'd2) begin
                    xm = 6'd15;
                end else begin
                    xm = 6'd63;
                end
            end
        end
    end
    wire       ptick = (pcnt == c_pre);
    wire       stick = ptick && ((xcnt & xm) == xm);
    wire       first = go && (pcnt == 12'd0) && ((xcnt & xm) == 6'd0);

    wire ev0 = first && (sl == 6'd0);
    wire ev1 = first && (sl == t_e1);
    wire ev2 = first && (sl == t_e2);
    wire ev3 = first && (sl == t_e3);

    reg  [4:0] rep_eff;
    always @* begin
        if (started) begin
            rep_eff = rep;
        end else begin
            if (rep_rx) begin
                rep_eff = rx_sr[4:0];
            end else begin
                rep_eff = w_rep;
            end
        end
    end
    wire       rep_last = !w_rmode && (rep_eff == 5'd0);
    wire       slot_end = go && stick && (sl == t_per);
    assign     rdone    = slot_end && rep_last;

    // ---------------------------------------------------------------- reaction rows (parallel one-hot priority)
    integer r;
    reg  [15:0]      rh_v;
    wire [15:0]      rh_win;
    reg              rhit;
    reg  [SA-1:0]    rtgt;
    reg  [3:0]       ract;
    reg  [3:0]       ridx;
    reg  [RW-1:0]    rw;
    reg              rcv;
    reg              rwok;
    always @* begin
        rw   = {RW{1'b0}};
        rcv  = 1'b0;
        rwok = 1'b1;
        for (r = 0; r < 16; r = r + 1) begin
            rw = row_flat[r*RW +: RW];
            if (A5 != 0) begin
                rcv = ln[rw[O_CND +: 4]];
            end else begin
                rcv = ln[{1'b0, rw[O_CND +: 3]}];
            end
            rwok = 1'b1;
            if (A1 != 0) begin
                case (rw[O_WIN +: 2])
                    2'd1:    rwok = !p1;
                    2'd2:    rwok = p1 && !p2;
                    2'd3:    rwok = p2;
                    default: rwok = 1'b1;
                endcase
            end
            rh_v[r] = c_run && rw[O_EN] && (rw[O_ANY] || (rw[O_SCP +: SA] == slot)) &&
                      (rcv == rw[O_POL]) && rwok;
        end
    end

    assign rh_win[0] = rh_v[0];
    generate
        for (gi = 1; gi < 16; gi = gi + 1) begin : g_rwin
            assign rh_win[gi] = rh_v[gi] & ~(|rh_v[gi-1:0]);
        end
    endgenerate

    always @* begin
        rhit = |rh_v;
        rtgt = {SA{1'b0}};
        ract = 4'd0;
        ridx = 4'd0;
        for (r = 0; r < 16; r = r + 1) begin
            // while stopped (c_run = 0) no row hits (rh_v = 0), so the selector is free for the scan row of the slot table
            if (rh_win[r] || (!c_run && (i_scan_row == r[3:0]))) begin
                rtgt = rtgt | row_flat[r*RW +: SA];
            end
            if (rh_win[r]) begin
                ract = ract | {((A6 != 0) ? row_flat[r*RW + O_A3] : 1'b0), row_flat[r*RW + O_ACT +: 3]};
                ridx = ridx | r[3:0];
            end
        end
    end

    wire etrans = !rhit && slot_end && rep_last;
    wire erep   = !rhit && slot_end && !rep_last;
    wire sch    = rhit || etrans;
    assign o_rhit     = rhit;
    assign o_etrans   = etrans;
    assign o_ridx     = ridx;
    assign o_slot_nxt = (!c_run || soft_rst) ? {SA{1'b0}} : (rhit ? rtgt : (etrans ? w_next : slot));
    assign o_scan_tgt = rtgt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            slot    <= {SA{1'b0}};
            started <= 1'b0;
            pcnt    <= 12'd0;
            xcnt    <= 6'd0;
            sl      <= 6'd0;
            rep     <= 5'd0;
            rep_rx  <= 1'b0;
            p1      <= 1'b0;
            p2      <= 1'b0;
        end else if (soft_rst) begin
            slot    <= {SA{1'b0}};
            started <= 1'b0;
            pcnt    <= 12'd0;
            xcnt    <= 6'd0;
            sl      <= 6'd0;
            rep     <= 5'd0;
            rep_rx  <= 1'b0;
            p1      <= 1'b0;
            p2      <= 1'b0;
        end else if (!c_run) begin
            // stopped: the sequencer waits at slot 0 (rep is reloaded when slot 0 starts)
            slot    <= {SA{1'b0}};
            started <= 1'b0;
            pcnt    <= 12'd0;
            xcnt    <= 6'd0;
            sl      <= 6'd0;
            rep_rx  <= 1'b0;
            p1      <= 1'b0;
            p2      <= 1'b0;
        end else begin
            if (rhit) begin
                slot <= rtgt;
            end else begin
                if (etrans) begin
                    slot <= w_next;
                end
            end
            if (sch) begin
                started <= 1'b0;
            end else begin
                if (go) begin
                    started <= 1'b1;
                end
            end
            if (sch || erep) begin
                pcnt <= 12'd0;
                xcnt <= 6'd0;
                sl   <= 6'd0;
                p1   <= 1'b0;
                p2   <= 1'b0;
            end else begin
                if (go) begin
                    if (ptick) begin
                        pcnt <= 12'd0;
                        xcnt <= xcnt + 6'd1;
                    end else begin
                        pcnt <= pcnt + 12'd1;
                    end
                    if (stick) begin
                        sl <= sl + 6'd1;
                    end
                    if (A1 != 0) begin
                        if (ev1) begin
                            p1 <= 1'b1;
                        end
                        if (ev2) begin
                            p2 <= 1'b1;
                        end
                    end
                end
            end
            if (go) begin
                if (erep) begin
                    rep <= rep_eff - 5'd1;
                end else begin
                    rep <= rep_eff;
                end
            end
            if (rhit && (ract == 4'd4)) begin
                rep_rx <= 1'b1;
            end else begin
                if (go && !started) begin
                    rep_rx <= 1'b0;
                end
            end
        end
    end

    // ---------------------------------------------------------------- waveform events
    reg [11:0] ch0_sel;
    always @* begin
        case (w_ch0)
            5'd0: ch0_sel = chr_flat[0 +: 12];
            5'd1: ch0_sel = chr_flat[12 +: 12];
            5'd2: ch0_sel = chr_flat[24 +: 12];
            5'd3: ch0_sel = chr_flat[36 +: 12];
            5'd4: ch0_sel = chr_flat[48 +: 12];
            5'd5: ch0_sel = chr_flat[60 +: 12];
            5'd6: ch0_sel = chr_flat[72 +: 12];
            5'd7: ch0_sel = chr_flat[84 +: 12];
            5'd8: ch0_sel = chr_flat[96 +: 12];
            5'd9: ch0_sel = chr_flat[108 +: 12];
            5'd10: ch0_sel = chr_flat[120 +: 12];
            5'd11: ch0_sel = chr_flat[132 +: 12];
            5'd12: ch0_sel = chr_flat[144 +: 12];
            5'd13: ch0_sel = chr_flat[156 +: 12];
            5'd14: ch0_sel = chr_flat[168 +: 12];
            5'd15: ch0_sel = chr_flat[180 +: 12];
            5'd16: ch0_sel = chr_flat[192 +: 12];
            5'd17: ch0_sel = chr_flat[204 +: 12];
            5'd18: ch0_sel = chr_flat[216 +: 12];
            5'd19: ch0_sel = chr_flat[228 +: 12];
            5'd20: ch0_sel = chr_flat[240 +: 12];
            5'd21: ch0_sel = chr_flat[252 +: 12];
            5'd22: ch0_sel = chr_flat[264 +: 12];
            5'd23: ch0_sel = chr_flat[276 +: 12];
            default: ch0_sel = 12'd0;
        endcase
    end
    wire [11:0] ch0 = ch0_sel;
    reg [11:0] ch1_sel;
    always @* begin
        case (w_ch1)
            5'd0: ch1_sel = chr_flat[0 +: 12];
            5'd1: ch1_sel = chr_flat[12 +: 12];
            5'd2: ch1_sel = chr_flat[24 +: 12];
            5'd3: ch1_sel = chr_flat[36 +: 12];
            5'd4: ch1_sel = chr_flat[48 +: 12];
            5'd5: ch1_sel = chr_flat[60 +: 12];
            5'd6: ch1_sel = chr_flat[72 +: 12];
            5'd7: ch1_sel = chr_flat[84 +: 12];
            5'd8: ch1_sel = chr_flat[96 +: 12];
            5'd9: ch1_sel = chr_flat[108 +: 12];
            5'd10: ch1_sel = chr_flat[120 +: 12];
            5'd11: ch1_sel = chr_flat[132 +: 12];
            5'd12: ch1_sel = chr_flat[144 +: 12];
            5'd13: ch1_sel = chr_flat[156 +: 12];
            5'd14: ch1_sel = chr_flat[168 +: 12];
            5'd15: ch1_sel = chr_flat[180 +: 12];
            5'd16: ch1_sel = chr_flat[192 +: 12];
            5'd17: ch1_sel = chr_flat[204 +: 12];
            5'd18: ch1_sel = chr_flat[216 +: 12];
            5'd19: ch1_sel = chr_flat[228 +: 12];
            5'd20: ch1_sel = chr_flat[240 +: 12];
            5'd21: ch1_sel = chr_flat[252 +: 12];
            5'd22: ch1_sel = chr_flat[264 +: 12];
            5'd23: ch1_sel = chr_flat[276 +: 12];
            default: ch1_sel = 12'd0;
        endcase
    end
    wire [11:0] ch1 = ch1_sel;
    reg [11:0] ch2_sel;
    always @* begin
        case (w_ch2)
            5'd0: ch2_sel = chr_flat[0 +: 12];
            5'd1: ch2_sel = chr_flat[12 +: 12];
            5'd2: ch2_sel = chr_flat[24 +: 12];
            5'd3: ch2_sel = chr_flat[36 +: 12];
            5'd4: ch2_sel = chr_flat[48 +: 12];
            5'd5: ch2_sel = chr_flat[60 +: 12];
            5'd6: ch2_sel = chr_flat[72 +: 12];
            5'd7: ch2_sel = chr_flat[84 +: 12];
            5'd8: ch2_sel = chr_flat[96 +: 12];
            5'd9: ch2_sel = chr_flat[108 +: 12];
            5'd10: ch2_sel = chr_flat[120 +: 12];
            5'd11: ch2_sel = chr_flat[132 +: 12];
            5'd12: ch2_sel = chr_flat[144 +: 12];
            5'd13: ch2_sel = chr_flat[156 +: 12];
            5'd14: ch2_sel = chr_flat[168 +: 12];
            5'd15: ch2_sel = chr_flat[180 +: 12];
            5'd16: ch2_sel = chr_flat[192 +: 12];
            5'd17: ch2_sel = chr_flat[204 +: 12];
            5'd18: ch2_sel = chr_flat[216 +: 12];
            5'd19: ch2_sel = chr_flat[228 +: 12];
            5'd20: ch2_sel = chr_flat[240 +: 12];
            5'd21: ch2_sel = chr_flat[252 +: 12];
            5'd22: ch2_sel = chr_flat[264 +: 12];
            5'd23: ch2_sel = chr_flat[276 +: 12];
            default: ch2_sel = 12'd0;
        endcase
    end
    wire [11:0] ch2 = ch2_sel;
    reg [11:0] ch3_sel;
    always @* begin
        case (w_ch3)
            5'd0: ch3_sel = chr_flat[0 +: 12];
            5'd1: ch3_sel = chr_flat[12 +: 12];
            5'd2: ch3_sel = chr_flat[24 +: 12];
            5'd3: ch3_sel = chr_flat[36 +: 12];
            5'd4: ch3_sel = chr_flat[48 +: 12];
            5'd5: ch3_sel = chr_flat[60 +: 12];
            5'd6: ch3_sel = chr_flat[72 +: 12];
            5'd7: ch3_sel = chr_flat[84 +: 12];
            5'd8: ch3_sel = chr_flat[96 +: 12];
            5'd9: ch3_sel = chr_flat[108 +: 12];
            5'd10: ch3_sel = chr_flat[120 +: 12];
            5'd11: ch3_sel = chr_flat[132 +: 12];
            5'd12: ch3_sel = chr_flat[144 +: 12];
            5'd13: ch3_sel = chr_flat[156 +: 12];
            5'd14: ch3_sel = chr_flat[168 +: 12];
            5'd15: ch3_sel = chr_flat[180 +: 12];
            5'd16: ch3_sel = chr_flat[192 +: 12];
            5'd17: ch3_sel = chr_flat[204 +: 12];
            5'd18: ch3_sel = chr_flat[216 +: 12];
            5'd19: ch3_sel = chr_flat[228 +: 12];
            5'd20: ch3_sel = chr_flat[240 +: 12];
            5'd21: ch3_sel = chr_flat[252 +: 12];
            5'd22: ch3_sel = chr_flat[264 +: 12];
            5'd23: ch3_sel = chr_flat[276 +: 12];
            default: ch3_sel = 12'd0;
        endcase
    end
    wire [11:0] ch3 = ch3_sel;

    function [2:0] pick;
        input [11:0] ch;
        input        e0, e1, e2, e3;
        begin
            if (e3) begin
                pick = ch[11:9];
            end else begin
                if (e2) begin
                    pick = ch[8:6];
                end else begin
                    if (e1) begin
                        pick = ch[5:3];
                    end else begin
                        if (e0) begin
                            pick = ch[2:0];
                        end else begin
                            pick = 3'd0;
                        end
                    end
                end
            end
        end
    endfunction

    wire [2:0] a0 = pick(ch0, ev0, ev1, ev2, ev3);
    wire [2:0] a1 = pick(ch1, ev0, ev1, ev2, ev3);
    wire [2:0] a2 = pick(ch2, ev0, ev1, ev2, ev3);
    wire [2:0] a3 = pick(ch3, ev0, ev1, ev2, ev3);

    wire [3:0] is_smp  = {a3 == 3'd6, a2 == 3'd6, a1 == 3'd6, a0 == 3'd6};
    wire [3:0] is_cmp  = {a3 == 3'd7, a2 == 3'd7, a1 == 3'd7, a0 == 3'd7};
    wire [3:0] is_dat  = {(a3 == 3'd3) || (a3 == 3'd4), (a2 == 3'd3) || (a2 == 3'd4),
                          (a1 == 3'd3) || (a1 == 3'd4), (a0 == 3'd3) || (a0 == 3'd4)};
    wire       smp_any = |is_smp;
    wire       tx_adv  = |is_dat;
    reg        smp_bit;
    always @* begin
        if (is_smp[0]) begin
            smp_bit = s[0];
        end else begin
            if (is_smp[1]) begin
                smp_bit = s[1];
            end else begin
                if (is_smp[2]) begin
                    smp_bit = s[2];
                end else begin
                    smp_bit = s[3];
                end
            end
        end
    end
    wire       cmp_bad = |(is_cmp & (s ^ {4{dbit}}));

    // next value of one pad pair {oe, out} for waveform action a (combinational, exported as pout_d / poe_d)
    function [1:0] pad_next;
        input [2:0] a;
        input       o;
        input       oe;
        input       d;
        begin
            case (a)
                3'd1:    pad_next = {1'b1, 1'b0};
                3'd2:    pad_next = {1'b1, 1'b1};
                3'd3:    pad_next = {1'b1, d};
                3'd4:    pad_next = {1'b1, !d};
                3'd5:    pad_next = {1'b0, o};
                default: pad_next = {oe, o};
            endcase
        end
    endfunction

    wire [1:0] pn0 = pad_next(a0, pout[0], poe[0], dbit);
    wire [1:0] pn1 = pad_next(a1, pout[1], poe[1], dbit);
    wire [1:0] pn2 = pad_next(a2, pout[2], poe[2], dbit);
    wire [1:0] pn3 = pad_next(a3, pout[3], poe[3], dbit);
    assign pout_d = soft_rst ? 4'd0 : {pn3[0], pn2[0], pn1[0], pn0[0]};
    assign poe_d  = soft_rst ? 4'd0 : {pn3[1], pn2[1], pn1[1], pn0[1]};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pout <= 4'd0;
            poe  <= 4'd0;
        end else begin
            pout <= pout_d;
            poe  <= poe_d;
        end
    end

    // ---------------------------------------------------------------- side actions
    wire act_push  = rhit && (ract == 4'd1);
    wire act_pull  = rhit && (ract == 4'd2);
    wire act_clr   = rhit && (ract == 4'd3);
    wire act_raise = rhit && (ract == 4'd5);
    wire act_lower = rhit && (ract == 4'd6);
    wire act_tlu   = rhit && (ract == 4'd8) && (A6 != 0);
    wire act_seed  = rhit && (ract == 4'd7) && (A4 != 0);

    // ---------------------------------------------------------------- A6: table lookup into the TX shift register
    // act_tlu (a row fired with side action 8) sends the address of the byte just received to ce_slotsram; the macro word comes
    // back with tlu_vld two clocks after the request is granted; the byte lane was kept in tlu_lane. tx_sr is loaded in the
    // clock of tlu_vld (a pull in the same clock wins; a drive-data event in the same clock loses: the table must not do that).
    wire [7:0] tlu_rx = c_msb ? rx_sr[7:0] : rx_sr[31:24];
    wire [7:0] tlu_byte;
    wire       tlu_load;
    generate
        if (A6 == 0) begin : g_notlu
            assign o_tlu      = 1'b0;
            assign o_tlu_addr = 8'd0;
            assign tlu_load   = 1'b0;
            assign tlu_byte   = 8'd0;
        end else begin : g_tlu
            reg [1:0] tlu_lane;
            reg [7:0] tlu_b;
            assign o_tlu      = act_tlu;
            assign o_tlu_addr = {c_tbase, tlu_rx[7:2]};
            assign tlu_load   = tlu_vld;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    tlu_lane <= 2'd0;
                end else if (soft_rst) begin
                    tlu_lane <= 2'd0;
                end else begin
                    if (act_tlu) begin
                        tlu_lane <= tlu_rx[1:0];
                    end
                end
            end
            always @* begin
                case (tlu_lane)
                    2'd0:    tlu_b = tlu_word[7:0];
                    2'd1:    tlu_b = tlu_word[15:8];
                    2'd2:    tlu_b = tlu_word[23:16];
                    default: tlu_b = tlu_word[31:24];
                endcase
            end
            assign tlu_byte = tlu_b;
        end
    endgenerate


    assign rx_push = act_push;
    assign tx_pull = act_pull;
    assign o_fail  = fail_q;
    assign o_match2 = match2;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            flag_q <= 1'b0;
            fail_q <= 1'b0;
        end else if (soft_rst) begin
            flag_q <= 1'b0;
            fail_q <= 1'b0;
        end else begin
            if (act_raise) begin
                flag_q <= 1'b1;
            end else begin
                if (act_lower) begin
                    flag_q <= 1'b0;
                end
            end
            if (sch || erep) begin
                fail_q <= 1'b0;
            end else begin
                if (cmp_bad) begin
                    fail_q <= 1'b1;
                end
            end
        end
    end

    // ---------------------------------------------------------------- receive path (A2 lives here)
    wire dec_bit = !(smp_bit ^ nrzi_prev);
    wire bit_x;
    generate
        if (A2 == 0) begin : g_bit_raw
            assign bit_x = smp_bit;
        end else begin : g_bit_dec
            reg bx;
            always @* begin
                if (c_nrzi) begin
                    bx = dec_bit;
                end else begin
                    bx = smp_bit;
                end
            end
            assign bit_x = bx;
        end
    endgenerate

    wire stuff_remove;
    generate
        if (A2 == 0) begin : g_norl
            assign stuff_remove = 1'b0;
            assign err_flag     = 1'b0;
        end else begin : g_rl
            wire rl_out, rl_ins;   // bit_out and stuff_insert are not needed in remove mode
            runlen_unit u_rl (
                .clk(clk), .rst_n(rst_n), .clr(soft_rst || act_clr),
                .bit_in(bit_x), .bit_valid(smp_any),
                .cfg_limit(c_rl4), .cfg_mode(1'b1), .cfg_ones_only(c_ones),
                .bit_out(rl_out), .stuff_insert(rl_ins), .stuff_remove(stuff_remove), .err_flag(err_flag)
            );
        end
    endgenerate

    wire rx_shift = smp_any && !stuff_remove;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_sr     <= 32'd0;
            tx_sr     <= 32'd0;
            bcnt      <= 6'd0;
            run_cnt   <= 3'd0;
            run_last  <= 1'b0;
            nrzi_prev <= 1'b0;
        end else if (soft_rst) begin
            rx_sr     <= 32'd0;
            tx_sr     <= 32'd0;
            bcnt      <= 6'd0;
            run_cnt   <= 3'd0;
            run_last  <= 1'b0;
            nrzi_prev <= 1'b0;
        end else begin
            if (rx_shift) begin
                if (c_msb) begin
                    rx_sr <= {rx_sr[30:0], bit_x};
                end else begin
                    rx_sr <= {bit_x, rx_sr[31:1]};
                end
            end
            if (act_pull) begin
                tx_sr <= tx_word;
            end else begin
                if (tlu_load) begin
                    if (c_msb) begin
                        tx_sr <= {tlu_byte, 24'd0};
                    end else begin
                        tx_sr <= {24'd0, tlu_byte};
                    end
                end else if (tx_adv) begin
                    if (c_msb) begin
                        tx_sr <= {tx_sr[30:0], 1'b0};
                    end else begin
                        tx_sr <= {1'b0, tx_sr[31:1]};
                    end
                end
            end
            if (act_clr) begin
                bcnt <= 6'd0;
            end else begin
                if (rx_shift) begin
                    bcnt <= bcnt + 6'd1;
                end
            end
            if (act_clr) begin
                run_cnt  <= 3'd0;
                run_last <= 1'b0;
            end else begin
                if (rx_shift) begin
                    run_last <= bit_x;
                    if ((run_cnt != 3'd0) && (bit_x == run_last)) begin
                        if (run_cnt != 3'd7) begin
                            run_cnt <= run_cnt + 3'd1;
                        end
                    end else begin
                        run_cnt <= 3'd1;
                    end
                end
            end
            if (act_clr) begin
                nrzi_prev <= 1'b0;
            end else begin
                if (smp_any) begin
                    nrzi_prev <= smp_bit;
                end
            end
        end
    end

    // LFSR (lfsr_unit, a 16-bit register). Width (1..16; a larger value works as 16), polynomial, seed and residue are configuration.
    // LF16 = 1 ties the width to 16 so that synthesis drops the width logic (measurement variant).
    wire [5:0] lwid_eff;
    generate
        if (LF16 == 0) begin : g_lwid_cfg
            assign lwid_eff = c_lwid;
        end else begin : g_lwid_16
            assign lwid_eff = 6'd16;
        end
    endgenerate
    wire [15:0] lreg;
    wire        lf_valid;   // valid_flag of the cell, not needed
    lfsr_unit u_lfsr (
        .clk(clk), .rst_n(rst_n),
        .cfg_width(lwid_eff), .cfg_poly(c_poly), .cfg_init(c_init),
        .cfg_xorout(c_res), .cfg_msb_first(c_lmsb),
        .load_init(act_clr || act_seed || soft_rst), .data_bit_in(bit_x), .bit_en(rx_shift),
        .residue_eq(residue_eq), .\reg (lreg), .valid_flag(lf_valid)
    );
    assign lfsr_val = lreg;

    generate
        if (A4 != 0 && A5 == 0) begin : g_dbg
            assign dbg_match2 = match2;
        end else begin : g_nodbg
            assign dbg_match2 = 1'b0;
        end
    endgenerate

    /* verilator lint_on UNUSEDSIGNAL */

endmodule
`default_nettype wire
