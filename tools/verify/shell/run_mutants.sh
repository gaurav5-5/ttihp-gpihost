#!/bin/bash
# run_mutants.sh - mutation check for the chip-shell RTL (gp_host_link, gp_cfg_bridge, gp_wdr_stage, gp_stream_fifos,
# gp_fifo, gp_pinmat).
#   bash tools/verify/shell/run_mutants.sh [ID-REGEX]
#   ID-REGEX (optional, extended regex matched against the whole id, e.g. 'B[0-9]|SQ.*') runs only those mutants.
# Each mutant is one text replacement applied to a COPY of one file of src/ (in out/mut/, deleted at the end); the
# module's testbenches then run against the copy. A mutant is killed when any of them fails (run_verilog_testbench.sh exit status != 0, or
# for the base host-link testbench a last RESULT line other than "RESULT: 0 errors"). A replacement whose text does not
# occur exactly once is reported as NOT-APPLIED and counts as a failure of this script. Last line: "mutants: K killed of T".
# The ids are local table keys only; the description beside each id says what the mutant breaks.
# Called by run_all.sh, which checks the tools; needs iverilog, vvp, python3 and yowasp-sby or sby on PATH.
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
D=$ROOT/src
TB=$HERE
SIM=$ROOT/tools/run_verilog_testbench.sh
M=$HERE/out/mut
CE="$D/ce_wcfg.v $D/ce_lgate.v $D/ce_lword.v $D/ce_wreg.v"
DLY=$TB/sg13cmos5l_dlygate4sd3_1.v
export IVERILOG
IVERILOG=$(command -v iverilog)
export VVP
VVP=$(command -v vvp)
if [ -z "$IVERILOG" ] || [ -z "$VVP" ]; then echo "run_mutants.sh: iverilog and vvp must be on PATH"; exit 2; fi
if command -v yowasp-sby > /dev/null; then
    SBYCMD="yowasp-sby --yosys yowasp-yosys --smtbmc yowasp-yosys-smtbmc --witness yowasp-yosys-witness"
elif command -v sby > /dev/null; then SBYCMD="sby"; else
    echo "run_mutants.sh: neither yowasp-sby nor sby on PATH"; exit 2; fi
FILTER=${1:-.*}
avail=$(free -m | awk '/^Mem:/ {print $7}')
if [ "$avail" -lt 1500 ]; then
    echo "run_mutants.sh: only $avail MB available, not starting"
    exit 3
fi

