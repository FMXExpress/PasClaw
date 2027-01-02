#!/bin/sh
# PasClaw installer for Linux (x86_64, aarch64).
#
#   curl -fsSL https://raw.githubusercontent.com/FMXExpress/PasClaw/main/install.sh | sh
#
# Downloads a release's Linux tarball from GitHub, checks it against the
# sha256 GitHub lists for the asset, unpacks it into one folder and links
# the binary onto the PATH. Run it again to upgrade; `pasclaw update`
# works on what it installs too (it replaces the binary in that folder).
#
#   as root      /opt/pasclaw           linked from /usr/local/bin/pasclaw
#   as a user    ~/.local/share/pasclaw linked from ~/.local/bin/pasclaw
#
# The binary stays in its folder because the OpenSSL libraries it loads
# ship next to it.
#
# Settings, all optional, as environment variables (with `| sh`, put them
# after the pipe: `... | PASCLAW_VERSION=v0.1.9 sh`):
#
#   PASCLAW_VERSION          release tag to install, e.g. v0.1.9 (default: latest)
#   PASCLAW_INSTALL_DIR      where the files go
#   PASCLAW_BIN_DIR          where the `pasclaw` link goes
#   PASCLAW_NO_MODIFY_PATH=1 do not add the bin folder to ~/.bashrc / ~/.profile
#
# For tests and mirrors: PASCLAW_REPO (owner/name), PASCLAW_API_URL
# (default https://api.github.com), PASCLAW_DOWNLOAD_URL (default
# https://github.com), PASCLAW_ARCH (instead of uname -m).

set -eu

REPO="${PASCLAW_REPO:-FMXExpress/PasClaw}"
API_URL="${PASCLAW_API_URL:-https://api.github.com}"
DOWNLOAD_URL="${PASCLAW_DOWNLOAD_URL:-https://github.com}"

say()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
# "/opt/pc//" -> "/opt/pc"; "/" stays "/".
strip_slashes() {
  p="$1"
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  printf '%s\n' "$p"
}
# The absolute path of a folder that exists (realpath is not everywhere).
abs_dir() { (CDPATH='' cd -- "$1" && pwd); }

# ---- what to fetch with ----------------------------------------------------
if command -v curl >/dev/null 2>&1; then
  fetch()      { curl -fsSL "$1"; }
  fetch_file() { curl -fsSL -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
  fetch()      { wget -qO- "$1"; }
  fetch_file() { wget -qO "$2" "$1"; }
else
  die "needs curl or wget"
fi
command -v tar >/dev/null 2>&1 || die "needs tar"

# ---- platform ---------------------------------------------------------------
OS="$(uname -s)"
[ "$OS" = "Linux" ] || die "this installer is for Linux (this is $OS). Windows, DOS and XP builds: https://github.com/$REPO/releases"

ARCH="${PASCLAW_ARCH:-$(uname -m)}"
case "$ARCH" in
  x86_64|amd64)   ARCH=x86_64 ;;
  aarch64|arm64)  ARCH=aarch64 ;;
  *) die "no Linux build for $ARCH (there are x86_64 and aarch64). Build from source: https://github.com/$REPO#build" ;;
esac

# ---- where ------------------------------------------------------------------
if [ "$(id -u)" = "0" ]; then
  INSTALL_DIR="${PASCLAW_INSTALL_DIR:-/opt/pasclaw}"
  BIN_DIR="${PASCLAW_BIN_DIR:-/usr/local/bin}"
else
  INSTALL_DIR="${PASCLAW_INSTALL_DIR:-$HOME/.local/share/pasclaw}"
  BIN_DIR="${PASCLAW_BIN_DIR:-$HOME/.local/bin}"
fi

