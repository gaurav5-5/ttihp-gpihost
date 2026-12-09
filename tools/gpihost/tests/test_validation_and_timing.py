import json
import os
import shutil
import stat
import subprocess
import sys
import pytest
from gpihost import gpasm, bxmap, gpmodel, cli

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL_DIR = os.path.dirname(HERE)
ARCH_K16 = os.path.join(TOOL_DIR, "arch", "N16_K16.json")


def test_tlu_rejects_base0_and_base1_slot_overlap():
    hex256 = " ".join(["5a"] * 256)
    for bad_base in (0, 1):
        pdl = f'timing T period=9\nslot A timing=T rep=forever\ntlu base={bad_base} bytes="{hex256}"\n'
        with pytest.raises(gpasm.AsmError, match="base"):
            gpasm.assemble(pdl, engine_id=0)
    # pack_bitstream also guards raw SRAM words 0x300..0x37F against slot overlap
    e0 = gpasm.assemble("timing T period=8\nslot A timing=T rep=forever\n", engine_id=0)
    e0_bad = dict(e0)
    e0_bad[0x301] = 0x5A5A5A5A
    with pytest.raises(ValueError, match="overlap"):
        gpmodel.pack_bitstream(e0=e0_bad)


def test_minslot_enforces_9_clocks_on_lookup_target_and_7_clocks_dual_sram():
    short_lookup = (
        "timing T6 period=6\n"
        "slot A timing=T6 next=A\n"
        "row scope=A when=bitcnt goto=A do=lookup\n"
    )
    with pytest.raises(gpasm.AsmError, match="9"):
        gpasm.assemble(short_lookup, engine_id=0)

    # window=e1e2 with e1 = 5: the row cannot fire before clock 6 of A, when the prefetch of A is done
    ok_lookup = (
        "timing T9 period=9 e1=5\n"
        "slot A timing=T9 next=A\n"
        "row scope=A when=bitcnt goto=A do=lookup window=e1e2\n"
    )
    wmap = gpasm.assemble(ok_lookup, engine_id=0)
    assert (wmap[0x230] >> 24) & 1 == 1

    # Dual-SRAM concurrent operation requires >= 7 clocks on non-forever slots
    six_clk = "timing T6 period=6\nslot A timing=T6 next=B\nslot B timing=T6 next=A\n"
    with pytest.raises(gpasm.AsmError, match="7"):
        gpasm.assemble(six_clk, engine_id=0, dual_sram=True)


def test_assembler_rejects_out_of_range_flag_operands():
    base = "timing T period=8\nslot A timing=T rep=forever\n"
    bad_cases = [
        base + "row scope=A when=fifo pol=2 goto=A\n",
        "lfsr width=8 poly=0x07 msb=2\n" + base,
        "runlen limit=5 ones=2\n" + base,
        "mode nrzi=2\n" + base,
        "mode rxsrc=2\n" + base,
    ]
    for src in bad_cases:
        with pytest.raises(gpasm.AsmError):
            gpasm.assemble(src, engine_id=0)


def test_assembler_rejects_unknown_keys():
    bad_cases = [
        "ctrl pre=1 bogus=7\n",
        "timing T period=8 perod=9\n",
        "char C e0=d1 e4=d0\n",
        "cell X fn=\"a\" a=s0 z=s1\n",
        "timing T period=8\nslot A timing=T badkey=1\n",
        "timing T period=8\nslot A timing=T rep=forever\nrow scope=A when=fifo goto=A badkey=1\n",
        "lfsr width=8 poly=0x07 tap=3\n",
        "runlen limit=5 mode=1\n",
        "mode nrzi=1 fast=1\n",
        "match1 value=0 mask=0 extra=1\n",
    ]
    for src in bad_cases:
        with pytest.raises(gpasm.AsmError, match="unknown key"):
            gpasm.assemble(src, engine_id=0)


def test_assembler_rejects_duplicate_timing_char_and_cell_names():
    with pytest.raises(gpasm.AsmError, match="duplicate"):
        gpasm.assemble("timing T period=8\ntiming T period=10\n", engine_id=0)
    with pytest.raises(gpasm.AsmError, match="duplicate"):
        gpasm.assemble("char C e0=d1\nchar C e0=d0\n", engine_id=0)
    with pytest.raises(gpasm.AsmError, match="duplicate"):
        gpasm.assemble("char hold e0=d1\n", engine_id=0)
    with pytest.raises(gpasm.AsmError, match="duplicate"):
        gpasm.assemble('cell X fn="a" a=s0\ncell X fn="not a" a=s0\n', engine_id=0)


