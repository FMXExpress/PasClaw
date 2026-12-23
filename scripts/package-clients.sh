#!/usr/bin/env bash
# Package the native Windows clients -- PasClaw Studio and PasClaw Desktop --
# as portable zips, the way release-artifacts.yml ships them.
#
#   scripts/package-clients.sh VERSION INDIR OUTDIR
#
# VERSION goes into the zip and folder names, so it has to look like one:
# letters, digits, ".", "+", "_" and "-", starting with a letter or digit.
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
# sk4d-<arch>.dll is skipped with a warning rather than shipped broken, and
# so is a sk4d-<arch>.dll without its exe. Desktop does not use Skia: its
# exe neither imports sk4d.dll nor holds its name.
#
# Every input is checked to be a Windows binary of the arch its name says
# before anything else happens. With nothing to package the script warns and
# exits 0 without touching the network.
#
# OUTDIR gets, for each exe packaged:
#
#   PasClaw-Studio-VERSION-ARCH-portable.zip
#   PasClaw-Desktop-VERSION-ARCH-portable.zip
#
# Each holds one folder of the same name (minus "-portable") with the exe,
# what it reads at run time from beside itself, the licences and a
# README.txt:
#
#   Studio:   PasclawStudio.exe, sk4d.dll, PasclawDark.style,
#             PasclawLight.style, WebView2Loader.dll,
#             licenses\ (Skia4Delphi and Skia, for sk4d.dll; llama-cpp-delphi,
#             the bindings in the 64-bit exe)
#   Desktop:  PasclawDesktop.exe, FMXStyles\Retro\ (styles + skins),
#             WebView2Loader.dll
#   both:     LICENSE.txt, WebView2Loader-LICENSE.txt,
#             THIRD-PARTY-NOTICES.txt, README.txt
#
# WebView2Loader.dll is what lets TWebBrowser use Edge WebView2 instead of
# the IE engine (see desktop/README.md). It comes from Microsoft's
# Microsoft.Web.WebView2 NuGet package, pinned by version and sha256 below;
# WEBVIEW2_NUPKG names a local copy of that .nupkg to skip the download.
#
# Environment:
#
#   WEBVIEW2_NUPKG        a local copy of the pinned .nupkg (no download)
#   PACKAGE_ASSETS_ROOT   the PasClaw checkout the shipped files come from:
#                         the style books, FMXStyles and the licence texts.
#                         Default: the checkout this script is in. A file
#                         that checkout does not have is taken from this
#                         script's own, with a note. release-artifacts.yml
#                         points it at the release tag's sources, so a
#                         re-run for an old tag ships that tag's files.
#   SOURCE_DATE_EPOCH     the timestamp every zip entry gets. Default: the
#                         commit date of PACKAGE_ASSETS_ROOT, else
#                         1980-01-02. The zips are reproducible: the same
#                         inputs, checkout and timestamp give the same
#                         bytes (entries sorted, no extra fields, UTC).
set -euo pipefail

WV2_VERSION=1.0.4314.35
WV2_SHA256=90778deb1b77e36292828b4b5833c9255c27533f40e0ddd55891ae718944edc4

die() { echo "package-clients: $*" >&2; exit 1; }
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

# PE machine of a Windows binary: prints x64 or x86. Anything that is not
# such a binary is an error, said in words rather than left to od.
pe_arch() {
  local f=$1 name size off sig machine
  name=$(basename "$f")
  size=$(wc -c < "$f")
  if [ "$size" -lt 64 ] || [ "$(od -An -tx1 -N2 "$f" | tr -d ' \n')" != 4d5a ]; then
    echo "package-clients: $name is not a PE file (no MZ signature)" >&2
    return 1
  fi
  # shellcheck disable=SC2046  # four numbers, split on purpose
  set -- $(od -An -tu1 -j60 -N4 "$f")
  off=$(($1 | $2 << 8 | $3 << 16 | $4 << 24))
  if [ $((off + 24)) -gt "$size" ]; then
    echo "package-clients: $name is not a PE file (its header offset is past the end of the file)" >&2
    return 1
  fi
  sig=$(od -An -tx1 -j"$off" -N4 "$f" | tr -d ' \n')
  if [ "$sig" != 50450000 ]; then
    echo "package-clients: $name is not a PE file (no PE signature)" >&2
    return 1
  fi
  machine=$(od -An -tx1 -j$((off + 4)) -N2 "$f" | tr -d ' \n')
  case $machine in
    6486) echo x64 ;;
    4c01) echo x86 ;;
    *)
      echo "package-clients: $name is a PE file for another machine (bytes $machine), neither x64 nor x86" >&2
      return 1
      ;;
  esac
}

# Stop unless FILE is a Windows binary of ARCH.
check_arch() {
  local got
  got=$(pe_arch "$1") || exit 1
  [ "$got" = "$2" ] || die "$(basename "$1") is a $got binary, not $2"
}

