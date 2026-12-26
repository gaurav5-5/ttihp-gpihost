# How GPIHost was verified

<!-- Verification chapter of the competition write-up. Every number carries its date and the commit it was measured on. -->

## 1. The answer

The chip passes all its simulation tests through its pins, both as source code (RTL) and as the routed layout. The layout meets 50 MHz timing. The chip has not been simulated with real gate delays and has not been made in silicon.

**How it was checked, and how well:**

| Question | Method | Result | Date |
|---|---|---|---|
| Does the whole chip work from its pins? | 8 tests, on the RTL and on the routed netlist | 8 of 8 on both | 24 Dec 2026 |
| Do real protocols run? | 16 checks; a cycle model and the RTL must agree on every pin and clock | 16 of 16 | 15 Dec |
| Would the shell tests notice a broken chip? | 152 deliberately broken copies (planted faults) of the host link, bridge, FIFOs and pin matrix | 152 of 152 caught | 15 Dec |
| Would the chip-top tests notice? | 74 planted faults in the top's wiring | 68 caught by simulation, 3 by a structure check, 2 by lint only, 1 by nothing; the last 3 change nothing a user could see | 24 Dec |
| Can an open-drain pad ever drive a 1? | formal proof, for all time | proven | 15 Dec |
| Can the layout be made? | design rules, layout against netlist, antenna | 0 / 0 / 0 errors; Tiny Tapeout precheck 10 of 10, run locally | 21 Dec |
| Does it run at 50 MHz? | static timing at three corners | setup +2.237 ns, hold +0.175 ns, worst cases | 21 Dec |

**What is not verified** (full list in section 19):

- **Some SRAM inputs switch more slowly than the macro was characterised for** (section 12).
- **One flipped address bit in a host load can switch a pad on** before the chip reports the error (section 19).
- **No simulation with extracted delays, no Magic design-rule check, no result from the Tiny Tapeout servers, no silicon.**

**Who did the work:** AI agents wrote most of the RTL and most of the tests. The owner chose the architecture. Section 17 has the dated log, with what the agents got wrong.

The checks found 25 defects, 8 of them in the chip's RTL. Two are still open (section 18).

## 2. What this page describes

State of 24 Dec 2026. The RTL is that of commit `3d93964` (15 Dec 2026). That commit changes only the layout recipe against `7aa2e31`, so the simulation results of `7aa2e31` hold for it. The layout figures come from the layout of 21 Dec, called the **layout of record** below.

| Stage | Done? | On what |
|---|---|---|
| RTL simulation | yes, every suite | `7aa2e31` |
| Synthesis and full layout | yes | layout of record |
| Gate-level simulation of the routed netlist | yes, zero-delay cell models only | layout of record |
| Gate-level simulation with extracted delays (SDF) | no | |
| Magic design-rule check | no; switched off in the recipe, the KLayout rules run in the precheck | |
| Precheck on the Tiny Tapeout servers | no; run locally only | |
| Silicon | no | |

The project measured every number here on its own development machine, unless it is marked *estimate* or *reported*. *Reported* means the work notes give the number but no log was kept. Work that is not merged is kept apart, in section 20.

## 3. The chip, and the words used below

GPIHost is a programmable protocol engine on one 8x4 Tiny Tapeout tile (IHP SG13 CMOS5L, 50 MHz clock). A host loads programs over a 4-pin serial link. Two engines run them: **E0** keeps its program in an SRAM macro, **E2** keeps it in latches and can change state every clock. A **LUT block** of 16 small logic cells adds glue logic. A **pin matrix** connects all of it to the 20 protocol pins.

| Word | Meaning here |
|---|---|
| RTL | The Verilog source of the chip in `src/` |
| Model | The Python cycle model in `tools/gpihost/gpmodel.py`; it predicts every pin on every clock |
| Slot | One step of an engine program: what the engine drives and samples, for a set number of clocks |
| Reaction row | A condition that makes an engine jump to another slot |
| Shell | The parts around the engines: host link, configuration bridge, write-data stage, FIFOs, pin matrix |
| Lock-step test | Two implementations get the same input; the test fails on the first clock where an output differs |
| Planted fault | A deliberately broken copy of the RTL. A check **catches** it when the check fails on that copy |
| Lint | A program that reads the RTL for suspicious code, such as an unused signal. It does not run the chip |
| Equivalent fault | A planted fault that changes the text but nothing a user could see |
| Delay cell | One of 116 library cells `sg13cmos5l_dlygate4sd3_1`, instantiated by hand, that give the latch write data its hold margin |
| Slew | The time a signal takes to switch. A slow slew makes a cell's timing data unreliable |
| Gate level | Simulation of the netlist that came out of the layout flow, instead of the RTL |

## 4. Before the RTL: how the design choice was checked

The architecture was chosen from about ten candidates in the first week of December. The candidates were tested before one was picked.

| Check | What was done | Result (1-5 Dec) |
|---|---|---|
| Stress suite | 16 protocol behaviours from 10 primary specifications; each candidate graded on each | 16 by 10 grid; it agrees with its own detail tables, 112 of 112 entries |
| Sealed protocol | one agent wrote an unfamiliar protocol and hid it from every designing agent | still sealed; no run on the chip is recorded |
| Red team | an agent attacked the ranking and wrote its own comparison first | corrections to the ranking |
| Unanchored proposal | one proposal written without seeing any project material | kept as a comparison point |
| Candidates as real RTL | the leading candidates built, with test benches and planted faults | for example 37 of 37, 66 of 68, 31 of 31 caught |
| Area numbers | synthesised netlists simulated against their RTL on 20,000 to 60,000 random vectors | 8 of 8 equal |
| One block, built twice | two agents wrote the pin matrix without sharing RTL | areas agree within 0.3 % |
| Layout probes | small layouts for fit, routing and latch storage | the limits that set the chip's size |

## 5. The layers of checking

Each layer has its own suite. A suite prints one line per check and a final count, and exits non-zero on any failure. A test bench that ends without its `RESULT:` line counts as failed.

