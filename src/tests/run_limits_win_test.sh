#!/bin/sh
# The process runner's output cap and closed stdin on the real Windows code
# path, run under Wine, for `make test-run-limits-win`.
#
#   run_limits_win_test.sh <run_limits_win_tests.exe> <scratch dir>
#
# The exe is built with Delphi for Win64 from
# src/tests/run_limits_win_tests.dproj (there is no Free Pascal build of
# it). Skipped, saying why, when the exe or wine (64-bit) is not there.
# Wine gets a prefix of its own under the scratch dir and a clean
# environment (no display: the exe is a console program and opens no
# window); its server is stopped on the way out.
set -u

EXE=$1
WORK=$2

if [ ! -f "$EXE" ]; then
  echo "  skip: process-runner limits on Windows: $EXE is not built (build src/tests/run_limits_win_tests.dproj with Delphi, Win64)"
  exit 0
fi
if ! command -v wine >/dev/null 2>&1; then
  echo "  skip: process-runner limits on Windows: wine is not installed"
  exit 0
fi

mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
EXE=$(cd "$(dirname "$EXE")" && pwd)/$(basename "$EXE")
# the exe writes a marker file beside itself: run a copy in the scratch dir
cp "$EXE" "$WORK/run_limits_win_tests.exe"

run() {
  env -i PATH="$PATH" HOME="$WORK" WINEPREFIX="$WORK/wineprefix" WINEDEBUG=-all "$@"
}
cleanup() {
  run wineserver -k >/dev/null 2>&1
}
trap cleanup EXIT INT TERM

if [ ! -f "$WORK/wineprefix/system.reg" ]; then
  if ! run wineboot -i >"$WORK/wineboot.log" 2>&1; then
    echo "  skip: process-runner limits on Windows: wineboot failed (see $WORK/wineboot.log)"
    exit 0
  fi
fi

run wine "$WORK/run_limits_win_tests.exe" 2>/dev/null
STATUS=$?
exit $STATUS