def test_cell_expression_evaluates_safely_without_eval():
    # Syntax error must surface as AsmError, not raw SyntaxError
    with pytest.raises(gpasm.AsmError):
        gpasm.assemble('cell X fn="a and" a=s0\n', engine_id=0)
    # Arbitrary Python calls/attributes must be rejected with AsmError
    with pytest.raises(gpasm.AsmError):
        gpasm.assemble('cell X fn="__import__(\'os\')" a=s0\n', engine_id=0)
    # Valid boolean & bitwise expressions compute exact truth table
    wmap = gpasm.assemble('cell X fn="(a and not b) ^ (c | d)" a=s0 b=s1 c=s2 d=s3\n', engine_id=0)
    tt = wmap[0x250] & 0xFFFF
    for idx in range(16):
        a, b, c, d = bool(idx & 1), bool(idx & 2), bool(idx & 4), bool(idx & 8)
        exp = int((a and not b) ^ (c or d))
        assert ((tt >> idx) & 1) == exp


def test_cli_no_traceback_and_supports_minslot_sparse_string_run_mask_and_uppercase_bcfg(tmp_path):
    env = dict(os.environ)
    env["PYTHONPATH"] = os.path.dirname(TOOL_DIR)
    env["PATH"] = os.path.dirname(sys.executable) + os.pathsep + env.get("PATH", "")

    # 1. Missing manifest prints clean 1-line error, no Python traceback
    r = subprocess.run(
        [sys.executable, "-m", "gpihost.cli", "pack", str(tmp_path / "missing.json"), "-o", str(tmp_path / "o.hex")],
        capture_output=True,
        text=True,
        env=env,
    )
    assert r.returncode != 0
    assert "Traceback" not in r.stderr
    assert "gpihost:" in r.stderr

    # 2. CLI asm --minslot and --sparse
    pdl = tmp_path / "p.pdl"
    pdl.write_text("timing T7 period=7\nslot S0 timing=T7 next=S0\n")
    out_cfg = tmp_path / "p.cfg"
    r_fail = subprocess.run(
        [sys.executable, "-m", "gpihost.cli", "asm", str(pdl), "-o", str(out_cfg), "--minslot", "8"],
        capture_output=True,
        text=True,
        env=env,
    )
    assert r_fail.returncode != 0
    assert "Traceback" not in r_fail.stderr
    r_ok = subprocess.run(
        [sys.executable, "-m", "gpihost.cli", "asm", str(pdl), "-o", str(out_cfg), "--sparse"],
        capture_output=True,
        text=True,
        env=env,
    )
    assert r_ok.returncode == 0
    assert len(out_cfg.read_text().splitlines()) < 20

    # 3. Manifest string run_mask
    manifest = tmp_path / "m.json"
    manifest.write_text(json.dumps({"e0": str(pdl), "run_mask": "0x1"}))
    out_hex = tmp_path / "m.hex"
    assert cli.main(["pack", str(manifest), "-o", str(out_hex)]) == 0

    # 4. Consistent uppercase hex format between bxmap.py and cli bxmap
    vf = tmp_path / "pass.v"
    vf.write_text(
        "module pass_m(input wire clk, input wire rst_n, input wire a, output reg y);\n"
        "  always @(posedge clk or negedge rst_n) if (!rst_n) y <= 1'b0; else y <= a;\n"
        "endmodule\n"
    )
    pf = tmp_path / "pass.pins"
    pf.write_text("in a pi0\nout y bo0\n")
    cli_bcfg = tmp_path / "cli.bcfg"
    mod_out = tmp_path / "mod_out"
    assert cli.main(["bxmap", "--arch", ARCH_K16, "--top", "pass_m", "--pins", str(pf), "-o", str(cli_bcfg), str(vf)]) == 0
    assert bxmap.main(["--arch", ARCH_K16, "--top", "pass_m", "--pins", str(pf), "--out", str(mod_out), str(vf)]) == 0
    assert cli_bcfg.read_text() == (mod_out / "config.bcfg").read_text()


def test_bxmap_works_from_readonly_tmp_copy(tmp_path):
    # Copy gpihost package into /tmp (tmp_path is under /tmp) and make the package directory read-only!
    pkg_parent = tmp_path / "ro_pkg"
    pkg_copy = pkg_parent / "gpihost"
    shutil.copytree(TOOL_DIR, pkg_copy, ignore=shutil.ignore_patterns("__pycache__", "tests", ".*"))
    vf = tmp_path / "m.v"
    vf.write_text(
        "module m(input wire clk, input wire rst_n, input wire a, output reg y);\n"
        "  always @(posedge clk or negedge rst_n) if (!rst_n) y <= 1'b0; else y <= a;\n"
        "endmodule\n"
    )
    os.chmod(pkg_copy, stat.S_IRUSR | stat.S_IXUSR)
    try:
        env = dict(os.environ)
        env["PYTHONPATH"] = str(pkg_parent)
        env["PATH"] = os.path.dirname(sys.executable) + os.pathsep + env.get("PATH", "")
        code = (
            "import gpihost.bxmap as b; "
            f"w = b.compile_verilog([{str(vf)!r}], 'm', {{'in': {{'a': 'pi0'}}, 'out': {{'y': 0}}}}, "
            f"{str(pkg_copy / 'arch' / 'N16_K16.json')!r}, tries=2, iters=1000); "
            "assert 0 in w"
        )
        r = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env)
        assert r.returncode == 0, r.stdout + r.stderr
    finally:
        os.chmod(pkg_copy, stat.S_IRWXU)