| Layer | Main technique | Result (15 Dec, `7aa2e31`) | Command from the repository root |
|---|---|---|---|
| Toolchain and model | unit tests | 46 passed | `pytest tools/gpihost` |
| Engine blocks | lock-step, random programs | 47 passed | `bash tools/verify/blocks/run_blocks.sh` |
| Shell | directed and random tests, host model, formal proof, planted faults | 55 passed | `bash tools/verify/shell/run_all.sh` |
| Chip top, static | lint, structure counts, power-on with unknown latches | 18 passed (24 Dec) | `tools/verify/top/run_top_checks.sh` |
| Chip through its pins | cocotb tests, expected values from the model | 8 of 8 (24 Dec) | `cd test && make -B` |
| Protocols | model against RTL; protocol checkers | 16 passed | `tools/verify/protocols/run_all.sh` |
| Netlist | delay cells present and connected | 116 of 116 (21 Dec) | `python3 tools/verify/top/check_dly.py <netlist> --expect 116` |
| SRAM supply | no metal of the SRAM in the way of the supply stripes | 6 of 6 gaps (25 Dec) | `python3 tools/verify/top/check_sram_gap.py <macro.gds>` |
| Layout | timing by path class, precheck, antenna | section 12 (21 Dec) | `bash tools/timing/path_slack.sh <run-dir>`, `bash tools/precheck/run_precheck.sh <run-dir>` |
| Gate level | the pin tests on the routed netlist | 8 of 8 (24 Dec) | `cd test && make -B GATES=yes` |

**How independent the references are:**

| Reference | Who judges the RTL | Independent of the RTL? |
|---|---|---|
| Protocol checkers | written from the protocol standards or secondary sources | yes, of the chip; not always of the program's author (section 10) |
| Python cycle model | a second description of the chip | partly; it was corrected in places to follow the RTL |
| Reference engine in the block suite | an earlier version of the same engine | no |
| Python model of the LUT block | written from the routing table | yes |

## 6. Toolchain and reference model

The model gives the expected values for the chip-level and protocol tests, so it has its own tests. A test that guards an old defect names the case:

```python
# tools/gpihost/tests/test_validation_and_timing.py
def test_minslot_for_a_slot_entered_by_a_reaction_row():
    # The row leaves IDLE in its first clock when a byte waits, while the prefetch of IDLE is in flight: the START
    # slot needs 6 + 4 clocks. A default transition into a slot needs only MINSLOT.
    with pytest.raises(gpasm.AsmError, match=r"line 12: slot 'START' lasts 8 clocks.*clock 1 of slot 'IDLE'.*>= 10 clocks on E0"):
        gpasm.assemble(_uart_tx_short(8, 8), engine_id=0)
```

A UART program at 8 clocks per bit had failed on the RTL, and the assembler had accepted it (defect 17). Now the assembler refuses it.

- **Covered:** the assembler, the LUT-block mapper, the frame packer and the cycle model.
- **Model against RTL:** the model of the SRAM slot fetch ran against the RTL in 200 random runs of 6,000 clocks, equal on every clock (9 Dec, scratch run). The protocol suite repeats the comparison on every scenario.
- **The manual is a test too:** it is built by running the tools, and 24 statements in it are re-checked at every build.

## 7. Engine blocks

A random test proves little if it never reaches the corners. The random test of E2 therefore fails itself when a slot was never visited or a reaction row never fired:

```verilog
// tools/verify/blocks/tb/tb_e2_rand.v
        if (mism != 0) errors = errors + mism;
        if (slot_seen !== 32'hFFFF_FFFF) begin
            errors = errors + 1;
            $display("FAIL not every slot was visited: %b", slot_seen);
        end
        if (row_seen !== 16'hFFFF) begin
            errors = errors + 1;
            $display("FAIL not every row fired: %b", row_seen);
        end
```

| Check | Against what | Size |
|---|---|---|
| E2 lock-step (`tb_slotlat_shell`, `tb_e2_rand`, `tb_slotlat_equiv`) | reference engine `ref/ce_core_ref.v` | 6 variants; random programs, 2 seeds; 60,000 clocks with 0 mismatches (9 Dec) |
| E0 with the SRAM macro model (`tb_lock`) | the same reference engine | 10 runs; an earlier version ran 195,292 clocks, 0 differences (5 Dec) |
| Lookup race (`tb_a6_srst_race`, `tb_race_sweep`) | the rule "a lookup never loads after a soft reset" | swept from 5 clocks before to 2 after the request |
| LUT block (`tb_bx_ref`) | an independent Python model | 4 runs, random configuration of every cell |
| Check register (`tb_lfsr_unit`) | catalogue CRC values over "123456789"; random polynomials | every width 0 to 16 |
| CAN de-stuffing (`tb_can_destuff`) | the rule from the CAN frame format | the case of defect 14 |
| Write-data source (`check_wdr_net`) | structure: every latch takes its data from the write-data stage | all latch blocks |

**Limit:** the reference engine is an earlier version of the same engine. A mistake that both versions share is not seen here; only the protocol checkers can see it.

## 8. Shell: host link, bridge, FIFOs, pin matrix

Each planted fault is one line: an id, the file, the group, the original text, the broken text and what it breaks. These two guard the fix for a host frame that is cut off part-way (defect 13):

```text
# tools/verify/shell/run_mutants.sh
AB1 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (1'b0 && receiving && frm_s) begin @@ link never returns to idle after an abandon (bytes are still dropped)
AB4 @@ gp_host_link.v @@ abandon @@ if (receiving && frm_s) begin @@ if (receiving && frm_s && (bit_idx == 3'd0)) begin @@ idle only between bytes (a cut inside a byte leaves the link receiving)
```

| Part | What runs |
|---|---|
| Host link | a Python host model; six co-simulations that must load a program in exactly the predicted clock count; a sampling-margin sweep at 1 to 32 clocks per bit; `tb_host_abandon` and `tb_host_glitch` for damaged frames |
| Bridge and write-data stage | address decode, word staging, run control, the soft-reset sequence; `tb_wdr_stage` also with the PDK delay-cell model |
| FIFOs | counts, overflow flags, pipe routing, at every FIFO depth |
| Pin matrix | selection, glitch filter, open drain at both pad settings; the formal proof (section 16) |
| Lint and pre-synthesis | Verilator `-Wall` with no warning allowed; the yosys checks the layout flow runs first |

