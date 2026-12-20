#!/usr/bin/env bash
# Package the native Windows clients -- PasClaw Studio and PasClaw Desktop --
# as portable zips, the way release-artifacts.yml ships them.
#
#   scripts/package-clients.sh VERSION INDIR OUTDIR
#
# INDIR holds what was built with Delphi (any subset; what is missing is
# skipped):
#
#   PasclawStudio-x64.exe    Release/Win64 of studio/PasclawStudio.dproj
#   PasclawStudio-x86.exe    Release/Win32 of the same
#   PasclawDesktop-x64.exe   Release/Win64 of desktop/PasclawDesktop.dproj
#   PasclawDesktop-x86.exe   Release/Win32 of the same
#   sk4d-x64.dll             Studio's Skia library: $(BDS)\bin64\sk4d.dll
#   sk4d-x86.dll             the 32-bit one:        $(BDS)\bin\sk4d.dll
#
# Studio draws with Skia (GlobalUseSkia) and does not start without the
# sk4d.dll of the RAD Studio that built it, so a Studio exe without its
# sk4d-<arch>.dll is skipped with a warning rather than shipped broken.
# Desktop does not use Skia.
#
# OUTDIR gets, for each exe found:
#
#   PasClaw-Studio-VERSION-ARCH-portable.zip
#   PasClaw-Desktop-VERSION-ARCH-portable.zip
#
# Each holds one folder of the same name (minus "-portable") with the exe,
# what it reads at run time from beside itself, the licences and a
# README.txt:
#
#   Studio:   PasclawStudio.exe, sk4d.dll, PasclawDark.style,
#             PasclawLight.style, WebView2Loader.dll
#   Desktop:  PasclawDesktop.exe, FMXStyles\Retro\ (styles + skins),
#             WebView2Loader.dll
#
# WebView2Loader.dll is what lets TWebBrowser use Edge WebView2 instead of
# the IE engine (see desktop/README.md). It comes from Microsoft's
# Microsoft.Web.WebView2 NuGet package, pinned by version and sha256 below;
# WEBVIEW2_NUPKG names a local copy of that .nupkg to skip the download.
set -euo pipefail

WV2_VERSION=1.0.4314.35
WV2_SHA256=90778deb1b77e36292828b4b5833c9255c27533f40e0ddd55891ae718944edc4

if [ $# -ne 3 ]; then
  echo "usage: $0 VERSION INDIR OUTDIR" >&2
  exit 2
fi
ver=$1
indir=$(cd "$2" && pwd)
mkdir -p "$3"
outdir=$(cd "$3" && pwd)
root=$(cd "$(dirname "$0")/.." && pwd)

warn() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$*"; else echo "warning: $*" >&2; fi
}

# PE machine of a Windows binary: x64 or x86 (anything else: "?").
pe_arch() {
  local off machine
  off=$(od -An -tu4 -j60 -N4 "$1" | tr -d ' ')
  machine=$(od -An -tx2 -j$((off + 4)) -N2 "$1" | tr -d ' ')
  case $machine in
    8664) echo x64 ;;
    014c) echo x86 ;;
    *) echo "?" ;;
  esac
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# --- WebView2Loader.dll, both arches, from the pinned NuGet package -------
nupkg=${WEBVIEW2_NUPKG:-}
if [ -z "$nupkg" ]; then
  nupkg=$work/webview2.nupkg
  curl -fsSL --retry 3 --max-time 300 \
    "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$WV2_VERSION/microsoft.web.webview2.$WV2_VERSION.nupkg" \
    -o "$nupkg"
fi
echo "$WV2_SHA256  $nupkg" | sha256sum -c --quiet - \
  || { echo "WebView2 package does not match the pinned sha256" >&2; exit 1; }
mkdir -p "$work/wv2"
unzip -q -o "$nupkg" 'build/native/x64/WebView2Loader.dll' \
  'build/native/x86/WebView2Loader.dll' LICENSE.txt -d "$work/wv2"

made=0

readme_common() {
  cat <<EOF

Not code-signed: Windows SmartScreen may say it "protected your PC";
choose More info, then Run anyway.

HTTPS: this was tested against a gateway on http://. Parts of the client
reach the gateway through Indy, which needs the OpenSSL 1.0.2 DLLs
(libeay32.dll, ssleay32.dll) for an https:// address; they are not
included. For a gateway on another machine, use http:// on a network you
trust, or an SSH tunnel to its loopback port.

WebView2Loader.dll lets the app and browser windows use Microsoft Edge
WebView2. It needs the WebView2 Runtime, which Windows 10 and 11 normally
have; without it those windows fall back to the old IE engine. Its licence
is WebView2Loader-LICENSE.txt.

PasClaw is MIT-licensed (LICENSE.txt).
Source, docs and the gateway: https://github.com/FMXExpress/PasClaw
EOF
}

# A heading and an underline as long as it.
heading() { printf '%s\n%s\n' "$1" "$(printf '%s' "$1" | tr -c '' '=')"; }

