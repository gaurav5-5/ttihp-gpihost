import pytest
from gpihost import gpasm


SAMPLE_UART_E0 = """
# 8N1 UART TX/RX smoke table for E0 (SA=6, MINSLOT >= 6; START is entered by a row in clock 1 of IDLE: >= 10)
ctrl pre=0 msb=0
thr 8
lfsr width=15 poly=0x4599 init=0x0000 residue=0x0000 msb=1
timing T_POLL period=1
timing T_BIT  period=8 e1=3 e2=7
timing T_START period=10
char   DRV0   e0=d0
char   DRV1   e0=d1
char   DATA   e0=data
char   SMP    e1=smp
slot IDLE timing=T_POLL rep=forever s0=DRV1
slot START timing=T_START next=BITS s0=DRV0
slot BITS  timing=T_BIT rep=7 next=STOP s0=DATA s1=SMP
slot STOP  timing=T_BIT next=IDLE s0=DRV1
row scope=IDLE when=fifo goto=START do=pull
"""

SHORT_SLOT_PROG = """
ctrl pre=0 msb=0
timing T_FAST period=3
char P e0=d1 e1=d0
slot S0 timing=T_FAST next=S1 s0=P
slot S1 timing=T_FAST next=S0 s0=P
"""


def test_minslot_rejects_short_etrans_slot_on_sram_engine():
    with pytest.raises(gpasm.AsmError, match="MINSLOT"):
        gpasm.assemble(SHORT_SLOT_PROG, engine_id=0)
    with pytest.raises(gpasm.AsmError, match="MINSLOT"):
        gpasm.assemble(SHORT_SLOT_PROG, engine_id=1)


def test_minslot_accepts_1_to_3_clock_slots_on_e2():
    wmap = gpasm.assemble(SHORT_SLOT_PROG, engine_id=2)
    assert (wmap[0x220] & 0x3F) == 2  # period-1 = 2 (3 clocks; e1..e3 default to 63)
    assert wmap[0x100] == 1  # S0 -> S1
    assert wmap[0x101] == 0  # S1 -> S0


def test_forever_poll_slot_allowed_on_sram_engine_and_full_image_complete():
    wmap = gpasm.assemble(SAMPLE_UART_E0, engine_id=0)
    # 0x24C (legacy run alias) must NOT be in the block map
    assert 0x24C not in wmap
    # Every slot low/high word (0..63), char (0..23), timing (0..7), row (0..15), reg (0x240..0x24B, 0x24D), cell (0..5) present
    for s in range(64):
        assert s in wmap
        assert (0x100 + s) in wmap
    for c in range(24):
        assert (0x200 + c) in wmap
    for t in range(8):
        assert (0x220 + t) in wmap
    for r in range(16):
        assert (0x230 + r) in wmap
    for reg in list(range(0x240, 0x24C)) + [0x24D]:
        assert reg in wmap
    for cell in range(6):
        assert (0x250 + cell) in wmap


def test_a6_lookup_supported_on_e0_e1_and_rejected_on_e2():
    hex_bytes = " ".join("%02x" % ((i * 7 + 3) & 0xFF) for i in range(256))
    prog_a6 = SAMPLE_UART_E0 + f'\ntlu base=2 bytes="{hex_bytes}"\nrow scope=STOP when=bitcnt goto=IDLE do=lookup\n'
    wmap = gpasm.assemble(prog_a6, engine_id=0)
    assert wmap[0x24D] == 2
    assert wmap[0x380] == (0x03 | (0x0A << 8) | (0x11 << 16) | (0x18 << 24))
    with pytest.raises(gpasm.AsmError):
        gpasm.assemble(prog_a6, engine_id=2)
