#!/usr/bin/env bash
# Package the two Free Pascal builds for old machines -- PCLAW.EXE for
# MS-DOS (docs/dos.md) and pasclaw.exe for Windows XP (docs/windows-xp.md)
# -- as release zips, the way release-artifacts.yml ships them.
#
#   scripts/package-retro.sh VERSION INDIR OUTDIR
#
# VERSION goes into the zip and folder names, so it has to look like one:
# letters, digits, ".", "+", "_" and "-", starting with a letter or digit.
#
# INDIR holds what `make dos` and `make xp` built (either or both; what is
# missing is skipped):
#
#   PCLAW.EXE      build/dos/PCLAW.EXE   the DOS client (go32v2)
#   CWSDPMI.EXE    build/dos/CWSDPMI.EXE the DPMI host it runs under
#   pasclaw.exe    build/xp/pasclaw.exe  the full pasclaw for 32-bit Windows
#
# `make package-retro` builds both and runs this on them.
#
# Every input is checked before anything is written: PCLAW.EXE is a DOS
# program with the go32 stub, CWSDPMI.EXE is byte for byte release 7 (its
# terms allow unmodified copies only), pasclaw.exe is a 32-bit Windows
# program whose header asks for no Windows newer than XP. A PCLAW.EXE
# without CWSDPMI.EXE (or the other way round) is an error: one does not
# run without the other. With nothing to package the script warns and
# exits 0. It never touches the network.
#
# OUTDIR gets:
#
#   pasclaw-VERSION-dos.zip          folder PCLAW\, 8.3 names throughout:
#       PCLAW.EXE  CWSDPMI.EXE  README.TXT  LICENSE.TXT  NOTICES.TXT
#       CWSDPMI.DOC  COPYING.DJ  COPYING.FPC  COPYING.LIB  COPYING.GPL
#   pasclaw-VERSION-winxp-x86.zip    folder pasclaw-VERSION-winxp-x86\:
#       pasclaw.exe  README.txt  LICENSE.txt  THIRD-PARTY-NOTICES.txt
#       licenses\ (Indy, FPC, Darian, CMUdict, zpaq)
#
# Neither zip holds a DLL. The XP build needs OpenSSL 1.0.2 (libeay32.dll,
# ssleay32.dll) for HTTPS and sqlite3.dll for memory and search; PasClaw
# has no pinned, checked source of XP-capable builds of them, so the
# README says what to get instead of the zip shipping somebody's binaries.
#
# The names are chosen so nothing mistakes them for another asset:
# `pasclaw update` picks by suffix (src/pkg/updater). The Delphi and Linux
# builds take -x64-setup.zip, -x86-setup.zip and -linux-<arch>.tar.gz; the
# Windows XP build takes -winxp-x86.zip (WinXPAssetSuffix there, which
# src/tests/package_retro_test.py holds this script's name to) and
# nothing else; nothing takes -dos.zip.
#
# Environment:
#
#   RETRO_LICENSES        where CWSDPMI.DOC, COPYING.DJ, COPYING.FPC,
#                         COPYING.LIB and COPYING.GPL are. Default:
#                         $DOS_TOOLCHAIN/licenses, else
#                         ~/.cache/pasclaw/dos-toolchain/licenses, where
#                         scripts/setup-dos-toolchain.sh puts them.
#   INDY_DIR              the Indy checkout pasclaw.exe was built with
#                         (its LICENSE-IndyBSD ships in the XP zip).
#                         Default: vendor/Indy of PACKAGE_ASSETS_ROOT.
#   PACKAGE_ASSETS_ROOT   the PasClaw checkout the shipped texts come from
#                         (LICENSE and the licences of what is compiled
#                         in). Default: the checkout this script is in. A
#                         file that checkout does not have is taken from
#                         this script's own, with a note.
#   SOURCE_DATE_EPOCH     the timestamp every zip entry gets. Default: the
#                         commit date of PACKAGE_ASSETS_ROOT, else
#                         1980-01-02. The same inputs, checkout and
#                         timestamp give the same zip bytes (entries
#                         sorted, no extra fields, UTC).
set -euo pipefail

