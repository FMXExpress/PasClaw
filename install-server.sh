#!/usr/bin/env bash
# PasClaw installer for a Linux server: the same setup GridRocket gives a
# PasClaw machine, on a box of your own.
#
#   - Docker, and PasClaw's official image (fmxexpress/pasclaw) running as a
#     container that restarts on its own and listens only on 127.0.0.1
#   - an access token the gateway requires (kept in a root-only file, never on
#     a command line)
#   - Caddy in front for HTTPS: a real Let's Encrypt certificate when you give
#     a domain, otherwise a self-signed one on the server's IP
#   - PasClaw's settings, chats and workspace in a Docker volume, so they
#     survive upgrades and reinstalls
#
# For PasClaw as a program on your own machine (CLI, REPL, a gateway you
# start yourself) use install.sh instead; this one hosts it as a service.
#
# Usage (as root, or with sudo):
#   curl -fsSL https://raw.githubusercontent.com/FMXExpress/PasClaw/main/install-server.sh | sudo bash -s -- --domain agent.example.com --email you@example.com
#   sudo bash install-server.sh                  # no domain: HTTPS on the IP, self-signed
#   sudo bash install-server.sh --local-only     # no Caddy: reach it through an SSH tunnel
#
# Run it again any time to upgrade PasClaw to the latest image; the token and
# your data are kept. See --help for every option.
#
# Docker comes from Docker's own installer (get.docker.com) when it is not
# installed yet; Caddy from its GitHub release, checked against the release's
# checksums.

set -euo pipefail

IMAGE="fmxexpress/pasclaw:latest"
CADDY_VERSION="2.10.2"       # used when Caddy isn't installed yet
PORT="8088"                 # host port on 127.0.0.1 (the container always uses 8088)
DOMAIN=""
EMAIL=""
TOKEN=""
NEW_TOKEN=0
LOCAL_ONLY=0
UNINSTALL=0
PURGE=0

NAME="pasclaw"
VOLUME="pasclaw-data"
# The two paths can be moved for tests; nothing else should need to.
CONF_DIR="${PASCLAW_SERVER_CONF_DIR:-/etc/pasclaw}"
ENV_FILE="$CONF_DIR/pasclaw.env"
CADDYFILE="${PASCLAW_SERVER_CADDYFILE:-/etc/caddy/Caddyfile}"
CADDY_MARK="# Managed by install-server.sh"
CADDY_MARK_OLD="# Managed by install-pasclaw.sh"   # what the first version of this script wrote
CADDY_UNIT_DESC="Caddy (HTTPS for PasClaw)"

# How to run this script again, for the hints it prints: its own path when it
# was run from a file, the curl line when it came in on a pipe.
SELF="${BASH_SOURCE[0]:-}"
if [ -n "$SELF" ] && [ -f "$SELF" ]; then
  RERUN="sudo bash $SELF"
else
  RERUN="curl -fsSL https://raw.githubusercontent.com/FMXExpress/PasClaw/main/install-server.sh | sudo bash -s --"
fi

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Install PasClaw with Docker and Caddy (HTTPS) on this Linux server.
(For PasClaw as a program on your own machine, use install.sh instead.)

Options:
  --domain NAME      Serve HTTPS on NAME with a Let's Encrypt certificate. NAME's
                     DNS A record must point at this server, and ports 80 and 443
                     must be reachable from the internet.
  --email ADDRESS    Contact address for Let's Encrypt (recommended with --domain).
  --local-only       Don't install Caddy. PasClaw listens on 127.0.0.1 only; reach
                     it with: ssh -L 8088:127.0.0.1:8088 you@server
  --port N           Host port PasClaw listens on, on 127.0.0.1 (default 8088).
  --token TOKEN      Use this access token instead of generating one.
  --new-token        Replace the existing access token with a new one.
  --image IMAGE      Docker image (default fmxexpress/pasclaw:latest).
  --uninstall        Remove the PasClaw container and stop the Caddy this script
                     set up (its Caddyfile is kept as Caddyfile.removed). Your
                     data and token are kept.
  --purge            With --uninstall: also delete PasClaw's data and token, and
                     the Caddy service file this script wrote.
  -h, --help         Show this help.

Without --domain or --local-only, Caddy serves HTTPS on the server's IP with a
self-signed certificate, so the browser shows a warning the first time.
EOF
}

GIVEN_DOMAIN=0; GIVEN_EMAIL=0; GIVEN_PORT=0; GIVEN_MODE=0

