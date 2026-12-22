#!/bin/sh
# The computer-use tools against the real Linux backend
# (PasClaw.Platform.Screen's X11 half), for `make test-computer-use`.
#
#   computer_use_x11_test.sh <computer_use_tests binary> <scratch dir>
#
# Two parts:
#
#  1. Checks that need the process environment arranged: a Wayland
#     session, no display, no xdotool on PATH, and a locked session as
#     `loginctl` reports it (a stand-in loginctl on PATH says
#     LockedHint=yes; a stand-in xdotool beside it records every call, and
#     must record none).
#
#  2. A round trip on a real X server: an Xvfb started here on a free
#     display (never :0 or :99) and stopped on the way out, with two
#     xterms in it. Skipped, saying which program is missing, when Xvfb,
#     xdotool, xterm or a screenshot program (import or scrot) is not
#     installed.
#
# Linux only: elsewhere there is no X11 backend to test.
set -u

BIN=$1
WORK=$2

if [ "$(uname -s)" != "Linux" ]; then
  echo "  skip: computer-use X11 checks are Linux only"
  exit 0
fi

mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
BIN=$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")
export PASCLAW_HOME="$WORK"

# ---- 1. the environment cases ----

STUB="$WORK/stub-bin"
rm -rf "$STUB"
mkdir -p "$STUB"
cat > "$STUB/xdotool" <<STUBEOF
#!/bin/sh
echo "\$@" >> "$WORK/xdotool-calls.log"
exit 0
STUBEOF
chmod +x "$STUB/xdotool"
EMPTY="$WORK/empty-bin"
mkdir -p "$EMPTY"

run_env() {
  # usage: run_env <case> VAR=value...   (a clean environment each time)
  case_name=$1
  shift
  env -i PASCLAW_HOME="$WORK" "$@" "$BIN" --env "$case_name" 2>/dev/null || exit 1
}

run_env wayland   PATH="$STUB" DISPLAY=:1 WAYLAND_DISPLAY=wayland-0
run_env wayland   PATH="$STUB" DISPLAY=:1 XDG_SESSION_TYPE=wayland
run_env nodisplay PATH="$STUB"
run_env notool    PATH="$EMPTY" DISPLAY=:1

cat > "$STUB/loginctl" <<STUBEOF
#!/bin/sh
echo "LockedHint=yes"
STUBEOF
chmod +x "$STUB/loginctl"
rm -f "$WORK/xdotool-calls.log"
run_env locked PATH="$STUB" DISPLAY=:1 XDG_SESSION_ID=7
if [ -s "$WORK/xdotool-calls.log" ]; then
  echo "FAIL: xdotool was run while the session was locked:"
  cat "$WORK/xdotool-calls.log"
  exit 1
fi
echo "  ok: locked session: xdotool was never run"
cat > "$STUB/loginctl" <<STUBEOF
#!/bin/sh
echo "LockedHint=no"
STUBEOF
run_env unlocked PATH="$STUB" DISPLAY=:1 XDG_SESSION_ID=7

# ---- 2. the round trip on a real X server ----

for tool in Xvfb xdotool xterm; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "  skip: computer-use X11 round trip: $tool is not installed"
    exit 0
  fi
done
if ! command -v import >/dev/null 2>&1 && ! command -v scrot >/dev/null 2>&1; then
  echo "  skip: computer-use X11 round trip: neither import (ImageMagick) nor scrot is installed"
  exit 0
fi

XVFB_PID=
TERM_PIDS=
cleanup() {
  for p in $TERM_PIDS; do kill "$p" 2>/dev/null; done
  if [ -n "$XVFB_PID" ]; then
    kill "$XVFB_PID" 2>/dev/null
    wait "$XVFB_PID" 2>/dev/null
  fi
}
trap cleanup EXIT INT TERM

# A free display from :140 up. Another test run may take the same number
# in the same moment, so the proof is an Xvfb that is still alive with its
# socket in place.
N=140
while :; do
  if [ "$N" -gt 190 ]; then
    echo "FAIL: no free X display between :140 and :190"
    exit 1
  fi
  if [ -e "/tmp/.X11-unix/X$N" ] || [ -e "/tmp/.X$N-lock" ]; then
    N=$((N + 1))
    continue
  fi
  Xvfb ":$N" -screen 0 1024x768x24 -nolisten tcp >/dev/null 2>&1 &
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
unset WAYLAND_DISPLAY XDG_SESSION_TYPE XDG_SESSION_ID

CU_TERM_OUT="$WORK/term-out.txt"
CU_OWN_OUT="$WORK/own-out.txt"
export CU_TERM_OUT CU_OWN_OUT
rm -f "$CU_TERM_OUT" "$CU_OWN_OUT"

# Two terminals that write what is typed into them to a file. The second
# is titled like one of PasClaw's own windows.
xterm -geometry 60x12+40+50 -T cu-target-term -e sh -c "cat > '$CU_TERM_OUT'" &
TERM_PIDS="$TERM_PIDS $!"
xterm -geometry 60x12+40+420 -T "PasClaw test window" -e sh -c "cat > '$CU_OWN_OUT'" &
TERM_PIDS="$TERM_PIDS $!"
i=0
while [ "$i" -lt 50 ]; do
  if xdotool search --name cu-target-term >/dev/null 2>&1 &&
     xdotool search --name "PasClaw test window" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
  i=$((i + 1))
done
sleep 0.3

"$BIN" --x11 2>/dev/null
STATUS=$?
[ "$STATUS" -eq 0 ] || exit $STATUS

# ---- 3. the same backend under a window manager ----
# The server above has none, so which window is in front and which
# process a window belongs to were never known there. With openbox (and
# an xclock, which says its process as most programs do; xterm does too)
# a raise is seen to arrive and the own-window rule goes by the process.
if ! command -v openbox >/dev/null 2>&1 || ! command -v xclock >/dev/null 2>&1; then
  echo "  skip: computer-use X11 under a window manager: openbox or xclock is not installed"
  exit 0
fi
for p in $TERM_PIDS; do kill "$p" 2>/dev/null; done
TERM_PIDS=
openbox >/dev/null 2>&1 &
TERM_PIDS="$TERM_PIDS $!"
sleep 0.5
rm -f "$CU_TERM_OUT" "$CU_OWN_OUT"
xterm -geometry 60x12+40+50 -T cu-wm-term -e sh -c "cat > '$CU_TERM_OUT'" &
TERM_PIDS="$TERM_PIDS $!"
xterm -geometry 60x12+40+420 -T "PasClaw wm window" -e sh -c "cat > '$CU_OWN_OUT'" &
TERM_PIDS="$TERM_PIDS $!"
xterm -geometry 40x8+560+420 -T cu-wm-term2 -e sh -c "cat > /dev/null" &
TERM_PIDS="$TERM_PIDS $!"
xclock -geometry 220x220+600+100 -title "PasclawStudio - clock" >/dev/null 2>&1 &
TERM_PIDS="$TERM_PIDS $!"
i=0
while [ "$i" -lt 50 ]; do
  if xdotool search --name cu-wm-term >/dev/null 2>&1 &&
     xdotool search --name "PasClaw wm window" >/dev/null 2>&1 &&
     xdotool search --name cu-wm-term2 >/dev/null 2>&1 &&
     xdotool search --name "PasclawStudio - clock" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
  i=$((i + 1))
done
sleep 0.5

"$BIN" --x11-wm 2>/dev/null
STATUS=$?
exit $STATUS
