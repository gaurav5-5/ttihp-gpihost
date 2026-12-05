GPIH-TR-001  GPIHost Toolchain Reference Manual
==============================================

What is here
  VERSION        document number, version, status, title: the only place they are defined
  build.sh       rebuilds everything:  ./build.sh <output-dir>
  gen/gen.py     runs the real tools and writes every generated include file
  src/*.tex      LaTeX source (main.tex, style.tex, front.tex, one file per chapter, app.tex)
  src/examples/  example sources used by the manual (engine programs, Verilog, pin map, manifests)
  GPIH-TR-001_gpihost-toolchain-reference_v<VERSION>.pdf   the built manual

How to build
  cd docs/gpihost-tools        (from the repository root)
  ./build.sh build
  The output directory must be inside the repository (not under /tmp): the LUT mapper stages
  Yosys files next to bxmap.py, and YoWASP Yosys cannot open them under /tmp.
  build.sh copies tools/gpihost into <output-dir>/snap, computes the SHA-256 table from that copy,
  runs every example, help text, diagnostic and test through gen/gen.py, runs pdflatex three times
  with makeindex, fails on an undefined reference, a tool error or a statement that no longer holds
  (Table "Statements re-checked"), lists overfull boxes as warnings, and copies the PDF here.
  Needs on PATH: python3 with pytest (for example an activated virtual environment), yowasp-yosys
  or yosys, pdflatex and makeindex. build.sh stops with a one-line message if one is missing. About 30 s.

When the tools change
  Re-run build.sh. Compare <output-dir>/gen/ with the previous build (diff -r) to see what moved:
  every generated word, frame, message and help text is a file there. If gen.py stops with a
  failing statement, fix the text of the manual (and the statement) to match the new code.

How to bump the version
  Edit VERSION only:
    PATCH (0.1.0 -> 0.1.1)  wording corrections, no documented behaviour changes
    MINOR (0.1.0 -> 0.2.0)  content added, or a compatible change of the tool snapshot
    MAJOR (0.x -> 1.0.0)    incompatible change of an encoding, address, frame or command line
  STATUS=Draft until the project has reviewed manual and tools; then STATUS=Released.
  Add a row for the new version to the revision history in src/front.tex (the current row uses
  the macros from VERSION; turn the previous row into literal text first).

What a v0.2.0 should add
  - Compare GPIHostOracle with the RTL simulation and document every difference.
  - Re-describe the tools after the defects of Chapter 12 are fixed (CLI tracebacks, tlu base 0/1,
    MINSLOT 7/9, unchecked operands, /tmp staging).
  - The chosen fabric variant (K=16 or K=8), FIFO depth and any 16-slot E2 once the sizing is decided.
  - A worked example for a second protocol class (SPI target with the A6 lookup, I2C with open drain)
    run end to end on the model with pin stimulus, and a host-driver example that reads results.
  - Bit-level host-link timing diagrams (frame strobe, data, answer slots, IRQ) from gen_trace.
  - A fuller index; per-field index entries.
  - Tool version numbers and file-format versions, once the tools are under version control.