# The value after an option; an option at the end, or followed by another
# option, is an error rather than a bare "shift count out of range".
need_value() {
  [ $# -ge 2 ] && [ -n "$2" ] && [ "${2#--}" = "$2" ] || die "$1 needs a value (see --help)"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) need_value "$@"; DOMAIN="$2"; GIVEN_DOMAIN=1; shift 2 ;;
    --email) need_value "$@"; EMAIL="$2"; GIVEN_EMAIL=1; shift 2 ;;
    --port) need_value "$@"; PORT="$2"; GIVEN_PORT=1; shift 2 ;;
    --token) need_value "$@"; TOKEN="$2"; shift 2 ;;
    --new-token) NEW_TOKEN=1; shift ;;
    --image) need_value "$@"; IMAGE="$2"; shift 2 ;;
    --local-only) LOCAL_ONLY=1; GIVEN_MODE=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) PURGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "run this as root: $RERUN"

# What the last run set up, so a plain rerun (the upgrade) keeps the domain,
# email, port and --local-only instead of falling back to the defaults.
# Options given now win; --domain or --local-only replaces the saved mode.
SETTINGS="$CONF_DIR/install-server.conf"
if [ -f "$SETTINGS" ] && [ "$UNINSTALL" -eq 0 ]; then
  saved() { sed -n "s/^$1=//p" "$SETTINGS" | head -1; }
  if [ "$GIVEN_DOMAIN" -eq 0 ] && [ "$GIVEN_MODE" -eq 0 ]; then
    DOMAIN="$(saved DOMAIN)"; LOCAL_ONLY="$(saved LOCAL_ONLY)"; LOCAL_ONLY="${LOCAL_ONLY:-0}"
  fi
  if [ "$GIVEN_EMAIL" -eq 0 ] && [ "$GIVEN_DOMAIN" -eq 0 ]; then EMAIL="$(saved EMAIL)"; fi
  if [ "$GIVEN_PORT" -eq 0 ]; then p="$(saved PORT)"; PORT="${p:-$PORT}"; fi
  say "Using the settings of the last install ($SETTINGS); options given now override them."
fi
[ "$(uname -s)" = "Linux" ] || die "this installer is for Linux"
case "$PORT" in ''|*[!0-9]*) die "--port must be a number" ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "--port must be 1-65535"
[ "$PURGE" -eq 0 ] || [ "$UNINSTALL" -eq 1 ] || die "--purge only goes with --uninstall"
if [ -n "$DOMAIN" ]; then
  [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "--domain is not a valid host name: $DOMAIN"
  [ "$LOCAL_ONLY" -eq 0 ] || die "--domain and --local-only don't go together"
fi
if [ -n "$EMAIL" ]; then
  [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || die "--email is not a valid address: $EMAIL"
fi
if [ -n "$TOKEN" ]; then
  [[ "$TOKEN" =~ ^[A-Za-z0-9._~-]{16,200}$ ]] || die "--token must be 16-200 characters of letters, digits, . _ ~ -"
fi

has_systemd() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; }
ours() { [ -f "$CADDYFILE" ] && { grep -qF "$CADDY_MARK" "$CADDYFILE" || grep -qF "$CADDY_MARK_OLD" "$CADDYFILE"; }; }

# ----------------------------------------------------------------- uninstall
if [ "$UNINSTALL" -eq 1 ]; then
  if command -v docker >/dev/null 2>&1; then
    docker rm -f "$NAME" >/dev/null 2>&1 && say "Removed the $NAME container." || say "No $NAME container to remove."
    if [ "$PURGE" -eq 1 ]; then
      docker volume rm "$VOLUME" >/dev/null 2>&1 && say "Deleted PasClaw's data (volume $VOLUME)." || true
    fi
  fi
  if [ "$PURGE" -eq 1 ]; then
    rm -rf "$CONF_DIR" && say "Deleted $CONF_DIR (the access token)."
  fi
  # Stop Caddy only when this script set it up; a Caddyfile someone else
  # wrote is left alone, since that Caddy may serve other sites.
  if ours; then
    if has_systemd; then
      systemctl disable --now caddy >/dev/null 2>&1 || true
    elif command -v caddy >/dev/null 2>&1; then
      caddy stop >/dev/null 2>&1 || true
    fi
    mv -f "$CADDYFILE" "$CADDYFILE.removed"
    say "Stopped Caddy; its PasClaw config is kept as $CADDYFILE.removed."
    unit=/etc/systemd/system/caddy.service
    if [ "$PURGE" -eq 1 ] && [ -f "$unit" ] && grep -qF "Description=$CADDY_UNIT_DESC" "$unit"; then
      rm -f "$unit"; has_systemd && systemctl daemon-reload || true
      say "Deleted the Caddy service file this script wrote (Caddy itself stays in $(command -v caddy || echo /usr/local/bin/caddy))."
    fi
  elif [ -f "$CADDYFILE" ] && grep -q "reverse_proxy 127.0.0.1:$PORT" "$CADDYFILE"; then
    warn "$CADDYFILE was not written by this script but still points at PasClaw; edit it yourself."
  fi
  exit 0
fi

# ------------------------------------------------------------------ packages
# Read ID/ID_LIKE in a subshell: sourcing os-release directly would overwrite
# this script's own variables (it defines NAME, VERSION, ...).
OS_IDS="$(. /etc/os-release 2>/dev/null && echo "${ID:-} ${ID_LIKE:-}" || true)"
OS_FAMILY="other"
case " $OS_IDS " in
  *" debian "*|*" ubuntu "*) OS_FAMILY="debian" ;;
  *" rhel "*|*" fedora "*|*" centos "*) OS_FAMILY="rhel" ;;
