# test_host_model.py - pytest for host_model.py. Run: pytest -p no:cacheprovider -q
import host_model as hm
import pytest


def test_crc_catalogue_check_value():
    # CRC-16/CCITT-FALSE over "123456789" is 0x29B1 (CRC RevEng catalogue; also asserted in tb_lfsr_unit.v)
    assert hm.crc16_ccitt_false(b"123456789") == 0x29B1


def test_block_load_frame_layout_and_residue():
    payload = bytes(range(10))
    f = hm.block_load_frame(0x1234, payload)
    assert f[:5] == bytes([0x10, 0x34, 0x12, 10, 0])
    assert f[5:15] == payload
    assert len(f) == 5 + 10 + 2
    assert hm.crc16_ccitt_false(f) == 0          # a good frame leaves the CRC at zero


def test_corrupted_frame_has_non_zero_residue():
    f = bytearray(hm.block_load_frame(0, b"abcdef"))
    f[7] ^= 0x04
    assert hm.crc16_ccitt_false(bytes(f)) != 0


@pytest.mark.parametrize("n", [1, 2, 3, 4, 16])
def test_generator_into_checker_all_frame_kinds(n):
    frames = [hm.reg_write_frame(0x00, 7), hm.reg_read_frame(0x01),
              hm.block_load_frame(0x4000, hm.prbs_payload(33, 5)), hm.block_load_frame(0, b"")]
    for fr in frames:
        ev, t_end = hm.gen_trace(fr, n, t0=10)
        assert hm.check_trace(ev, n) == fr


def test_trace_shape():
    ev, t_end = hm.gen_trace(bytes([0x01]), 4, t0=0)
    # FRM falls at 0, bit 0 (value 1) starts at 4, FRM rises after 1 + 8 bit periods
    assert ev[0] == (0, 0, 0)
    assert (4, 0, 1) in ev
    assert t_end == 4 * (1 + 8)
    assert (t_end, 1, 0) in ev                      # FRM rises, DIN idle 0


def test_checker_rejects_ragged_frame():
    ev, t_end = hm.gen_trace(bytes([0x02, 0x00]), 4)
    bad = [(t, f, d) if f == 0 else (t - 2, f, d) for (t, f, d) in ev]    # FRM rises 2 clocks early
    with pytest.raises(ValueError):
        hm.check_trace(bad, 4)


def test_divider_must_be_positive():
    with pytest.raises(ValueError):
        hm.gen_trace(bytes([1]), 0)


def test_block_load_size_limits():
    with pytest.raises(ValueError):
        hm.block_load_frame(0x10000, b"")
    with pytest.raises(ValueError):
        hm.block_load_frame(0, bytes(0x10000))


# Clocks from FRM fall to the IRQ edge measured on the RTL by run_cosim.sh (iverilog, work/hostlink/host_link.v).
MEASURED = {(16 * 1024, 1): 16454, (16 * 1024, 4): 65808, (16 * 1024, 16): 263216,
            (64 * 1024, 1): 65606, (64 * 1024, 4): 262416, (64 * 1024, 16): 1049648}


@pytest.mark.parametrize("key", sorted(MEASURED))
def test_rtl_load_time_inside_model_bounds(key):
    bits, n = key
    rep = hm.load_report(bits, n)
    assert rep["irq_low"] <= MEASURED[key] <= rep["irq_high"]


def test_load_report_numbers():
    r = hm.load_report(16 * 1024, 1)
    assert r["frame_bytes"] == 2055
    assert r["frame_clocks"] == 16441
    assert abs(r["efficiency"] - 2048 / 2055) < 1e-12
