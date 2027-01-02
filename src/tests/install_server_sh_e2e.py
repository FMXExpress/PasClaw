#!/usr/bin/env python3
"""install-server.sh with stand-in docker, curl, caddy and friends.

Each case runs the script under bash with a PATH whose first folder holds
shims that log their arguments and answer like the real tools would: docker
keeps a "container exists" file, curl plays the gateway (health 200, /v1/models
401 without the token and 200 with it, or 200 without it when the case wants
an open gateway) and the public-IP lookup, caddy validates and starts. The
token file and the Caddyfile go to a temp folder through the two test
variables, so nothing in /etc, no network and no real Docker are touched.

Needs root (the script refuses otherwise) and no running systemd (with
systemd the script writes /etc/systemd/system/caddy.service); it skips
otherwise.
"""
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "install-server.sh")
FAILS = []


def check(cond, msg):
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond:
        FAILS.append(msg)


SHIMS = {
    "docker": r'''#!/bin/sh
echo "docker $*" >> "$STUB_LOG"
case "$1" in
  --version) echo "Docker version 27.0.0, build stub" ;;
  info|pull|logs) ;;
  volume) [ "$2" = rm ] && rm -f "$STUB_DIR/volume"; [ "$2" = create ] && touch "$STUB_DIR/volume" ;;
  inspect) [ -f "$STUB_DIR/container" ] || exit 1 ;;
  run) touch "$STUB_DIR/container"; echo 0123456789ab ;;
  rm) [ -f "$STUB_DIR/container" ] || exit 1; rm -f "$STUB_DIR/container" ;;
esac
exit 0
''',
    "curl": r'''#!/bin/sh
echo "curl $*" >> "$STUB_LOG"
url=""; fmt=""; auth=""
while [ $# -gt 0 ]; do
  case "$1" in
    -w) fmt="$2"; shift 2 ;;
    -H) auth="$2"; [ "$auth" = "@-" ] && auth="$(cat)"; shift 2 ;;
    -o|--max-time|--resolve|--retry) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *ipify*) printf '%s' "$STUB_PUBLIC_IP"; exit 0 ;;
  *get.docker.com*|*github.com/caddyserver*) echo "unexpected download $url" >&2; exit 22 ;;
esac
code=200
case "$url" in
  */v1/models)
    tok="$(sed -n 's/^PASCLAW_GATEWAY_TOKEN=//p' "$STUB_ENV_FILE" 2>/dev/null)"
    if [ "$auth" = "Authorization: Bearer $tok" ] || [ -n "$STUB_GATEWAY_OPEN" ]; then code=200; else code=401; fi ;;
esac
[ -n "$fmt" ] && printf '%s' "$code"
[ "$code" = 200 ] || [ -n "$fmt" ] || exit 22
exit 0
''',
    "caddy": r'''#!/bin/sh
echo "caddy $*" >> "$STUB_LOG"
case "$1" in
  version) echo "v2.10.2 stub" ;;
  validate) [ -z "$STUB_CADDY_INVALID" ] || exit 1 ;;
esac
exit 0
''',
    "hostname": '#!/bin/sh\necho "10.0.0.5 fd00::5 "\n',
    "ufw": '#!/bin/sh\necho "ufw $*" >> "$STUB_LOG"\necho "Status: inactive"\n',
    "firewall-cmd": '#!/bin/sh\nexit 1\n',
    "setcap": '#!/bin/sh\nexit 0\n',
    "systemctl": '#!/bin/sh\necho "systemctl $*" >> "$STUB_LOG"\nexit 0\n',
}


