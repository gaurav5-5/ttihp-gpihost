import struct
import pytest
from gpihost import gpasm, gpmodel


def test_reg_write_check_byte():
    # 0x00 and 0x01 stay 3-byte frames
    f0 = gpmodel.reg_write_frame(0x00, 0x04)
    assert f0 == bytes([0x01, 0x00, 0x04])
    f1 = gpmodel.reg_write_frame(0x01, 0x00)
    assert f1 == bytes([0x01, 0x01, 0x00])
    # >= 0x02 carries 4th byte chk = ~(addr ^ data) & 0xFF
    f3 = gpmodel.reg_write_frame(0x03, 0x05)
    exp_chk = (~(0x03 ^ 0x05)) & 0xFF
    assert f3 == bytes([0x01, 0x03, 0x05, exp_chk])


def test_block_load_and_block_read_crc16_frames():
    payload = bytes([0xDE, 0xAD, 0xBE, 0xEF])
    bl = gpmodel.block_load_frame(0x3800, payload)
    assert bl[:5] == bytes([0x10, 0x00, 0x38, 0x04, 0x00])
    assert gpmodel.crc16_ccitt_false(bl) == 0

    br = gpmodel.block_read_frame(0x3940, 4)
    assert br[:5] == bytes([0x11, 0x40, 0x39, 0x04, 0x00])
    assert len(br) == 7
    assert gpmodel.crc16_ccitt_false(br) == 0


def test_e50_byte_aligned_status_decoder():
    # Byte 0..2: {rx_ovf, tx_ovf, rx_cnt[2:0], tx_cnt[2:0]}; Byte 3: {run_ctrl[3:0], busy[3:0]}
    b0 = (1 << 7) | (0 << 6) | (3 << 3) | 2
    b1 = (0 << 7) | (1 << 6) | (1 << 3) | 4
    b2 = (0 << 7) | (0 << 6) | (2 << 3) | 0
    b3 = (0xB << 4) | 0x2
    word = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    st = gpmodel.decode_e50_status(word)
    assert st["run_ctrl"] == 0xB
    assert st["busy"] == 0x2
    assert st["engines"][0] == {"rx_ovf": 1, "tx_ovf": 0, "rx_cnt": 3, "tx_cnt": 2}
    assert st["engines"][1] == {"rx_ovf": 0, "tx_ovf": 1, "rx_cnt": 1, "tx_cnt": 4}
    assert st["engines"][2] == {"rx_ovf": 0, "tx_ovf": 0, "rx_cnt": 2, "tx_cnt": 0}


def test_pack_bitstream_completeness_and_host_rules():
    prog_e2 = """
    ctrl pre=0 msb=0
    timing T1 period=1
    char HI e0=d1
    char LO e0=d0
    slot S0 timing=T1 next=S1 s0=HI
    slot S1 timing=T1 next=S0 s0=LO
    """
    e2_map = gpasm.assemble(prog_e2, engine_id=2)
    frames = gpmodel.pack_bitstream(e2=e2_map, pinmat={0x18: (1 << 6) | 8}, run_mask=0x4)
    # Must NOT write 0xE22 (byte 0x3888) via BLOCK_LOAD; must issue soft_rst (reg 0x04) before run_ctrl (reg 0x03)
    reg_writes = [f for f in frames if f[0] == 0x01]
    assert any(f[1] == 0x04 and (f[2] & 0x4) for f in reg_writes)
    assert reg_writes[-1] == gpmodel.reg_write_frame(0x03, 0x04)
    idx_srst = next(i for i, f in enumerate(frames) if f[0] == 0x01 and f[1] == 0x04)
    idx_run = next(i for i, f in enumerate(frames) if f[0] == 0x01 and f[1] == 0x03)
    assert idx_srst < idx_run