esac

ensure_tools() {
  command -v curl >/dev/null 2>&1 && return
  say "Installing curl"
  case "$OS_FAMILY" in
    debian) apt-get update -y -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl ca-certificates gnupg ;;
    rhel) dnf install -y curl ca-certificates ;;
    *) die "please install curl, then run this again" ;;
  esac
}

ensure_docker() {
  if command -v docker >/dev/null 2>&1; then
    say "Docker is installed ($(docker --version | head -1))."
  else
    say "Installing Docker (get.docker.com)"
    curl -fsSL https://get.docker.com | sh
  fi
  if has_systemd; then systemctl enable --now docker >/dev/null 2>&1 || true; fi
  docker info >/dev/null 2>&1 || die "Docker is installed but not running; start it (e.g. systemctl start docker) and run this again"
}

new_token() {
  # 40 characters from a URL-safe alphabet: safe in headers, shells and URLs.
  local t=""
  while [ ${#t} -lt 40 ]; do
    t="$t$(head -c 64 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c $((40 - ${#t})))"
  done
  printf '%s' "$t"
}

# ------------------------------------------------------------------- PasClaw
write_env() {
  install -d -m 0700 "$CONF_DIR"
  local existing=""
  if [ -f "$ENV_FILE" ]; then
    existing="$(sed -n 's/^PASCLAW_GATEWAY_TOKEN=//p' "$ENV_FILE" | head -1)"
  fi
  if [ -n "$TOKEN" ]; then
    :
  elif [ -n "$existing" ] && [ "$NEW_TOKEN" -eq 0 ]; then
    TOKEN="$existing"
    say "Keeping the existing access token (use --new-token to replace it)."
  else
    TOKEN="$(new_token)"
    say "Generated a new access token."
  fi
  umask 077
  # PASCLAW_CONFIG points at a file the image's first-boot template never
  # writes, so PasClaw starts with no model provider and its setup dialog
  # offers every provider (the bundled template pre-registers only two).
  cat > "$ENV_FILE" <<EOF
PASCLAW_GATEWAY_TOKEN=$TOKEN
PASCLAW_CONFIG=/home/pasclaw/.pasclaw/pasclaw.json
EOF
  chmod 0600 "$ENV_FILE"
  printf 'DOMAIN=%s\nEMAIL=%s\nPORT=%s\nLOCAL_ONLY=%s\n' "$DOMAIN" "$EMAIL" "$PORT" "$LOCAL_ONLY" > "$SETTINGS"
  chmod 0600 "$SETTINGS"
}

run_pasclaw() {
  say "Pulling $IMAGE"
  docker pull "$IMAGE" >/dev/null
  docker volume create "$VOLUME" >/dev/null
  if docker inspect "$NAME" >/dev/null 2>&1; then
    say "Replacing the existing $NAME container (your data stays in volume $VOLUME)."
    docker rm -f "$NAME" >/dev/null
  fi
  say "Starting PasClaw on 127.0.0.1:$PORT"
  docker run -d --name "$NAME" --restart unless-stopped \
    --env-file "$ENV_FILE" \
    -v "$VOLUME:/home/pasclaw/.pasclaw" \
    -p "127.0.0.1:$PORT:8088" \
    "$IMAGE" >/dev/null
}

check_pasclaw() {
  local base="http://127.0.0.1:$PORT" i code
  say "Waiting for the gateway"
  for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "$base/v1/health" 2>/dev/null; then break; fi
    if [ "$i" -eq 60 ]; then
      docker logs --tail 30 "$NAME" >&2 || true
      die "PasClaw did not answer on $base/v1/health within 2 minutes (logs above)"
    fi
    sleep 2
  done
  # The token must be required: refuse to leave an open gateway behind.
  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/models" || true)"
  if [ "$code" != "401" ]; then
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    die "the gateway answered $code without the token (expected 401); it was stopped so it isn't left open"
  fi
  # The header comes in on stdin (-H @-) so the token is never on a command line, where ps would show it.
  code="$(printf 'Authorization: Bearer %s\n' "$TOKEN" | curl -s -o /dev/null -w '%{http_code}' -H @- "$base/v1/models" || true)"
  [ "$code" = "200" ] || die "the gateway did not accept the access token (HTTP $code)"
  say "Gateway is up and requires the access token."
}

# --------------------------------------------------------------------- Caddy
ensure_caddy() {
  if command -v caddy >/dev/null 2>&1; then
    say "Caddy is installed ($(caddy version | head -1))."
  else
    # Caddy's official release binary, checked against the release's
    # checksums: works on any distribution and doesn't depend on a package
    # repository's signing key.
    local arch tmp base
    case "$(uname -m)" in
      x86_64|amd64) arch="amd64" ;;
      aarch64|arm64) arch="arm64" ;;
      armv7l) arch="armv7" ;;
      *) die "no Caddy build for $(uname -m); install Caddy yourself or use --local-only" ;;
    esac
    command -v tar >/dev/null 2>&1 || die "tar is needed to unpack Caddy"
    command -v sha512sum >/dev/null 2>&1 || die "sha512sum is needed to check Caddy's download"
    base="https://github.com/caddyserver/caddy/releases/download/v$CADDY_VERSION"
    tmp="$(mktemp -d)"
    say "Installing Caddy $CADDY_VERSION"
    curl -fsSL --retry 3 -o "$tmp/caddy.tar.gz" "$base/caddy_${CADDY_VERSION}_linux_${arch}.tar.gz"
    curl -fsSL --retry 3 -o "$tmp/checksums.txt" "$base/caddy_${CADDY_VERSION}_checksums.txt"
    local want got
    want="$(awk -v f="caddy_${CADDY_VERSION}_linux_${arch}.tar.gz" '$2 == f {print $1}' "$tmp/checksums.txt")"
    got="$(sha512sum "$tmp/caddy.tar.gz" | awk '{print $1}')"
    [ -n "$want" ] && [ "$want" = "$got" ] || { rm -rf "$tmp"; die "Caddy download failed its checksum"; }
    tar -xzf "$tmp/caddy.tar.gz" -C "$tmp" caddy
    install -m 0755 "$tmp/caddy" /usr/local/bin/caddy
    rm -rf "$tmp"
  fi
  # Let Caddy bind 80/443 without running as root (ignored where unsupported).
  command -v setcap >/dev/null 2>&1 && setcap cap_net_bind_service=+ep "$(command -v caddy)" 2>/dev/null || true
  if has_systemd && [ ! -f /etc/systemd/system/caddy.service ] && [ ! -f /lib/systemd/system/caddy.service ] && [ ! -f /usr/lib/systemd/system/caddy.service ]; then
    getent group caddy >/dev/null || groupadd --system caddy
    id caddy >/dev/null 2>&1 || useradd --system --gid caddy --create-home --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy
    cat > /etc/systemd/system/caddy.service <<UNIT