# CWSDPMI release 7 (csdpmi7b.zip), as the FPC 3.2.2 DOS release carries it.
CWSDPMI_SHA256=2de899fecaa90632b8b9bdfc0305cb0375e59ae252c37e32d06c1ed3f98a8f44
CWSDPMI_DOC_SHA256=4d278854e4ae881ebad408bb9c94dc4072f954875f29dc502b7847e06ba65978
CWSDPMI_SOURCE=https://www.delorie.com/pub/djgpp/current/v2misc/csdpmi7s.zip

die() { echo "package-retro: $*" >&2; exit 1; }
warn() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$*"; else echo "warning: $*" >&2; fi
}

if [ $# -ne 3 ]; then
  echo "usage: $0 VERSION INDIR OUTDIR" >&2
  exit 2
fi
ver=$1
if ! [[ $ver =~ ^[0-9A-Za-z][0-9A-Za-z.+_-]*$ ]]; then
  die "VERSION '$ver' is not a version: use letters, digits, '.', '+', '_' and '-', starting with a letter or digit (for example 0.2.0)"
fi
[ -d "$2" ] || die "INDIR '$2' is not a directory"
indir=$(cd "$2" && pwd)
mkdir -p "$3"
outdir=$(cd "$3" && pwd)
root=$(cd "$(dirname "$0")/.." && pwd)
assets=${PACKAGE_ASSETS_ROOT:-$root}
[ -d "$assets" ] || die "PACKAGE_ASSETS_ROOT '$assets' is not a directory"
assets=$(cd "$assets" && pwd)

hex() { od -An -tx1 -j"$2" -N"$3" "$1" | tr -d ' \n'; }
# A little-endian number of N (1..4) bytes at an offset.
num() {
  local v=0 i=0 b
  for b in $(od -An -tu1 -j"$2" -N"$3" "$1"); do
    v=$((v | b << (8 * i))); i=$((i + 1))
  done
  echo "$v"
}
sha256() { sha256sum "$1" | cut -d' ' -f1; }

# Stop unless FILE is a DOS program: an MZ header and no PE one.
check_mz() {
  local f=$1 name size off
  name=$(basename "$f")
  size=$(wc -c < "$f")
  if [ "$size" -lt 64 ] || [ "$(hex "$f" 0 2)" != 4d5a ]; then
    die "$name is not a DOS program (no MZ signature)"
  fi
  off=$(num "$f" 60 4)
  if [ "$off" -gt 0 ] && [ $((off + 4)) -le "$size" ] && [ "$(hex "$f" "$off" 4)" = 50450000 ]; then
    die "$name is a Windows program, not a DOS one"
  fi
}

# Stop unless FILE is a 32-bit Windows console or GUI program that XP's
# loader takes: machine i386, PE32, subsystem version 5.1 or lower.
check_pe_xp() {
  local f=$1 name size off machine magic major minor
  name=$(basename "$f")
  size=$(wc -c < "$f")
  if [ "$size" -lt 64 ] || [ "$(hex "$f" 0 2)" != 4d5a ]; then
    die "$name is not a PE file (no MZ signature)"
  fi
  off=$(num "$f" 60 4)
  if [ $((off + 96)) -gt "$size" ]; then
    die "$name is not a PE file (its header offset is past the end of the file)"
  fi
  [ "$(hex "$f" "$off" 4)" = 50450000 ] || die "$name is not a PE file (no PE signature)"
  machine=$(hex "$f" $((off + 4)) 2)
  [ "$machine" = 4c01 ] || die "$name is not a 32-bit x86 program (machine bytes $machine)"
  magic=$(hex "$f" $((off + 24)) 2)
  [ "$magic" = 0b01 ] || die "$name is not a PE32 image (optional header magic $magic)"
  major=$(num "$f" $((off + 24 + 48)) 2)
  minor=$(num "$f" $((off + 24 + 50)) 2)
  if [ "$major" -gt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -gt 1 ]; }; then
    die "$name asks for Windows $major.$minor or later; Windows XP is 5.1"
  fi
}

