#!/bin/bash
# NFR-REL-01: `kill -9` at any point must not corrupt the database or lose committed work.
#
# Randomised, and run before every release build. This is the test that makes "your work is
# safe" a measurement rather than an intention — and the reason `writeDurable` exists at all.
#
#   Tools/crash-harness.sh                 200 iterations (default)
#   Tools/crash-harness.sh --iterations 20 quick pass during development
#   Tools/crash-harness.sh --keep          keep the database after a failure, to inspect

set -uo pipefail
cd "$(dirname "$0")/.."

ITERATIONS=200
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --iterations) ITERATIONS="$2"; shift 2 ;;
    --keep)       KEEP=1; shift ;;
    *) echo "unknown option: $1"; exit 2 ;;
  esac
done

WORKDIR=$(mktemp -d /tmp/praxis-crash.XXXXXX)
DB="$WORKDIR/praxis.sqlite"
BIN=".build/debug/HarnessCLI"

cleanup() {
  [ "$KEEP" -eq 0 ] && rm -rf "$WORKDIR"
}
trap cleanup EXIT

echo "▸ building harness"
swift build --package-path Packages/PraxisKit --product HarnessCLI >/dev/null 2>&1 || {
  echo "✗ harness build failed"; exit 1
}
BIN="Packages/PraxisKit/$BIN"
[ -x "$BIN" ] || { echo "✗ harness binary not found at $BIN"; exit 1; }

echo "▸ $ITERATIONS iterations against $DB"
echo ""

failures=0
for i in $(seq 1 "$ITERATIONS"); do
  "$BIN" write --db "$DB" >/dev/null 2>&1 &
  PID=$!

  # Kill at a random point: sometimes before the first commit, sometimes deep into a run.
  # Both matter — the first exercises open/migrate, the rest exercise steady-state writes.
  SLEEP=$(awk -v seed="$i" 'BEGIN { srand(seed); printf "%.3f", 0.05 + rand() * 1.2 }')
  sleep "$SLEEP"

  kill -9 $PID 2>/dev/null
  wait $PID 2>/dev/null

  if OUTPUT=$("$BIN" verify --db "$DB" 2>&1); then
    printf "\r  %3d/%d  %s        " "$i" "$ITERATIONS" "$OUTPUT"
  else
    echo ""
    echo "✗ iteration $i FAILED after ${SLEEP}s"
    echo "  $OUTPUT"
    [ "$KEEP" -eq 1 ] && echo "  database kept at $DB"
    failures=$((failures + 1))
    break
  fi
done

echo ""
echo ""
if [ "$failures" -eq 0 ]; then
  echo "✓ $ITERATIONS iterations, no corruption and no lost writes"
  exit 0
fi
echo "✗ $failures failure(s) — NFR-REL-01 is not met"
exit 1