[Unit]
Description=$CADDY_UNIT_DESC
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=caddy
Group=caddy
ExecStart=$(command -v caddy) run --environ --config $CADDYFILE --adapter caddyfile
ExecReload=$(command -v caddy) reload --config $CADDYFILE --adapter caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
  fi
}

# This server's addresses for the self-signed certificate: its public IP (as
# the internet sees it), its own interface addresses, and localhost.
# Looked up once, in the main shell (set_public_ip), so every use agrees.
PUBLIC_IP=""
set_public_ip() {
  PUBLIC_IP="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || PUBLIC_IP=""
}
server_addrs() {
  {
    [ -n "$PUBLIC_IP" ] && echo "$PUBLIC_IP"
    hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true
    echo 127.0.0.1
    echo localhost
  } | grep -v '^$' | awk '!seen[$0]++'
}
first_addr() { server_addrs | head -1; }

write_caddyfile() {
  install -d "$(dirname "$CADDYFILE")"
  if [ -s "$CADDYFILE" ] && ! ours; then
    local backup
    backup="$CADDYFILE.bak.$(date +%Y%m%d%H%M%S)"
    cp "$CADDYFILE" "$backup"
    warn "an existing $CADDYFILE was saved as $backup and replaced"
  fi
  {
    echo "$CADDY_MARK"
    if [ -n "$EMAIL" ] && [ -n "$DOMAIN" ]; then printf '{\n  email %s\n}\n\n' "$EMAIL"; fi
    if [ -n "$DOMAIN" ]; then
      printf '%s {\n  reverse_proxy 127.0.0.1:%s\n}\n' "$DOMAIN" "$PORT"
    else
      # No domain: a self-signed certificate (Caddy's own local CA) for this
      # server's addresses only. default_sni covers browsers that connect by
      # bare IP and send no server name.
      printf '{\n  default_sni %s\n}\n\n' "$(first_addr)"
      printf '%s {\n  tls internal\n  reverse_proxy 127.0.0.1:%s\n}\n' "$(server_addrs | paste -sd, - | sed 's/,/, /g')" "$PORT"
    fi
  } > "$CADDYFILE"
  caddy fmt --overwrite "$CADDYFILE" >/dev/null 2>&1 || true
  caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 \
    || die "the generated $CADDYFILE is not valid; run: caddy validate --config $CADDYFILE"
}