# --- What is there to package? Decided before anything is written ---------
plan=()
if [ -f "$indir/PCLAW.EXE" ] && [ -f "$indir/CWSDPMI.EXE" ]; then
  check_mz "$indir/PCLAW.EXE"
  grep -q -a 'go32stub' "$indir/PCLAW.EXE" \
    || die "PCLAW.EXE is not a go32v2 program (no go32 stub); build it with 'make dos'"
  check_mz "$indir/CWSDPMI.EXE"
  got=$(sha256 "$indir/CWSDPMI.EXE")
  [ "$got" = "$CWSDPMI_SHA256" ] \
    || die "CWSDPMI.EXE has sha256 $got, not release 7's $CWSDPMI_SHA256; its terms allow shipping it unmodified only"
  plan+=(dos)
elif [ -f "$indir/PCLAW.EXE" ]; then
  die "PCLAW.EXE has no CWSDPMI.EXE beside it in $indir; it does not run without one"
elif [ -f "$indir/CWSDPMI.EXE" ]; then
  die "CWSDPMI.EXE has no PCLAW.EXE beside it in $indir"
fi
if [ -f "$indir/pasclaw.exe" ]; then
  check_pe_xp "$indir/pasclaw.exe"
  plan+=(winxp)
fi

if [ ${#plan[@]} -eq 0 ]; then
  warn "no PCLAW.EXE + CWSDPMI.EXE and no pasclaw.exe to package in $indir"
  exit 0
fi

# --- The shipped texts ------------------------------------------------------
# Prints where PATH (relative to a checkout) is: in the assets root, else in
# this script's own checkout, with a note.
asset() {
  if [ -e "$assets/$1" ]; then
    printf '%s\n' "$assets/$1"
  elif [ "$assets" != "$root" ] && [ -e "$root/$1" ]; then
    echo "note: $1 is not in $assets -- using the one in this script's checkout" >&2
    printf '%s\n' "$root/$1"
  else
    echo "package-retro: $1 is missing from $assets" >&2
    return 1
  fi
}
lic=${RETRO_LICENSES:-${DOS_TOOLCHAIN:-$HOME/.cache/pasclaw/dos-toolchain}/licenses}
toolchain_text() {
  [ -f "$lic/$1" ] || die "$1 is missing from $lic; run 'make dos-toolchain' (scripts/setup-dos-toolchain.sh puts it there), or set RETRO_LICENSES"
  printf '%s\n' "$lic/$1"
}
a_license=$(asset LICENSE)
t_fpc=$(toolchain_text COPYING.FPC)
t_lib=$(toolchain_text COPYING.LIB)
for p in "${plan[@]}"; do
  case $p in
    dos)
      t_doc=$(toolchain_text CWSDPMI.DOC)
      t_dj=$(toolchain_text COPYING.DJ)
      t_gpl=$(toolchain_text COPYING.GPL)
      got=$(sha256 "$t_doc")
      [ "$got" = "$CWSDPMI_DOC_SHA256" ] \
        || die "CWSDPMI.DOC has sha256 $got, not release 7's $CWSDPMI_DOC_SHA256"
      ;;
    winxp)
      if [ -n "${INDY_DIR:-}" ]; then
        a_indy=$INDY_DIR/LICENSE-IndyBSD
        [ -f "$a_indy" ] || die "INDY_DIR '$INDY_DIR' has no LICENSE-IndyBSD"
      else
        a_indy=$(asset vendor/Indy/LICENSE-IndyBSD) \
          || die "Indy's licence is needed for the XP zip: run 'make get-indy', or set INDY_DIR"
      fi
      a_darian=$(asset src/pkg/providers/darian/LICENSE)
      a_cmudict=$(asset src/pkg/providers/darian/CMUDICT-LICENSE)
      a_zpaq=$(asset src/pkg/vendor/zpaq/LICENSE)
      a_zpaq_notice=$(asset src/pkg/vendor/zpaq/NOTICE)
      ;;
  esac