def test_gpmodel_clears_runlen_de_stuffing_state_on_clear_action():
    # CAN mode (limit=5, ones=0, MSB-first) on E2: Frame A ends in five 1s (`01011111` = 0x5F), pushes,
    # runs 1-clock clear slot (`do=clear`), then Frame B begins with SOF `0` (`01010101` = 0x55).
    pdl = """
    ctrl pre=0 msb=1
    thr 8
    runlen limit=5 ones=0
    timing T2 period=2
    timing T1 period=1
    char SMP e0=smp
    slot S0 timing=T2 rep=forever s0=SMP
    slot S1 timing=T1 next=S0
    row scope=S0 when=bitcnt goto=S1 do=push
    row scope=S1 when=rep_done goto=S0 do=clear
    """
    e2 = gpasm.assemble(pdl, engine_id=2)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    # Route uio[0] (pool 0) to E2 s[0] (pinmat 0x02)
    for f in gpmodel.pack_bitstream(e2=e2, pinmat={0x02: 0}, run_mask=0x4):
        assert sim.apply_host_frame(f) == b"\xa5"
    # Prime 2-FF input synchronizer (s1, s2) with first bit of Frame A (0)
    bits_a = [0, 1, 0, 1, 1, 1, 1, 1]
    bits_b = [0, 1, 0, 1, 0, 1, 0, 1]
    # Drive via uio_in[0]; account for 2-clock s1->s2 sync before starting E2
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x03, 0x0)) == b"\xa5"
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x04, 0x4)) == b"\xa5"
    sim.step(uio_in=bits_a[0])
    sim.step(uio_in=bits_a[0])
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x03, 0x4)) == b"\xa5"
    stream = []
    for b in bits_a:
        stream.extend([b, b])
    stream.append(1)  # 1 clock for S1 (do=clear)
    for b in bits_b:
        stream.extend([b, b])
    stream.extend([1, 1, 1, 1])
    # Feed shifted by 2 clocks so s2 presents stream[t] at engine clock t
    padded = stream[2:] + [1, 1]
    for idx, b in enumerate(stream):
        nxt_pad = padded[idx]
        sim.step(uio_in=nxt_pad)
    assert list(sim.rx_fifos[2])[:2] == [0x0000005F, 0x00005F55]


def test_module_dash_m_invocation_emits_no_runtime_warning():
    env = dict(os.environ)
    env["PYTHONPATH"] = os.path.dirname(TOOL_DIR)
    for mod in ("gpihost.gpasm", "gpihost.bxmap"):
        r = subprocess.run(
            [sys.executable, "-W", "error::RuntimeWarning", "-m", mod, "--help"],
            capture_output=True,
            text=True,
            env=env,
        )
        assert r.returncode == 0, r.stderr


def test_gpmodel_a6_lookup_loads_tx_sr_two_clocks_after_grant():
    hex256 = " ".join("%02x" % (0xB7 if i == 0 else 0x00) for i in range(256))
    pdl = f"""
    ctrl pre=0 msb=1
    thr 1
    tlu base=2 bytes="{hex256}"
    timing T9 period=9
    char SMP e0=smp
    slot S0 timing=T9 rep=forever s0=SMP
    slot S1 timing=T9 rep=forever
    row scope=S0 when=bitcnt goto=S1 do=lookup
    """
    e0 = gpasm.assemble(pdl, engine_id=0)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(e0=e0, pinmat={0x00: 14}, run_mask=0x1):  # pool 14 = const 0
        assert sim.apply_host_frame(f) == b"\xa5"
    # Clock 0: S0 samples bit 0 -> bcnt becomes 1 at end of clock 0
    sim.step()
    assert sim.engines[0].bcnt == 1
    assert sim.engines[0].tx_sr == 0
    # Clock 1: bitcnt==1 fires row `do=lookup`! Hardware latches lk_rq=1; tx_sr MUST still be 0 after clock 1!
    sim.step()
    assert sim.engines[0].tx_sr == 0
    # Clock 2: arbiter grants lk_gnt=1, SRAM reads word; lk_wt becomes 1; tx_sr MUST still be 0 after clock 2!
    sim.step()
    assert sim.engines[0].tx_sr == 0
    # Clock 3 (2 clocks after grant): tlu_vld=1 loads tx_sr = 0xB7000000!
    sim.step()
    assert sim.engines[0].tx_sr == 0xB7000000


