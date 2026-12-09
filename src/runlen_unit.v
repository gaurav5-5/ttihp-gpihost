// runlen_unit.v - consecutive-equal-bit (run-length) counter with stuff control.
//
// Two modes, selected by cfg_mode:
//   cfg_mode = 0  INSERT  : wire-side bit stuffing (CAN/USB/FD).
//   cfg_mode = 1  REMOVE  : wire-side de-stuffing.
// cfg_limit [3:0]: maximum number of consecutive equal bits before a stuff
// bit is inserted (insert mode) / expected as stuff (remove mode).
//   CAN  -> 5,  USB -> 6.  cfg_limit == 0 disables stuffing entirely
//   (wire passes through, err_flag never asserted).
// cfg_ones_only:
//   0 = a run is consecutive equal bits of EITHER polarity (CAN: limit 5).
//   1 = only a run of ONES counts; a 0 clears the run and is never counted, and
//       the stuff bit is a 0 (USB 7.1.9: limit 6; HDLC: limit 5).
//
// ---------------- INSERT mode (cfg_mode = 0) ----------------
// The module forwards every accepted input bit and inserts one complementary
// bit after cfg_limit consecutive equal bits:
//   - On each cycle with bit_valid=1 (in the RUN state) the input bit is
//     forwarded combinationally on bit_out in the SAME cycle.
//   - When the run counter reaches cfg_limit, the NEXT cycle is a STUFF
//     cycle: bit_out = ~(last run polarity), stuff_insert pulses for one
//     cycle, and the input is NOT accepted that cycle (bit_valid is
//     ignored; the sender must re-present the bit on the following cycle).
//   - After the stuff bit, the stuff bit itself counts as the first bit of
//     a new run of the opposite polarity (last_bit <= ~old, run_count <= 1).
//   - err_flag is never asserted in insert mode (the input may carry any
//     bit pattern; stuffing keeps the output legal).
//
// ---------------- REMOVE mode (cfg_mode = 1) ----------------
//   - bit_valid bits are forwarded combinationally on bit_out, EXCEPT a
//     stuff bit: when run_count == cfg_limit and the incoming bit differs
//     from the run polarity, that bit is the (inverse) stuff bit and is
//     DROPPED: stuff_remove pulses for one cycle, bit_out is NOT valid for
//     that bit (consumer must ignore it), and the run trackers treat it as
//     the first bit of a new opposite-polarity run (last_bit <= new bit,
//     run_count <= 1), mirroring insert-mode behaviour.
//   - If run_count == cfg_limit and the incoming bit EQUALS the run
//     polarity, the stuff bit is missing: err_flag pulses for one cycle,
//     the bit is forwarded, run_count saturates at cfg_limit+1.
//     (For cfg_limit = 6 this fires on the 7th equal bit; for cfg_limit = 5
//     on the 6th - the bus-off condition in both CAN and USB.)
//   - cfg_limit == 0 passes everything through with only run tracking.
//
// Outputs:
//   bit_out       combinational forward of the accepted input bit (insert:
//                 or the stuff bit during a STUFF cycle). NOT registered.
//   stuff_insert  high during the cycle a stuff bit is emitted (insert mode).
//   stuff_remove  high during the cycle a stuff bit is dropped (remove mode).
//   err_flag      high during the cycle a missing-stuff-bit is detected
//                 (remove mode only). All three are combinational, i.e. they
//                 are concurrent with the bit they describe (bit_out valid
//                 semantics apply: insert cycle -> bit_out IS the stuff bit).
//
// Reset: asynchronous, active low. run_count, last_bit and state reset to
// run_count = 0, last_bit = 0, state = RUN.
// clr: synchronous, priority over everything else; the same three values.
// The engine's soft reset and its side action clear drive it, so that a soft reset engine and a new frame start with no run in
// progress. clr = 0: the cell as measured.
module runlen_unit (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       clr,
    input  wire       bit_in,
    input  wire       bit_valid,
    input  wire [3:0] cfg_limit,
    input  wire       cfg_mode,      // 0 = insert, 1 = remove
    input  wire       cfg_ones_only, // 0 = equal bits of either polarity, 1 = ones only
    output wire       bit_out,
    output wire       stuff_insert,
    output wire       stuff_remove,
    output wire       err_flag
);

    localparam S_RUN   = 1'b0;
    localparam S_STUFF = 1'b1;

    reg        state;
    reg [3:0]  run_count;
    reg        last_bit;

    wire        stuffing_on  = (cfg_limit != 4'd0);
    /* verilator lint_off UNUSEDSIGNAL */   // run_full is not read (ins_full and rem_full are used); kept as in the measured cell
    wire        run_full     = (run_count >= cfg_limit);
    /* verilator lint_on UNUSEDSIGNAL */
    wire        same_bit     = (run_count != 4'd0) && (bit_in == last_bit);
    wire [3:0]  run_sat      = (run_count == 4'hF) ? 4'hF : run_count + 4'd1;
    wire [3:0]  run_inc      = cfg_ones_only ? (bit_in ? run_sat : 4'd0)
                                             : (same_bit ? run_sat : 4'd1);

    // INSERT mode locals
    wire        ins_accept   = bit_valid && (state == S_RUN);
    wire [3:0]  ins_run_next = run_inc;
    wire        ins_full     = stuffing_on && (ins_run_next >= cfg_limit);

    // REMOVE mode locals (strobes gated by bit_valid and remove mode)
    wire        rem_active   = cfg_mode && bit_valid;
    wire        rem_full     = stuffing_on && (run_count >= cfg_limit);
    wire        rem_drop     = rem_active && rem_full && (bit_in != last_bit);
    wire        rem_err      = rem_active && rem_full && (bit_in == last_bit);

    // combinational output bit and strobes (all concurrent with the event)
    assign bit_out = (state == S_STUFF) ? ~last_bit : bit_in;

    assign stuff_insert = (state == S_STUFF);
    assign stuff_remove = rem_drop;
    assign err_flag     = rem_err;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_RUN;
            run_count    <= 4'd0;
            last_bit     <= 1'b0;
        end else if (clr) begin
            state        <= S_RUN;
            run_count    <= 4'd0;
            last_bit     <= 1'b0;
        end else begin
            if (state == S_STUFF) begin
                // stuff bit was emitted this cycle; ignore bit_in.
                state     <= S_RUN;
                last_bit  <= ~last_bit;
                if (cfg_ones_only) run_count <= 4'd0;
                else               run_count <= 4'd1;
            end else if (!cfg_mode) begin
                // INSERT
                if (ins_accept) begin
                    last_bit  <= bit_in;
                    if (ins_full) begin
                        state     <= S_STUFF;
                        run_count <= ins_run_next; // value irrelevant; STUFF resets to 1
                    end else begin
                        run_count <= ins_run_next;
                    end
                end
            end else begin
                // REMOVE
                if (bit_valid) begin
                    if (rem_drop) begin
                        // stuff bit seen: drop it, it opens a new run of its own polarity
                        last_bit     <= bit_in;
                        if (cfg_ones_only) run_count <= 4'd0;
                        else               run_count <= 4'd1;
                    end else if (rem_err) begin
                        // missing stuff bit: flag, forward bit, saturate run
                        run_count <= (run_count == 4'hF) ? 4'hF : run_count + 4'd1;
                        // last_bit unchanged (same polarity run continues)
                    end else begin
                        last_bit  <= bit_in;
                        run_count <= run_inc;
                    end
                end
            end
        end
    end

endmodule