done

epoch=${SOURCE_DATE_EPOCH:-}
if [ -z "$epoch" ]; then
  epoch=$(git -C "$assets" log -1 --format=%ct 2>/dev/null || true)
fi
[ -n "$epoch" ] || epoch=315619200
[[ $epoch =~ ^[0-9]+$ ]] || die "SOURCE_DATE_EPOCH '$epoch' is not a number of seconds"
# A zip cannot hold a date before 1980.
[ "$epoch" -ge 315619200 ] || epoch=315619200

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A heading and an underline as long as it.
heading() { printf '%s\n%s\n' "$1" "$(printf '%s' "$1" | tr -c '' '=')"; }

# Write text as a CRLF file, the last line ended too: crlf DEST reads
# stdin, txt SRC DEST copies a file. ascii DEST does the same and stops on a byte DOS would show as
# something else (the DOS texts are plain ASCII, the same in every code
# page).
# shellcheck disable=SC1003  # $a\ is sed for "end the last line"
crlf() { sed -e 's/\r$//; s/$/\r/' -e '$a\' > "$1"; }
txt() { crlf "$2" < "$1"; }
ascii() {
  crlf "$1"
  if LC_ALL=C grep -q '[^[:print:][:space:]]' "$1"; then
    die "$(basename "$1") would hold a character that is not plain ASCII"
  fi
}

# --- DOS --------------------------------------------------------------------
readme_dos() {
  heading "PasClaw for DOS $ver"
  cat <<EOF

PCLAW.EXE is a PasClaw agent for MS-DOS. The agent loop and its tools run
on the DOS PC: the model reads files, lists directories, writes and edits
files and runs commands through COMMAND.COM, asking you before each
write, edit and command.

A DOS PC cannot reach a model by itself (no TCP/IP, no TLS). That one
step goes down a serial line to "pasclaw bridge" on a modern machine,
which hands each request to a PasClaw gateway. The provider keys never
leave the modern machine.

What you need
-------------

  The DOS PC      A 486 or later, MS-DOS 5 or later or FreeDOS, and a
                  serial port. It does not run on a 386. In DOSBox-X it
                  ran with 2 MB of memory.
  The cable       A null-modem cable, or a straight cable with a
                  null-modem adapter. A USB serial adapter on the modern
                  side is fine. No flow control lines are used.
  The modern      PasClaw $ver on Windows or Linux, from the same release
  machine         page, with a working provider:

                    pasclaw gateway
                    pasclaw bridge --serial COM3

                  (on Linux: --serial /dev/ttyUSB0).

Install
-------

Copy this directory to the DOS PC, for example to C:\\PCLAW, by floppy,
CF card or serial file transfer. PCLAW.EXE and CWSDPMI.EXE must stay in
the same directory: CWSDPMI.EXE is the DPMI host PCLAW.EXE runs under.

Run
---

  C:\\PCLAW> PCLAW
  pclaw> what is in AUTOEXEC.BAT?

  PCLAW /P:"list the .BAS files here"     one request, then exit
  PCLAW /PORT:COM2 /BAUD:38400            another port or speed

The bridge must use the same speed (--baud). The default is COM1 at
115200. /YES writes, edits and runs without asking. The same settings can
go in PCLAW.CFG as KEY=VALUE lines. /CLEAR forgets the chat, /QUIT
leaves, Esc cancels a wait.

In DOSBox-X, run "pasclaw bridge" (it listens on 127.0.0.1:5150) and set

  [serial]
  serial1=nullmodem server:127.0.0.1 port:5150 transparent:1

If it says "no answer within N s": the bridge is not running, or the two
ends are at different speeds, or the cable is not a null-modem one.

Everything else -- every switch, the tools and their limits, the wire
format, troubleshooting -- is in the manual:

  https://github.com/FMXExpress/PasClaw/blob/main/docs/dos.md

Files
-----

  PCLAW.EXE     the client
  CWSDPMI.EXE   CWSDPMI release 7, the DPMI host. Not part of PasClaw:
                see CWSDPMI.DOC and NOTICES.TXT
  README.TXT    this file
  LICENSE.TXT   PasClaw's licence (MIT)
  NOTICES.TXT   what else is in here, under which terms, and where its
                source is
  CWSDPMI.DOC   CWSDPMI's manual and terms
  COPYING.DJ    the terms of the DJGPP stub PCLAW.EXE starts with
  COPYING.FPC   the terms of the Free Pascal run-time library
  COPYING.LIB   the GNU Library General Public License, version 2
  COPYING.GPL   the GNU General Public License, version 2

Source: https://github.com/FMXExpress/PasClaw
EOF
}

notices_dos() {
  heading "Third-party notices -- PasClaw for DOS $ver"
  cat <<EOF

PasClaw itself is MIT-licensed: LICENSE.TXT. This directory also holds
software from others, under their own terms.

CWSDPMI.EXE
  CWSDPMI release 7, a DPMI host.
  Copyright (C) 1995-2010 Charles W Sandmann (cwsdpmi@earthlink.net).
  It is here unmodified, as its terms require; they are at the top of
  CWSDPMI.DOC, which is its own documentation, unchanged.

  You have the right to receive the source code and binary updates of
  CWSDPMI. The source of release 7 is csdpmi7s.zip:

    $CWSDPMI_SOURCE

  and on any other DJGPP mirror, in v2misc. The binary distribution is
  csdpmi7b.zip, beside it. This copy came from the Free Pascal 3.2.2 DOS
  release (dos322full.zip, https://www.freepascal.org).

The stub at the start of PCLAW.EXE
  PCLAW.EXE is a go32v2 program. It starts with the DJGPP stub loader,
  which finds and starts CWSDPMI.
  The STUB.EXE stub loader is Copyright (C) 1993-1995 DJ Delorie.
  Terms: COPYING.DJ. They ask that you are told where to get DJGPP
  yourself: https://www.delorie.com/djgpp/

The Free Pascal run-time library and packages
  PCLAW.EXE is built with Free Pascal 3.2.2 and links its run-time
  library and its fcl-base and fcl-json packages.
  Copyright (c) the Free Pascal Development Team.
  Terms: COPYING.FPC -- the GNU Library General Public License
  (COPYING.LIB), with the addition that object files and libraries
  linked into an application may be distributed without source code.
  Source: https://www.freepascal.org

COPYING.GPL is the GNU General Public License, version 2, which
COPYING.DJ and CWSDPMI.DOC refer to.
EOF
}

package_dos() {
  local name="pasclaw-$ver-dos" dir="$work/stage/PCLAW" f
  rm -rf "$work/stage"
  mkdir -p "$dir"
  cp "$indir/PCLAW.EXE" "$dir/PCLAW.EXE"
  cp "$indir/CWSDPMI.EXE" "$dir/CWSDPMI.EXE"
  readme_dos | ascii "$dir/README.TXT"
  notices_dos | ascii "$dir/NOTICES.TXT"
  txt "$a_license" "$dir/LICENSE.TXT"
  # Byte for byte: these may be copied verbatim only.
  cp "$t_doc" "$dir/CWSDPMI.DOC"
  cp "$t_dj" "$dir/COPYING.DJ"
  cp "$t_fpc" "$dir/COPYING.FPC"
  cp "$t_lib" "$dir/COPYING.LIB"
  cp "$t_gpl" "$dir/COPYING.GPL"
  for f in "$dir"/*; do
    [[ $(basename "$f") =~ ^[A-Z0-9]{1,8}(\.[A-Z0-9]{1,3})?$ ]] \
      || die "$(basename "$f") is not a DOS 8.3 name"
  done
  zip_dir PCLAW "$name.zip"
}

# --- Windows XP -------------------------------------------------------------
readme_xp() {
  heading "PasClaw $ver for Windows XP (32-bit)"
  cat <<EOF

This is the full pasclaw.exe -- the agent, the gateway and web UI, every
tool, sessions and memory -- built with Free Pascal for 32-bit Windows,
and made to load on Windows XP SP2 and later.

It is NOT the main Windows build. On a current Windows, take
PasClaw-$ver-x64-setup.zip (or -x86-setup.zip / -x86-portable.zip) from
the same release page instead: that one is built with Delphi, is
self-contained (SQLite inside, HTTPS through Windows' own TLS) and can
update itself, but needs a newer Windows than XP. This one starts on XP,
and needs the DLLs below beside it.

Status -- read this first
-------------------------

Tried on Windows XP SP2 (a LiveXP disc in an emulator): "pasclaw
version", "status" and "doctor" ran, and "pasclaw update" got as far as
asking for the release list. That machine had no TCP/IP, so these have
NOT been tried on XP yet:

  - HTTPS to a model provider (OpenSSL)
  - a running gateway, and the web UI in an XP browser
  - an agent turn
  - an update that downloads and replaces pasclaw.exe

Before each release an automated check confirms that every function
pasclaw.exe imports exists in the XP SP2 system DLLs, so it loads; that
is not the same as having been run there. Reports are welcome:
https://github.com/FMXExpress/PasClaw/issues

What to put beside pasclaw.exe
------------------------------

No DLL comes in this zip. PasClaw has no checked source of builds of
them that run on XP, so it does not hand you somebody else's binaries.
Get them yourself, from a source you trust, as 32-bit builds that
themselves run on XP (many recent builds are made with toolchains that
no longer target it), and put them in this folder:

  libeay32.dll, ssleay32.dll
      OpenSSL 1.0.2, 32-bit. Needed for HTTPS, so for every hosted model
      provider. pasclaw loads exactly these two names: OpenSSL 1.1 and
      3.x use other names and are not loaded. 1.0.2u, the last 1.0.2,
      does TLS 1.2. The OpenSSL project publishes source only, and
      stopped fixing 1.0.2 in 2019: its known flaws stay. Use it on a
      network you trust.

  sqlite3.dll
      SQLite, 32-bit. Needed by memory search and facts, the knowledge
      base, session search and the database tools; pasclaw names it when
      it is missing. sqlite.org publishes a precompiled 32-bit DLL for
      Windows (not tried on XP by us).

pasclaw.exe starts without them ("pasclaw version", "status", "doctor").

Run
---

  pasclaw onboard        set up a provider
  pasclaw agent          chat in the console
  pasclaw gateway        the web UI, on http://127.0.0.1:8088

Different on XP
---------------

  - No colour in the console: XP's cannot show it, so pasclaw turns it
    off. Characters the console font lacks show as boxes or "?"; Lucida
    Console has the box-drawing ones.
  - "pasclaw version" says "winxp-x86 build". "pasclaw update" and
    "Check for updates" in the web UI update this build from the next
    pasclaw-<version>-winxp-x86.zip, never from the main Windows
    installer: the new pasclaw.exe is put in place, the one that was
    there is kept as pasclaw.exe.old, and the DLLs are left alone. Then
    restart pasclaw. The update check is HTTPS, so it needs the OpenSSL
    DLLs; without them, download the zip on another machine and replace
    pasclaw.exe by hand. (The download and the replace are tested
    with a stand-in release server on Linux, not yet on an XP machine.)
  - Not code-signed. On newer Windows, SmartScreen may say it "protected
    your PC"; choose More info, then Run anyway.

The manual: https://github.com/FMXExpress/PasClaw/blob/main/docs/windows-xp.md

PasClaw is MIT-licensed (LICENSE.txt). What is compiled into pasclaw.exe
from others, and under which licence, is in THIRD-PARTY-NOTICES.txt.
Source and docs: https://github.com/FMXExpress/PasClaw
EOF
}

notices_xp() {
  heading "Third-party notices -- PasClaw $ver for Windows XP"
  cat <<EOF

PasClaw itself is MIT-licensed: LICENSE.txt. pasclaw.exe also has
software from others compiled into it, under their own licences. Nothing
else is in this folder: no DLLs are shipped.

Indy (Internet Direct)
  The HTTP client and server, and the OpenSSL binding.
  Portions of this software are Copyright (c) 1993 - 2018, Chad Z. Hower
  (Kudzu) and the Indy Pit Crew - http://www.IndyProject.org/
  Dual licensed; PasClaw uses it under the Indy Modified BSD License:
  licenses\\Indy-LICENSE.txt
  https://github.com/IndySockets/Indy

The Free Pascal run-time library and packages
  pasclaw.exe is built with Free Pascal 3.2.2 and links its run-time
  library and packages.
  Copyright (c) the Free Pascal Development Team.
  Terms: licenses\\FPC-COPYING.txt -- the GNU Library General Public
  License (licenses\\LGPL-2.txt), with the addition that object files and
  libraries linked into an application may be distributed without source
  code. Source: https://www.freepascal.org

LazUtils
  File and UTF-8 helpers from the Lazarus project.
  Copyright (c) the Lazarus developers.
  The GNU Library General Public License (licenses\\LGPL-2.txt) with the
  same linking exception: an executable linked with it may be distributed
  under terms of your choice. Source: https://www.lazarus-ide.org

Darian
  The built-in English voice.
  Copyright (c) 2026 Austin Way. MIT licence: licenses\\Darian-LICENSE.txt

  Its pronunciations come from the CMU Pronouncing Dictionary.
  Copyright (C) 1993-2015 Carnegie Mellon University. All rights reserved.
  Licence: licenses\\CMUdict-LICENSE.txt

LIBZPAQ, Free Pascal port
  Compression for checkpoints.
  Copyright (c) 2026 Xelitan. MIT licence: licenses\\zpaq-LICENSE.txt
  What the port itself contains: licenses\\zpaq-NOTICE.txt
EOF
}

package_xp() {
  local name="pasclaw-$ver-winxp-x86"
  local dir="$work/stage/$name"
  rm -rf "$work/stage"
  mkdir -p "$dir/licenses"
  cp "$indir/pasclaw.exe" "$dir/pasclaw.exe"
  readme_xp | crlf "$dir/README.txt"
  notices_xp | crlf "$dir/THIRD-PARTY-NOTICES.txt"
  txt "$a_license" "$dir/LICENSE.txt"
  txt "$a_indy" "$dir/licenses/Indy-LICENSE.txt"
  txt "$t_fpc" "$dir/licenses/FPC-COPYING.txt"
  txt "$t_lib" "$dir/licenses/LGPL-2.txt"
  txt "$a_darian" "$dir/licenses/Darian-LICENSE.txt"
  txt "$a_cmudict" "$dir/licenses/CMUdict-LICENSE.txt"
  txt "$a_zpaq" "$dir/licenses/zpaq-LICENSE.txt"
  txt "$a_zpaq_notice" "$dir/licenses/zpaq-NOTICE.txt"
  if find "$dir" -iname '*.dll' | grep -q .; then
    die "a DLL found its way into the XP folder"
  fi
  zip_dir "$name" "$name.zip"
}

# zip_dir FOLDER ZIPNAME: the staged folder as OUTDIR/ZIPNAME. Reproducible:
# one timestamp and one set of permissions for everything, entries in a
# fixed order, no extra fields (-X), dates written as UTC.
zip_dir() {
  chmod -R u=rwX,go=rX "$work/stage/$1"
  find "$work/stage/$1" -exec touch -h -d "@$epoch" {} +
  rm -f "$work/out.zip"
  (cd "$work/stage" && find "$1" -type f | LC_ALL=C sort \
    | TZ=UTC zip -q -X -@ "$work/out.zip")
  mv -f "$work/out.zip" "$outdir/$2"
  echo "built $2"
}

for item in "${plan[@]}"; do
  case $item in
    dos) package_dos ;;
    winxp) package_xp ;;
  esac
done