def test_gpmodel_sequences_running_soft_rst_and_reports_busy():
    pdl = "timing T6 period=6\nslot S0 timing=T6 rep=forever\n"
    e0 = gpasm.assemble(pdl, engine_id=0)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(e0=e0, run_mask=0x1):
        assert sim.apply_host_frame(f) == b"\xa5"
    sim.step()
    # Soft-reset E0 while running: REG_READ 0x04 and 0xE50 busy bit 0 must report busy != 0 until scan completes
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x04, 0x1)) == b"\xa5"
    busy_reg = sim.apply_host_frame(gpmodel.reg_read_frame(0x04))[0]
    assert (busy_reg & 0x1) == 1
    # The stop restarts the scan of ce_slotsram: 18 jobs of 5 clocks (current word, prefetch word, 16 row targets).
    # The scan of the configuration writes was still in flight (a frame takes no model clocks) and is restarted too.
    # busy stays 1 for 91 clocks and the bridge releases the run bit one clock later.
    for _ in range(91):
        sim.step()
        assert (sim.apply_host_frame(gpmodel.reg_read_frame(0x04))[0] & 0x1) == 1
    assert sim._blk_run(0) == 0
    sim.step()
    assert (sim.apply_host_frame(gpmodel.reg_read_frame(0x04))[0] & 0x1) == 0
    assert sim._blk_run(0) == 1


def _busy0(sim):
    return sim.apply_host_frame(gpmodel.reg_read_frame(0x04))[0] & 0x1


def _steps_until_idle(sim, limit=400):
    n = 0
    while _busy0(sim) and n < limit:
        sim.step()
        n += 1
    return n


def test_gpmodel_sram_busy_follows_the_slot_table_job_sequencer():
    # Clock counts of ce_slotsram with a free macro port: a job is 5 clocks, a full scan is 18 jobs.
    e0 = gpasm.assemble("timing T6 period=6\nslot S0 timing=T6 rep=forever\n", engine_id=0)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    frames = gpmodel.pack_bitstream(e0=e0, run_mask=0x1)
    for f in frames[:-1]:
        assert sim.apply_host_frame(f) == b"\xa5"
    # slot and row writes start the scan: busy until it is done (one more clock for the slot write itself)
    assert _busy0(sim) == 1
    assert _steps_until_idle(sim) == 92
    assert sim.apply_host_frame(frames[-1]) == b"\xa5"
    for _ in range(10):
        sim.step()
        assert _busy0(sim) == 0          # a forever slot: no slot change, no prefetch
    # stop without soft reset: the scan runs again from slot 0
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x03, 0x0)) == b"\xa5"
    assert _busy0(sim) == 1
    assert _steps_until_idle(sim) == 91
    # a row write restarts the scan; a slot word write (low or next word) needs one clock more; a raw word only the write
    sim.apply_host_frame(gpmodel.block_load_frame(0x230 * 4, bytes(4)))
    assert _steps_until_idle(sim) == 91
    sim.apply_host_frame(gpmodel.block_load_frame(0x005 * 4, bytes(4)))
    assert _steps_until_idle(sim) == 92
    sim.apply_host_frame(gpmodel.block_load_frame(0x105 * 4, bytes(4)))
    assert _steps_until_idle(sim) == 92
    sim.apply_host_frame(gpmodel.block_load_frame(0x380 * 4, bytes(4)))
    assert _steps_until_idle(sim) == 2


def test_gpmodel_sram_busy_shows_the_prefetch_after_each_slot_change():
    pdl = "timing T8 period=8\nslot A timing=T8 next=B\nslot B timing=T8 next=A\n"
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    frames = gpmodel.pack_bitstream(e0=gpasm.assemble(pdl, engine_id=0), run_mask=0x1)
    for f in frames[:-1]:
        assert sim.apply_host_frame(f) == b"\xa5"
    _steps_until_idle(sim)
    assert sim.apply_host_frame(frames[-1]) == b"\xa5"
    pat = []
    for _ in range(32):
        sim.step()
        pat.append(_busy0(sim))
    # every 8 clocks the slot changes; the prefetch of the next word keeps busy at 1 for 5 clocks
    assert pat == ([0] * 7 + [1] * 5 + [0] * 3 + [1] * 5 + [0] * 3 + [1] * 5 + [0] * 3 + [1])


def test_gpmodel_cut_frames_get_no_answer_and_change_no_status():
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x02, 0x00)) == b"\xa5"
    assert (sim.last_ok, sim.crc_err) == (1, 0)
    cut = [
        b"",
        bytes([0x01]),
        bytes([0x01, 0x05]),
        bytes([0x01, 0x05, 0x01]),          # checked REG_WRITE without its check byte
        bytes([0x02]),
        bytes([0x10, 0x00]),
        bytes([0x11, 0x40, 0x39, 0x04, 0x00, 0x00]),
    ]
    for fr in cut:
        assert sim.apply_host_frame(fr) == b""
        assert (sim.last_ok, sim.crc_err) == (1, 0)
    # a BLOCK_LOAD cut inside its data: the words that arrived whole are written, the rest is not, no answer
    full = gpmodel.block_load_frame((0x800 + 0x242) * 4, bytes([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]))
    assert sim.apply_host_frame(full[: 5 + 6]) == b""
    assert sim.engines[2].regs[0x242] == 0x44332211
    assert sim.engines[2].regs[0x243] == 0
    assert (sim.last_ok, sim.crc_err) == (1, 0)
    # the same frame without its last CRC byte: both words written, still no answer
    assert sim.apply_host_frame(full[:-1]) == b""
    assert sim.engines[2].regs[0x243] == 0x88776655
    assert (sim.last_ok, sim.crc_err) == (1, 0)
    # an unknown opcode is a whole frame after one byte: F0, last_ok cleared
    assert sim.apply_host_frame(bytes([0x77])) == b"\xf0"
    assert sim.last_ok == 0