start_caddy() {
  if has_systemd; then
    systemctl enable caddy >/dev/null 2>&1 || true
    systemctl restart caddy
  else
    warn "systemd isn't running here, so Caddy is started directly and won't come back after a reboot"
    caddy stop >/dev/null 2>&1 || true
    caddy start --config "$CADDYFILE" --adapter caddyfile >/var/log/caddy-pasclaw.log 2>&1 \
      || die "Caddy didn't start; see /var/log/caddy-pasclaw.log"
  fi
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null && say "Opened ports 80 and 443 in ufw."
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-service=http --add-service=https >/dev/null && firewall-cmd --reload >/dev/null \
      && say "Opened http and https in firewalld."
  fi
}

check_caddy() {
  local host="${DOMAIN:-localhost}" code i
  for i in $(seq 1 20); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' --resolve "$host:443:127.0.0.1" "https://$host/v1/health" || true)"
    [ "$code" = "200" ] && { say "HTTPS is answering."; return; }
    sleep 3
  done
  if [ -n "$DOMAIN" ]; then
    warn "HTTPS isn't answering yet. Let's Encrypt needs $DOMAIN to point at this server and ports 80/443 open; check: journalctl -u caddy"
  else
    warn "HTTPS isn't answering yet; check: journalctl -u caddy"
  fi
}


# ----------------------------------------------------------------------- run
ensure_tools
ensure_docker
write_env
run_pasclaw
check_pasclaw

if [ "$LOCAL_ONLY" -eq 0 ]; then
  [ -n "$DOMAIN" ] || set_public_ip
  ensure_caddy
  write_caddyfile
  start_caddy
  open_firewall
  check_caddy
  if [ -n "$DOMAIN" ]; then BASE="https://$DOMAIN"; else BASE="https://$(first_addr)"; fi
else
  BASE="http://127.0.0.1:$PORT"
fi

cat <<EOF

  PasClaw is running.

    Chat      $BASE/
    Desktop   $BASE/desktop
    Token     $TOKEN

  PasClaw asks for the token the first time you open it in a browser. Then
  pick a model provider in its setup dialog and add your API key there.
EOF
if [ "$LOCAL_ONLY" -eq 1 ]; then
  cat <<EOF

  It only listens on this server. From your computer:
    ssh -L $PORT:127.0.0.1:$PORT you@this-server
  then open http://127.0.0.1:$PORT/
EOF
elif [ -z "$DOMAIN" ]; then
  cat <<EOF

  The certificate is self-signed, so your browser warns you the first time.
  For a trusted one, point a domain at this server and run:
    $RERUN --domain your.domain --email you@example.com
EOF
fi
cat <<EOF

  Token file   $ENV_FILE (root only)
  Data         Docker volume $VOLUME (kept on upgrade and uninstall)
  Logs         docker logs -f $NAME
  Upgrade      $RERUN
  New token    $RERUN --new-token
  Uninstall    $RERUN --uninstall   (add --purge to delete data and token)

EOF
