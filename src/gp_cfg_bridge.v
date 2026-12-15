`default_nettype none
// gp_cfg_bridge.v - the host link's memory and register port to the chip.
//   Writes:  byte writes (mem_we, mem_addr, mem_wdata from gp_host_link) to the word address waddr = mem_addr[13:2];
//            lanes 0..2 are written into cfg_wdata[23:0] at once (no strobe), lane 3 commits the 32-bit little-endian word:
//            cfg_wdata[31:24] and cfg_addr (= waddr[9:0]) are loaded and ONE of these pulses for one clock (cycle 0 of the write):
//              waddr 0x000..0xBFF  blk_we[e] for engine e = waddr[11:10], only while !run_ctrl[e]; offset 0x24C is not
//                                  forwarded: it writes run_ctrl[e] from word bit 0 (the legacy alias of the same flop)
//              waddr 0xC00..0xDFF  blk_we[3] (bx_block), only while !run_ctrl[3]
//              waddr 0xE00..0xE1F  pm_we (gp_pinmat; never gated: pin routing is not part of a block's run state)
//              waddr 0xE20         pm_we too: the glitch-filter bypass word (14 bits, cfg_wdata[13:0]) is a latch word of gp_pinmat
//              waddr 0xE21         soft-reset request cfg_wdata[3:0] (see below), fifo_flush <= cfg_wdata[10:8], rx_pop <=
//                                  cfg_wdata[14:12] (strobes), pipe_cfg <= cfg_wdata[21:16] (kept)
//              waddr 0xE22         run_ctrl <= cfg_wdata[3:0]
//              waddr 0xE30..0xE32  tx_push[waddr - 0xE30] (the word is cfg_wdata, held until the next byte write, >= 8 clocks)
//            Byte addresses with mem_addr[15:14] != 0 are ignored (no alias of 0x0000..0x3FFF).
//   Registers (REG_WRITE / REG_READ 0x02..0x07 through reg_we, reg_addr, mem_wdata / reg_rdata):
//              0x02 irq_mask (R/W)   0x03 run_ctrl[3:0] (R/W)   0x04 W: soft-reset request[3:0], R: busy[3:0] | seq
//              0x05 W: rx_pop[2:0] strobe, R: fifo_stat {2'b0, rx_nonempty[2:0], tx_full[2:0]}
//              0x06 R: bx_bo         0x07 R: ovf_flags {2'b0, tx_ovf[2:0], rx_ovf[2:0]}      others: 0
//   Reads (BLOCK_READ through mem_addr / mem_rdata, combinational; 0 outside these words and for mem_addr[15:14] != 0):
//              0xE40..0xE42 RX FIFO heads (non-popping)   0xE50 status, one byte per engine (no field crosses a byte):
//                [31:28] run_ctrl[3:0]  [27:24] busy[3:0] | seq[3:0]
//                [23] rx_ovf[2] [22] tx_ovf[2] [21:19] RX2 count [18:16] TX2 count
//                [15] rx_ovf[1] [14] tx_ovf[1] [13:11] RX1 count [10:8]  TX1 count
//                [7]  rx_ovf[0] [6]  tx_ovf[0] [5:3]   RX0 count [2:0]   TX0 count
//              0xE51 {2'b0, pi, 8'b0, bx_bo}   0xE52+e {14'b0, e_fail[e], e_flag0[e], e_lfsr[e]}   0xE55+e e_rxsr[e]
//   irq_att = |(irq_mask & {|e_flag0, |{tx_ovf, rx_ovf}, tx_empty[2:0], rx_nonempty[2:0]}) (gp_host_link raises HOST_IRQ
//            with it while idle).
//   Power-on clear: nclr resets to 0 and is set at the first clock edge after reset. cfg_clr = !nclr is high
//            from reset until that edge: every latch word of every block opens its gate in that first clock (ce_wcfg
//            clr), and the staged write data is 0 then (all stages reset to 0, commits are blocked while !nclr).
//            run_ctrl, the strobes and the write enables are asynchronously reset flip-flops: safe with no clock.
//   Latch write data: one gp_wdr_stage per latch block (E0, E1, E2 shared by ce_core and ce_slotlat, bx_block, gp_pinmat),
//            all here; WDR_STAGES[b] = 0 drops the stage of block b ({pm, bx, e2, e1, e0}): its wdr is then cfg_wdata
//            and the block stages internally.
//   Soft reset: a request is never ignored. run_ctrl is the host's register; blk_run =
//            run_ctrl & !seq is what the blocks get (the top wires blk_run to ce_core.c_run_in, ce_slotsram.c_run,
//            ce_slotlat.c_run and bx_block.bx_run). Stopped block: one soft_rst clock. Running block: the restart
//            sequence seq[b] (run low, strobe after one full clock of run low, run low for at least SR_MIN >= 2 clocks and
//            until busy[b] = 0, then run follows run_ctrl again); details at the sequencer below.
module gp_cfg_bridge #(
    parameter WDR_MODE   = 1,
    parameter WDR_STAGES = 5'b11111,
    parameter SR_MIN     = 4
) (
    input  wire        clk,
    input  wire        rst_n,
    // gp_host_link side
    input  wire        mem_we,
    input  wire [15:0] mem_addr,
    input  wire [7:0]  mem_wdata,
    output reg  [7:0]  mem_rdata,
    input  wire        reg_we,
    input  wire [7:0]  reg_addr,
    output reg  [7:0]  reg_rdata,
    output wire        irq_att,
    // configuration port to the blocks
    output reg  [9:0]  cfg_addr,
    output reg  [31:0] cfg_wdata,
    output reg  [3:0]  blk_we,
    output reg         pm_we,
    output wire        cfg_clr,
    output wire [31:0] e0_wdr,
    output wire [31:0] e1_wdr,
    output wire [31:0] e2_wdr,
    output wire [31:0] bx_wdr,
    output wire [19:0] pm_wdr,
    // control
    output reg  [3:0]  run_ctrl,
    output wire [3:0]  blk_run,
    output reg  [3:0]  soft_rst,
    output reg  [2:0]  fifo_flush,
    output reg  [2:0]  rx_pop,
    output reg  [2:0]  tx_push,
    output reg  [5:0]  pipe_cfg,
    // status
    input  wire [95:0] rx_head,
    input  wire [8:0]  tx_cnt,
    input  wire [8:0]  rx_cnt,
    input  wire [2:0]  tx_full,
    input  wire [2:0]  tx_empty,
    input  wire [2:0]  rx_ovf,
    input  wire [2:0]  tx_ovf,
    input  wire [3:0]  busy,
    input  wire [13:0] pi,
    input  wire [7:0]  bx_bo,
    input  wire [47:0] e_lfsr,
    input  wire [2:0]  e_flag0,
    input  wire [2:0]  e_fail,
    input  wire [95:0] e_rxsr
);
    // ---- power-on clear sweep ----
    reg nclr;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            nclr <= 1'b0;
        end else begin
            nclr <= 1'b1;
        end
    end
    assign cfg_clr = !nclr;

    // ---- write path ----
    wire        in_win = !(|mem_addr[15:14]);          // 0x0000..0x3FFF
    wire [11:0] wa     = mem_addr[13:2];
    // the fields a commit decodes (bits 21:0 of the word) are in lanes 0..2, which are already in cfg_wdata when lane 3 arrives
    wire        commit = mem_we && in_win && (mem_addr[1:0] == 2'd3) && nclr;
    wire [1:0]  eidx   = wa[11:10];                     // engine index for waddr 0x000..0xBFF
    wire        is_eng = !(&wa[11:10]);
    wire        is_bx  = (wa[11:9] == 3'b110);
    wire        is_pm  = (wa[11:5] == 7'b1110000);
    wire        is_fb  = (wa == 12'hE20);               // glitch-filter bypass word (a latch word of gp_pinmat)
    wire        is_al  = (wa[9:0] == 10'h24C);          // engine offset 0x24C: run_ctrl alias

    reg [7:0] irq_mask;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_wdata <= 32'd0; cfg_addr <= 10'd0;
            blk_we <= 4'd0; pm_we <= 1'b0;
            run_ctrl <= 4'd0; fifo_flush <= 3'd0; rx_pop <= 3'd0; tx_push <= 3'd0;
            pipe_cfg <= 6'd0; irq_mask <= 8'd0;
        end else begin
            blk_we <= 4'd0; pm_we <= 1'b0;
            fifo_flush <= 3'd0; rx_pop <= 3'd0; tx_push <= 3'd0;
            if (mem_we && in_win) begin
                case (mem_addr[1:0])
                    2'd0:    cfg_wdata[7:0]   <= mem_wdata;
                    2'd1:    cfg_wdata[15:8]  <= mem_wdata;
                    2'd2:    cfg_wdata[23:16] <= mem_wdata;
                    default: ;
                endcase
            end
            if (commit) begin
                cfg_wdata[31:24] <= mem_wdata;
                cfg_addr  <= wa[9:0];
                if (is_eng) begin
                    if (is_al) begin
                        run_ctrl[eidx] <= cfg_wdata[0];
                    end else if (!run_ctrl[eidx]) begin
                        blk_we[eidx] <= 1'b1;
                    end
                end
                if (is_bx && !run_ctrl[3]) begin
                    blk_we[3] <= 1'b1;
                end
                if (is_pm || is_fb) begin
                    pm_we <= 1'b1;
                end
                case (wa)
                    12'hE21: begin
                        fifo_flush <= cfg_wdata[10:8];
                        rx_pop     <= cfg_wdata[14:12];
                        pipe_cfg   <= cfg_wdata[21:16];
                    end
                    12'hE22: run_ctrl   <= cfg_wdata[3:0];
                    12'hE30: tx_push[0] <= 1'b1;
                    12'hE31: tx_push[1] <= 1'b1;
                    12'hE32: tx_push[2] <= 1'b1;
                    default: ;
                endcase
            end
            if (reg_we) begin
                case (reg_addr)
                    8'h02:   irq_mask <= mem_wdata;
                    8'h03:   run_ctrl <= mem_wdata[3:0];
                    8'h05:   rx_pop   <= mem_wdata[2:0];
                    default: ;
                endcase
            end
        end
    end
    // ---- soft reset and the restart sequence ----
    //   sr_req[b]: a soft-reset request for block b in this clock (0xE21[3:0] commit or REG_WRITE 0x04 data[3:0]).
    //   Block stopped (run_ctrl[b] = 0): soft_rst[b] for one clock, in the clock after the request.
    //   Block running: seq[b] holds blk_run[b] low from the request edge on (run_ctrl[b] keeps its value); after one full
    //   clock with run low, soft_rst[b] for one clock; blk_run[b] stays low for SR_MIN clocks and then until busy[b] = 0.
    //   A request for a block in a sequence is absorbed. A host write to run_ctrl[b] during a sequence takes effect in the
    //   register at once; blk_run[b] = run_ctrl[b] & !seq[b], so a cleared bit leaves the block stopped after the sequence.
    reg  [3:0] sr_req;
    always @* begin
        sr_req = 4'd0;
        if (commit && (wa == 12'hE21)) begin
            sr_req = cfg_wdata[3:0];
        end
        if (reg_we && (reg_addr == 8'h04)) begin
            sr_req = sr_req | mem_wdata[3:0];
        end
    end
    localparam SCW = (SR_MIN > 2) ? $clog2(SR_MIN) : 1;
    localparam integer   SC_LAST_I = SR_MIN - 1;
    localparam [SCW-1:0] SC_LAST   = SC_LAST_I[SCW-1:0];
    // SR_MIN = 1 would release run in the clock of the strobe. Elaboration check, Verilog-2005
    // generate: for SR_MIN < 2 a module that does not exist is instantiated, so iverilog, Verilator and yosys all stop.
    generate
        if (SR_MIN < 2) begin : g_sr_min_check
            SR_MIN_must_be_at_least_2 u_sr_min_check ();
        end
    endgenerate
    reg  [3:0]       seq;
    reg  [4*SCW-1:0] sc;                                // clocks with run low so far, minus 1, per block
    integer b;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seq      <= 4'd0;
            sc       <= {(4 * SCW){1'b0}};
            soft_rst <= 4'd0;
        end else begin
            for (b = 0; b < 4; b = b + 1) begin
                soft_rst[b] <= 1'b0;
                if (seq[b]) begin
                    if (sc[b * SCW +: SCW] == {SCW{1'b0}}) begin
                        soft_rst[b] <= 1'b1;                 // the block has had run low for one full clock
                    end
                    if (sc[b * SCW +: SCW] != SC_LAST) begin
                        sc[b * SCW +: SCW] <= sc[b * SCW +: SCW] + 1'b1;
                    end else if (!busy[b]) begin
                        seq[b] <= 1'b0;                      // minimum over and the block is not busy: release
                    end
                end else if (sr_req[b]) begin
                    if (run_ctrl[b]) begin
                        seq[b]             <= 1'b1;          // running: take run low first
                        sc[b * SCW +: SCW] <= {SCW{1'b0}};
                    end else begin
                        soft_rst[b] <= 1'b1;                 // stopped: strobe at once
                    end
                end
            end
        end
    end
    assign blk_run = run_ctrl & ~seq;
    wire [3:0] busy_rb = busy | seq;                    // busy read-back: 1 during a restart sequence

    // ---- read path (combinational; gp_host_link samples mem_rdata in the clock in which its mem_re is high) ----
    wire [2:0] rx_ne = {|rx_cnt[8:6], |rx_cnt[5:3], |rx_cnt[2:0]};
    // 0xE50 status word: no count crosses a byte boundary, so the host link
    // reads each count whole at the fetch of its byte. Byte e (e = 0..2) is engine e, byte 3 is run and busy.
    wire [7:0] e50_b0 = {rx_ovf[0], tx_ovf[0], rx_cnt[2:0], tx_cnt[2:0]};
    wire [7:0] e50_b1 = {rx_ovf[1], tx_ovf[1], rx_cnt[5:3], tx_cnt[5:3]};
    wire [7:0] e50_b2 = {rx_ovf[2], tx_ovf[2], rx_cnt[8:6], tx_cnt[8:6]};
    reg [31:0] rword;
    always @* begin
        rword = 32'd0;
        if (in_win) begin
            case (wa)
                12'hE40: rword = rx_head[31:0];
                12'hE41: rword = rx_head[63:32];
                12'hE42: rword = rx_head[95:64];
                12'hE50: rword = {run_ctrl, busy_rb, e50_b2, e50_b1, e50_b0};
                12'hE51: rword = {2'b00, pi, 8'h00, bx_bo};
                12'hE52: rword = {14'd0, e_fail[0], e_flag0[0], e_lfsr[15:0]};
                12'hE53: rword = {14'd0, e_fail[1], e_flag0[1], e_lfsr[31:16]};
                12'hE54: rword = {14'd0, e_fail[2], e_flag0[2], e_lfsr[47:32]};
                12'hE55: rword = e_rxsr[31:0];
                12'hE56: rword = e_rxsr[63:32];
                12'hE57: rword = e_rxsr[95:64];
                default: rword = 32'd0;
            endcase
        end
    end
    always @* begin
        case (mem_addr[1:0])
            2'd0:    mem_rdata = rword[7:0];
            2'd1:    mem_rdata = rword[15:8];
            2'd2:    mem_rdata = rword[23:16];
            default: mem_rdata = rword[31:24];
        endcase
    end
    always @* begin
        case (reg_addr)
            8'h02:   reg_rdata = irq_mask;
            8'h03:   reg_rdata = {4'd0, run_ctrl};
            8'h04:   reg_rdata = {4'd0, busy_rb};
            8'h05:   reg_rdata = {2'b00, rx_ne, tx_full};
            8'h06:   reg_rdata = bx_bo;
            8'h07:   reg_rdata = {2'b00, tx_ovf, rx_ovf};
            default: reg_rdata = 8'h00;
        endcase
    end
    assign irq_att = |(irq_mask & {|e_flag0, |{tx_ovf, rx_ovf}, tx_empty, rx_ne});
    // ---- latch write-data stages, one per block ----
    // Pin-matrix data: bits 13:0 are inverted for a write to 0xE20 (cfg_addr[5] is set only there among the pin-matrix words
    // 0xE00..0xE20): gp_pinmat stores the bypass word inverted, as a filter-enable word, so that its power-on clear (0) is
    // the reset value "every input bypasses the filter".
    wire [19:0] pm_d = {cfg_wdata[19:14], cfg_wdata[13:0] ^ {14{cfg_addr[5]}}};
    generate
        if (WDR_STAGES[0]) begin : g_e0
            gp_wdr_stage #(.W(32), .WDR_MODE(WDR_MODE)) u_wdr_e0 (.clk(clk), .rst_n(rst_n), .d(cfg_wdata), .q(e0_wdr));
        end else begin : g_e0_none
            assign e0_wdr = cfg_wdata;
        end
        if (WDR_STAGES[1]) begin : g_e1
            gp_wdr_stage #(.W(32), .WDR_MODE(WDR_MODE)) u_wdr_e1 (.clk(clk), .rst_n(rst_n), .d(cfg_wdata), .q(e1_wdr));
        end else begin : g_e1_none
            assign e1_wdr = cfg_wdata;
        end
        if (WDR_STAGES[2]) begin : g_e2
            gp_wdr_stage #(.W(32), .WDR_MODE(WDR_MODE)) u_wdr_e2 (.clk(clk), .rst_n(rst_n), .d(cfg_wdata), .q(e2_wdr));
        end else begin : g_e2_none
            assign e2_wdr = cfg_wdata;
        end
        if (WDR_STAGES[3]) begin : g_bx
            gp_wdr_stage #(.W(32), .WDR_MODE(WDR_MODE)) u_wdr_bx (.clk(clk), .rst_n(rst_n), .d(cfg_wdata), .q(bx_wdr));
        end else begin : g_bx_none
            assign bx_wdr = cfg_wdata;
        end
        if (WDR_STAGES[4]) begin : g_pm
            gp_wdr_stage #(.W(20), .WDR_MODE(WDR_MODE)) u_wdr_pm (.clk(clk), .rst_n(rst_n), .d(pm_d), .q(pm_wdr));
        end else begin : g_pm_none
            assign pm_wdr = pm_d;
        end
    endgenerate
endmodule
`default_nettype wire