def test_gpmodel_block_load_keeps_staged_lanes_across_frames():
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    base = (0x800 + 0x242) * 4
    assert sim.apply_host_frame(gpmodel.block_load_frame(base, bytes([0xAA, 0xBB, 0xCC]))) == b"\xa5"
    assert sim.engines[2].regs[0x242] == 0
    # a second frame writes lane 3 only: gp_cfg_bridge commits it with the lanes 0..2 it kept
    assert sim.apply_host_frame(gpmodel.block_load_frame(base + 3, bytes([0xDD]))) == b"\xa5"
    assert sim.engines[2].regs[0x242] == 0xDDCCBBAA


def test_pack_bitstream_refuses_e0_and_e1_writing_one_raw_word_differently():
    hex_a = " ".join(["5a"] * 256)
    hex_b = " ".join(["a5"] * 256)
    pdl = 'timing T period=9\nslot A timing=T rep=forever\ntlu base=2 bytes="%s"\n'
    e0 = gpasm.assemble(pdl % hex_a, engine_id=0)
    e1_same = gpasm.assemble(pdl % hex_a, engine_id=1)
    e1_other = gpasm.assemble(pdl % hex_b, engine_id=1)
    assert gpmodel.pack_bitstream(e0=e0, e1=e1_same)
    with pytest.raises(ValueError, match="raw SRAM word 128"):
        gpmodel.pack_bitstream(e0=e0, e1=e1_other)


def test_minslot_checks_a_loadrep_target_at_repeat_count_0():
    # rep=31 makes slot B 32 clocks as written, but entered through do=loadrep it takes RX[4:0], which can be 0: 1 clock
    # window=after2 with e2 = 5: the row cannot fire before clock 6 of A, when the prefetch of A is done
    short = (
        "timing T1 period=1\ntiming T6 period=6 e2=5\n"
        "slot A timing=T6 rep=forever\n"
        "slot B timing=T1 rep=31 next=A\n"
        "row scope=A when=fifo goto=B do=loadrep window=after2\n"
    )
    with pytest.raises(gpasm.AsmError, match="loadrep target slot 'B' lasts 1 clocks"):
        gpasm.assemble(short, engine_id=0)
    ok = short.replace("slot B timing=T1 rep=31", "slot B timing=T6 rep=31")
    assert gpasm.assemble(ok, engine_id=0)
    # a forever target has no repeat count, and E2 has MINSLOT 1
    assert gpasm.assemble(short.replace("slot B timing=T1 rep=31", "slot B timing=T1 rep=forever"), engine_id=0)
    assert gpasm.assemble(short, engine_id=2)


def test_gpmodel_lookup_byte_loads_in_the_clock_in_which_run_falls():
    hex256 = " ".join("%02x" % (0xB7 if i == 0 else 0x00) for i in range(256))
    pdl = f"""
    ctrl pre=0 msb=1
    thr 1
    tlu base=2 bytes="{hex256}"
    timing T9 period=9
    char SMP e0=smp
    slot S0 timing=T9 rep=forever s0=SMP
    slot S1 timing=T9 rep=forever
    row scope=S0 when=bitcnt goto=S1 do=lookup
    """
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(e0=gpasm.assemble(pdl, engine_id=0), pinmat={0x00: 14}, run_mask=0x1):
        assert sim.apply_host_frame(f) == b"\xa5"
    sim.step()   # bcnt becomes 1
    sim.step()   # the row fires: lookup requested
    sim.step()   # granted: the word is valid in the next clock
    assert sim.engines[0].lk_wt == 1
    assert sim.engines[0].tx_sr == 0
    # the host stops the engine without a soft reset: tlu_vld is not gated by run, the byte still loads
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x03, 0x0)) == b"\xa5"
    sim.step()
    assert sim.engines[0].tx_sr == 0xB7000000
    assert sim.engines[0].lk_wt == 0


def test_gpmodel_soft_reset_request_during_a_restart_sequence_is_absorbed():
    e2 = gpasm.assemble("timing T1 period=1\nslot S0 timing=T1 rep=forever\n", engine_id=2)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(e2=e2, run_mask=0x4):
        assert sim.apply_host_frame(f) == b"\xa5"
    sim.step()
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x04, 0x4)) == b"\xa5"
    assert sim._blk_run(2) == 0
    sim.step()
    sim.step()
    # a second request while run is held low changes nothing: run comes back 4 clocks after the first request
    assert sim.apply_host_frame(gpmodel.reg_write_frame(0x04, 0x4)) == b"\xa5"
    sim.step()
    assert sim._blk_run(2) == 0
    sim.step()
    assert sim._blk_run(2) == 1