**Result (15 Dec):** `run_all.sh: 55 passed, 0 failed` and `mutants: 152 killed of 152`. The same counts came out on 12 and 21 Dec.

**Limits:** the engines are stand-ins here. `tb_host_race` uses one random seed. No gate level, no timing.

## 9. Chip top through its pins

The block and protocol suites run on a test harness, not on the chip top `src/project.v`. That leaves the top's wiring unchecked: on 10 Dec, 25 of 74 planted wiring faults passed every test. Six path tests were added. Each plays a trace that the model wrote, using the pins only:

```python
# test/test_paths.py
async def run_trace(dut, name):
    errors = await play_path_trace(dut, os.path.join(HERE, "paths_%s.trace" % name))
    assert not errors, "%d check(s) failed in paths_%s.trace: %s" % (len(errors), name, "; ".join(errors[:6]))
```

| Test | What it shows |
|---|---|
| `test/test.py` (smoke) | outputs at 0 at power-on with the clock stopped; every load frame answered `0xA5`; E2 toggles a pin; the LUT block passes a signal; a word crosses from E0 to E2; E0 sends three UART bytes, decoded from the pin |
| `test/test_paths.py` (7 tests) | status words, input pins, peer selections, pad outputs, soft and hard reset of every block, E0 drive and lookup; run bits, busy, interrupt, FIFO pop and flush |
| `test/tb_xinit.v` | with all latches unknown and the SRAM full of non-zero words, reset alone holds every output at 0; a negative mode leaves one load out and must fail |
| lint and structure counts | no Verilator warning at three parameter sets; 116 delay cells, one SRAM macro, no pad cells |
| trace files | every committed trace is exactly what the generators write now |

What these tests catch is in section 14.

**Model limit:** the model's SRAM starts empty after a hard reset; the RTL keeps its words. One status read after a hard reset is left out of the reset scenario for that reason.

## 10. Protocol scenarios: model against RTL

Each scenario is a real protocol program, a stimulus and a list of host frames. It passes only if three things hold:

1. A protocol checker that knows nothing of the chip accepts the model's pins and FIFO words.
2. The same checker accepts the RTL, given the same frames and stimulus.
3. The model and the RTL agree on every pad output and every FIFO word, clock by clock.

| Scenario | Engine, clock | Checked by | Checker by another author than the program? |
|---|---|---|---|
| 9-bit multidrop UART target, 115200 baud | E0, 50 MHz | UART checker | yes |
| SPI target with a 256-entry reply table in SRAM | E0, 50 MHz | SPI checker | yes |
| 1-Wire target on an open-drain pad | E0, 50 MHz | 1-Wire checker | yes |
| WS2812 forward (keep the first pixel, re-time the rest) | E0, 50 MHz | WS2812 checker | yes |
| Manchester receive, 1 Mbit/s (E0) and 10 Mbit/s (E2) | 50 MHz; 40 and 60 MHz | Manchester checker | yes |
| UART in, SPI out, no host action | E0, E2 | UART and SPI checkers | yes |
| SPI target + Manchester receive + CRC-8, at once | E0, E2, LUT | each part's checker; a bitwise CRC-8 | no for the CRC-8 |
| USB low-speed SE0 (end of packet, bus reset, suspend) | E0, 50 MHz | decoder from the USB 2.0 numbers | no |
| Manchester transmit, 10 Mbit/s | E0, 40 and 60 MHz | Manchester checker | no |
| MIL-STD-1553B word receive, parity checked in the chip | E0, 50 MHz | 1553 checker | no |

A "no" matters: one author can put the same mistake into the program and its checker. Section 17 shows two cases where that happened.

Three more checks run with the scenarios:

- **The checks can fail:** each must fail on an empty run, on two flipped bits, on missing FIFO words, and with every driven pad inverted.
- **Short slots:** eight cases of the slot-length hazard (defect 17); the RTL sends the right bytes exactly where the assembler's rule says it does.
- **LUT glue:** a serial CRC-8, a quadrature decoder and a 4-way arbiter, equal to their references over 600 random clocks.

**Limits:**

- The harness has a byte-level host port. The serial link is covered by the shell suite and the pin tests.
- The WS2812 scenario uses the timing of the 2013 datasheet. The maker's current sheet is tighter: a 0-bit is high for at most 380 ns, and the reset is longer than 280 µs. The scenario does not show compliance with it.

**Result (15 Dec):** `TOTAL: 16 PASS, 0 FAIL`.

## 11. Netlist check: the delay cells

The latches take their write data from a falling-edge stage, through 116 delay cells that give the hold margin. The layout flow may silently swap such a cell for a plain buffer. So a script checks the netlist:

| Date | Layout | Result | What followed |
|---|---|---|---|
| 9 Dec | probe | FAIL: 3 of 148 cells swapped | slew repair after global routing switched off in that recipe |
| 12 Dec | register-reduced RTL | FAIL: 6 of 116 swapped | cells protected; hold repair then stopped (`RSZ-3009`) |
| 12-13 Dec | same, cells and their driver nets protected | PASS, 116 of 116 | setting put into `src/config.json` (`3d93964`) |
| 21 Dec | layout of record | PASS, 116 of 116 | |

What `tools/verify/top/check_dly.py` checks:

- there are exactly 116 delay cells, each still the right library cell;
- each is driven by its own falling-edge flip-flop, through buffers at most;
- each reaches a latch data pin in every active stage, and no path goes around the cells;
- there is one SRAM macro and no pad cell in the core.

The GitHub layout build runs the same check on its own netlist and fails if one cell was swapped.

## 12. Layout: timing, design rules, precheck

**The flow's own summary does not show the setup margin.** The chip has 5,610 latches. A latch lets data through while it is open, so the timing tool lets a path "borrow" time and reports 0.000 ns for it. When nothing fails, the summary shows 0.000 as the worst slack. A separate timing query (`tools/timing/path_slack.sh`) reads the margin by path class:

