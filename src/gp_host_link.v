`default_nettype none
// gp_host_link.v - 4-pin clk-synchronous host link of GPIHost.
// Built from an earlier verified host link: opcodes 0x01 and 0x02 for register addresses 0x00..0x01, and 0x10, behave
// bit-identically to it (its testbench, co-simulations with exact load-clock counts and a sampling-margin sweep pass
// unchanged). Changes: div_cnt 8 bits and sample_div 9 bits; REG_WRITE check byte for addresses >= 0x02.
//
// Pins (synchronous to clk; the host drives the clock):
//   pin_frm  in   frame strobe, active low (2-flop synchroniser)      pin_din  in   host data, LSB first (2-flop sync)
//   pin_dout out  answer, registered                                  pin_irq  out  registered, see below
// Bit period = N clocks (register 0x00, reset 4, writes clamp to >= 1). Frames, LSB first per byte:
//   0x01 REG_WRITE  01 addr data                   -> A5, for addr 0x00 (divider, here) and 0x01 (ignored): original frame
//                   01 addr data chk                -> addr >= 0x02 carries chk = ~(addr ^ data). Match: A5 and, for
//                                                     0x02..0x07, a reg_we pulse to the bridge with the data on
//                                                     mem_wdata (others ignored). Mismatch: nothing written, no pulse,
//                                                     answer 3C, crc_err set, last_ok cleared (as a BLOCK_LOAD CRC error)
//   0x02 REG_READ   02 addr                        -> value. 0x00 divider, 0x01 {6'b0, crc_err, last_ok} (read clears
//                                                     crc_err, sets last_ok), 0x02..0x07 reg_rdata from the bridge
//                                                     (taken one clock after the address byte), others 0x00
//   0x10 BLOCK_LOAD 10 alo ahi llo lhi data[len] chi clo -> A5 / 3C (CRC error). Bytes stream to mem_we/mem_addr/
//                                                     mem_wdata as they arrive (no payload buffer)
//   0x11 BLOCK_READ 11 alo ahi llo lhi chi clo     -> header CRC good: data[len] chi clo A5; bad: 3C.
//                                                     data[k] = mem_rdata at mem_addr = addr + k, sampled in the clock
//                                                     in which mem_re is 1 (one mem_re pulse per data byte, never on a
//                                                     bad header). chi clo = CRC-16/CCITT-FALSE over data[len] only
//                                                     (init 0xFFFF, MSB first): the host's CRC over data + chi + clo is 0
//   anything else  -> F0
// CRC everywhere: CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection, no final xor), MSB-first CRC bytes.
// Answer framing: each answer byte takes 10 bit slots on the free-running bit tick: lead 0, 8 data bits LSB first,
// trail 0. A BLOCK_READ answer is its bytes back to back (10 slots each). One slot after the last byte, pin_irq is
// high for one clock (frame completion). While idle, pin_irq is also high whenever irq_att is (the bridge's masked
// FIFO/engine attention, optional masked attention when idle); with the reset mask 0 this never happens.
// Frame timing on FRM_N. H = max(N, 4) clocks:
//   - A frame ends when FRM_N is high. A byte whose last bit is sampled while the chip sees FRM_N high is dropped and the
//     link goes back to idle at once: no answer, no completion IRQ, no mem_we / reg_we from that byte. Bytes accepted
//     before stay committed (BLOCK_LOAD words are written as they arrive). Bit j of a frame is accepted if FRM_N rises no
//     earlier than floor(N/2) + 1 clocks into it, so at the normal end of a frame FRM_N stays low until the last bit has
//     been presented for that long (measured by tb_host_glitch.v, section S4).
//   - A frame start (FRM_N falls) is taken only if the link is idle and FRM_N was high for at least H clocks before the
//     fall. Otherwise the fall is ignored, and so is the whole frame after it, until FRM_N falls again after a high of H
//     clocks (a frame is never taken up in the middle). So a high glitch of fewer than H clocks inside a frame abandons it
//     and the host's remaining bytes are ignored; a glitch of H clocks or more abandons it and then starts a new frame at
//     its end (the remaining bytes are parsed as a new frame; only a header check before BLOCK_LOAD commits would close it).
//   - A frame cut before its first data bit (FRM_N low shorter than the first sample point, e.g. a low glitch on an idle
//     FRM_N) is abandoned like any other: silent, no answer. FRM_N held low with DIN = 0 still decodes as opcode 0x00
//     and answers F0.
//   - After an abandon the host keeps FRM_N high for at least H clocks before the next frame. The same after reset: keep
//     FRM_N high for at least 4 clocks (H at the reset divider 4) after rst_n rises before the first frame, and never hold
//     FRM_N low across the release of reset (the synchronisers reset to 1, so a low FRM_N would show as a false frame start;
//     with the counter at 0 it is refused instead). Measured (tb_host_glitch.v S5): the first frame is taken if the pin was
//     sampled high at 2 or more clock edges after the release and refused entirely if at 1; the 4 clocks of the host rule
//     leave 2 clocks of margin. Normal frames need nothing: the answer keeps FRM_N high for at least 10 bit periods.
module gp_host_link (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pin_frm,
    input  wire        pin_din,
    output reg         pin_dout,
    output reg         pin_irq,
    output reg         mem_we,
    output reg         mem_re,
    output reg  [15:0] mem_addr,
    output reg  [7:0]  mem_wdata,
    input  wire [7:0]  mem_rdata,
    output reg         reg_we,
    output reg  [7:0]  reg_addr,
    input  wire [7:0]  reg_rdata,
    input  wire        irq_att
);

    localparam ST_IDLE = 3'd0, ST_OP = 3'd1, ST_REG = 3'd2,
               ST_HDR  = 3'd3, ST_DAT = 3'd4, ST_CRC = 3'd5, ST_RESP = 3'd6;

    // ---- 2FF input synchronisers ----
    reg frm_m, frm_s, frm_d, din_m, din_s;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            frm_m <= 1'b1; frm_s <= 1'b1; frm_d <= 1'b1;
            din_m <= 1'b0; din_s <= 1'b0;
        end else begin
            frm_m <= pin_frm; frm_s <= frm_m; frm_d <= frm_s;
            din_m <= pin_din; din_s <= din_m;
        end
    end
    wire frm_fall = frm_d & ~frm_s;

    // ---- bit-rate divider (compare with ">=", so a smaller new divider cannot be overrun). div_reg itself is written
    //      (and reset to 4) in the FSM block only, so it has a single driver ----
    reg [7:0]  div_reg;
    reg [7:0]  div_cnt;       // 8 bits: it never exceeds div_reg - 1 <= 254
    wire bit_tick = (div_cnt >= (div_reg - 8'd1));

    // ---- hold-off: clocks FRM_N has been high, saturating at 255, set to 0 by reset (so it also holds off a frame
    //      start right after reset). A frame start is taken only if it reached H = max(div_reg, 4) before the fall ----
    reg  [7:0] hi_cnt;
    reg  [7:0] hold_min;
    always @* begin
        if (div_reg < 8'd4) hold_min = 8'd4;
        else                hold_min = div_reg;
    end
    wire       start_ok = (hi_cnt >= hold_min);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)                 hi_cnt <= 8'd0;
        else if (!frm_s)            hi_cnt <= 8'd0;
        else if (hi_cnt != 8'hFF)   hi_cnt <= hi_cnt + 8'd1;
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)        div_cnt <= 8'd0;
        else if (bit_tick) div_cnt <= 8'd0;
        else               div_cnt <= div_cnt + 8'd1;
    end

    // ---- CRC-16/CCITT-FALSE, MSB-first, tableless ----
    function [15:0] crc16_byte;
        input [15:0] c;
        input [7:0]  b;
        integer i;
        reg [15:0] v;
        begin
            v = c ^ {b, 8'h00};
            for (i = 0; i < 8; i = i + 1) begin
                if (v[15]) v = (v << 1) ^ 16'h1021;
                else       v = v << 1;
            end
            crc16_byte = v;
        end
    endfunction

    // ---- main FSM ----
    reg [2:0]  state;
    reg [2:0]  bit_idx;
    reg [6:0]  shift;         // the 7 bits received so far
    reg [2:0]  byte_cnt;      // counts bytes after opcode (1..4 for header)
    reg [7:0]  opcode;
    reg [15:0] addr_reg;
    reg [15:0] len_left;      // BLOCK_LOAD: data bytes left; BLOCK_READ: data bytes still to fetch
    reg [15:0] crc_acc;       // receive CRC; during a BLOCK_READ answer, the CRC over the data sent so far
    reg [8:0]  sample_div;    // 9 bits: at most N - 1 + N/2 <= 381
    reg        crc_phase;     // 0 = expecting crc_hi, 1 = expecting crc_lo
    reg [7:0]  resp;
    reg [3:0]  resp_idx;      // 0 = lead slot, 1..8 = data bits LSB first, 9 = trail, 10 = end of byte
    reg        last_ok, crc_err;
    reg        rd_mode;       // the answer in progress is a BLOCK_READ stream
    reg [2:0]  rd_tail;       // BLOCK_READ trailer: 0 none loaded, 1 crc_hi, 2 crc_lo, 3 A5 loaded, 4 A5 is the last byte
    reg        rd_pend;       // REG_READ of a bridged register: take reg_rdata in the next clock

    wire       receiving   = (state != ST_IDLE) && (state != ST_RESP);
    wire       sample_tick = receiving && (sample_div == 9'd0) && !frm_s;   // FRM_N high: the byte is dropped (abandon)
    wire [7:0] rx_byte     = {din_s, shift};
    wire       rx_br       = (rx_byte >= 8'h02) && (rx_byte <= 8'h07);    // bridged register, address byte arriving
    wire       ra_br       = (reg_addr >= 8'h02) && (reg_addr <= 8'h07);  // bridged register, address latched
    wire       ra_chk      = |reg_addr[7:1];                               // REG_WRITE carries a check byte (>= 0x02)

    // one CRC network: the received byte while receiving, the read byte while answering
    reg [7:0] crc_in;
    always @* begin
        if (state == ST_RESP) begin
            crc_in = mem_rdata;
        end else begin
            crc_in = rx_byte;
        end
    end
    wire [15:0] crc_nxt = crc16_byte(crc_acc, crc_in);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_IDLE; bit_idx <= 3'd0; shift <= 7'd0; byte_cnt <= 3'd0;
            opcode <= 8'd0; reg_addr <= 8'd0; addr_reg <= 16'd0; len_left <= 16'd0;
            crc_acc <= 16'hFFFF; sample_div <= 9'd0; crc_phase <= 1'b0;
            resp <= 8'd0; resp_idx <= 4'd0;
            last_ok <= 1'b0; crc_err <= 1'b0;
            pin_dout <= 1'b0; pin_irq <= 1'b0;
            mem_we <= 1'b0; mem_addr <= 16'd0; mem_wdata <= 8'd0;
            div_reg <= 8'd4;
            mem_re <= 1'b0; reg_we <= 1'b0;
            rd_mode <= 1'b0; rd_tail <= 3'd0; rd_pend <= 1'b0;
        end else begin
            pin_irq <= 1'b0;
            if ((state == ST_IDLE) && irq_att) begin
                pin_irq <= 1'b1;
            end
            mem_we <= 1'b0;
            mem_re <= 1'b0;
            reg_we <= 1'b0;
            if (mem_we) begin
                mem_addr <= mem_addr + 16'd1;
            end
            // BLOCK_READ fetch: the byte at mem_addr is taken in the clock in which mem_re is high
            if (mem_re) begin
                resp     <= mem_rdata;
                crc_acc  <= crc_nxt;
                mem_addr <= mem_addr + 16'd1;
                len_left <= len_left - 16'd1;
            end
            // bridged REG_READ: the bridge answers for reg_addr, latched one clock ago
            if (rd_pend) begin
                resp    <= reg_rdata;
                rd_pend <= 1'b0;
            end

            // no watchdog: FRM_N held low with DIN=0 decodes as an all-zero frame (bad opcode -> F0)

            // ---- frame start ----
            if (frm_fall && state == ST_IDLE && start_ok) begin
                state      <= ST_OP;
                bit_idx    <= 3'd0;
                shift      <= 7'd0;
                byte_cnt   <= 3'd0;
                crc_acc    <= 16'hFFFF;
                crc_phase  <= 1'b0;
                // first sample in the middle of bit 0 (N - 1 + N/2 clocks after the frame-start event)
                sample_div <= {1'b0, div_reg} - 9'd1 + {2'd0, div_reg[7:1]};
            // ---- bit reception ----
            end else if (sample_tick) begin
                shift <= rx_byte[7:1];
                if (bit_idx == 3'd7) begin
                    bit_idx <= 3'd0;
                    case (state)
                        ST_OP: begin
                            opcode   <= rx_byte;
                            byte_cnt <= 3'd1;
                            crc_acc  <= crc_nxt;          // crc_acc is 0xFFFF here (set at frame start)
                            case (rx_byte)
                                8'h01, 8'h02: state <= ST_REG;
                                8'h10, 8'h11: state <= ST_HDR;
                                default: begin
                                    resp <= 8'hF0; last_ok <= 1'b0;
                                    state <= ST_RESP; resp_idx <= 4'd0;
                                end
                            endcase
                        end
                        ST_REG: begin
                            crc_acc <= crc_nxt;
                            if (byte_cnt == 3'd1) begin
                                reg_addr <= rx_byte;
                                byte_cnt <= 3'd2;
                                if (opcode == 8'h02) begin
                                    if (rx_byte == 8'h00) begin
                                        resp <= div_reg;
                                    end else if (rx_byte == 8'h01) begin
                                        resp <= {6'b0, crc_err, last_ok};
                                    end else begin
                                        resp <= 8'h00;
                                    end
                                    if (rx_br) begin
                                        rd_pend <= 1'b1;
                                    end
                                    resp_idx <= 4'd0; state <= ST_RESP;
                                    last_ok  <= 1'b1; crc_err <= 1'b0;
                                end
                            end else if (byte_cnt == 3'd2) begin
                                if (ra_chk) begin
                                    mem_wdata <= rx_byte;            // checked REG_WRITE: hold the data byte,
                                    byte_cnt  <= 3'd3;               // the check byte follows
                                end else begin
                                    if (reg_addr == 8'h00) begin
                                        if (rx_byte == 8'h00) begin
                                            div_reg <= 8'd1;
                                        end else begin
                                            div_reg <= rx_byte;
                                        end
                                    end
                                    resp <= 8'hA5; last_ok <= 1'b1; crc_err <= 1'b0;
                                    resp_idx <= 4'd0; state <= ST_RESP;
                                end
                            end else begin
                                // check byte: the write happens only if it equals ~(addr ^ data)
                                if (rx_byte == ~(reg_addr ^ mem_wdata)) begin
                                    if (ra_br) begin
                                        reg_we <= 1'b1;
                                    end
                                    resp <= 8'hA5; last_ok <= 1'b1; crc_err <= 1'b0;
                                end else begin
                                    resp <= 8'h3C; crc_err <= 1'b1; last_ok <= 1'b0;   // as a frame CRC error
                                end
                                resp_idx <= 4'd0; state <= ST_RESP;
                            end
                        end
                        ST_HDR: begin
                            crc_acc  <= crc_nxt;
                            byte_cnt <= byte_cnt + 3'd1;
                            case (byte_cnt)
                                3'd1: addr_reg[7:0]  <= rx_byte;
                                3'd2: addr_reg[15:8] <= rx_byte;
                                3'd3: len_left[7:0]  <= rx_byte;
                                3'd4: begin
                                    len_left[15:8] <= rx_byte;
                                    if (opcode == 8'h11) begin
                                        state <= ST_CRC;              // BLOCK_READ: the header CRC follows
                                    end else if ({rx_byte, len_left[7:0]} == 16'h0000) begin
                                        state <= ST_CRC;
                                    end else begin
                                        mem_addr <= addr_reg;
                                        state    <= ST_DAT;
                                    end
                                end
                                default: ;
                            endcase
                        end
                        ST_DAT: begin
                            crc_acc   <= crc_nxt;
                            mem_wdata <= rx_byte;
                            mem_we    <= 1'b1;   // mem_addr advances when the pulse is consumed
                            if (len_left <= 16'd1) begin
                                state <= ST_CRC;
                            end else begin
                                len_left <= len_left - 16'd1;
                            end
                        end
                        ST_CRC: begin
                            crc_acc <= crc_nxt;
                            if (crc_phase) begin
                                resp_idx <= 4'd0;
                                state    <= ST_RESP;
                                if (crc_nxt == 16'h0000) begin
                                    last_ok <= 1'b1; crc_err <= 1'b0;
                                    if (opcode == 8'h11) begin
                                        // BLOCK_READ with a good header: stream data, CRC, A5
                                        rd_mode  <= 1'b1;
                                        crc_acc  <= 16'hFFFF;
                                        mem_addr <= addr_reg;
                                        if (len_left == 16'd0) begin
                                            resp    <= 8'hFF;             // crc_hi of no data
                                            rd_tail <= 3'd1;
                                        end else begin
                                            mem_re  <= 1'b1;              // fetch data[0] in the next clock
                                            rd_tail <= 3'd0;
                                        end
                                    end else begin
                                        resp <= 8'hA5;
                                    end
                                end else begin
                                    resp <= 8'h3C; last_ok <= 1'b0; crc_err <= 1'b1;
                                end
                            end
                            crc_phase <= ~crc_phase;
                        end
                        default: ;
                    endcase
                end else begin
                    bit_idx <= bit_idx + 3'd1;
                end
                sample_div <= {1'b0, div_reg - 8'd1};
            end else if (receiving && sample_div != 9'd0) begin
                sample_div <= sample_div - 9'd1;
            end

            // ---- response shift-out ----
            if (state == ST_RESP && bit_tick) begin
                case (resp_idx)
                    4'd0: begin pin_dout <= 1'b0;    resp_idx <= 4'd1; end // lead slot
                    4'd1: begin pin_dout <= resp[0]; resp_idx <= 4'd2; end
                    4'd2: begin pin_dout <= resp[1]; resp_idx <= 4'd3; end
                    4'd3: begin pin_dout <= resp[2]; resp_idx <= 4'd4; end
                    4'd4: begin pin_dout <= resp[3]; resp_idx <= 4'd5; end
                    4'd5: begin pin_dout <= resp[4]; resp_idx <= 4'd6; end
                    4'd6: begin pin_dout <= resp[5]; resp_idx <= 4'd7; end
                    4'd7: begin pin_dout <= resp[6]; resp_idx <= 4'd8; end
                    4'd8: begin pin_dout <= resp[7]; resp_idx <= 4'd9; end
                    4'd9: begin
                        pin_dout <= 1'b0; resp_idx <= 4'd10;              // trail slot
                        if (rd_mode) begin                                // BLOCK_READ: load the next answer byte
                            if (len_left != 16'd0) begin
                                mem_re <= 1'b1;
                            end else begin
                                case (rd_tail)
                                    3'd0:    resp <= crc_acc[15:8];
                                    3'd1:    resp <= crc_acc[7:0];
                                    3'd2:    resp <= 8'hA5;
                                    default: ;
                                endcase
                                rd_tail <= rd_tail + 3'd1;
                            end
                        end
                    end
                    default: begin
                        if (rd_mode && (rd_tail != 3'd4)) begin
                            pin_dout <= 1'b0; resp_idx <= 4'd1;          // lead slot of the next byte
                        end else begin
                            pin_dout <= 1'b0; pin_irq <= 1'b1; resp_idx <= 4'd0; state <= ST_IDLE;
                            rd_mode  <= 1'b0;
                        end
                    end
                endcase
            end

            // ---- abandoned frame: FRM_N high while a frame is being received ends it, with no answer ----
            if (receiving && frm_s) begin
                state <= ST_IDLE;                                 // abandon: no answer, no IRQ, no write from this byte
            end
        end
    end
endmodule
`default_nettype wire