# sim_ok <run_verilog_testbench.sh args...>: 0 pass, 1 testbench failure or timeout, 2 compile error (the mutant is broken, not killed)
sim_ok() {
    local out
    out=$(timeout 1800 "$SIM" "$@" 2>&1)   # wall clock; tb_host_race alone takes about 8 min
    local rc=$?
    case "$out" in *"COMPILE ERROR"*) return 2 ;; esac
    if [ "$rc" -ne 0 ]; then return 1; fi
    return 0
}
# stack_tbs <source dir>: the testbenches of the host link + bridge + FIFOs stack and of the bridge + pin matrix pair
stack_tbs() {
    local S=$1
    sim_ok "$TB/tb_host_readback.v" "$S/gp_host_link.v" "$S/gp_cfg_bridge.v" "$S/gp_wdr_stage.v" \
        "$S/gp_stream_fifos.v" "$S/gp_fifo.v" "$DLY" $CE || return $?
    sim_ok -D WDR_MODE=1 "$TB/tb_shell_pm.v" "$S/gp_cfg_bridge.v" "$S/gp_pinmat.v" "$S/gp_wdr_stage.v" "$DLY" $CE || return $?
    sim_ok "$TB/tb_host_race.v" "$S/gp_host_link.v" "$S/gp_cfg_bridge.v" "$S/gp_wdr_stage.v" \
        "$S/gp_stream_fifos.v" "$S/gp_fifo.v" "$DLY" $CE || return $?
    return 0
}
# run_set <set> <source dir>: 0 if every testbench of the set passes (mutant survived), 1 if one fails (killed),
# 2 if the mutant does not compile / the proof ends in an error
run_set() {
    local set=$1
    local S=$2
    local v
    case "$set" in
        wdr)
            for v in 0 1; do
                sim_ok -D WDR_MODE=$v "$TB/tb_wdr_stage.v" "$S/gp_wdr_stage.v" "$DLY" $CE || return $?
            done ;;
        bridge)
            for v in 0 1; do
                sim_ok -D WDR_MODE=$v "$TB/tb_cfg_bridge.v" "$S/gp_cfg_bridge.v" "$S/gp_wdr_stage.v" "$DLY" $CE || return $?
            done
            stack_tbs "$S" || return $? ;;
        host)
            "$IVERILOG" -g2001 -o "$M/base.vvp" "$TB/tb_host_link.v" "$TB/host_link_o8_wrap.v" "$S/gp_host_link.v" \
                > /dev/null 2>&1 || return 2
            [ "$(timeout 300 "$VVP" "$M/base.vvp" 2>&1 | grep "RESULT:" | tail -n 1)" = "RESULT: 0 errors" ] || return 1
            stack_tbs "$S" || return $? ;;
        abandon)     # abandoned-frame tests (fast fail), plus the base testbench for the well-formed frames
            sim_ok -D FASTFAIL "$TB/tb_host_abandon.v" "$S/gp_host_link.v" || return $?
            sim_ok -D FASTFAIL -D QUICK "$TB/tb_host_glitch.v" "$S/gp_host_link.v" || return $?
            "$IVERILOG" -g2001 -o "$M/base.vvp" "$TB/tb_host_link.v" "$TB/host_link_o8_wrap.v" "$S/gp_host_link.v" \
                > /dev/null 2>&1 || return 2
            [ "$(timeout 300 "$VVP" "$M/base.vvp" 2>&1 | grep "RESULT:" | tail -n 1)" = "RESULT: 0 errors" ] || return 1
            return 0 ;;
        holdoff)     # hold-off and FRM_N timing test (fast fail), plus the base testbench for the well-formed frames
            sim_ok -D FASTFAIL -D QUICK "$TB/tb_host_glitch.v" "$S/gp_host_link.v" || return $?
            "$IVERILOG" -g2001 -o "$M/base.vvp" "$TB/tb_host_link.v" "$TB/host_link_o8_wrap.v" "$S/gp_host_link.v" \
                > /dev/null 2>&1 || return 2
            [ "$(timeout 300 "$VVP" "$M/base.vvp" 2>&1 | grep "RESULT:" | tail -n 1)" = "RESULT: 0 errors" ] || return 1
            return 0 ;;
        fifo)
            for v in 4 2; do
                sim_ok -D FD=$v "$TB/tb_stream_fifos.v" "$S/gp_stream_fifos.v" "$S/gp_fifo.v" "$D/ce_lgate.v" \
                    "$D/ce_lword.v" || return $?
            done
            stack_tbs "$S" || return $? ;;
        pinmat)
            for v in 1 0; do
                sim_ok -D FAST_PAD=$v "$TB/tb_pinmat.v" "$S/gp_pinmat.v" "$S/gp_wdr_stage.v" "$DLY" $CE || return $?
            done
            for v in 1 0; do
                sim_ok -D WDR_MODE=$v "$TB/tb_shell_pm.v" "$S/gp_cfg_bridge.v" "$S/gp_pinmat.v" "$S/gp_wdr_stage.v" \
                    "$DLY" $CE || return $?
            done ;;
        formal)      # the pin-matrix proof and its covers (FAST_PAD = 1) on the mutated gp_pinmat: killed if the proof
                     # fails or a cover is no longer reached (a vacuous proof)
            mkdir -p "$M/fv"
            cp "$TB/pinmat_od.sby" "$TB/pinmat_od_fv.v" "$M/fv/"
            sed -i "s#^\.\./\.\./\.\./src/#$S/#" "$M/fv/pinmat_od.sby"
            (cd "$M/fv" && timeout 1200 $SBYCMD -f pinmat_od.sby prove_fast cover_fast > /dev/null 2>&1)
            local fp fc
            fp=$(cat "$M/fv/pinmat_od_prove_fast/status" 2>/dev/null)
            fc=$(cat "$M/fv/pinmat_od_cover_fast/status" 2>/dev/null)
            case "$fp" in FAIL*) return 1 ;; PASS*) ;; *) return 2 ;; esac
            case "$fc" in FAIL*) return 1 ;; PASS*) return 0 ;; esac
            return 2 ;;
    esac
    return 0
}
# ---- mutant table: id @@ file @@ test set @@ exact text (must occur once) @@ replacement @@ what the mutant breaks ----
exec 3<<'EOF'
W1 @@ gp_wdr_stage.v @@ wdr @@ always @(negedge clk or negedge rst_n) begin @@ always @(posedge clk or negedge rst_n) begin @@ WDR_MODE 1 stage loads at the rising edge
W2 @@ gp_wdr_stage.v @@ wdr @@ wdr_neg <= {W{1'b0}}; @@ wdr_neg <= {W{1'b1}}; @@ wdr_neg resets to ones
W3 @@ gp_wdr_stage.v @@ wdr @@ wdr_pos <= d; @@ wdr_pos <= wdr_pos; @@ WDR_MODE 0 stage never loads
W4 @@ gp_wdr_stage.v @@ wdr @@ (.A(wdr_neg), .X(q)) @@ (.A({wdr_neg[W-1:1], 1'b0}), .X(q)) @@ delay cell of bit 0 fed 0
W5 @@ gp_wdr_stage.v @@ wdr @@ assign q = wdr_pos; @@ assign q = d; @@ WDR_MODE 0 stage bypassed
H1 @@ gp_host_link.v @@ host @@ if (crc_nxt == 16'h0000) begin @@ if (1'b1) begin @@ frame CRC ignored
H2 @@ gp_host_link.v @@ host @@ crc_acc  <= 16'hFFFF; @@ crc_acc  <= 16'h0000; @@ BLOCK_READ data CRC starts at 0
H3 @@ gp_host_link.v @@ host @@ resp    <= reg_rdata; @@ resp    <= 8'h00; @@ bridged REG_READ answers 0
H4 @@ gp_host_link.v @@ host @@ if ((state == ST_IDLE) && irq_att) begin @@ if (1'b0) begin @@ no attention IRQ while idle
H5 @@ gp_host_link.v @@ host @@ if (len_left != 16'd0) begin @@ if (len_left > 16'd1) begin @@ BLOCK_READ sends one data byte too few
H6 @@ gp_host_link.v @@ host @@ (rx_byte <= 8'h07); @@ (rx_byte <= 8'h06); @@ REG_READ 0x07 not bridged
H7 @@ gp_host_link.v @@ host @@ 3'd2:    resp <= 8'hA5; @@ 3'd2:    resp <= 8'h5A; @@ BLOCK_READ trailer byte wrong
H8 @@ gp_host_link.v @@ host @@ resp    <= 8'hFF;             // crc_hi of no data @@ resp    <= 8'h00; @@ BLOCK_READ of length 0 answers a wrong CRC
HA1 @@ gp_host_link.v @@ host @@ op_alt   <= rx_byte[1] | (rx_byte[0] & rx_byte[4]); @@ op_alt   <= rx_byte[1]; @@ BLOCK_READ (0x11) decoded as BLOCK_LOAD
HA2 @@ gp_host_link.v @@ host @@ op_alt   <= rx_byte[1] | (rx_byte[0] & rx_byte[4]); @@ op_alt   <= rx_byte[1] | rx_byte[0]; @@ REG_WRITE (0x01) decoded as a read
HA3 @@ gp_host_link.v @@ host @@ 3'd1: mem_addr[7:0]  <= rx_byte; @@ 3'd1: mem_addr[15:8] <= rx_byte; @@ address byte 1 loaded into the high half
HA4 @@ gp_host_link.v @@ host @@ 3'd2: mem_addr[15:8] <= rx_byte; @@ 3'd2: mem_addr[7:0]  <= rx_byte; @@ address byte 2 loaded into the low half
H9 @@ gp_host_link.v @@ host @@ resp <= 8'h3C; last_ok <= 1'b0; crc_err <= 1'b1; @@ resp <= 8'h3C; last_ok <= 1'b0; crc_err <= 1'b1; mem_re <= op_alt; @@ mem_re pulses after a bad BLOCK_READ header
H10 @@ gp_host_link.v @@ host @@ (reg_addr >= 8'h02) && (reg_addr <= 8'h07); @@ (reg_addr >= 8'h03) && (reg_addr <= 8'h07); @@ REG_WRITE 0x02 (irq_mask) not bridged
R7 @@ gp_host_link.v @@ host @@ wire       rx_br       = (rx_byte >= 8'h02) && (rx_byte <= 8'h07); @@ wire       rx_br       = (rx_byte >= 8'h03) && (rx_byte <= 8'h07); @@ REG_READ 0x02 (irq_mask) not bridged, answers 0
H11 @@ gp_host_link.v @@ host @@ if ((state == ST_IDLE) && irq_att) begin @@ if (irq_att) begin @@ attention also raises HOST_IRQ during a frame
CK1 @@ gp_host_link.v @@ host @@ if (rx_byte == ~(reg_addr ^ mem_wdata)) begin @@ if (1'b1) begin @@ check byte ignored
CK2 @@ gp_host_link.v @@ host @@ if (rx_byte == ~(reg_addr ^ mem_wdata)) begin @@ if (rx_byte == ~mem_wdata) begin @@ check byte compared with the data only
CK3 @@ gp_host_link.v @@ host @@ byte_cnt  <= 3'd3;               // the check byte follows @@ byte_cnt  <= 3'd3; reg_we <= ra_br; @@ write committed when the data byte arrives, before the check byte
CK4 @@ gp_host_link.v @@ host @@ if (rx_byte == ~(reg_addr ^ mem_wdata)) begin @@ if (rx_byte == ~({5'd0, reg_addr[2:0]} ^ mem_wdata)) begin @@ check byte does not cover address bits 7:3
CK5 @@ gp_host_link.v @@ host @@ wire       ra_chk      = |reg_addr[7:1]; @@ wire       ra_chk      = ra_br; @@ addresses 0x08..0xFF take the unchecked 3-byte frame
K4 @@ gp_host_link.v @@ host @@ wire       ra_chk      = |reg_addr[7:1]; @@ wire       ra_chk      = |reg_addr[7:0]; @@ REG_WRITE 0x01 also waits for a 4th byte (base frame of 0x01 broken)
K6 @@ gp_host_link.v @@ host @@ reg [8:0]  sample_div; @@ reg [7:0]  sample_div; @@ bit-rate counter one bit too narrow: sample_div 8 bits (wrong first sample for large N)
K7 @@ gp_host_link.v @@ host @@ reg [7:0]  div_cnt;  @@ reg [6:0]  div_cnt;  @@ bit-rate counter one bit too narrow: div_cnt 7 bits (no bit tick for N >= 129)
B1 @@ gp_cfg_bridge.v @@ bridge @@ nclr <= 1'b0; @@ nclr <= 1'b1; @@ no power-on clear sweep
B2 @@ gp_cfg_bridge.v @@ bridge @@ end else if (!run_ctrl[eidx]) begin @@ end else begin @@ engine config writes not gated by run_ctrl
B3 @@ gp_cfg_bridge.v @@ bridge @@ if (is_bx && !run_ctrl[3]) begin @@ if (is_bx) begin @@ bx_block config writes not gated by run_ctrl
B4 @@ gp_cfg_bridge.v @@ bridge @@ wire        in_win = !(|mem_addr[15:14]); @@ wire        in_win = 1'b1; @@ byte addresses above 0x3FFF alias the map
B5 @@ gp_cfg_bridge.v @@ bridge @@ rx_pop     <= cfg_wdata[14:12]; @@ rx_pop     <= cfg_wdata[13:11]; @@ 0xE21 pop field shifted
B6 @@ gp_cfg_bridge.v @@ bridge @@ wire [7:0] e50_b1 = {rx_ovf[1], tx_ovf[1], rx_cnt[5:3], tx_cnt[5:3]}; @@ wire [7:0] e50_b1 = {tx_ovf[1], rx_ovf[1], rx_cnt[5:3], tx_cnt[5:3]}; @@ 0xE50 overflow flags of engine 1 swapped
B20 @@ gp_cfg_bridge.v @@ bridge @@ rword = {run_ctrl, busy_rb, e50_b2, e50_b1, e50_b0}; @@ rword = {run_ctrl, busy_rb, e50_b2[7:1], e50_b1[7], e50_b2[0], e50_b1[6:0], e50_b0}; @@ 0xE50 TX2 count moved back across a byte boundary (bit 0 in byte 1, bits 2:1 in byte 2)
B7 @@ gp_cfg_bridge.v @@ bridge @@ {2'b00, rx_ne, tx_full} @@ {2'b00, tx_full, rx_ne} @@ fifo_stat fields swapped
B8 @@ gp_cfg_bridge.v @@ bridge @@ tx_empty, rx_ne}); @@ rx_ne, tx_empty}); @@ irq_att sources swapped
B9 @@ gp_cfg_bridge.v @@ bridge @@ if (is_al) begin @@ if (1'b0) begin @@ 0x24C alias forwarded to the engine instead of run_ctrl
BL10 @@ gp_cfg_bridge.v @@ bridge @@ 2'd1:    cfg_wdata[15:8]  <= mem_wdata; @@ 2'd1:    cfg_wdata[23:16] <= mem_wdata; @@ byte lanes out of order
R1 @@ gp_cfg_bridge.v @@ bridge @@ wire        is_pm  = (wa[11:5] == 7'b1110000); @@ wire        is_pm  = (wa[11:4] == 8'b11100000); @@ pm_we only for 0xE00..0xE0F: output-pad words 0xE10..0xE1D never written
R2 @@ gp_pinmat.v @@ pinmat @@ .we(cfg_we && (cfg_addr == 32)), @@ .we(cfg_we && (cfg_addr[4:0] == 5'd0)), @@ the bypass word also written by 0xE00 (address bit 5 ignored): an in_sel E0 write overwrites it
R5 @@ gp_cfg_bridge.v @@ bridge @@ wire        is_al  = (wa[9:0] == 10'h24C); @@ wire        is_al  = (wa[7:0] == 8'h4C); @@ run_ctrl alias also at engine offsets 0x04C, 0x14C, 0x34C (raw sram0 word 0x4C swallowed)
R6a @@ gp_cfg_bridge.v @@ bridge @@ sr_req = sr_req | mem_wdata[3:0]; @@ sr_req = sr_req | {mem_wdata[3:1], 1'b0}; @@ REG_WRITE 0x04 cannot soft-reset E0
B11 @@ gp_cfg_bridge.v @@ bridge @@ wire        is_bx  = (wa[11:9] == 3'b110); @@ wire        is_bx  = (wa[11:10] == 2'b11); @@ bx_block range runs on over 0xE00..0xFFF
B12 @@ gp_cfg_bridge.v @@ bridge @@ wire        is_eng = !(&wa[11:10]); @@ wire        is_eng = !wa[11]; @@ engine range stops at 0x7FF (E2 never written)
B13 @@ gp_cfg_bridge.v @@ bridge @@ 8'h03:   run_ctrl <= mem_wdata[3:0]; @@ 8'h03:   run_ctrl <= {mem_wdata[3], mem_wdata[1], mem_wdata[2], mem_wdata[0]}; @@ REG_WRITE 0x03 bits 1 and 2 swapped
B14 @@ gp_cfg_bridge.v @@ bridge @@ 8'h05:   rx_pop   <= mem_wdata[2:0]; @@ 8'h05:   rx_pop   <= {1'b0, mem_wdata[1:0]}; @@ REG_WRITE 0x05 cannot pop RX2
B15 @@ gp_cfg_bridge.v @@ bridge @@ pipe_cfg <= 6'd0; irq_mask <= 8'd0; @@ pipe_cfg <= 6'd0; irq_mask <= 8'hFF; @@ irq_mask resets to all ones
B16 @@ gp_cfg_bridge.v @@ bridge @@ cfg_wdata[13:0] ^ {14{cfg_addr[5]}}}; @@ cfg_wdata[13:0] ^ {14{cfg_addr[5] | cfg_clr}}}; @@ the clear sweep writes ones into the bypass word's latches (filters on after reset instead of bypassed)
B17 @@ gp_cfg_bridge.v @@ bridge @@ |rx_cnt[2:0]}; @@ rx_cnt[0]}; @@ RX0 non-empty only for odd counts
B18 @@ gp_cfg_bridge.v @@ bridge @@ wire        is_al  = (wa[9:0] == 10'h24C); @@ wire        is_al  = (wa[9:2] == 8'h93); @@ run_ctrl alias swallows offsets 0x24C..0x24F
B19 @@ gp_cfg_bridge.v @@ bridge @@ 12'hE22: run_ctrl   <= cfg_wdata[3:0]; @@ 12'hE22: run_ctrl   <= cfg_wdata[4:1]; @@ 0xE22 run field shifted
SQ1 @@ gp_cfg_bridge.v @@ bridge @@ seq[b]             <= 1'b1;          // running: take run low first @@ seq[b]             <= 1'b1; soft_rst[b] <= 1'b1; @@ restart strobe fired while run is still high at the block
SQ2 @@ gp_cfg_bridge.v @@ bridge @@ end else if (!busy[b]) begin @@ end else begin @@ restart releases run without waiting for busy
SQ3 @@ gp_cfg_bridge.v @@ bridge @@ parameter SR_MIN     = 4 @@ parameter SR_MIN     = 2 @@ restart minimum shortened to 2 clocks (SR_MIN = 1 is refused at elaboration)
SQ4 @@ gp_cfg_bridge.v @@ bridge @@ assign blk_run = run_ctrl & ~seq; @@ assign blk_run = run_ctrl & ~{4{|seq}}; @@ a restart holds the sibling blocks' run outputs too
SQ5 @@ gp_cfg_bridge.v @@ bridge @@             seq      <= 4'd0; @@             seq      <= seq; @@ restart state not cleared by rst_n
SQ6 @@ gp_cfg_bridge.v @@ bridge @@ wire [3:0] busy_rb = busy | seq; @@ wire [3:0] busy_rb = busy; @@ busy read-back 0 during a restart
Q6 @@ gp_cfg_bridge.v @@ bridge @@ end else if (!busy[b]) begin @@ end else if (!busy[b] || !run_ctrl[b]) begin @@ sequence ends without waiting for busy once the host has stopped the block (a restart then runs while busy)
Q3 @@ gp_cfg_bridge.v @@ bridge @@ wire [3:0] busy_rb = busy | seq; @@ wire [3:0] busy_rb = busy | (seq & run_ctrl); @@ busy read-back drops in a sequence after a host stop; near-equivalent at the pins (only clocks with seq 1, run_ctrl 0, busy 0: the last sequence clock of a busy block, up to 3 clocks of a busy-free one; a REG_READ samples one clock), killed at the bridge ports by CB16 RB
SQ7 @@ gp_cfg_bridge.v @@ bridge @@ if (seq[b]) begin @@ if (seq[b] && !(sr_req[b] && (sc[b * SCW +: SCW] == SC_LAST) && !busy[b])) begin @@ a request in the release clock starts a new sequence (second strobe) instead of being absorbed
SQ8 @@ gp_cfg_bridge.v @@ bridge @@ end else if (sr_req[b]) begin @@ end else if (sr_req[b] && !(run_ctrl[b] && (sc[b * SCW +: SCW] == SC_LAST))) begin @@ a running block's request after a completed sequence is lost (sc left at SC_LAST)
SQ9 @@ gp_cfg_bridge.v @@ bridge @@ if (sc[b * SCW +: SCW] != SC_LAST) begin @@ if ((sc[b * SCW +: SCW] != SC_LAST) || busy[b]) begin @@ minimum counter not held while busy (wraps: extra strobes, late release)
F1 @@ gp_fifo.v @@ fifo @@ wire wr = push && (!full || rd) && !flush; @@ wire wr = push && !full && !flush; @@ push into a full FIFO with a pop is dropped
F2 @@ gp_fifo.v @@ fifo @@ assign drop  = push && full && !pop && !flush; @@ assign drop  = push && full && !flush; @@ overflow flagged although a pop made room
F3 @@ gp_fifo.v @@ fifo @@ wire rd = pop && !empty && !flush; @@ wire rd = pop && !flush; @@ pop of an empty FIFO underflows
F4 @@ gp_fifo.v @@ fifo @@ wptr <= wptr + 1'b1; @@ wptr <= wptr; @@ write pointer stuck
F5 @@ gp_stream_fifos.v @@ fifo @@ rx_ovf[k] <= 1'b0; @@ rx_ovf[k] <= rx_ovf[k]; @@ flush keeps rx_ovf
F6 @@ gp_stream_fifos.v @@ fifo @@ rx_h[g * 32 +: 32] & {32{!rx_empty[g]}}; @@ rx_h[g * 32 +: 32]; @@ empty RX head not 0
F7 @@ gp_stream_fifos.v @@ fifo @@ wire [2:0] rpush = eng_rx_push; @@ wire [2:0] rpush = eng_rx_push & ~{(pipe_cfg[1:0] == 2'd3) || (pipe_cfg[3:2] == 2'd3) || (pipe_cfg[5:4] == 2'd3), (pipe_cfg[1:0] == 2'd2) || (pipe_cfg[3:2] == 2'd2) || (pipe_cfg[5:4] == 2'd2), (pipe_cfg[1:0] == 2'd1) || (pipe_cfg[3:2] == 2'd1) || (pipe_cfg[5:4] == 2'd1)}; @@ piped engine does not fill its own RX FIFO (every rx_push must fill the engine's own RX FIFO)
R4 @@ gp_stream_fifos.v @@ fifo @@ sel_q <= pipe_cfg; @@ sel_q <= sel_q; @@ router source select never registered (TX data always from host)
F8 @@ gp_stream_fifos.v @@ fifo @@ hrej[i] = tx_push[i] && (|pipe_cfg[i * 2 +: 2]); @@ hrej[i] = 1'b0; @@ host push into a piped TX FIFO not flagged
F9 @@ gp_stream_fifos.v @@ fifo @@ case (sel_q[i * 2 +: 2]) @@ case (pipe_cfg[i * 2 +: 2]) @@ TX data source not registered (router change at a push edge)
F10 @@ gp_stream_fifos.v @@ fifo @@ rxd_q <= eng_rx_word; @@ rxd_q <= {eng_rx_word[95:1], 1'b0}; @@ captured engine word bit 0 stuck
F11 @@ gp_stream_fifos.v @@ fifo @@ 2'd2:    tpush[i] = eng_rx_push[1]; @@ 2'd2:    tpush[i] = eng_rx_push[2]; @@ router source 2 takes engine 2's pushes
R3 @@ gp_pinmat.v @@ pinmat @@ s1 <= 14'd0; s2 <= 14'd0; @@ s1 <= 14'h3FFF; s2 <= 14'h3FFF; @@ synchroniser resets to 1 instead of 0
R8 @@ gp_pinmat.v @@ pinmat @@ .dq({cfg_wdr[7], cfg_wdr[4:0]}) @@ .dq({1'b0, cfg_wdr[4:0]}) @@ cfg_od latch fed 0 (open drain can never be enabled)
P11 @@ gp_pinmat.v @@ pinmat @@ .we(cfg_we && (cfg_addr == g)) @@ .we(cfg_we && (cfg_addr[3:0] == g)) @@ in_sel words also written by 0x10..0x12 (uio pads 0..2)
P12 @@ gp_pinmat.v @@ pinmat @@ .we(cfg_we && (cfg_addr == 24 + g)) @@ .we(cfg_we && (cfg_addr == 23 + g)) @@ output-pad out_sel words one address low
P13 @@ gp_pinmat.v @@ pinmat @@ if ((cfg_addr[5:3] == 3'b011) && (cfg_addr[2:0] == k[2:0])) begin @@ if ((cfg_addr[5:3] == 3'b011) && (cfg_addr[1:0] == k[1:0])) begin @@ uo_en decode ignores address bit 2
P14 @@ gp_pinmat.v @@ pinmat @@ filt <= 14'd0; @@ filt <= 14'h3FFF; @@ spike filter resets to 1
P15 @@ gp_pinmat.v @@ pinmat @@ s1 <= 14'd0; s2 <= 14'd0; @@ s1 <= 14'd0; s2 <= 14'h3FFF; @@ second synchroniser stage resets to 1
P1 @@ gp_pinmat.v @@ pinmat @@ filt <= (h1 & h0 & s2) | (filt & (h1 | h0 | s2)); @@ filt <= (h0 & s2) | (filt & (h0 | s2)); @@ 2-sample spike filter
P2 @@ gp_pinmat.v @@ pinmat @@ uio_oe  <= mux_oe & ~(od & mux_d[7:0]); @@ uio_oe  <= mux_oe; @@ open drain does not release on 1
P3 @@ gp_pinmat.v @@ pinmat @@ uio_out <= ~od & mux_d[7:0]; @@ uio_out <= mux_d[7:0]; @@ open drain drives 1
P4 @@ gp_pinmat.v @@ pinmat @@ pin_out <= uo_en & mux_d[13:8]; @@ pin_out <= mux_d[13:8]; @@ uo_en ignored
P5 @@ gp_pinmat.v @@ pinmat @@ {20'd0, eng_oe} @@ {20'hFFFFF, eng_oe} @@ oe_mode 2 with a non-engine source drives
P6 @@ gp_pinmat.v @@ pinmat @@ bo[4 + (i % 4)]; @@ bo[i % 4]; @@ oe_mode 3 takes the wrong bo bit
P7 @@ gp_pinmat.v @@ pinmat @@ {8'd0, bo, 1'b1, 1'b0, pi} @@ {8'd0, bo, 1'b0, 1'b1, pi} @@ input pool constants swapped
P8 @@ gp_pinmat.v @@ pinmat @@ assign pi = (~filt_en & s2) @@ assign pi = (~filt_en & s1) @@ bypass skips one synchroniser stage
P9 @@ gp_pinmat.v @@ pinmat @@ assign eng_d  = e_pout_d; @@ assign eng_d  = e_pout; @@ FAST_PAD 1 takes the registered engine pins
P10 @@ gp_pinmat.v @@ pinmat @@ oe_mode[k * 2 +: 2] <= cfg_wdata[6:5]; @@ oe_mode[k * 2 +: 2] <= cfg_wdata[5:4]; @@ oe_mode field shifted
AW1 @@ gp_cfg_bridge.v @@ bridge @@ 2'd1:    cfg_wdata[15:8]  <= mem_wdata; @@ 2'd1:    cfg_wdata[7:0]   <= mem_wdata; @@ lane 1 written into lane 0
AW2 @@ gp_cfg_bridge.v @@ bridge @@ 2'd2:    cfg_wdata[23:16] <= mem_wdata; @@ 2'd2:    ; @@ lane 2 is never written
AW3 @@ gp_cfg_bridge.v @@ bridge @@ cfg_wdata[31:24] <= mem_wdata; @@ cfg_wdata[31:24] <= cfg_wdata[31:24]; @@ the commit does not load lane 3
AW4 @@ gp_cfg_bridge.v @@ bridge @@ if (mem_we && in_win) begin @@ if (mem_we) begin @@ lane writes outside 0x0000..0x3FFF are not ignored
PB1 @@ gp_cfg_bridge.v @@ bridge @@ cfg_wdata[13:0] ^ {14{cfg_addr[5]}}}; @@ cfg_wdata[13:0]}; @@ the bypass word is stored without the inversion (reset value would be right, every written value inverted)
PB2 @@ gp_cfg_bridge.v @@ bridge @@ if (is_pm || is_fb) begin @@ if (is_pm) begin @@ a write to 0xE20 gives no pin-matrix write enable
PB3 @@ gp_pinmat.v @@ pinmat @@ .we(cfg_we && (cfg_addr == 32)), .clr(cfg_clr), @@ .we(cfg_we && (cfg_addr == 32)), .clr(1'b0), @@ the bypass word is not cleared by the sweep (unknown until written)
PB4 @@ gp_pinmat.v @@ pinmat @@ assign pi = (~filt_en & s2) | (filt_en & filt); @@ assign pi = (filt_en & s2) | (~filt_en & filt); @@ the stored bypass word is read with the wrong polarity
PB5 @@ gp_pinmat.v @@ pinmat @@ .d(14'd0), .dq(cfg_wdr[13:0]), .q(filt_en)); @@ .d(14'd0), .dq({cfg_wdr[13:1], 1'b1}), .q(filt_en)); @@ bit 0 of the bypass word is stuck at filter on
PB6 @@ gp_pinmat.v @@ pinmat @@ if ((cfg_addr[5:3] == 3'b010) && (cfg_addr[2:0] == k[2:0])) begin @@ if ((cfg_addr[4:3] == 2'b10) && (cfg_addr[2:0] == k[2:0])) begin @@ oe_mode decode ignores address bit 5: a write to 0x30..0x37 changes the output enables
PB7 @@ gp_pinmat.v @@ pinmat @@ if ((cfg_addr[5:3] == 3'b011) && (cfg_addr[2:0] == k[2:0])) begin @@ if ((cfg_addr[4:3] == 2'b11) && (cfg_addr[2:0] == k[2:0])) begin @@ uo_en decode ignores address bit 5: a write to 0x38..0x3D changes the output enables
FM1 @@ gp_pinmat.v @@ formal @@ uio_out <= ~od & mux_d[7:0]; @@ uio_out <= mux_d[7:0]; @@ (proof) open drain drives 1
FM2 @@ gp_pinmat.v @@ formal @@ filt <= (h1 & h0 & s2) | (filt & (h1 | h0 | s2)); @@ filt <= (h0 & s2) | (filt & (h0 | s2)); @@ (proof) 2-sample spike filter
FM3 @@ gp_pinmat.v @@ formal @@ .dq({cfg_wdr[7], cfg_wdr[4:0]}) @@ .dq({1'b0, cfg_wdr[4:0]}) @@ (proof + covers) cfg_od latch fed 0: the proof passes vacuously, the open-drain covers must fail
AB1 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (1'b0 && receiving && frm_s) begin @@ link never returns to idle after an abandon (bytes are still dropped)
AB1b @@ gp_host_link.v @@ abandon @@ wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_s; @@ wire       sample_tick = receiving && (sample_div == 9'd0); @@ the byte sampled in the clock the rise reaches the chip is still accepted (cancel window one clock short)
AB2 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (frm_s) begin @@ FRM_N high also ends the answer in progress (every normal end of frame cuts the response)
AB3 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (sample_div == 9'd0)) begin @@ idle only when the sample counter is 0 (a short FRM_N pulse between ticks is missed)
AB4 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (bit_idx == 3'd0)) begin @@ idle only between bytes (a cut inside a byte leaves the link receiving)
AB5 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_d) begin @@ return to idle reads the frame line one clock late
AB5b @@ gp_host_link.v @@ abandon @@ wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_s; @@ wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_d; @@ byte gate reads the frame line one clock late (cancel window one clock short)
AB6 @@ gp_host_link.v @@ abandon @@ wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_s; @@ wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_m; @@ byte gate reads the frame line one clock early (cancels a byte that was already sampled)
AB7 @@ gp_host_link.v @@ abandon @@ state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte @@ state <= ST_OP  ;                                 // abandon: no answer, no IRQ, no write from this byte @@ abandon leaves the link receiving
AB8 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s) begin mem_we <= (state == ST_DAT) && (bit_idx == 3'd7); @@ the byte at the abandon is still written to memory
AB9 @@ gp_host_link.v @@ abandon @@ state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte @@ state <= ST_RESP; resp <= 8'h3C; resp_idx <= 4'd0; // abandon: no answer, no IRQ, no write from this byte @@ abandoned frame answered 3C
AB11 @@ gp_host_link.v @@ abandon @@ state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte @@ state <= ST_IDLE; pin_irq <= 1'b1;        // abandon: no answer, no IRQ, no write from this byte @@ abandoned frame raises the completion IRQ
AB12 @@ gp_host_link.v @@ abandon @@ state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte @@ state <= ST_IDLE; reg_we <= (reg_addr == 8'h04) && (byte_cnt == 3'd3); // abandon: no answer, no IRQ, no write from this byte @@ the cancelled check byte still writes the register
AB13 @@ gp_host_link.v @@ abandon @@ state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte @@ state <= ST_IDLE; div_reg <= 8'd7;      // abandon: no answer, no IRQ, no write from this byte @@ abandon corrupts the divider
RM1 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && !((state == ST_HDR || state == ST_CRC) && op_alt)) begin @@ no abandon of a BLOCK_READ request (header / header CRC)
RM2 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && !(state == ST_DAT && len_left > 16'd16)) begin @@ no abandon while more than 16 payload bytes are left
RM3 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (div_reg < 8'd16)) begin @@ no abandon at dividers >= 16
RM4 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && frm_d) begin @@ abandon needs FRM_N high for 2 clocks
RM5 @@ gp_host_link.v @@ abandon @@ crc_acc    <= 16'hFFFF; @@ crc_acc    <= crc_acc; @@ frame CRC not re-initialised at frame start
RM6 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (state != ST_CRC)) begin @@ no abandon in the CRC bytes
RM8 @@ gp_host_link.v @@ abandon @@ mem_we    <= 1'b1;   // mem_addr advances when the pulse is consumed @@ mem_we    <= !frm_m; @@ accepted payload byte dropped when FRM_N rises in the next clock
RM9 @@ gp_host_link.v @@ abandon @@ reg_we <= 1'b1; @@ reg_we <= !frm_m; @@ accepted checked REG_WRITE dropped when FRM_N rises in the next clock
RM10 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (state != ST_OP)) begin @@ no abandon inside the opcode byte
RN5 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && !((state == ST_REG) && (div_reg > 8'd64))) begin @@ no abandon in a register frame at dividers above 64
RN6 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && !((state == ST_REG) && (div_reg > 8'd8))) begin @@ no abandon in a register frame at dividers above 8 (N = 16, 32, 100, 255)
RN7 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && !((state == ST_REG) && (div_reg > 8'd16))) begin @@ no abandon in a register frame at dividers above 16 (N = 32, 100, 255)
HO1 @@ gp_host_link.v @@ holdoff @@ if (!rst_n)                 hi_cnt <= 8'd0; @@ if (!rst_n)                 hi_cnt <= 8'hFF; @@ hold-off counter resets to 0xFF (no hold-off after reset, a low FRM_N at the release starts a frame)
HO10 @@ gp_host_link.v @@ holdoff @@ if (!rst_n)                 hi_cnt <= 8'd0; @@ if (!rst_n)                 hi_cnt <= 8'd3; @@ hold-off counter pre-loaded to H-1 = 3 at reset
HO11 @@ gp_host_link.v @@ holdoff @@ if (!rst_n)                 hi_cnt <= 8'd0; @@ if (!rst_n)                 hi_cnt <= 8'd1; @@ hold-off counter pre-loaded to 1 at reset (a frame 1 clock after the release would be taken)
HO2 @@ gp_host_link.v @@ holdoff @@ else if (!frm_s)            hi_cnt <= 8'd0; @@ else if (1'b0)               hi_cnt <= 8'd0; @@ hold-off counter not cleared while FRM_N is low (counts frame time as idle time)
HO3a @@ gp_host_link.v @@ holdoff @@ wire       start_ok = (hi_cnt >= hold_min); @@ wire       start_ok = (hi_cnt > hold_min); @@ hold-off one clock too long (off by one)
HO3b @@ gp_host_link.v @@ holdoff @@ wire       start_ok = (hi_cnt >= hold_min); @@ wire       start_ok = (hi_cnt >= hold_min - 8'd1); @@ hold-off one clock too short (off by one)
HO4 @@ gp_host_link.v @@ holdoff @@ else if (hi_cnt != 8'hFF)   hi_cnt <= hi_cnt + 8'd1; @@ else                        hi_cnt <= hi_cnt + 8'd1; @@ hold-off counter wraps instead of saturating (long idle refuses a frame)
HO4b @@ gp_host_link.v @@ holdoff @@ else if (hi_cnt != 8'hFF)   hi_cnt <= hi_cnt + 8'd1; @@ else if (hi_cnt != 8'h7F)   hi_cnt <= hi_cnt + 8'd1; @@ hold-off counter saturates at 127 (dividers above 127 never start a frame)
HO5a @@ gp_host_link.v @@ holdoff @@ if (div_reg < 8'd4) hold_min = 8'd4; @@ if (div_reg < 8'd3) hold_min = 8'd4; @@ hold-off floor missing for N = 3 (H = 3 instead of 4)
HO5b @@ gp_host_link.v @@ holdoff @@ if (div_reg < 8'd4) hold_min = 8'd4; @@ if (div_reg < 8'd5) hold_min = 8'd5; @@ hold-off floor 5 instead of 4
HO5c @@ gp_host_link.v @@ holdoff @@ if (div_reg < 8'd4) hold_min = 8'd4; @@ if (1'b0) hold_min = 8'd4; @@ hold-off floor of 4 missing (H = N)
HO5d @@ gp_host_link.v @@ holdoff @@ else                hold_min = div_reg; @@ else                hold_min = {1'b0, div_reg[7:1]}; @@ hold-off is N/2 instead of N
HO6a @@ gp_host_link.v @@ holdoff @@ if (frm_fall && state == ST_IDLE && start_ok) begin @@ if (frm_fall && state == ST_IDLE && (start_ok || div_reg == 8'd1)) begin @@ hold-off bypassed at N = 1
HO6b @@ gp_host_link.v @@ holdoff @@ if (frm_fall && state == ST_IDLE && start_ok) begin @@ if (frm_fall && state == ST_IDLE && (start_ok || div_reg > 8'd100)) begin @@ hold-off bypassed at large dividers
HO6c @@ gp_host_link.v @@ holdoff @@ if (frm_fall && state == ST_IDLE && start_ok) begin @@ if (frm_fall && state == ST_IDLE && (start_ok || last_ok)) begin @@ hold-off bypassed when the last frame was good
HO6d @@ gp_host_link.v @@ holdoff @@ if (frm_fall && state == ST_IDLE && start_ok) begin @@ if (frm_fall && state == ST_IDLE && (start_ok || crc_err)) begin @@ hold-off bypassed when the last frame had a CRC error
HO7 @@ gp_host_link.v @@ holdoff @@ else if (!frm_s)            hi_cnt <= 8'd0; @@ else if (!frm_d)            hi_cnt <= 8'd0; @@ hold-off counter clear one clock late
HO8 @@ gp_host_link.v @@ holdoff @@ reg  [7:0] hi_cnt; @@ reg  [6:0] hi_cnt; @@ hold-off counter 7 bits wide
HO9 @@ gp_host_link.v @@ holdoff @@ if (frm_fall && state == ST_IDLE && start_ok) begin @@ if (frm_fall && start_ok) begin @@ frame start taken in any state (also during the answer)
EOF

# ---- loop and summary ----
rm -rf "$M"
mkdir -p "$M"
total=0
killed=0
bad=0
declare -A s_tot s_kill
while IFS= read -r line <&3; do
    [ -z "$line" ] && continue
    id=$(echo "$line" | awk -F ' @@ ' '{print $1}')
    echo "$id" | grep -Eqx "$FILTER" || continue
    file=$(echo "$line" | awk -F ' @@ ' '{print $2}')
    set=$(echo "$line" | awk -F ' @@ ' '{print $3}')
    old=$(echo "$line" | awk -F ' @@ ' '{print $4}')
    new=$(echo "$line" | awk -F ' @@ ' '{print $5}')
    what=$(echo "$line" | awk -F ' @@ ' '{print $6}')
    rm -rf "$M/src" "$M/fv"
    mkdir -p "$M/src"
    cp "$D"/*.v "$M/src/"
    python3 -I -c 'import sys
p, o, n = sys.argv[1:4]
s = open(p).read()
if s.count(o) != 1:
    sys.exit(3)
open(p, "w").write(s.replace(o, n))' "$M/src/$file" "$old" "$new"
    if [ $? -ne 0 ]; then
        echo "$id $file $set NOT-APPLIED ($what)"
        bad=$((bad + 1))
        continue
    fi
    total=$((total + 1))
    s_tot[$set]=$(( ${s_tot[$set]:-0} + 1 ))
    run_set "$set" "$M/src"
    r=$?
    if [ "$r" -eq 1 ]; then
        res=KILLED
        killed=$((killed + 1))
        s_kill[$set]=$(( ${s_kill[$set]:-0} + 1 ))
    elif [ "$r" -eq 0 ]; then
        res=SURVIVED
    else
        res=ERROR
        bad=$((bad + 1))
    fi
    echo "$id $file $set $res ($what)"
done
exec 3<&-
rm -rf "$M"
for set in wdr host abandon holdoff bridge fifo pinmat formal; do
    echo "set $set: ${s_kill[$set]:-0} killed of ${s_tot[$set]:-0}"
done
echo "mutants: $killed killed of $total ($bad not applied or broken)"
if [ "$killed" -ne "$total" ] || [ "$bad" -ne 0 ]; then exit 1; fi
exit 0