def test_gpihost_oracle_executes_e2_1clock_toggle_and_checked_reg_write():
    prog_e2 = """
    ctrl pre=0 msb=0
    timing T1 period=1
    char HI e0=d1
    char LO e0=d0
    slot S0 timing=T1 next=S1 s0=HI
    slot S1 timing=T1 next=S0 s0=LO
    """
    e2_map = gpasm.assemble(prog_e2, engine_id=2)
    # Route E2 pout[0] (src index 8) to uo_out[0] (pinmat 0x18: uo_en=1 at bit 6, out_sel=8)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    frames = gpmodel.pack_bitstream(e2=e2_map, pinmat={0x18: (1 << 6) | 8}, run_mask=0x4)
    for f in frames:
        resp = sim.apply_host_frame(f)
        assert resp[-1] == 0xA5
    # Bad check byte on REG_WRITE 0x03 must return 0x3C and NOT change run_ctrl!
    bad = bytes([0x01, 0x03, 0x00, 0x00])
    assert sim.apply_host_frame(bad) == bytes([0x3C])
    assert sim.run_ctrl == 0x4
    # Step 8 clocks and verify uo_out[0] alternates every single clock (1-clock E2 slots!)
    uo0 = [sim.step() & 1 for _ in range(8)]
    for i in range(1, len(uo0)):
        assert uo0[i] != uo0[i - 1], f"expected 1-clock toggle on uo_out[0], got {uo0}"


def test_gpihost_oracle_autonomous_pipe_and_block_read_pop(tmp_path):
    from gpihost import cli
    import json

    # E0 samples constant-1 input 8 times (6-clock slot) and pushes RX word -> piped via pipe_cfg into E2 TX FIFO!
    e0_pdl = tmp_path / "e0.pdl"
    e0_pdl.write_text(
        """
        ctrl pre=0 msb=1
        thr 4
        timing T6 period=6
        char SMP e0=smp
        slot S0 timing=T6 rep=forever s0=SMP
        row scope=S0 when=bitcnt goto=S0 do=push
        """
    )
    e2_pdl = tmp_path / "e2.pdl"
    e2_pdl.write_text(
        """
        ctrl pre=0 msb=1
        timing T1 period=1
        slot WAIT timing=T1 rep=forever
        row scope=WAIT when=fifo goto=WAIT do=pull
        """
    )
    # Route constant 1 (pool index 15) to E0 s[0]; pipe_cfg: E2 TX FIFO <- E0 RX push (pipe_src[2] = 1 -> 1 << 4 = 0x10)
    manifest = tmp_path / "m.json"
    out_hex = tmp_path / "frames.hex"
    manifest.write_text(
        json.dumps({
            "e0": str(e0_pdl),
            "e2": str(e2_pdl),
            "pinmat": {"0x00": 15},
            "pipe_cfg": 0x10,
            "run_mask": 0x5,
        })
    )
    assert cli.main(["pack", str(manifest), "-o", str(out_hex)]) == 0
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for line in out_hex.read_text().splitlines():
        resp = sim.apply_host_frame(bytes.fromhex(line))
        assert resp[-1] == 0xA5
    for _ in range(30):
        sim.step()
    # Read status 0xE50 via BLOCK_READ (Host Rule 1: status first!)
    st_resp = sim.apply_host_frame(gpmodel.block_read_frame(0xE50 * 4, 4))
    assert st_resp[-1] == 0xA5
    assert gpmodel.crc16_ccitt_false(st_resp[:-1]) == 0
    st = gpmodel.decode_e50_status(struct.unpack("<I", st_resp[:4])[0])
    assert st["engines"][0]["rx_cnt"] >= 1
    # Read E0 RX head (0xE40) non-destructively, then pop via checked REG_WRITE 0x05
    hd_resp = sim.apply_host_frame(gpmodel.block_read_frame(0xE40 * 4, 4))
    head_val = struct.unpack("<I", hd_resp[:4])[0]
    assert (head_val & 0xF) == 0xF
    # Autonomous pipe also delivered the pushed word to E2 and E2 pulled it into tx_sr!
    assert (sim.engines[2].tx_sr & 0xF) == 0xF
    cnt_before = len(sim.rx_fifos[0])
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x05, 0x01)) == bytes([0xA5])
    assert len(sim.rx_fifos[0]) == cnt_before - 1