def test_assembler_and_cli_report_malformed_input_without_a_traceback(tmp_path):
    for src in ("timing\n", "char\n", "cell\n", "slot\n"):
        with pytest.raises(gpasm.AsmError, match="needs a name"):
            gpasm.assemble(src, engine_id=0)
    # a manifest whose bx.files is not a list
    manifest = tmp_path / "bad.json"
    manifest.write_text(json.dumps({"bx": {"files": 5, "top": "m", "pinmap": {}}}))
    assert cli.main(["pack", str(manifest), "-o", str(tmp_path / "o.hex")]) == 1
    # the stand-alone scripts print one line for a missing file
    env = dict(os.environ)
    env["PYTHONPATH"] = os.path.dirname(TOOL_DIR)
    r = subprocess.run(
        [sys.executable, os.path.join(TOOL_DIR, "gpasm.py"), str(tmp_path / "missing.pdl"), str(tmp_path / "o.cfg")],
        capture_output=True,
        text=True,
        env=env,
    )
    assert r.returncode == 1
    assert "Traceback" not in r.stderr
    assert r.stderr.startswith("gpasm: ")
    r = subprocess.run(
        [sys.executable, "-m", "gpihost.bxmap", "--arch", ARCH_K16, "--top", "m", "--pins", str(tmp_path / "missing.pins"),
         "--out", str(tmp_path / "bx_out"), str(tmp_path / "missing.v")],
        capture_output=True,
        text=True,
        env=env,
    )
    assert r.returncode == 1
    assert "Traceback" not in r.stderr
    assert r.stderr.startswith("bxmap: ")


def test_tlu_refuses_byte_values_above_ff(tmp_path):
    base = "timing T period=9\nslot A timing=T rep=forever\n"
    vals = ["100"] + ["00"] * 255
    with pytest.raises(gpasm.AsmError, match="outside 00..FF"):
        gpasm.assemble(base + 'tlu base=2 bytes="%s"\n' % " ".join(vals), engine_id=0)
    (tmp_path / "t.hex").write_text(" ".join(vals))
    with pytest.raises(gpasm.AsmError, match="outside 00..FF"):
        gpasm.assemble(base + "tlu base=2 file=t.hex\n", engine_id=0, base_dir=str(tmp_path))


def test_cli_pack_resolves_a_relative_bx_arch_against_the_manifest(tmp_path, monkeypatch):
    proj = tmp_path / "proj"
    proj.mkdir()
    shutil.copy(ARCH_K16, proj / "arch.json")
    (proj / "pass.v").write_text(
        "module pass_m(input wire clk, input wire rst_n, input wire a, output reg y);\n"
        "  always @(posedge clk or negedge rst_n) if (!rst_n) y <= 1'b0; else y <= a;\n"
        "endmodule\n"
    )
    manifest = proj / "m.json"
    manifest.write_text(json.dumps({
        "bx": {"files": ["pass.v"], "top": "pass_m", "arch": "arch.json", "pinmap": {"in": {"a": "pi0"}, "out": {"y": 0}}},
    }))
    other = tmp_path / "elsewhere"
    other.mkdir()
    monkeypatch.chdir(other)
    assert cli.main(["pack", str(manifest), "-o", str(tmp_path / "o.hex")]) == 0


def test_gen_trace_holds_frm_high_before_the_frame_and_returns_the_next_start():
    fr = gpmodel.reg_read_frame(0x00)
    for n in (1, 4, 9):
        hold = max(n, 4)
        ev, t_next = gpmodel.gen_trace(fr, n, t0=100)
        assert ev[0] == (100, 1, 0)
        assert ev[1] == (100 + hold, 0, 0)
        t_rise = 100 + hold + n * (1 + 8 * len(fr))
        assert ev[-2][:2] == (t_rise, 1)
        assert all(e[1] == 0 for e in ev[1:-2])
        assert t_next == t_rise + n * 12          # a 1-byte answer: 10 bit slots and 2 of margin
    # a BLOCK_READ of 4 bytes answers 4 + 3 bytes; a divider write is answered at the new divider
    _ev, t_next = gpmodel.gen_trace(gpmodel.block_read_frame(0x3940, 4), 4, t0=0)
    assert t_next == 4 + 4 * (1 + 56) + 4 * (10 * 7 + 2)
    _ev, t_next = gpmodel.gen_trace(gpmodel.reg_write_frame(0x00, 16), 4, t0=0)
    assert t_next == 4 + 4 * (1 + 24) + 16 * 12


