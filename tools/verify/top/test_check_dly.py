"""Unit tests for tools/verify/top/check_dly.py."""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK_DLY = os.path.join(HERE, "check_dly.py")
PY = sys.executable


def _make_mini_pnl(
    extra_hold=True,
    wdr_master="sg13cmos5l_dlygate4sd3_1",
    bad_a=False,
    bad_x=False,
    bypass_latch=False,
    iopad=False,
):
    lines = [
        "module top (clk, VPWR, VGND);",
        " input clk, VPWR, VGND;",
        " RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (.A_CLK(clk));",
    ]
    for b in range(2):
        lines.append(
            f" sg13cmos5l_dfrbpq_1 _ff{b}_ (.CLK(net_clk), .D(d{b}), "
            f".Q(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg[{b}] ), .RESET_B(rst), .VDD(VPWR), .VSS(VGND));"
        )
    if extra_hold:
        lines.append(
            " sg13cmos5l_dlygate4sd3_1 hold1 (.A(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg[0] ), "
            ".VDD(VPWR), .VSS(VGND), .X(net_h0));"
        )
        a0 = "net_h0"
    else:
        a0 = "\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg[0] "
    if bad_a:
        a0 = "unrelated_net"
    x0 = "dead_out" if bad_x else "\\bx_wdr[0] "
    lines.append(
        f" {wdr_master} \\u_bridge.g_bx.u_wdr_bx.g_neg.u_wdr_dly[0]  (.A({a0}), .VDD(VPWR), .VSS(VGND), .X({x0}));"
    )
    lines.append(
        " sg13cmos5l_dlygate4sd3_1 \\u_bridge.g_bx.u_wdr_bx.g_neg.u_wdr_dly[1]  "
        "(.A(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg[1] ), .VDD(VPWR), .VSS(VGND), .X(\\bx_wdr[1] ));"
    )
    lines.append(" sg13cmos5l_buf_4 fan1 (.A(\\bx_wdr[1] ), .VDD(VPWR), .VSS(VGND), .X(net_f1));")
    lines.append(" sg13cmos5l_dlhq_1 lat0 (.D(\\bx_wdr[0] ), .GATE(g0), .Q(q0), .VDD(VPWR), .VSS(VGND));")
    lines.append(" sg13cmos5l_dlhq_1 lat1 (.D(net_f1), .GATE(g0), .Q(q1), .VDD(VPWR), .VSS(VGND));")
    if bypass_latch:
        lines.append(
            " sg13cmos5l_buf_2 byp (.A(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg[1] ), "
            ".VDD(VPWR), .VSS(VGND), .X(net_byp));"
        )
        lines.append(" sg13cmos5l_dlhq_1 lat_byp (.D(net_byp), .GATE(g0), .Q(qb), .VDD(VPWR), .VSS(VGND));")
    if iopad:
        lines.append(" sg13cmos5l_IOPadOut16mA pad_bad (.pad(p));")
    lines.append("endmodule")
    return "\n".join(lines) + "\n"


def _run(nl_path, expect=2, extra_args=()):
    return subprocess.run(
        [PY, "-I", CHECK_DLY, str(nl_path), "--expect", str(expect), *extra_args],
        capture_output=True,
        text=True,
    )


def test_passes_gate_level_pnl_with_upstream_hold_and_downstream_fanout(tmp_path):
    p = tmp_path / "good.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=True))
    res = _run(p, expect=2)
    assert res.returncode == 0, res.stdout + res.stderr


def test_fails_when_u_wdr_dly_resized_to_buf_even_if_total_dlygate_matches(tmp_path):
    p = tmp_path / "resized.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=True, wdr_master="sg13cmos5l_buf_1"))
    res = _run(p, expect=2)
    assert res.returncode != 0, res.stdout


def test_fails_when_u_wdr_dly_input_not_from_wdr_neg(tmp_path):
    p = tmp_path / "bada.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=False, bad_a=True))
    res = _run(p, expect=2)
    assert res.returncode != 0, res.stdout


def test_fails_when_active_stage_bit_does_not_reach_latch(tmp_path):
    p = tmp_path / "badx.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=False, bad_x=True))
    res = _run(p, expect=2)
    assert res.returncode != 0, res.stdout


def test_fails_when_wdr_neg_bypasses_u_wdr_dly_to_latch(tmp_path):
    p = tmp_path / "bypass.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=False, bypass_latch=True))
    res = _run(p, expect=2)
    assert res.returncode != 0, res.stdout


def test_fails_when_iopad_cell_present(tmp_path):
    p = tmp_path / "iopad.pnl.v"
    p.write_text(_make_mini_pnl(extra_hold=False, iopad=True))
    res = _run(p, expect=2)
    assert res.returncode != 0, res.stdout


def test_passes_elaborated_rtl_netlist(tmp_path):
    rtl_flat = "\n".join([
        "module top (clk);",
        "  input clk;",
        "  reg [1:0] \\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg ;",
        "  RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (.A_CLK(clk));",
        "  sg13cmos5l_dlygate4sd3_1 \\u_bridge.g_bx.u_wdr_bx.g_neg.u_wdr_dly[0]  (",
        "    .A(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg [0]),",
        "    .X(\\u_bx.u_osel_0.dq )",
        "  );",
        "  sg13cmos5l_dlygate4sd3_1 \\u_bridge.g_bx.u_wdr_bx.g_neg.u_wdr_dly[1]  (",
        "    .A(\\u_bridge.g_bx.u_wdr_bx.g_neg.wdr_neg [1]),",
        "    .X(\\u_bx.u_osel_1.dq )",
        "  );",
        "endmodule",
        "",
    ])
    p = tmp_path / "top_flat.v"
    p.write_text(rtl_flat)
    res = _run(p, expect=2)
    assert res.returncode == 0, res.stdout + res.stderr