# ---- which release ----------------------------------------------------------
# The release JSON gives the tag and each asset's sha256. When the API
# cannot be read (GitHub allows 60 requests an hour per IP without a
# token, which shared servers run into), the tag comes from the
# /releases/latest redirect instead and the download is not checked.
if [ -n "${PASCLAW_VERSION:-}" ]; then
  TAG="$PASCLAW_VERSION"
  case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
  RELEASE_JSON="$(fetch "$API_URL/repos/$REPO/releases/tags/$TAG" 2>/dev/null || true)"
else
  RELEASE_JSON="$(fetch "$API_URL/repos/$REPO/releases/latest" 2>/dev/null || true)"
  TAG="$(printf '%s\n' "$RELEASE_JSON" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  if [ -z "$TAG" ] && command -v curl >/dev/null 2>&1; then
    TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$DOWNLOAD_URL/$REPO/releases/latest" 2>/dev/null | sed 's#.*/##')"
    case "$TAG" in v[0-9]*) ;; *) TAG="" ;; esac
  fi
  [ -n "$TAG" ] || die "could not find the latest release (offline, or the GitHub API rate limit; set PASCLAW_VERSION=vX.Y.Z to name one)"
fi
[ -n "$RELEASE_JSON" ] || warn "could not read release $TAG from $API_URL; installing without its sha256"
VER="${TAG#v}"
ASSET="pasclaw-$VER-linux-$ARCH.tar.gz"

# The sha256 GitHub lists for the asset: the "digest" that follows its
# "name" in the release JSON. Split on commas too, so a JSON body that is
# one line (not pretty-printed) reads the same.
DIGEST="$(printf '%s\n' "$RELEASE_JSON" | tr ',' '\n' | awk -v a="\"$ASSET\"" '
  index($0, "\"name\"") && index($0, a) { found = 1; next }
  found && index($0, "\"name\"")        { exit }
  found && index($0, "\"digest\"")      { print; exit }' |
  sed -n 's/.*"sha256:\([0-9a-fA-F]\{64\}\)".*/\1/p')"

if [ -n "$RELEASE_JSON" ] && ! printf '%s\n' "$RELEASE_JSON" | grep -q "\"$ASSET\""; then
  die "release $TAG has no $ASSET"
fi

# ---- download and check -----------------------------------------------------
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t pasclaw)"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT TERM

say "Downloading PasClaw $VER ($ARCH)..."
fetch_file "$DOWNLOAD_URL/$REPO/releases/download/$TAG/$ASSET" "$TMP/$ASSET" ||
  die "download failed: $DOWNLOAD_URL/$REPO/releases/download/$TAG/$ASSET (is $TAG a release? https://github.com/$REPO/releases)"

if [ -n "$DIGEST" ]; then
  if command -v sha256sum >/dev/null 2>&1; then
    GOT="$(sha256sum "$TMP/$ASSET" | cut -d' ' -f1)"
  elif command -v shasum >/dev/null 2>&1; then
    GOT="$(shasum -a 256 "$TMP/$ASSET" | cut -d' ' -f1)"
  else
    GOT=""
    warn "no sha256sum or shasum here: the download is not checked"
  fi
  if [ -n "$GOT" ]; then
    [ "$(printf '%s' "$GOT" | tr 'A-F' 'a-f')" = "$(printf '%s' "$DIGEST" | tr 'A-F' 'a-f')" ] ||
      die "sha256 mismatch for $ASSET (want $DIGEST, got $GOT); nothing was installed"
    say "  sha256 matches the release."
  fi
elif [ -n "$RELEASE_JSON" ]; then
  warn "the release lists no sha256 for $ASSET: the download is not checked"
fi

mkdir -p "$TMP/x"
tar -xzf "$TMP/$ASSET" -C "$TMP/x" || die "could not unpack $ASSET"
SRC="$TMP/x/pasclaw-$VER-linux-$ARCH"
[ -x "$SRC/pasclaw" ] || die "$ASSET has no pasclaw binary where expected"