# --- What is there to package? Decided before anything is fetched ---------
plan=()
for arch in x64 x86; do
  exe=$indir/PasclawStudio-$arch.exe
  dll=$indir/sk4d-$arch.dll
  if [ -f "$exe" ] && [ -f "$dll" ]; then
    check_arch "$exe" "$arch"
    check_arch "$dll" "$arch"
    plan+=("Studio $arch")
  elif [ -f "$exe" ]; then
    warn "PasclawStudio-$arch.exe has no sk4d-$arch.dll beside it -- skipping Studio $arch (it does not start without Skia)"
  elif [ -f "$dll" ]; then
    warn "sk4d-$arch.dll has no PasclawStudio-$arch.exe beside it -- nothing to package it with"
  fi
  exe=$indir/PasclawDesktop-$arch.exe
  if [ -f "$exe" ]; then
    check_arch "$exe" "$arch"
    plan+=("Desktop $arch")
  fi
done

if [ ${#plan[@]} -eq 0 ]; then
  warn "no Studio or Desktop exe to package in $indir"
  exit 0
fi

# --- The shipped files, from the assets checkout ---------------------------
# Prints where PATH (relative to a checkout) is: in the assets root, else in
# this script's own checkout, with a note.
asset() {
  if [ -e "$assets/$1" ]; then
    printf '%s\n' "$assets/$1"
  elif [ "$assets" != "$root" ] && [ -e "$root/$1" ]; then
    echo "note: $1 is not in $assets -- using the one in this script's checkout" >&2
    printf '%s\n' "$root/$1"
  else
    echo "package-clients: $1 is missing from $assets" >&2
    return 1
  fi
}
a_license=$(asset LICENSE)
case " ${plan[*]} " in
  *" Studio "*)
    a_dark=$(asset studio/PasclawDark.style)
    a_light=$(asset studio/PasclawLight.style)
    a_s4d=$(asset studio/licenses/Skia4Delphi-LICENSE.txt)
    a_skia=$(asset studio/licenses/Skia-LICENSE.txt)
    a_llama=$(asset src/pkg/vendor/llama-cpp-delphi/LICENSE)
    a_llama_notice=$(asset src/pkg/vendor/llama-cpp-delphi/NOTICE)
    ;;
esac
case " ${plan[*]} " in
  *" Desktop "*)
    a_retro=$(asset desktop/FMXStyles/Retro)
    a_retro_license=$(asset desktop/retro/LICENSE)
    ;;
esac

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

# --- WebView2Loader.dll, both arches, from the pinned NuGet package -------
nupkg=${WEBVIEW2_NUPKG:-}
if [ -z "$nupkg" ]; then
  nupkg=$work/webview2.nupkg
  curl -fsSL --retry 3 --max-time 300 \
    "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$WV2_VERSION/microsoft.web.webview2.$WV2_VERSION.nupkg" \
    -o "$nupkg" \
    || die "could not download Microsoft.Web.WebView2 $WV2_VERSION from nuget.org; set WEBVIEW2_NUPKG to a local copy of the .nupkg"
fi
[ -f "$nupkg" ] || die "WEBVIEW2_NUPKG '$nupkg' is not a file"
echo "$WV2_SHA256  $nupkg" | sha256sum -c --quiet - \
  || die "the WebView2 package does not match the pinned sha256"
mkdir -p "$work/wv2"
unzip -q -o "$nupkg" 'build/native/x64/WebView2Loader.dll' \
  'build/native/x86/WebView2Loader.dll' LICENSE.txt -d "$work/wv2"


