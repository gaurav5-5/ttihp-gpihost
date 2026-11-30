# Tools

Reusable scripts. Each takes the working-copy path (a project root holding `info.yaml`, `src/` and `tt/`) as its first argument.

| Script | What it does | How to call |
| :--- | :--- | :--- |
| `harden_timed.sh` | Runs the Tiny Tapeout hardening flow (same LibreLane command line as `tt_tool.py --harden`) into `runs/<run-tag>`, with wall-clock timing and the memory watcher. Writes `logs/<run-tag>.{flow.log,mem.log,time.txt}`. Refuses to start under 4 GB of available memory. Extra arguments go to LibreLane. | `tools/harden_timed.sh <working-copy> <run-tag> [-c CLOCK_PERIOD=16.67] [--to OpenROAD.STAPostPNR]` |
| `memwatch.sh` | Logs available host memory, swap, and the memory and CPU of the LibreLane container that has the working copy mounted, one line per interval. Kills that container (only that one) if available memory drops below the minimum. Stops when `logs/.memwatch_stop` appears. Started by `harden_timed.sh`; can also run alone. | `tools/memwatch.sh <working-copy> <log-file> [interval-s] [min-available-MB]` |
| `step_times.py` | Prints wall-clock seconds and peak memory per flow step of a run directory, then the N longest steps, optionally next to a reference run. | `.venv/bin/python3 tools/step_times.py <working-copy> [run-tag] [--ref <run-dir>] [--top N]` |

Example working copy: `agents/probe/harden-8x4/` (eight `pe0_48` engines in an 8x4 tile).