# ---- install ----------------------------------------------------------------
# Unpack beside the target, then swap, so a failed copy leaves the old
# install as it was.
# Both folders as absolute paths without a trailing slash: "$INSTALL_DIR.new"
# must be a sibling, not a child, and the link must not point at a path that
# is only right relative to the directory the installer ran from.
INSTALL_DIR="$(strip_slashes "$INSTALL_DIR")"
BIN_DIR="$(strip_slashes "$BIN_DIR")"
case "$INSTALL_DIR" in
  /|.|..|*/.|*/..) die "PASCLAW_INSTALL_DIR must name a folder of its own, not $INSTALL_DIR" ;;
esac
mkdir -p "$(dirname "$INSTALL_DIR")" "$BIN_DIR" ||
  die "cannot create $(dirname "$INSTALL_DIR") or $BIN_DIR (run as root, or set PASCLAW_INSTALL_DIR / PASCLAW_BIN_DIR)"
case "$INSTALL_DIR" in
  /*) ;;
  *) PARENT="$(abs_dir "$(dirname "$INSTALL_DIR")")" || die "cannot enter $(dirname "$INSTALL_DIR")"
     INSTALL_DIR="${PARENT%/}/$(basename "$INSTALL_DIR")" ;;
esac
case "$BIN_DIR" in
  /*) ;;
  *) BIN_DIR="$(abs_dir "$BIN_DIR")" || die "cannot enter $BIN_DIR" ;;
esac
rm -rf "$INSTALL_DIR.new"
cp -R "$SRC" "$INSTALL_DIR.new" || die "cannot write $INSTALL_DIR.new"
rm -rf "$INSTALL_DIR.old"
[ -e "$INSTALL_DIR" ] && mv "$INSTALL_DIR" "$INSTALL_DIR.old"
mv "$INSTALL_DIR.new" "$INSTALL_DIR"
rm -rf "$INSTALL_DIR.old"
ln -sfn "$INSTALL_DIR/pasclaw" "$BIN_DIR/pasclaw"

say "Installed PasClaw $VER in $INSTALL_DIR"
say "  $BIN_DIR/pasclaw -> $INSTALL_DIR/pasclaw"

# ---- runtime library --------------------------------------------------------
# The binary loads SQLite at run time (the runtime library, not -dev).
if command -v ldconfig >/dev/null 2>&1 && ! ldconfig -p 2>/dev/null | grep -q 'libsqlite3\.so'; then
  warn "libsqlite3 was not found. Install it with one of:"
  warn "  apt-get install -y libsqlite3-0      (Debian, Ubuntu)"
  warn "  dnf install -y sqlite-libs           (Fedora, RHEL)"
  warn "  apk add sqlite-libs                  (Alpine)"
fi

# ---- PATH -------------------------------------------------------------------
ON_PATH=0
case ":$PATH:" in *":$BIN_DIR:"*) ON_PATH=1 ;; esac
if [ "$ON_PATH" = "0" ]; then
  LINE="export PATH=\"$BIN_DIR:\$PATH\""
  if [ "${PASCLAW_NO_MODIFY_PATH:-0}" != "1" ] && [ -n "${HOME:-}" ]; then
    for RC in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.zshrc"; do
      # .profile always; the others only when the shell is in use
      [ "$RC" = "$HOME/.profile" ] || [ -f "$RC" ] || continue
      grep -qsF "$LINE" "$RC" || printf '\n# PasClaw\n%s\n' "$LINE" >> "$RC"
    done
    say ""
    say "$BIN_DIR was added to your PATH for new shells. For this one, run:"
    say "  $LINE"
  else
    say ""
    say "$BIN_DIR is not on your PATH. Add it with:"
    say "  $LINE"
  fi
fi

say ""
"$INSTALL_DIR/pasclaw" version 2>/dev/null | tail -n 1 || true
say ""
say "Next:"
say "  pasclaw onboard    pick a provider, paste its key, choose options"
say "  pasclaw agent      chat in the terminal"
say "  pasclaw gateway    web UI and API on http://127.0.0.1:8088"
