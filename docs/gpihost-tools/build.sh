#!/usr/bin/env bash
# build.sh <output-dir>: rebuild the GPIHost toolchain reference manual from scratch.
# Runs the real tools (snapshot copy of tools/gpihost) to generate every example, help text and checksum,
# then runs pdflatex and checks the log. Fails loudly on any tool error or unresolved reference.
set -euo pipefail

if [ $# -ne 1 ]; then
    echo "usage: $0 <output-dir>" >&2
    exit 2
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="$(mkdir -p "$1" && cd "$1" && pwd)"
PY="$(command -v python3 || true)"
if [ -z "$PY" ]; then echo "build.sh: python3 not found on PATH" >&2; exit 1; fi
if ! "$PY" -c "import pytest" 2>/dev/null; then echo "build.sh: python3 on PATH has no pytest (activate the project venv)" >&2; exit 1; fi
if ! command -v yowasp-yosys >/dev/null && ! command -v yosys >/dev/null; then
    echo "build.sh: yosys not found: put yowasp-yosys or yosys on PATH" >&2; exit 1
fi
if ! command -v pdflatex >/dev/null || ! command -v makeindex >/dev/null; then
    echo "build.sh: pdflatex and makeindex must be on PATH" >&2; exit 1
fi

# shellcheck disable=SC1091
. <(grep -E '^[A-Z]+=' "$HERE/VERSION")
BUILD_DATE="$(date +%Y-%m-%d)"
PDFNAME="${DOCNUM}_${SLUG}_v${VERSION}.pdf"
echo "build.sh: ${DOCNUM} v${VERSION} ${STATUS} ${BUILD_DATE}"

# 1. Fresh build tree and a snapshot of the tools (the tools write scratch directories next to themselves).
rm -rf "$OUT/snap" "$OUT/gen" "$OUT/tex"
mkdir -p "$OUT/snap" "$OUT/gen" "$OUT/tex"
cp -r "$REPO/tools/gpihost" "$OUT/snap/gpihost"
find "$OUT/snap" -name __pycache__ -type d -prune -exec rm -rf {} +

# 2. Version macros, from VERSION only.
cat > "$OUT/gen/version.tex" <<TEX
\\newcommand{\\DocNumber}{${DOCNUM}}
\\newcommand{\\DocVersion}{${VERSION}}
\\newcommand{\\DocStatus}{${STATUS}}
\\newcommand{\\DocTitle}{${TITLE}}
\\newcommand{\\DocDate}{${BUILD_DATE}}
TEX

# 3. Run the tools and write the include files (fails on any tool error).
PYTHONPATH="$OUT/snap" PYTHONDONTWRITEBYTECODE=1 "$PY" "$HERE/gen/gen.py" \
    --repo "$REPO" --snap "$OUT/snap" --examples "$HERE/src/examples" --out "$OUT/gen"

# 4. LaTeX: three passes and the index.
cp "$HERE"/src/*.tex "$OUT/tex/"
cd "$OUT/tex"
export TEXINPUTS=".:$OUT/gen:$HERE/src/examples:"
pdflatex -interaction=nonstopmode -halt-on-error main.tex > pass1.out || { tail -40 main.log; exit 1; }
makeindex -q main.idx
pdflatex -interaction=nonstopmode -halt-on-error main.tex > pass2.out || { tail -40 main.log; exit 1; }
makeindex -q main.idx
pdflatex -interaction=nonstopmode -halt-on-error main.tex > pass3.out || { tail -40 main.log; exit 1; }

# 5. Checks on the final log.
if grep -E "Reference .* undefined|Citation .* undefined|There were undefined references|Rerun to get|\?\?" main.log ; then
    echo "build.sh: FAIL: undefined references or citations (see above)" >&2
    exit 1
fi
if grep -c "Overfull \\\\hbox" main.log > /dev/null; then
    echo "build.sh: warning: $(grep -c 'Overfull \\hbox' main.log) overfull hbox(es):"
    grep -A1 "Overfull \\\\hbox" main.log | grep -v "^--" | head -20
fi

cp main.pdf "$OUT/$PDFNAME"
cp main.pdf "$HERE/$PDFNAME"
echo "build.sh: OK: $HERE/$PDFNAME ($(pdfinfo main.pdf | awk '/^Pages/ {print $2}') pages)"
