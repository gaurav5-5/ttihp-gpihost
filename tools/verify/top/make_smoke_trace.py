#!/usr/bin/env python3
"""make_smoke_trace.py: write the frame list of the chip smoke test (test/smoke.trace) with the toolchain in tools/gpihost.

Usage: make_smoke_trace.py <out.trace> [<arch.json>]   (default arch: tools/gpihost/arch/N16_K16.json)
The LUT fabric design is compiled in a temporary directory beside <out.trace>.
One frame per line: "<byte count> <bytes in hex, in send order>".

A second file is written beside the first, <out>_e0.trace (test/smoke_e0.trace): the frames of the E0 stage of the test.
They stop every block, load a UART transmitter into E0 (8N1, LSB first, E0_UART_BIT clocks per bit, TX line on E0
signal 1), route that signal to uo_out[2], write E0_UART_BYTES into the E0 TX FIFO and start E0. The file's first line
is a comment that carries what the test expects on the pin: "# uart clocks_per_bit=<n> bytes=<hex> <hex> ...".
"""
import os
import sys
import tempfile

TOOLS = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, TOOLS)
from gpihost import gpasm, bxmap, gpmodel

E0_PDL = """
# E0: samples constant-1 input (4 bits) on 6-clock slot and pushes RX word -> piped to E2 TX FIFO!
ctrl pre=0 msb=1
thr 4
timing T6 period=6
char SMP e0=smp
slot S0 timing=T6 rep=forever s0=SMP
row scope=S0 when=bitcnt goto=S0 do=push
"""

E2_PDL = """
# E2: 1-clock toggle on pout[0] while pulling piped word from TX FIFO on pout[1]
ctrl pre=0 msb=1
timing T1 period=1
char HI e0=d1
char LO e0=d0
slot S0 timing=T1 next=S1 s0=HI
slot S1 timing=T1 next=S0 s0=LO
row scope=S0 when=fifo goto=S1 do=pull
"""

# E0 stage: the UART transmitter of the manual (docs/gpihost-tools/src/examples/uart_tx.pdl) at 10 clocks per bit.
# Not fewer: with a byte waiting, the row leaves IDLE right after STOP entered it, so two slot changes follow each
# other faster than one slot-table prefetch takes. Measured on the RTL: with START at 10 clocks every byte is right;
# with all slots at 9 clocks or fewer the stop bit of the second byte lasts one clock.
E0_UART_BIT = 10
E0_UART_BYTES = (0xA3, 0x5E, 0x01)
E0_UART_PDL = """
ctrl   pre=0 msb=0
timing BIT period=%d
char   HI  e0=d1
char   LO  e0=d0
char   DAT e0=data
slot   IDLE  timing=BIT rep=forever s1=HI
slot   START timing=BIT s1=LO  next=DATA
slot   DATA  timing=BIT rep=7 s1=DAT next=STOP
slot   STOP  timing=BIT s1=HI  next=IDLE
row    scope=IDLE when=fifo goto=START do=pull
""" % E0_UART_BIT

PASS_V = """
module pass_uio0(
    input  wire clk,
    input  wire rst_n,
    input  wire x,
    output reg  y
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) y <= 1'b0;
        else        y <= x;
    end
endmodule
"""


def main():
    out_path = sys.argv[1]
    arch_path = sys.argv[2] if len(sys.argv) > 2 else gpmodel.DEFAULT_ARCH
    # optional third argument: E2_SA of the top (default 5 = 32 slots); the row and slot word layout depends on it
    e2_sa = int(sys.argv[3]) if len(sys.argv) > 3 else None
    e0_map = gpasm.assemble(E0_PDL, engine_id=0)
    e2_map = gpasm.assemble(E2_PDL, engine_id=2, sa=e2_sa)
    with tempfile.TemporaryDirectory(dir=os.path.dirname(os.path.abspath(out_path)), prefix=".smk_") as td:
        vf = os.path.join(td, "pass.v")
        with open(vf, "w") as fh:
            fh.write(PASS_V)
        bx_map = bxmap.compile_verilog([vf], "pass_uio0", {"in": {"x": "pi0"}, "out": {"y": 0}}, arch_path)

    # Pin routing:
    #   0x00 (E0 in_sel): s[0] = pool[15] (constant 1)
    #   0x18 (uo_out[0]): uo_en=1 (bit 6), out_sel=8 (E2 pout_d[0])
    #   0x19 (uo_out[1]): uo_en=1 (bit 6), out_sel=12 (bx_bo[0])
    pinmat = {
        0x00: 15,
        0x18: (1 << 6) | 8,
        0x19: (1 << 6) | 12,
    }
    frames = gpmodel.pack_bitstream(
        e0=e0_map,
        e2=e2_map,
        bx=bx_map,
        pinmat=pinmat,
        filt_bypass=0x3FFF,
        pipe_cfg=0x10,  # E2 TX FIFO <- E0 RX push
        run_mask=0xD,   # run bx (bit 3) + E2 (bit 2) + E0 (bit 0)
    )
    with open(out_path, "w") as fh:
        for fr in frames:
            fh.write("%d %s\n" % (len(fr), " ".join("%02x" % b for b in fr)))

    # E0 stage: stop every block first, so that E0 does not run a half-written program
    #   0x1A (uo_out[2]): uo_en=1 (bit 6), out_sel=1 (E0 pout_d[1], the TX line)
    uart_map = gpasm.assemble(E0_UART_PDL, engine_id=0)
    e0_frames = [gpmodel.reg_write_frame(0x03, 0)]
    e0_frames += gpmodel.pack_bitstream(
        e0=uart_map,
        pinmat={0x1A: (1 << 6) | 1},
        filt_bypass=0x3FFF,
        tx_init={0: list(E0_UART_BYTES)},
        run_mask=0x1,
    )
    with open(os.path.splitext(out_path)[0] + "_e0.trace", "w") as fh:
        fh.write("# uart clocks_per_bit=%d bytes=%s\n" % (E0_UART_BIT, " ".join("%02x" % b for b in E0_UART_BYTES)))
        for fr in e0_frames:
            fh.write("%d %s\n" % (len(fr), " ".join("%02x" % b for b in fr)))


if __name__ == "__main__":
    main()