class Env:
    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="install-server-")
        self.bin = os.path.join(self.dir, "bin")
        os.makedirs(self.bin)
        for name, body in SHIMS.items():
            p = os.path.join(self.bin, name)
            with open(p, "w") as f:
                f.write(body)
            os.chmod(p, 0o755)
        self.conf = os.path.join(self.dir, "etc-pasclaw")
        self.caddyfile = os.path.join(self.dir, "etc-caddy", "Caddyfile")
        self.log = os.path.join(self.dir, "calls.log")

    def run(self, *args, extra=None, stdin_script=False):
        env = {
            "PATH": self.bin + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": self.dir,
            "PASCLAW_SERVER_CONF_DIR": self.conf,
            "PASCLAW_SERVER_CADDYFILE": self.caddyfile,
            "STUB_LOG": self.log, "STUB_DIR": self.dir,
            "STUB_ENV_FILE": os.path.join(self.conf, "pasclaw.env"),
            "STUB_PUBLIC_IP": "203.0.113.7",
        }
        env.update(extra or {})
        open(self.log, "w").close()
        if stdin_script:
            with open(SCRIPT) as f:
                p = subprocess.run(["bash", "-s", "--"] + list(args), stdin=f, env=env,
                                   capture_output=True, text=True, timeout=120)
        else:
            p = subprocess.run(["bash", SCRIPT] + list(args), env=env, capture_output=True, text=True, timeout=120)
        self.out = p.stdout + p.stderr
        self.calls = open(self.log).read()
        return p.returncode

    def token(self):
        with open(os.path.join(self.conf, "pasclaw.env")) as f:
            return re.search(r"^PASCLAW_GATEWAY_TOKEN=(.*)$", f.read(), re.M).group(1)

    def caddy(self):
        return open(self.caddyfile).read() if os.path.exists(self.caddyfile) else ""


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def main():
    if os.geteuid() != 0:
        print("SKIP: install-server.sh needs root")
        return 0
    if os.path.isdir("/run/systemd/system"):
        print("SKIP: systemd is running here; the script would write /etc/systemd/system/caddy.service")
        return 0

    print("== domain install")
    e = Env()
    rc = e.run("--domain", "agent.example.com", "--email", "ops@example.com")
    check(rc == 0, "exit 0 (%s)" % e.out[-400:].replace("\n", " | "))
    tok = e.token()
    check(re.fullmatch(r"[A-Za-z0-9]{40}", tok) is not None, "a 40-character token was generated")
    check(mode(e.conf) == 0o700 and mode(os.path.join(e.conf, "pasclaw.env")) == 0o600, "token folder 0700, file 0600")
    run_line = next((l for l in e.calls.splitlines() if l.startswith("docker run")), "")
    check("-p 127.0.0.1:8088:8088" in run_line and "--env-file" in run_line and "--restart unless-stopped" in run_line,
          "container on 127.0.0.1 only, env file, restart policy")
    check(tok not in e.calls, "the token is on no command line")
    cf = e.caddy()
    check("# Managed by install-server.sh" in cf and "email ops@example.com" in cf, "Caddyfile marked, with the email")
    check("agent.example.com {" in cf and "reverse_proxy 127.0.0.1:8088" in cf and "tls internal" not in cf,
          "Caddyfile serves the domain with a real certificate")
    check("caddy validate" in e.calls and "caddy start" in e.calls, "Caddy validated and started (no systemd)")
    check("https://agent.example.com/" in e.out and tok in e.out, "summary shows the URL and the token")
    check("sudo bash " + SCRIPT + " --new-token" in e.out, "hints rerun the script by its path")
    check("get.docker.com" not in e.calls and "caddyserver" not in e.calls, "nothing downloaded when docker and caddy exist")

    print("== plain rerun keeps token and domain; --new-token replaces the token")
    rc = e.run()
    check(rc == 0 and e.token() == tok, "rerun keeps the token")
    check("agent.example.com {" in e.caddy() and "tls internal" not in e.caddy(), "rerun keeps the domain (no fall back to self-signed)")
    check("docker rm -f pasclaw" in e.calls, "rerun replaces the container")
    rc = e.run("--new-token")
    check(rc == 0 and e.token() != tok and "agent.example.com {" in e.caddy(), "--new-token: new token, same domain")

    print("== no domain: self-signed on the server's addresses")
    e = Env()
    rc = e.run()
    cf = e.caddy()
    check(rc == 0, "exit 0")
    check("tls internal" in cf and "default_sni 203.0.113.7" in cf, "tls internal, default_sni is the public IP")
    check(re.search(r"203\.0\.113\.7, 10\.0\.0\.5, 127\.0\.0\.1, localhost \{", cf) is not None,
          "site lists public IP, interface IPv4, 127.0.0.1, localhost (IPv6 left out)")
    check("https://203.0.113.7/" in e.out, "summary URL is the public IP")

    print("== --local-only, then switching to a domain")
    e = Env()
    rc = e.run("--local-only", "--port", "9099")
    check(rc == 0 and "caddy" not in e.calls and not os.path.exists(e.caddyfile), "no Caddy at all")
    check("-p 127.0.0.1:9099:8088" in e.calls and "ssh -L 9099:127.0.0.1:9099" in e.out, "custom port used and in the tunnel hint")
    rc = e.run()
    check(rc == 0 and "caddy" not in e.calls and "-p 127.0.0.1:9099:8088" in e.calls, "plain rerun stays local-only on 9099")
    rc = e.run("--domain", "a.example.org")
    check(rc == 0 and "a.example.org {" in e.caddy() and "reverse_proxy 127.0.0.1:9099" in e.caddy(),
          "--domain later switches it to HTTPS, keeping the port")

    print("== an open gateway is stopped, not left running")
    e = Env()
    rc = e.run("--local-only", extra={"STUB_GATEWAY_OPEN": "1"})
    check(rc != 0 and "expected 401" in e.out, "fails when /v1/models answers without the token")
    check("docker rm -f pasclaw" in e.calls.split("docker run", 1)[-1], "the container is removed")

    print("== argument errors")
    e = Env()
    for args, want in [(["--domain"], "--domain needs a value"), (["--domain", "--local-only"], "--domain needs a value"),
                       (["--port", "x1"], "--port must be a number"), (["--port", "70000"], "--port must be 1-65535"),
                       (["--token", "short"], "--token must be"), (["--domain", "bad_name!"], "not a valid host name"),
                       (["--domain", "a.b", "--local-only"], "don't go together"), (["--purge"], "only goes with --uninstall"),
                       (["--bogus"], "unknown option")]:
        rc = e.run(*args)
        check(rc != 0 and want in e.out and "docker run" not in e.calls, "%s -> %s" % (" ".join(args), want))
    rc = e.run("--help")
    check(rc == 0 and "install.sh instead" in e.out, "--help points at install.sh for the program install")
    rc = e.run("--local-only", "--token", "abcdefghijklmnop1234")
    check(rc == 0 and e.token() == "abcdefghijklmnop1234", "--token sets the token")

    print("== invalid Caddyfile is refused")
    e = Env()
    rc = e.run(extra={"STUB_CADDY_INVALID": "1"})
    check(rc != 0 and "is not valid" in e.out and "caddy start" not in e.calls, "caddy validate failing stops before start")

    print("== a foreign Caddyfile is backed up")
    e = Env()
    os.makedirs(os.path.dirname(e.caddyfile))
    with open(e.caddyfile, "w") as f:
        f.write("other.example.com {\n  respond hi\n}\n")
    rc = e.run("--domain", "agent.example.com")
    baks = [n for n in os.listdir(os.path.dirname(e.caddyfile)) if n.startswith("Caddyfile.bak.")]
    check(rc == 0 and len(baks) == 1 and "saved as" in e.out, "the old Caddyfile is saved as Caddyfile.bak.*")

    print("== piped from curl: hints show the curl line")
    e = Env()
    rc = e.run("--local-only", stdin_script=True)
    check(rc == 0 and "install-server.sh | sudo bash -s -- --new-token" in e.out and "sudo bash bash" not in e.out,
          "hints use the curl | sudo bash -s -- line")

    print("== uninstall and purge")
    e = Env()
    e.run("--domain", "agent.example.com")
    rc = e.run("--uninstall")
    check(rc == 0 and "docker rm -f pasclaw" in e.calls and "caddy stop" in e.calls, "container removed, Caddy stopped")
    check(not os.path.exists(e.caddyfile) and os.path.exists(e.caddyfile + ".removed"), "Caddyfile kept as Caddyfile.removed")
    check(os.path.exists(os.path.join(e.conf, "pasclaw.env")) and "volume rm" not in e.calls, "token and data kept")
    rc = e.run("--uninstall", "--purge")
    check(rc == 0 and not os.path.exists(e.conf) and "docker volume rm pasclaw-data" in e.calls, "--purge deletes token and data")
    e = Env()
    os.makedirs(os.path.dirname(e.caddyfile))
    with open(e.caddyfile, "w") as f:
        f.write("x.example.com {\n  reverse_proxy 127.0.0.1:8088\n}\n")
    rc = e.run("--uninstall")
    check(rc == 0 and os.path.exists(e.caddyfile) and "caddy stop" not in e.calls and "edit it yourself" in e.out,
          "a Caddyfile it did not write is left alone, with a warning")

    print("== a Caddyfile from the first version of the script counts as its own")
    e = Env()
    os.makedirs(os.path.dirname(e.caddyfile))
    with open(e.caddyfile, "w") as f:
        f.write("# Managed by install-pasclaw.sh\nold.example.com {\n  reverse_proxy 127.0.0.1:8088\n}\n")
    rc = e.run("--domain", "agent.example.com")
    baks = [n for n in os.listdir(os.path.dirname(e.caddyfile)) if n.startswith("Caddyfile.bak.")]
    check(rc == 0 and not baks, "replaced without a backup")

    print("%d failed" % len(FAILS))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