readme_common() {
  cat <<EOF

Not code-signed: Windows SmartScreen may say it "protected your PC";
choose More info, then Run anyway.

HTTPS: an https:// gateway address works with Windows' own TLS, and its
certificate is checked against the Windows certificate store. No OpenSSL
DLLs are needed beside the exe.

WebView2Loader.dll lets the app and browser windows use Microsoft Edge
WebView2. It needs the WebView2 Runtime, which Windows 10 and 11 normally
have; without it those windows fall back to the old IE engine. Its licence
is WebView2Loader-LICENSE.txt.

PasClaw is MIT-licensed (LICENSE.txt). What else is in this folder, and
under which licence, is in THIRD-PARTY-NOTICES.txt.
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
  sk4d.dll             Skia, which Studio draws with. Required. It is
                       Skia4Delphi (MIT) with Skia (BSD 3-Clause); their
                       licences are in the licenses folder.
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

# Third-party notices: what is in the folder that is not PasClaw's own.
notices() {
  heading "Third-party notices -- PasClaw $1 $ver"
  cat <<EOF

PasClaw itself is MIT-licensed: LICENSE.txt. This folder also holds
software from others, under their own licences.
EOF
  if [ "$1" = Studio ]; then
    cat <<EOF

sk4d.dll
  Skia4Delphi, the library RAD Studio installs for drawing with Skia.
  Copyright (c) Skia4Delphi. MIT licence: licenses\\Skia4Delphi-LICENSE.txt
  https://github.com/skia4delphi/skia4delphi

  It contains Skia. Copyright (c) Google Inc. BSD 3-Clause licence:
  licenses\\Skia-LICENSE.txt
  https://github.com/google/skia

  Skia in turn builds in other open-source libraries (FreeType, HarfBuzz,
  ICU, libpng, zlib and more). Their licences are in Skia's third_party
  directory: https://github.com/google/skia/tree/main/third_party

PasclawStudio.exe (the 64-bit build)
  The Local models tab is built with llama-cpp-delphi, Embarcadero's Delphi
  bindings for llama.cpp, compiled into the program with the changes the
  NOTICE lists. Its README states the
  MIT licence; the repository has no licence file of its own, so
  licenses\\llama-cpp-delphi-LICENSE.txt and
  licenses\\llama-cpp-delphi-NOTICE.txt are PasClaw's record of that.
  https://github.com/Embarcadero/llama-cpp-delphi

  llama.cpp itself is not in this folder: its DLLs are downloaded by
  whoever wants local models (the tab says where from).
EOF
  else
    cat <<EOF

FMXStyles\\Retro
  The retro styles and window skins, from Cross-Platform-Retro-OS-Styles.
  MIT licence: FMXStyles\\LICENSE.txt
  https://github.com/FMXExpress/Cross-Platform-Retro-OS-Styles
EOF
  fi
  cat <<EOF

WebView2Loader.dll
  From Microsoft's Microsoft.Web.WebView2 package, version $WV2_VERSION.
  Copyright (c) Microsoft Corporation. Licence: WebView2Loader-LICENSE.txt
  https://www.nuget.org/packages/Microsoft.Web.WebView2

The exe is built with Embarcadero Delphi and links its run-time library
and FireMonkey.
EOF
}

# Write text as a CRLF file, so Notepad on any Windows shows it right:
# crlf DEST reads stdin, txt SRC DEST copies a file.
crlf() { sed 's/\r$//; s/$/\r/' > "$1"; }
txt() { crlf "$2" < "$1"; }

package() {
  local app=$1 arch=$2
  local name="PasClaw-$app-$ver-$arch"
  local dir="$work/stage/$name"
  rm -rf "$work/stage"
  mkdir -p "$dir"
  txt "$a_license" "$dir/LICENSE.txt"
  cp "$work/wv2/build/native/$arch/WebView2Loader.dll" "$dir/"
  txt "$work/wv2/LICENSE.txt" "$dir/WebView2Loader-LICENSE.txt"
  notices "$app" | crlf "$dir/THIRD-PARTY-NOTICES.txt"
  case $app in
    Studio)
      cp "$indir/PasclawStudio-$arch.exe" "$dir/PasclawStudio.exe"
      cp "$indir/sk4d-$arch.dll" "$dir/sk4d.dll"
      cp "$a_dark" "$dir/PasclawDark.style"
      cp "$a_light" "$dir/PasclawLight.style"
      mkdir -p "$dir/licenses"
      txt "$a_s4d" "$dir/licenses/Skia4Delphi-LICENSE.txt"
      txt "$a_skia" "$dir/licenses/Skia-LICENSE.txt"
      txt "$a_llama" "$dir/licenses/llama-cpp-delphi-LICENSE.txt"
      txt "$a_llama_notice" "$dir/licenses/llama-cpp-delphi-NOTICE.txt"
      readme_studio "$arch" | crlf "$dir/README.txt"
      ;;
    Desktop)
      cp "$indir/PasclawDesktop-$arch.exe" "$dir/PasclawDesktop.exe"
      mkdir -p "$dir/FMXStyles"
      cp -R "$a_retro" "$dir/FMXStyles/Retro"
      txt "$a_retro_license" "$dir/FMXStyles/LICENSE.txt"
      readme_desktop "$arch" | crlf "$dir/README.txt"
      ;;
  esac
  # Reproducible: one timestamp and one set of permissions for everything,
  # entries in a fixed order, no extra fields (-X), dates written as UTC.
  chmod -R u=rwX,go=rX "$dir"
  find "$dir" -exec touch -h -d "@$epoch" {} +
  rm -f "$work/out.zip"
  (cd "$work/stage" && find "$name" -type f | LC_ALL=C sort \
    | TZ=UTC zip -q -X -@ "$work/out.zip")
  mv -f "$work/out.zip" "$outdir/$name-portable.zip"
  echo "built $name-portable.zip"
}

for item in "${plan[@]}"; do
  # shellcheck disable=SC2086  # "Studio x64" is two arguments
  package $item
done
