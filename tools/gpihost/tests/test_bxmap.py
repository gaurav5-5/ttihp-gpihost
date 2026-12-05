import os
import pytest
from gpihost import bxmap

ARCH_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "arch")
DATA_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data")
ARCH_K16 = os.path.join(ARCH_DIR, "N16_K16.json")
ARCH_K8 = os.path.join(ARCH_DIR, "N16_K8.json")


STEER_V = """
module steer(
    input  wire clk,
    input  wire rst_n,
    input  wire sel,
    input  wire a,
    input  wire b,
    output reg  y
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) y <= 1'b0;
        else        y <= sel ? b : a;
    end
endmodule
"""

QUAD_V = """
module quad_dec(
    input  wire clk,
    input  wire rst_n,
    input  wire a,
    input  wire b,
    output reg  step_p,
    output reg  dir_p
);
    reg a_d, b_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_d    <= 1'b0;
            b_d    <= 1'b0;
            step_p <= 1'b0;
            dir_p  <= 1'b0;
        end else begin
            a_d    <= a;
            b_d    <= b;
            step_p <= (a ^ a_d) ^ (b ^ b_d);
            dir_p  <= a ^ b_d;
        end
    end
endmodule
"""

CRC8_GLUE_V = """
module crc8_step(
    input  wire clk,
    input  wire rst_n,
    input  wire en,
    input  wire din,
    output reg  c0,
    output reg  c1,
    output reg  c2,
    output reg  c7
);
    // Compact 4-tap LFSR/CRC responder using engine & pin events (<= 16 cells)
    wire fb = c7 ^ din;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            c0 <= 1'b0; c1 <= 1'b0; c2 <= 1'b0; c7 <= 1'b0;
        end else if (en) begin
            c0 <= fb;
            c1 <= c0 ^ fb;
            c2 <= c1 ^ fb;
            c7 <= c2;
        end
    end
endmodule
"""


def test_bxmap_maps_steer_and_quad_on_k16_and_k8(tmp_path):
    vfile = tmp_path / "quad.v"
    vfile.write_text(QUAD_V)
    pinmap = {
        "in": {"a": "pi0", "b": "pi1"},
        "out": {"step_p": 0, "dir_p": 1},
    }
    for arch in (ARCH_K16, ARCH_K8):
        wmap = bxmap.compile_verilog([str(vfile)], "quad_dec", pinmap, arch, peer_sel=0x15)
        assert wmap[0x130] == 0x15
        for c in range(16):
            assert c in wmap
        for o in range(8):
            assert (0x120 + o) in wmap


def test_bxmap_maps_engine_event_crc_glue_on_k16_and_k8(tmp_path):
    vfile = tmp_path / "crc_glue.v"
    vfile.write_text(CRC8_GLUE_V)
    pinmap = {
        "in": {"en": "e0_rx_push_q", "din": "pi2_rise"},
        "out": {"c0": 0, "c1": 1, "c2": 2, "c7": 3},
    }
    for arch in (ARCH_K16, ARCH_K8):
        wmap = bxmap.compile_verilog([str(vfile)], "crc8_step", pinmap, arch)
        assert len(wmap) >= 16 + 8 + 8 + 1


def test_bxmap_rejects_unavailable_ext_net_on_k8(tmp_path):
    vfile = tmp_path / "steer.v"
    vfile.write_text(STEER_V)
    # pi12 exists on K=16 (pi0..pi13) but NOT on K=8 (pi0..pi7)
    pinmap = {"in": {"sel": "pi12", "a": "pi0", "b": "pi1"}, "out": {"y": 0}}
    wmap_k16 = bxmap.compile_verilog([str(vfile)], "steer", pinmap, ARCH_K16)
    assert 0 in wmap_k16
    with pytest.raises(bxmap.MapError):
        bxmap.compile_verilog([str(vfile)], "steer", pinmap, ARCH_K8)


@pytest.mark.parametrize("arch_path", [ARCH_K16, ARCH_K8])
def test_bxmap_maps_four_benchmarks_steer_crc8_quad_spisl(arch_path):
    cases = [
        (
            [os.path.join(DATA_DIR, "steer.v")],
            "steer",
            {"in": {"a": "pi1", "b": "pi2", "c": "pi3", "brise": "pi2_rise", "f1": "e1_flag0"}, "out": {"go0": 0, "vp": 1, "vq": "any"}},
        ),
        (
            [os.path.join(DATA_DIR, "crc8.v")],
            "crc8",
            {"in": {"din": "pi0", "en": "pi1", "init": "pi2"}, "out": {f"crc[{i}]": "any" for i in range(8)}},
        ),
        (
            [os.path.join(DATA_DIR, "quad.v")],
            "quad",
            {
                "in": {"a": "pi0", "b": "pi1"},
                "out": {"step": "any", "dir": "any", "err": "any", "cnt[0]": "any", "cnt[1]": "any", "cnt[2]": "any", "cnt[3]": "any"},
            },
        ),
        (
            [os.path.join(DATA_DIR, "spisl.v")],
            "spisl",
            {
                "in": {"sck_rise": "pi0_rise", "cs": "pi1", "mosi": "pi2"},
                "out": {**{f"rx[{i}]": "any" for i in range(7)}, "done": "any"},
            },
        ),
    ]
    for files, top, pm in cases:
        wmap = bxmap.compile_verilog(files, top, pm, arch_path)
        assert len(wmap) >= 16 + 8 + 8 + 1