def test_overlong_block_load_and_block_read_ignore_trailing_bytes_like_rtl():
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    # In gp_host_link, ST_CRC transitions to ST_RESP (receiving=0) right after the 2nd CRC byte;
    # trailing bytes clocked while HOST_FRM_N stays low are ignored rather than corrupting the CRC.
    load_fr = gpmodel.block_load_frame(0x3880, b"\x3f\x00\x00\x00") + b"\xde\xad"
    assert sim.apply_host_frame(load_fr) == b"\xa5"
    assert sim.cfg_filt_bypass == 0x003F
    assert sim.last_ok == 1 and sim.crc_err == 0

    bread_fr = gpmodel.block_read_frame(0x3944, 4) + b"\xbe\xef"
    resp = sim.apply_host_frame(bread_fr)
    assert len(resp) == 7 and resp[-1:] == b"\xa5"
    assert sim.last_ok == 1 and sim.crc_err == 0


def test_bo_readback_tracks_blk_run_during_soft_reset_sequence(tmp_path):
    vfile = tmp_path / "const1.v"
    vfile.write_text(
        "module const1(input wire clk, input wire rst_n, input wire a, output reg y);\n"
        "  always @(posedge clk or negedge rst_n) if (!rst_n) y <= 1'b0; else y <= ~a;\n"
        "endmodule\n"
    )
    bx = bxmap.compile_verilog([str(vfile)], "const1", {"in": {"a": "pi0"}, "out": {"y": 0}}, ARCH_K16)
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(bx=bx, run_mask=0x8):
        assert sim.apply_host_frame(f) == b"\xa5"
    sim.step()
    assert sim.apply_host_frame(gpmodel.reg_read_frame(0x06)) == b"\x01"
    assert (sim._read_word(0xE51) & 0xFF) == 0x01
    # While the bridge restart sequence holds blk_run[3]=0 (with run_ctrl[3]=1), bx_block gates bo to 0
    # even before or if any cell q bit is non-zero.
    sim.sr_cnt[3] = 2
    assert sim._blk_run(3) == 0 and ((sim.run_ctrl >> 3) & 1) == 1
    assert sim.apply_host_frame(gpmodel.reg_read_frame(0x06)) == b"\x00"
    assert (sim._read_word(0xE51) & 0xFF) == 0x00


def test_oracle_n_sram_1_ties_off_e1_and_preserves_quadrant1_tlu():
    with pytest.raises(ValueError, match="n_sram"):
        gpmodel.GPIHostOracle(n_sram=0)
    hex256 = " ".join("%02x" % (0x5A if i == 0 else 0x00) for i in range(256))
    e0_pdl = f"""
    ctrl pre=0 msb=1
    thr 1
    tlu base=2 bytes="{hex256}"
    timing T9 period=9
    char SMP e0=smp
    slot S0 timing=T9 rep=forever s0=SMP
    slot S1 timing=T9 rep=forever
    row scope=S0 when=bitcnt goto=S1 do=lookup
    """
    e1_pdl = (
        "timing T6 period=6\nchar HI e0=d1\n"
        "slot S0 timing=T6 rep=forever s0=HI\n"
        "row scope=S0 when=fifo goto=S0 do=pull\n"
    )
    sim = gpmodel.GPIHostOracle(fast_pad=1, n_sram=1)
    for f in gpmodel.pack_bitstream(
        e0=gpasm.assemble(e0_pdl, engine_id=0),
        e1=gpasm.assemble(e1_pdl, engine_id=1),
        pinmat={0x00: 14, 0x18: (1 << 6) | 4},  # uo_out[0] <- E1 pout_d[0] (tied to 0 when n_sram=1)
        tx_init={1: [0xCAFEBABE]},
        run_mask=0x3,
    ):
        assert sim.apply_host_frame(f) == b"\xa5"
    # Unpopulated E1 never touches sram0[64..127], never reports SRAM busy, never pulls TX1, and drives 0 on pads
    assert all(w == 0 for w in sim.sram[64:128])
    assert (sim._busy_mask() & 0x2) == 0
    for _ in range(5):
        assert (sim.step() & 1) == 0
    assert list(sim.tx_fifos[1]) == [0xCAFEBABE]
    assert sim.engines[0].tx_sr == 0x5A000000


_UART_TX_SHORT = """
ctrl   pre=0 msb=0
timing BIT   period=%(bit)d e2=%(e2)d
timing START period=%(start)d
char   HI  e0=d1
char   LO  e0=d0
char   DAT e0=data
slot   IDLE  timing=BIT rep=forever s1=HI
slot   START timing=START s1=LO  next=DATA
slot   DATA  timing=BIT rep=7 s1=DAT next=STOP
slot   STOP  timing=BIT s1=HI  next=IDLE
row    scope=IDLE when=fifo goto=START do=pull%(window)s
"""


def _uart_tx_short(bit, start, window="", e2=63):
    return _UART_TX_SHORT % {"bit": bit, "start": start, "e2": e2, "window": window}