| Path class, layout of record (21 Dec) | Worst slack |
|---|---|
| Flip-flop endpoints, setup, slow corner (1.08 V, 125 C) | +2.237 ns |
| Clock-gate enable, setup, slow corner | +2.886 ns |
| Hold, slow / typical / fast corner | +0.600 / +0.337 / +0.175 ns |
| Write data through the delay cells, hold, slow / typical / fast | +0.998 / +0.454 / +0.184 ns |

| Other check on the same layout | Result |
|---|---|
| Flow exit, run time | 0, 2,269 s |
| Synthesis area / placed standard cells | 443,351 µm² / 590,025 µm² |
| Tile used, with the SRAM macro | 52.9 % |
| Routing rules / layout against netlist (LVS) / antenna | 0 / 0 / 0 errors |
| Tiny Tapeout precheck, run locally | 10 of 10 (8 of them can fail, see below) |
| Pins over the slew limit, slow / typical / fast | **86 / 10 / 2**, not repaired |
| Pins over the capacitance limit | 0 / 0 / 0 |

**Open: slow signals into the SRAM.** Some of those pins are inputs of the SRAM macro, and they exceed the macro's own limit:

| Corner | SRAM pins over the limit | Worst slew | Macro's limit |
|---|---|---|---|
| Slow | 10 of the 86 | 1.015 ns | 0.595 ns |
| Typical | all 10 | 0.651 ns | 0.476 ns |
| Fast | both | 0.419 ns | 0.380 ns |

Beyond its limit the macro has no measured data. The timing tool extrapolates, so the margins above rest on extrapolated numbers at these pins. How the macro behaves there is not known. The next layout must have no such pin before it can be signed off.

**What the precheck result means.** Two of the ten checks cannot fail on an IHP layout: one uses another process's layer table, one runs only for analog pins. Seven were shown to fail on a deliberately broken input (5 Dec). For example, a 0.02 µm metal sliver gives "failed with 16 DRC violations", and a damaged pin fails the pin check. The eighth, a zero-area test, was shown to fail only as a single function, not through the full command. The precheck has no antenna check for this process, so `tools/precheck/check_antenna.sh` reads the flow's antenna result.

**How the timing was closed (9 and 10 Dec).** One probe layout missed setup by 4.10 ns. The failing paths showed three causes: a 1.5 mm wire with no buffer, wire estimates that were too light (measured: extracted wires 1.41 times the estimate, median of 43 nets), and hold-repair cells on paths that then lacked setup time.

| Step | Change | Setup margin |
|---|---|---|
| First closed layouts (9-10 Dec) | corrected wire estimate, setup repair margin 2.5 ns, hold repair margin 0.2 ns | +1.70 ns |
| `221f65e` (10 Dec) | slew repair after global routing, hold repair margin 0.3 ns | +2.11 ns, fewer slew violations |

**Two cautions.** A plain timing query can mislead: one that starts at a latch's opening edge leaves out the borrowed time, and once showed +3.25 ns on paths that failed by 1.72 ns. Two runs of the flow on the same input also differ slightly in placement, so a rebuilt layout will not match these figures to the last digit.

## 13. Gate-level test

The pin tests touch only the pins, so the same tests run on the netlist that came out of the layout flow.

| Date | Netlist | Result |
|---|---|---|
| 6 Dec | first chip netlist after clock tree and hold repair | 1 of 1 (smoke test) |
| 9-10 Dec | first layouts that met timing | 1 of 1; E0 was not exercised |
| 12 Dec | layout of `221f65e` | 7 of 7 |
| 15 Dec | recipe of `3d93964` | 7 of 7 |
| 21 Dec | layout of record | 7 of 7 |
| 24 Dec | layout of record, with the control test added | 8 of 8 |

**Why the count went from 1 to 8.** On 6 Dec a reviewing agent planted 34 faults against the smoke test, and 26 passed. The test never decoded the chip's answers, and E0 was skipped at gate level. Now the test decodes every answer, a pins-only stage runs a UART transmitter on E0 (`41c1e7c`), and the path tests were added (six on 12 Dec, a seventh on 24 Dec).

**Limits:** zero-delay cell models; no extracted delays. One status step of the smoke test reads internal signals and is skipped at gate level. The PDK cell models did not work on Icarus Verilog 12 (flip-flops stayed unknown), so these runs used a newer version.

**Run:** copy the final netlist to `test/gate_level_netlist.v`, then `cd test && make -B GATES=yes`.

## 14. Planted faults, by the method that caught them

A passing test says nothing if it would also pass on a broken chip. So each suite runs against copies of the RTL with one fault each. **Who catches the fault matters:** a simulation shows that a user would see wrong behaviour. Lint only sees that the code looks odd.

| Suite | Faults | Caught by simulation | By structure check or formal proof | By lint only | By nothing |
|---|---|---|---|---|---|
| Shell (15 Dec) | 152 | 149 | 3 | 0 | 0 |
| Chip top (24 Dec) | 74 | 68 | 3 | 2 | 1 |

The shell split comes from the re-run of 21 Dec described below. In both suites the unbroken design passes first.

### How six lint-only faults got a pin test

Until 24 Dec lint alone caught 8 faults, and six of them would change what the pins show. Lint sees them because the fault leaves a signal unused. If the same mistake were made without leaving one, lint would be silent: two of the six were rewritten that way on 21 Dec, and **both passed every check of that day**.

One pin test, `test_path_control`, now drives all six. Each fault fails it with the wrong value one would expect:

| Fault | What the broken chip does | What the test saw |
|---|---|---|
| H03 | the host never gets the attention interrupt | `HOST_IRQ` stays 0 |
| H06 | the status never shows a block as busy | busy reads 0 in 8 reads |
| F02 | the host cannot remove a word from a receive FIFO | the count stays 1 after the pop |
| F03 | a FIFO flush never happens | the count stays 1 after the flush |
| B01 | E2 runs when E0 is told to run | E2 drives its pin |
| B03 | E2 sees E0's input pins | the pin follows the wrong input |

### The other faults that simulation does not catch

