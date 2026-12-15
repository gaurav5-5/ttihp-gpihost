# Block verification suite: time-slice engines and LUT fabric

`run_blocks.sh` checks the engine and fabric blocks in `src/` on their own, below the chip top. It reads the design only from `src/`. Test benches, the reference models and the fabric generator are in this directory. Everything the suite writes goes to `out/` here.

## What it proves

| Check | What it shows |
|---|---|
| `generate N16 K16` | The fabric generator (`gen/gen_bx_block.py`, `gen/bxarch.py`) writes `src/bx_block.v` (byte for byte; only the comment line that names the generator may differ), and the routing tables `tools/gpihost/arch/N16_K16.json` and `N16_K8.json` that the LUT mapper uses. The N16 K8 and N24 variants are generated into `out/gen/` and tested below. |
| `check_wdr_net` | Structural check with yosys: every latch word in `ce_core` (E2 and E0/E1 settings), `ce_slotlat` and `bx_block` takes its data from the shell's staged write data `wdr_in`, never from the live bus. |
| `tb_lfsr_unit` | `lfsr_unit` (16-bit register, width 0..16) against a reference written in the testbench from the rule in the unit's header: the catalogue CRCs over "123456789", every width in both directions with random polynomial, seed, residue, data and enable, `load_init` priority, reset, and a width above 16 working as 16. |
| `tb_slotlat_shell` (6 variants) | Fast engine E2 (`ce_core` + `ce_slotlat`) in lock step with a reference engine (`ref/ce_core_ref.v` + `ref/ce_slotmem.v`), with the shell's write timing. Includes stop, soft reset, and T10: two reaction rows firing in the same clock, where only the lower row may win. |
| `tb_e2_rand` (2 seeds) | E2 against the reference with random programs over all 32 slots and all 16 reaction rows, back-to-back writes, and a soft reset while running. It fails if a slot or a row was never used. |
| `tb_can_destuff` | CAN-mode bit de-stuffing (`limit=5, ones=0`): removes intra-frame stuff bits and verifies that reaction side action `clear` resets `runlen_unit` between frames so a following frame's leading SOF `0` is not dropped. |
| `tb_lock` (10 runs) | SRAM engine (`ce_core` + `ce_slotsram` + `ce_sramarb` + the PDK macro model) in lock step with the reference engine. Covers table lookup (A6), soft reset of a running engine (T5), and reset values (`TB_CPLAIN`). |
| `tb_a6_srst_race`, `tb_race_sweep` (2 modes) | Two SRAM engines on one macro port behind the real `gp_cfg_bridge`. A table lookup issued around a soft reset never loads the transmit register after the reset (the lookup's timing is swept from 5 clocks before the request to 2 after, against 0 to 4 clocks of lookups from the other engine). The other engine's lookups are all answered. The engine is released and answers its next lookup. |
| `tb_bx_latch`, `tb_bx_latch2` | `bx_block` (K16 and K8) configuration writes, latch clear and run gating. |
| `tb_bx_ref` (4 runs) | `bx_block` against an independent model (`tb/bx_model.py`) written from the routing table: random configuration of every cell, lane and output, random inputs, soft reset. Run for N16 K16 (latch and flip-flop words), N16 K8 and N24 K16. |
| `tb_slotlat_equiv` | E2 against the reference with 1-clock slots, stop and soft reset. |
| `lint ...` (9) | Verilator `-Wall` gives no warnings on each block, at the parameter sets the chip uses. |

## Run

From the repository root:

```bash
# run_blocks.sh needs PDK_ROOT/PDK (for the SRAM macro model) and python3, yosys, iverilog, vvp, verilator on PATH
PDK_ROOT=<your pdk root> PDK=ihp-sg13cmos5l tools/verify/blocks/run_blocks.sh
```

The script prints one line per check and `checks: N passed, M failed` at the end. The exit status is 0 only if every check passed. The log of each simulation is kept in `out/log/`.

**Tools:**
- `iverilog` and `vvp` (Icarus Verilog 12 or newer)
- `verilator` (5.x)
- `python3` (standard library only)
- `yowasp-yosys` or `yosys`; with YoWASP, the checkout must not be under `/tmp`

**PDK:** the IHP SG13 PDK with the `sg13cmos5l_sram` library, found as `$PDK_ROOT/$PDK/libs.ref/...` or under a ciel version directory `$PDK_ROOT/ciel/*/versions/*/$PDK/libs.ref/...`. If a tool or the PDK is missing, the script stops with one line that names it.

**Time:** about 2.5 minutes on one core.

## Known limits

- Simulation is RTL only (Icarus, zero delay). No timing and no gate-level netlist are checked here. Latch timing is modelled by event order: the clock gate falls in the active region and the staged data changes in the non-blocking region.
- The reference engine `ref/ce_core_ref.v` is an earlier version of the same engine, not an independent design. Behaviour that both versions share is not checked against anything outside the design.
- `tb_bx_ref` takes its routing from the routing table, so a change that alters the table and the generated Verilog in the same way is not seen. The reproducibility check against the published table catches it only when the table is not regenerated too.
- Equivalence of reaction-row priority is checked by simulation (T10 for rows 4 and 5; random programs for the rest), not formally.