def test_minslot_for_a_slot_entered_by_a_reaction_row():
    # The row leaves IDLE in its first clock when a byte waits, while the prefetch of IDLE is in flight: the START
    # slot needs 6 + 4 clocks. A default transition into a slot needs only MINSLOT.
    with pytest.raises(gpasm.AsmError, match=r"line 12: slot 'START' lasts 8 clocks.*clock 1 of slot 'IDLE'.*>= 10 clocks on E0"):
        gpasm.assemble(_uart_tx_short(8, 8), engine_id=0)
    with pytest.raises(gpasm.AsmError, match=r"slot 'START' lasts 9 clocks.*>= 10 clocks"):
        gpasm.assemble(_uart_tx_short(9, 9), engine_id=0)
    gpasm.assemble(_uart_tx_short(8, 10), engine_id=0)
    gpasm.assemble(_uart_tx_short(10, 10), engine_id=0)
    # dual SRAM: MINSLOT 7, so 11
    with pytest.raises(gpasm.AsmError, match=r">= 11 clocks on E1"):
        gpasm.assemble(_uart_tx_short(8, 10), engine_id=1, dual_sram=True)
    gpasm.assemble(_uart_tx_short(8, 11), engine_id=1, dual_sram=True)
    # an explicit minslot moves the limit with it
    gpasm.assemble(_uart_tx_short(8, 8), engine_id=0, minslot=2)


def test_minslot_for_a_row_target_counts_the_row_window():
    # window=after2 with e2 = 4 slices: the row cannot fire before clock 5 of IDLE, the prefetch of IDLE is done
    gpasm.assemble(_uart_tx_short(8, 8, " window=after2", e2=4), engine_id=0)
    gpasm.assemble(_uart_tx_short(8, 6, " window=after2", e2=4), engine_id=0)
    # e2 = 2 slices: clock 3 at the earliest, 3 clocks of the job are left: 6 + 2
    with pytest.raises(gpasm.AsmError, match=r"slot 'START' lasts 7 clocks.*clock 3 of slot 'IDLE'.*>= 8 clocks"):
        gpasm.assemble(_uart_tx_short(8, 7, " window=after2", e2=2), engine_id=0)
    gpasm.assemble(_uart_tx_short(8, 8, " window=after2", e2=2), engine_id=0)
    # a window whose edge the slot never reaches: the row cannot fire there at all
    gpasm.assemble(_uart_tx_short(8, 6, " window=after2", e2=40), engine_id=0)


def test_minslot_for_a_row_target_knows_rep_done_and_forever_and_e2():
    # a rep_done row fires in the last clock of its scope slot: its target needs only MINSLOT
    gpasm.assemble("""
timing T6 period=6
slot A timing=T6 next=B
slot B timing=T6 next=A
row scope=A when=rep_done goto=B
""", engine_id=0)
    # a rep=forever target has no length to check, but a row out of it can fire while its own prefetch waits:
    # A (row in clock 1) -> F (forever, row in clock 1) -> C
    chain = """
timing T period=%d
timing L period=20
slot A timing=L next=A
slot F timing=L rep=forever
slot C timing=T next=A
row scope=A when=fifo goto=F
row scope=F when=match goto=C
"""
    with pytest.raises(gpasm.AsmError, match=r"line 8: slot 'C' lasts 9 clocks.*slot 'F'.*>= 10 clocks"):
        gpasm.assemble(chain % 9, engine_id=0)
    gpasm.assemble(chain % 10, engine_id=0)
    # E2 has no prefetch: no such limit
    gpasm.assemble(_uart_tx_short(2, 1), engine_id=2)


def _model_uart_bytes(bit, start, minslot=None):
    sim = gpmodel.GPIHostOracle(fast_pad=1)
    for f in gpmodel.pack_bitstream(
        e0=gpasm.assemble(_uart_tx_short(bit, start), engine_id=0, minslot=minslot),
        pinmat={0x18: (1 << 6) | 1},
        tx_init={0: [0xA3, 0x5E, 0x01]},
        run_mask=0x1,
    ):
        assert sim.apply_host_frame(f) == b"\xa5"
    lv = [sim.step() & 1 for _ in range(50 * max(bit, start) + 60)]
    out = []
    i = lv.index(1)
    while True:
        while i < len(lv) and lv[i] == 1:
            i += 1
        if i + start + 9 * bit > len(lv):
            return out
        mid = [lv[i + start // 2]] + [lv[i + start + k * bit + bit // 2] for k in range(9)]
        if mid[0] != 0 or mid[9] != 1:
            return out + [None]
        out.append(sum(mid[1 + j] << j for j in range(8)))
        i += start + 8 * bit + bit // 2


def test_gpmodel_runs_a_stale_slot_word_when_the_prefetch_is_late():
    # as the RTL does (tools/verify/protocols/tests/test_short_slots.py compares the two clock by clock)
    assert _model_uart_bytes(10, 10) == [0xA3, 0x5E, 0x01]
    assert _model_uart_bytes(8, 10) == [0xA3, 0x5E, 0x01]
    assert _model_uart_bytes(8, 9, minslot=2) != [0xA3, 0x5E, 0x01]
    assert _model_uart_bytes(8, 8, minslot=2)[0] == 0xA3      # the first byte leaves from an idle slot table