| Fault | Why |
|---|---|
| P06, A16 (lint only) | equivalent, by reading the RTL |
| N02 (caught by nothing) | the engine E1, which is not built, asks for the SRAM all the time at low priority. It gets only clocks E0 does not use. The pins were compared over the whole test and are identical |
| A03, H04, H05 (structure check) | seen in the elaborated design, by its cell counts and latch connections. A03, for example, only moves write data in time, which RTL simulation cannot see |

So 71 of the 74 faults matter, and simulation or structure checks catch all 71.

### A time-out used to count as "caught"

The committed fault runners stop a check after a time limit (30 minutes for the shell, 20 for the chip top). They then count the fault as caught, although no check failed. On 20 Dec this produced one false "caught": the log showed 30,106 cases without an error when the limit struck. That run was on an unmerged tree.

| Question | Answer |
|---|---|
| Are the 152 shell faults really caught? | A corrected runner, with a 2-hour limit and one line of evidence per fault, ran on 21 Dec: 152 caught by a failing check, 0 time-outs, 0 survivors |
| Was that the committed tree? | No. The shell files were the same; the engines, the FIFO wrapper and the chip top carried three unmerged changes |
| Are the committed shell counts safe? | 50 faults cannot have timed out. For the other 102 it is unlikely (longest test 7 minutes, limit 30) but not proven fault by fault |
| Are the chip-top counts safe? | Yes for the run of 24 Dec: its log names the failed check of each fault, and none is a time-out |
| Is the runner fixed in the repository? | Not yet |

### Faults planted by a reviewer

Reviewing agents planted faults of their own, without seeing the author's list. This found more than the authors' own faults did:

| Date | Suite | Author's faults | Reviewer's faults | What changed |
|---|---|---|---|---|
| 5 Dec | shell | 48 of 48 caught | 6 of 8 survived | tests added; the list grew to 152 |
| 5 Dec | engine blocks | 20 of 20 caught | 10 of 20 survived | the reviewer's random test and LUT-block model adopted |
| 5 Dec | engine blocks, second review | 20 of 20 caught | 4 of 7 caught, 2 equivalent, 1 survived | only a formal check saw the survivor; test T10 added |
| 6 Dec | smoke test | none planted | 26 of 34 survived | section 13 |

*Reported, no log kept (9 Dec):* 16 of 16 faults in three protocol programs, on the model only; 17 model fixes, each removed once to see a test fail.

## 15. The life of the test fixtures

A fixture is everything around the design under test: benches, models, trace generators, runners. Fixtures had mistakes too. This table holds the changes that taught something; defects in fixtures are in section 18.

| Date | Fixture | What happened | Lesson |
|---|---|---|---|
| 1 Dec | simulation runner | a bench without its `RESULT:` line now counts as failed | stopping early must not look like a pass |
| 5 Dec | power-on test | a review of the plan showed it would pass even if words were never loaded; a negative mode was added | a test that cannot fail proves nothing |
| 5 Dec | `tb_slotlat_equiv` | wrong at the start and nearly idle (177 slot changes in 3,000 clocks); one line corrected after the owner approved | measure the activity |
| 5 Dec | precheck runner | a review found that only 3 of 10 checks had been shown to fail; 7 of 10 after it | know what a pass means |
| 6 Dec | all suites | moved into `tools/verify/` and run from a copy outside the project | a clone must work |
| 9 Dec | host-link tests | written before the fix and shown failing on the old RTL; one expected value changed on the owner's word | the test comes first |
| 9 Dec | four unit tests | their programs had the slot-length hazard; programs changed, assertions kept | |
| 12 Dec | register reduction | four expected values changed on purpose, because a configuration word moved | the commit `7aa2e31` names them |
| 12 Dec | block suite | two slot-scan faults survive it; the protocol suite catches them | still open |
| 20 Dec | UART test bytes | A5 and 3C read the same in both bit orders, so a bit-order fault survived; bytes changed | choose data that shows the fault |

**A test that stopped, investigated.** On 20 Dec `tb_host_abandon` ended without its result line in three runs, in three separate trees, within 0.1 s of each other. The suite reported each as failed. The simulator prints no result line when another program stops it, and the shared timing fits that. Who stopped it is not known. On 21 Dec the test passed inside a full suite (36,938 cases).

## 16. Formal methods and random tests

### Formal proof in the repository

The pin matrix carries safety properties, proven for all time by k-induction (SymbiYosys with the z3 solver), at both pad settings:

```verilog
// src/gp_pinmat.v (under `ifdef FORMAL)
    always @* begin
        assert (!(|(f_od_q & uio_out)));
        assert (!(|(f_od_q & uio_out & uio_oe)));
    end
