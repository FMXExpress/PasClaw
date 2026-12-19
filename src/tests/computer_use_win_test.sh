#!/bin/sh
# The computer-use tools against the real Windows backend
# (PasClaw.Platform.Screen's Win32 half), run under Wine on an Xvfb, for
# `make test-computer-use-win`.
#
#   computer_use_win_test.sh <computer_use_win_tests.exe> <scratch dir>
#
# The exe is built with Delphi for Win64 from
# src/tests/computer_use_win_tests.dproj (there is no Free Pascal build of
# it). Skipped, saying why, when the exe, wine (64-bit), Xvfb or a free
# display is not there. Wine gets a prefix of its own under the scratch
# dir and an Xvfb of its own (never :0 or :99), both stopped on the way
# out.
set -u

EXE=$1
WORK=$2

if [ ! -f "$EXE" ]; then
  echo "  skip: computer-use Windows round trip: $EXE is not built (build src/tests/computer_use_win_tests.dproj with Delphi, Win64)"
  exit 0
fi
for tool in wine Xvfb; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "  skip: computer-use Windows round trip: $tool is not installed"
    exit 0
  fi
done

mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
EXE=$(cd "$(dirname "$EXE")" && pwd)/$(basename "$EXE")
WINEPREFIX="$WORK/wineprefix"
WINEDEBUG=-all
export WINEPREFIX WINEDEBUG

SW=1280
SH=800
XVFB_PID=
cleanup() {
  wineserver -k >/dev/null 2>&1
  if [ -n "$XVFB_PID" ]; then
    kill "$XVFB_PID" 2>/dev/null
    wait "$XVFB_PID" 2>/dev/null
  fi
}
trap cleanup EXIT INT TERM

# A free display from :200 up, as computer_use_x11_test.sh finds one.
N=200
while :; do
  if [ "$N" -gt 250 ]; then
    echo "  skip: computer-use Windows round trip: no free X display between :200 and :250"
    exit 0
  fi
  if [ -e "/tmp/.X11-unix/X$N" ] || [ -e "/tmp/.X$N-lock" ]; then
    N=$((N + 1))
    continue
  fi
  Xvfb ":$N" -screen 0 ${SW}x${SH}x24 -nolisten tcp >/dev/null 2>&1 &
  XVFB_PID=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -e "/tmp/.X11-unix/X$N" ] && kill -0 "$XVFB_PID" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$XVFB_PID" 2>/dev/null && [ -e "/tmp/.X11-unix/X$N" ]; then
    break
  fi
  wait "$XVFB_PID" 2>/dev/null
  XVFB_PID=
  N=$((N + 1))
done
DISPLAY=":$N"
export DISPLAY
unset WAYLAND_DISPLAY

if [ ! -f "$WINEPREFIX/system.reg" ]; then
  if ! wineboot -i >"$WORK/wineboot.log" 2>&1; then
    echo "  skip: computer-use Windows round trip: wineboot failed (see $WORK/wineboot.log)"
    exit 0
  fi
fi

# PasClaw's home, as the Windows program sees it (Wine's Z: drive)
mkdir -p "$WORK/home"
PASCLAW_HOME=$(winepath -w "$WORK/home" 2>/dev/null)
[ -n "$PASCLAW_HOME" ] || PASCLAW_HOME="$WORK/home"
export PASCLAW_HOME
CU_EXPECT_W=$SW
CU_EXPECT_H=$SH
export CU_EXPECT_W CU_EXPECT_H

wine "$EXE" 2>/dev/null
STATUS=$?
exit $STATUS