def _make_mini_elab(e0_latch_data="\\u_bridge.g_e0.u_wdr_e0.q [1:0]", with_latch=True):
    """Elaborated netlist with two stages (E0 and E2) of two delay cells each, and one latch of each block."""
    lines = [
        "module top (clk);",
        "  input clk;",
        "  reg [1:0] \\u_bridge.g_e0.u_wdr_e0.g_neg.wdr_neg ;",
        "  reg [1:0] \\u_bridge.g_e2.u_wdr_e2.g_neg.wdr_neg ;",
        "  reg [1:0] \\g_sram_eng[0].u_core.g_cell[0].u.g_lat.u_w.q ;",
        "  reg [1:0] \\u_e2.u_core.g_cell[0].u.g_lat.u_w.q ;",
        "  RM_IHPSG13_1P_256x32_c2_bm_bist sram0 (.A_CLK(clk));",
    ]
    for stage, short, alias in (("g_e0", "e0", "\\g_sram_eng[0].u_core.g_rl4.un.dq"), ("g_e2", "e2", "\\u_e2.u_core.g_rl4.un.dq")):
        base = "\\u_bridge.%s.u_wdr_%s" % (stage, short)
        lines.append("  sg13cmos5l_dlygate4sd3_1 %s.g_neg.u_wdr_dly[0]  (.A(%s.g_neg.wdr_neg [0]), .X(%s ));" % (base, base, alias))
        lines.append("  sg13cmos5l_dlygate4sd3_1 %s.g_neg.u_wdr_dly[1]  (.A(%s.g_neg.wdr_neg [1]), .X(%s.q [1]));" % (base, base, base))
    if with_latch:
        lines.append("  always @*")
        lines.append("    if (\\g_sram_eng[0].u_core.g_cell[0].u.g_lat.u_g.gclk ) \\g_sram_eng[0].u_core.g_cell[0].u.g_lat.u_w.q  = "
                     "{ %s };" % e0_latch_data.replace("[1:0]", "[1]") + "")
        lines.append("  always @*")
        lines.append("    if (\\u_e2.u_core.g_cell[0].u.g_lat.u_g.gclk ) \\u_e2.u_core.g_cell[0].u.g_lat.u_w.q  = "
                     "{ \\u_bridge.g_e2.u_wdr_e2.q [1], \\u_e2.u_core.g_rl4.un.dq  };")
    lines.append("endmodule")
    return "\n".join(lines) + "\n"


LATCH_ARGS = ("--latch-stage", "g_sram_eng[0].u_core.=g_e0", "--latch-stage", "u_e2.=g_e2")


def test_latch_sources_pass_when_every_latch_takes_its_own_stage(tmp_path):
    p = tmp_path / "ok.v"
    p.write_text(_make_mini_elab("\\u_bridge.g_e0.u_wdr_e0.q [1], \\g_sram_eng[0].u_core.g_rl4.un.dq "))
    res = _run(p, expect=4, extra_args=LATCH_ARGS)
    assert res.returncode == 0, res.stdout + res.stderr
    assert "1 g_sram_eng[0].u_core. latches from g_e0" in res.stdout


def test_latch_sources_fail_when_e0_latch_takes_the_write_data_without_a_stage(tmp_path):
    p = tmp_path / "nostage.v"
    p.write_text(_make_mini_elab("\\u_bridge.cfg_wdata [1], \\g_sram_eng[0].u_core.g_rl4.un.dq "))
    res = _run(p, expect=4, extra_args=LATCH_ARGS)
    assert res.returncode != 0, res.stdout
    assert "cfg_wdata" in res.stdout


def test_latch_sources_fail_when_e0_latch_takes_the_stage_of_another_block(tmp_path):
    p = tmp_path / "otherstage.v"
    p.write_text(_make_mini_elab("\\u_bridge.g_e2.u_wdr_e2.q [1], \\g_sram_eng[0].u_core.g_rl4.un.dq "))
    res = _run(p, expect=4, extra_args=LATCH_ARGS)
    assert res.returncode != 0, res.stdout


def test_latch_sources_fail_when_no_latch_has_the_prefix(tmp_path):
    p = tmp_path / "nolatch.v"
    p.write_text(_make_mini_elab(with_latch=False))
    res = _run(p, expect=4, extra_args=LATCH_ARGS)
    assert res.returncode != 0, res.stdout
    assert "no latch found" in res.stdout


def test_latch_sources_are_not_checked_without_the_option(tmp_path):
    p = tmp_path / "nostage_noopt.v"
    p.write_text(_make_mini_elab("\\u_bridge.cfg_wdata [1], \\g_sram_eng[0].u_core.g_rl4.un.dq "))
    res = _run(p, expect=4)
    assert res.returncode == 0, res.stdout + res.stderr