```

- **Open drain:** a pad set to open drain never drives a 1.
- **Glitch filter:** with the filter on, a 1- or 2-clock spike never reaches the engines.
- **Not empty:** cover statements show that the pad does pull low, does release, and that a 3-clock pulse passes.
- **Can fail:** three planted faults target the proof. Two make it fail. The third makes it pass without meaning anything, and the cover statements then fail:

```text
# tools/verify/shell/run_mutants.sh
FM3 @@ gp_pinmat.v @@ formal @@ .dq({cfg_wdr[7], cfg_wdr[4:0]}) @@ .dq({1'b0, cfg_wdr[4:0]}) @@ (proof + covers) cfg_od latch fed 0: the proof passes vacuously, the open-drain covers must fail
```

### Formal equivalence, run once, not in the repository

On 5 Dec a reviewing agent compared the old and the reworked engine RTL with yosys equivalence checking:

| Design | Points proven | Unproven |
|---|---|---|
| E2 engine | 15,303 | 0 |
| Core at the E0 settings | 8,836 | 0 |
| Core at the E2 settings | 8,703 | 0 |
| Control: the same check with a planted fault | | 12 |

One of the reviewer's faults let two reaction rows win in the same clock. All 42 simulation checks of that day passed it; only this method saw it. Test T10 now covers the case by simulation.

### Random tests

| Test | What is random | Guard against a weak run |
|---|---|---|
| `tb_e2_rand` | programs over all 32 slots and 16 rows; 2 seeds | fails if a slot or row was never used |
| `tb_lock` | host writes to E0 and the reference, 10 runs | fails a run with fewer than 5 slot changes |
| `tb_slotlat_shell` | engine stimulus, 6 variants | fails if the activity counters stay at 0 |
| `tb_bx_ref` | configuration of every LUT cell, and its inputs | compared with an independent model |
| `tb_lfsr_unit` | polynomial, seed and data at every width | catalogue CRC values as fixed points |
| `tb_host_race` | host timing around engine events | none; one seed only |

Coverage is measured by these guards, not by a coverage tool.

## 17. How AI was used

**AI agents wrote most of the RTL, and most of the tests, the model, the checkers, the planted faults and this page.** They also ran the suites and the layouts. The git history does not show this, because every commit carries the owner's identity. The project's work notes do: they name an agent as author for every RTL part that was traced for this page, and no part written by the owner was found. The SRAM model, the cell models and the project skeleton come from the PDK and the Tiny Tapeout template.

| The owner | The AI agents |
|---|---|
| chose the architecture | measured, compared and recommended |
| approved each commit | wrote RTL, tests, model, tools and documents |
| decided the questions the agents put to them | reviewed and attacked each other's results |
| ordered the audit of the agents' decisions | ran the audit |

### The rules, and where they were not kept

An agent that writes a block and its tests can make the same mistake in both. The rules exist to catch that. They were not always followed:

| Rule | Where it was not kept |
|---|---|
| A second agent reviews the work in its own copy and plants its own faults | done for the shell and engine work of 5-9 Dec and for the unmerged RTL of 20-21 Dec. No such review is on record for `9e44204`, `3a5082e`, `fb19cbc`, `60ffca9` and `aa8f8f8`. `7aa2e31` was read line by line, without the reviewer's own faults |
| The author of a program does not write its checker | not kept for four scenarios (section 10) |
| The owner decides architecture and trade-offs | three decisions were made by an agent, not by the owner: a host rule in place of hardware (5 Dec), a layout protection removed (10 Dec), an open hazard left off the owner's list (15 Dec) |
| A test is never changed to make it pass | no breach found; changed expected values are named in section 15 |
| Every claim is marked as measured, read at its source, estimated or unverified | a mark was lost when a WS2812 timing was copied into a summary |

Each agent starts from one role file that fixes what it may do and what its report must contain:

| Role file | The role | It must not |
|---|---|---|
| `.claude/agents/protemu-gather.md` | collects facts with quotes and sources | rank, recommend or fill a gap from memory |
| `.claude/agents/protemu-rtl.md` | writes Verilog, test benches, planted faults, models | count a test that reads values from inside the design |
| `.claude/agents/protemu-harden.md` | prepares and runs layout | run a second heavy job at once |
| `.claude/agents/protemu-review.md` | attacks another agent's result | confirm a result because it is the current one |
| `.claude/agents/protemu-writer.md` | writes reports and this page | make the architecture decision |

Shared procedures are in `.claude/skills/protemu-build/SKILL.md` (synthesis and layout) and `.claude/skills/protemu-sim/SKILL.md` (simulation).

### Dated log

All dates are December 2026. "Got wrong" is what the AI's own claim or work had wrong.

| Date | What the AI did | What checked it | What it got wrong |
|---|---|---|---|
| 1 | wrote an area script | a second synthesis method | one core reported as 152,982 µm² instead of 121,571 (`785b937`) |
| 1 | built candidate blocks | independent review | an open-drain pad drove 1 for a clock; the USB bit-stuffing counter counted zeros |
| 1 | reported the first full layout | the audit of 20 Dec | wrote "passes every check" above a list of SRAM slew violations |
| 5 | wrote the shell RTL and its tests | reviewer's own faults | 48 of 48 own faults caught, but 6 of the reviewer's 8 survived; a host could read a word that never existed |
| 5 | wrote the engine blocks and tests | reviewer's faults; formal equivalence | 10 of the reviewer's 20 faults survived; one more was seen only by the formal check |
| 5 | ruled that the host must avoid the torn read | the audit | decided it without asking the owner. On 21 Dec the owner chose the hardware fix |
| 6 | wrote the chip's smoke test | independent audit | 26 of 34 planted faults passed it |
| 6 | wrote the manual by running the tools | the tools' output | nothing on record; it exposed 10 tool defects |
| 9 | advised that E0 cannot send 10 Mbit/s Manchester | a trial program | it can; the program passed the next day |
| 9 | fixed the host link | reviewer's glitch test | the first fix made 90 wrong writes in 5,820 glitch cases, where the old link had none (final fix `f7a3533`) |
| 9 | reported the de-stuffing defect as fixed | code review, then the test | fixed only in a working copy (final fix `83c421e`) |
| 9 | explained the missed timing | the next layout; the audit | forecast that the layout would not close, and it did; gave 1.75 as the wire error, where the measured median is 1.41 |
| 10 | removed the protection of the delay cells | `check_dly.py` | did not say so in the commit; on 12 Dec 6 of 116 cells were swapped (restored in `3d93964`) |
| 10-12 | wrote 74 chip-top faults and six path tests | the fault runner; the audit | reported "73 of 74 caught" without saying that 8 were seen by lint only (`aa8f8f8`) |
| 15 | handed over the list of open questions | the audit | left out the block-load hazard (section 19) |
| 20 | wrote more protocol programs (unmerged) | the audit | WS2812B used an old datasheet; USB low speed used the full-speed polarity in program and checker alike; one count of "45 of 45 faults" included 4 that never ran |
| 20 | ran the shell faults on new RTL (unmerged) | the audit read the log | a time-out was counted as "caught" (section 14) |
| 20-21 | **audited its own decisions, on the owner's order:** ten agents read about 535 decisions and claims, ten more tried to break each finding | the second ten; a recount from the logs | 3 findings refuted, 1 half-refuted; two auditors disagreed on the lint-only count (8 or 11; the logs say 8) |
| 21 | explained why `tb_host_abandon` had stopped | a reproduction | first blamed the time limit; that test has none (section 15) |
| 24 | wrote the pin test for the six faults that only lint caught | the fault runner, all 74 faults; the routed netlist | the first draft expected one fixed busy value; the trace generator refused it, because the bit changes all the time |
| 20-24 | wrote this page | the audit; a check against logs and source | an earlier draft said "73 of 74", "every change is reviewed" and "the owner chose" the torn-read rule. All three were wrong |

**What the audit found to be sound:** every figure it re-read from a run report matched, and all 30 checksums it recomputed were right.

**What the wrong claims have in common:** a check that reported a success it had not earned, a cause stated before it was measured, and an author judging their own work.

## 18. Defects found

"Chip" means the RTL of the current chip or its direct ancestor. "Prototype" means a candidate block written before the architecture was chosen. The count: 8 chip, 4 prototype, 5 tests and checkers, 3 toolchain and model, 4 layout flow, 1 script. **Defects 24 and 25 are open.**

| # | Date | Where | Defect | Found by | Fixed how |
|---|---|---|---|---|---|
| 1 | 1 Dec | prototype | An open-drain pad drove 1 for one clock on release | independent review | fixed; the current pin matrix carries a proof |
| 2 | 1 Dec | prototype | The USB bit-stuffing counter counted zeros; USB 2.0 (7.1.9) stuffs after six ones | independent review | fixed |
| 3 | 1 Dec | script | The area script overstated variable part-selects | cross-check of synthesis results | `785b937` |
| 4 | 1 Dec | prototype | Host link: 65,519 clocks without a tick possible; first sample failed at 1 clock per bit | co-simulation with the host model | fixed before the shell was written |
| 5 | 1 Dec | prototype | A table write during a scan left a slot word stale | directed two-slot test | fixed; a planted fault guards it |
| 6 | 1 Dec | checker | The UART checker accepted a 10 % fast transmitter with wrong bytes | negative test of the checker | fixed |
| 7 | 5 Dec | chip | A stopped SRAM engine kept its old slot word and ran it on restart | random lock-step | the slot table sees run; the host waits for busy = 0 |
| 8 | 5 Dec | chip | A soft reset left the run-length unit uncleared: first bits dropped as stuff bits | comparison with a fresh start, 171,146 clocks | clear input added |
| 9 | 5 Dec | chip | A table lookup could load the transmit register after a soft reset | reading the code, then a failing test | fixed; old RTL 28 errors in 40 trials, new 0 |
| 10 | 5 Dec | chip | A host block read could return a word that never existed, with a good check byte | independent review | host rule 7 in `docs/info.md`; a hardware fix is built, not merged |
| 11 | 5 Dec | test | Two reaction rows winning at once passed all 42 block checks | formal equivalence check | test T10 |
| 12 | 5 Dec | flow | A loop variable shared by two blocks stopped the flow; synthesis used an I/O pad cell as a buffer | first layout run | `tools/yosys_presynth_check.py`; pad cells excluded |
| 13 | 6 Dec | chip | After `HOST_FRM_N` cut a frame, the host link kept reading bits as data | independent audit, reproduced in simulation | `f7a3533` |
| 14 | 6 Dec | chip | The action `clear` did not clear the run counter: the start bit of the next CAN frame was dropped | independent audit; failing test `tb_can_destuff` | `83c421e` |
| 15 | 6 Dec | test | The smoke test never decoded the chip's answers; E0 not exercised at gate level | independent audit | answers decoded; E0 stage `41c1e7c` |
| 16 | 6 Dec | toolchain | 10 tool defects, for example the packer destroying lookup tables at bases 0 and 1 | writing the manual by running the tools | `6d5cc2a` |
| 17 | 9 Dec | toolchain | A slot entered by a reaction row needs up to 10 clocks; the assembler accepted shorter ones | a new pin test at 8 clocks per bit | `fb19cbc`: the assembler refuses; RTL unchanged by the owner's choice |
| 18 | 9 Dec | toolchain | 14 code-review findings, for example a table rescan of 34 clocks in the model against about 90 in the RTL | code review, each checked against the RTL | `6d5cc2a`, `83c421e` |
| 19 | 9 Dec | flow | Setup missed by 4.10 ns | reading the failing paths stage by stage | recipe in `src/config.json` (section 12) |
| 20 | 6 Dec | flow | With the delay cells protected, hold repair stopped with an error (`RSZ-3009`) | the flow log, then the resizer's source (8 Dec) | cells and driver nets protected, `3d93964` |
| 21 | 10 Dec | test | 25 of 74 faults in the chip top's wiring passed every test | the chip-top fault runner | six path tests, `aa8f8f8`; a seventh on 24 Dec for six faults that only lint saw |
| 22 | 12 Dec | flow | The resizer swapped 6 of 116 delay cells for buffers | `check_dly.py` | `3d93964` |
| 23 | 12 Dec | chip | Two pin-matrix registers decoded 5 of 6 address bits (not reachable from the host) | review of the register reduction | `7aa2e31`, with two new planted faults |
| 24 | 20 Dec | test | Both fault runners count a time-out as "caught" | audit of the AI's decisions | **open**; a corrected runner exists, not merged |
| 25 | 6 Dec | chip | A block load writes each word before the frame's check byte is tested | independent audit, reproduced in simulation | **open** (section 19) |
| 26 | 24 Dec | flow | The first GitHub layout build failed: the SRAM and many cells had no supply. LibreLane 3.1.0 on GitHub runs `pdngen` in one compiled step, so the hooks of `src/pdn_cfg.tcl` never ran; LibreLane 3.1.0.dev4, used locally, still ran them | the power check of the GitHub build | `src/pdn_cfg.tcl` works with both versions and stops with an error if its hooks cannot run |

## 19. What is not verified

**The hazard to know first.** The host loads words with a `BLOCK_LOAD` frame, and each word acts as soon as its fourth byte arrives. The check byte comes last. So one flipped address bit on the wire can put a word into the pin matrix and switch a pad driver on. The chip then answers "CRC error", but the pad keeps driving until the host rewrites it or resets the chip. This was reproduced in simulation on 6 and 21 Dec. On 24 Dec the owner chose the fix: a check on the frame header, and holding words that act at once until the frame is proven good. It is not in this chip yet.

| Not verified | Why it matters | What would close it |
|---|---|---|
| SRAM inputs beyond the macro's slew limit | behaviour there is not characterised (section 12) | a layout with no such pin, and a check that fails on one |
| Simulation with extracted delays (SDF) | zero-delay models cannot show a timing failure | a gate-level run with the layout's SDF, and one at too high a clock that must fail |
| Magic design-rule check | only the KLayout rules ran | a run with `RUN_MAGIC_DRC` switched on; the GitHub build uses the same recipe and does not run it |
| Precheck on the Tiny Tapeout servers | local KLayout is 0.30.12; the servers use 0.30.8 | the GitHub `gds` job on the final commit |
| GitHub `gds` and `test` jobs on this RTL | no result recorded yet | run them and read the results |
| The inside of the SRAM macro in LVS | LVS treats it as a black box | nothing in this flow |
| An independent reference for the engines | the reference is an earlier version of the same engine | a second engine design; none exists |
| Row priority, formally | the formal check was run once, outside the repository | add the equivalence scripts to the block suite |
| Time-outs in the committed fault runs | a time-out counts as "caught" (section 14) | merge the corrected runner and run it on the committed tree |
| A `HOST_FRM_N` glitch of H clocks or more inside a frame | a new frame starts from the remaining bits; about 0.9 % of glitch positions in a sweep wrote wrong bytes | the header check above, once built |
| A corrupted register write that becomes opcode 0x00 | the check byte does not catch it (host rule 10) | nothing planned |
| Fault N02 | visible only at the SRAM macro | a test of the macro's signals |
| Slot-scan faults in the block suite | two pass it; the protocol suite catches them | a block test of the scan |
| That every single test can fail | shown only for tests that some planted fault reaches | break the design under each test and expect a fail |
| Some protocol standards | paywalled, so secondary sources were used (for example IEEE 802.3) | read the standard texts |
| Silicon | | the shuttle |

## 20. Finished or measured, but not merged

State of 21 Dec. None of this is in the chip described above. "Model = RTL" means the same pins on every clock.

| Work | Result | Caveat |
|---|---|---|
| UART 8N1 and SPI modes 0 to 3 | 36 scenarios, model = RTL; 23 of 23 planted faults caught | |
| I2C controller (100, 400 kHz) and target with clock stretching | model = RTL; 8 of 8 | |
| JTAG, SWD, PS/2 device and host | 13 scenarios, model = RTL; 40 of 40 | |
| MIL-STD-1553B, DALI, 1-Wire controller, SENT (partial), WS2812B | model = RTL; 72 of 72 | the WS2812B timing fails the maker's current datasheet; 1-Wire faults on the model only |
| MDIO, 3-wire SPI, LIN and HDLC (partial), 10BASE-T link pulses, Quad SPI read | 72 of 72 | link-pulse faults on the model only |
| Bit stuffing on transmit (HDLC, CAN, USB) as an engine program | 27 of 27 runs send the right bits | the checker did not compare bit lengths: 9 runs had uneven bits (8 and 9 clocks). One-word frames only, no whole CAN frame |
| USB frames | model = RTL | **not low-speed USB:** the idle polarity was full-speed, in program and checker alike |
| RTL: bit-counter reload, receive-FIFO-full condition, length counter | all suites pass | review: merge after fixes; 8 of the reviewer's 12 faults pass the author's length-counter tests |
| RTL: bridge waits for busy, streaming read, receive spill, whole-word register for block reads | the first three: suites pass; the last: its own bench passes and 10 of 10 faults are caught | review of the first: 2 of the reviewer's 12 faults survived. The last has no full shell run on record here |
| RTL: 32-bit shift register | all suites pass; 59 of 59 | review not finished |
| RTL: new LUT block, 40 cells | an independent bench ran 173,000 clocks with 0 errors | review: merge after fixes. No layout with it meets timing yet: one probe missed hold by 0.053 ns, the next missed setup by 4.028 ns |

## 21. How to reproduce the numbers

Run from the repository root. The simulation results belong to the RTL of `3d93964`. `PDK_ROOT` must point at the PDK version directory that holds `ihp-sg13cmos5l` (with a ciel store, `versions/<hash>`, not the store root).

```bash
# shell session at the repository root
export PDK_ROOT=<pdk version directory> PDK=ihp-sg13cmos5l
pytest tools/gpihost                                  # 46 passed
bash tools/verify/blocks/run_blocks.sh                # checks: 47 passed, 0 failed       (~2.5 min)
bash tools/verify/shell/run_all.sh                    # 55 passed, 0 failed; 152 killed of 152   (~2 h)
tools/verify/top/run_top_checks.sh                    # checks: 18 passed, 0 failed       (~40 s)
tools/verify/protocols/run_all.sh                     # TOTAL: 16 PASS, 0 FAIL            (~5 min)
(cd test && make -B)                                  # TESTS=8 PASS=8
tools/verify/top/run_mutants_top.py -j 6              # 68 by simulation, 5 static, 1 survived  (~20 min)
(cd tools/verify/shell && sby -f pinmat_od.sby)       # formal proof alone; also part of run_all.sh
```

- **The chip-top fault runner exits 1** on a good tree, because N02 survives. Its "5 static" are the 2 lint-only faults and the 3 structure-check faults of section 14.
- **Layout:** build it with the Tiny Tapeout flow and `src/config.json`. Then run `tools/timing/path_slack.sh <run-dir>`, `tools/precheck/run_precheck.sh <run-dir>`, `tools/precheck/check_antenna.sh <run-dir>`, the delay-cell check of section 11 and the gate-level test of section 13.

| Tool | Used for |
|---|---|
| Icarus Verilog 12 or newer (gate level: newer than 12) | all simulation |
| Verilator 5 | lint |
| Yosys (or YoWASP Yosys), SymbiYosys with z3 | elaboration, structure checks, formal proof |
| Python 3 with pytest and cocotb | model, toolchain, pin tests |
| LibreLane in Docker, KLayout | layout, precheck |

**Where another file of the repository still disagrees with this page:**

| File | It says | This page says |
|---|---|---|
| `docs/gpihost-tools/` (manual) | three engines and six FIFOs | the chip has two engines, E0 and E2 |