readme_studio() {
  heading "PasClaw Studio $ver ($1) -- portable"
  cat <<EOF

PasClaw Studio is the native Windows client for PasClaw: chat and build
with the agent, and manage its memory, knowledge base, files, MCP servers,
skills, workflows and settings.

Studio does not run the agent itself. It connects to a PasClaw gateway,
which you run separately:

1. Start a gateway. With the PasClaw installer or the portable
   PasClaw-$ver-$1-portable.zip from the same release:

     PasClaw.exe gateway

   It listens on http://127.0.0.1:8088.

2. Run PasclawStudio.exe from this folder. It connects to
   http://127.0.0.1:8088. When nothing answers there, the
   "Connect to PasClaw" window asks for the server URL and, if the gateway
   has one, its bearer token. They are saved in
   Documents\\pasclaw-studio.ini.

Keep the files together:

  PasclawStudio.exe    the client
  sk4d.dll             Skia, which Studio draws with. Required.
  PasclawDark.style,
  PasclawLight.style   the dark and light themes
  WebView2Loader.dll   Edge WebView2 for app previews (see below)
EOF
  readme_common
}

readme_desktop() {
  heading "PasClaw Desktop $ver ($1) -- portable"
  cat <<EOF

PasClaw Desktop is the native Windows desktop client for PasClaw: windows,
icons, a taskbar and virtual desktops for the agent's chats, projects and
apps, in 27 retro styles. F11 makes it fill the screen.

It does not run the agent itself. It connects to a PasClaw gateway, which
you run separately:

1. Start a gateway. With the PasClaw installer or the portable
   PasClaw-$ver-$1-portable.zip from the same release:

     PasClaw.exe gateway

2. Run PasclawDesktop.exe from this folder. It tries, in order:
   PASCLAW_GATEWAY when it is set; the address saved by its
   "Connect to PasClaw" window; the gateway running on this machine
   (run\\gateway.json in %USERPROFILE%\\.pasclaw or PASCLAW_HOME), on any
   port; http://127.0.0.1:8088. The token comes from PASCLAW_TOKEN, else
   what was saved, else the local gateway's config.json. When nothing
   answers, the "Connect to PasClaw" window asks. Its settings are saved in
   %USERPROFILE%\\PasClaw\\desktop.ini.

Keep the files together:

  PasclawDesktop.exe   the client
  FMXStyles\\Retro\\     the styles and window skins (MIT, see
                       FMXStyles\\LICENSE.txt). Without them the client
                       runs unstyled and the style picker is empty.
  WebView2Loader.dll   Edge WebView2 for app and browser windows
EOF
  readme_common
}

# Write TEXT (stdin) as a CRLF file, so Notepad on any Windows shows it right.
crlf() { sed 's/$/\r/' > "$1"; }

package() {
  local app=$1 arch=$2 exe=$3
  local name="PasClaw-$app-$ver-$arch"
  local dir="$work/stage/$name"
  local got
  got=$(pe_arch "$exe")
  if [ "$got" != "$arch" ]; then
    echo "$(basename "$exe") is a $got binary, not $arch" >&2
    exit 1
  fi
  rm -rf "$work/stage"
  mkdir -p "$dir"
  cp "$root/LICENSE" "$dir/LICENSE.txt"
  cp "$work/wv2/build/native/$arch/WebView2Loader.dll" "$dir/"
  cp "$work/wv2/LICENSE.txt" "$dir/WebView2Loader-LICENSE.txt"
  case $app in
    Studio)
      cp "$exe" "$dir/PasclawStudio.exe"
      cp "$indir/sk4d-$arch.dll" "$dir/sk4d.dll"
      cp "$root/studio/PasclawDark.style" "$root/studio/PasclawLight.style" "$dir/"
      readme_studio "$arch" | crlf "$dir/README.txt"
      ;;
    Desktop)
      cp "$exe" "$dir/PasclawDesktop.exe"
      mkdir -p "$dir/FMXStyles"
      cp -R "$root/desktop/FMXStyles/Retro" "$dir/FMXStyles/"
      cp "$root/desktop/retro/LICENSE" "$dir/FMXStyles/LICENSE.txt"
      readme_desktop "$arch" | crlf "$dir/README.txt"
      ;;
  esac
  rm -f "$outdir/$name-portable.zip"
  (cd "$work/stage" && zip -qrX "$outdir/$name-portable.zip" "$name")
  echo "built $name-portable.zip"
  made=$((made + 1))
}

for arch in x64 x86; do
  exe=$indir/PasclawStudio-$arch.exe
  if [ -f "$exe" ]; then
    dll=$indir/sk4d-$arch.dll
    if [ ! -f "$dll" ]; then
      warn "PasclawStudio-$arch.exe has no sk4d-$arch.dll beside it -- skipping Studio $arch (it does not start without Skia)"
    elif [ "$(pe_arch "$dll")" != "$arch" ]; then
      echo "sk4d-$arch.dll is a $(pe_arch "$dll") binary, not $arch" >&2
      exit 1
    else
      package Studio "$arch" "$exe"
    fi
  fi
  exe=$indir/PasclawDesktop-$arch.exe
  if [ -f "$exe" ]; then
    package Desktop "$arch" "$exe"
  fi
done

if [ "$made" -eq 0 ]; then
  warn "no Studio or Desktop exe to package in $indir"
fi
