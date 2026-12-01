"""The gateway runs the nightly maintenance pass on its own.

A real `pasclaw gateway` on a fresh home with no cron entries:
  - maintenance.at "00:00" (always past): the pass runs at the first tick,
    today's report lands in workspace/memory/maintenance/, the day is
    stamped in workspace/cron/maintain.last, and the log says so;
  - restarted the same day: no second pass;
  - maintenance.auto false: no pass;
  - started with --no-tools: the pass still runs;
  - started with --profile: the pass runs with the profile's settings
    (a keep_superseded_days only the profile sets shows in the report).

usage: maintain_auto_e2e.py <pasclaw binary>
"""
import datetime, json, os, socket, subprocess, sys, tempfile, time

BIN = os.path.abspath(sys.argv[1])


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def gateway(home, seconds, extra=()):
    """Run the gateway for a few seconds; return its log."""
    port = free_port()
    cfg = json.load(open(os.path.join(home, "config.json")))
    cfg["gateway"] = {"port": port, "bind_addr": "127.0.0.1"}
    json.dump(cfg, open(os.path.join(home, "config.json"), "w"))
    env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="")
    p = subprocess.Popen([BIN, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp", *extra],
                         cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    time.sleep(seconds)
    p.terminate()
    out = p.communicate(timeout=20)[0].decode("utf-8", "replace")
    return out


def home_with(maintenance):
    home = tempfile.mkdtemp(prefix="pasclaw-maintain-auto-")
    os.makedirs(os.path.join(home, "workspace", "memory"))
    json.dump({"maintenance": maintenance}, open(os.path.join(home, "config.json"), "w"))
    return home


def check(cond, what):
    print(("  ok: " if cond else "FAIL: ") + what)
    if not cond:
        sys.exit(1)


today = datetime.date.today().isoformat()

home = home_with({"at": "00:00"})
report = os.path.join(home, "workspace", "memory", "maintenance", today + ".md")
log = gateway(home, 4)
check(os.path.isfile(report), "a gateway with no cron entries ran the nightly pass (today's report)")
check("maintain: nightly pass for workspace" in log, "and logged it")
stamp = os.path.join(home, "workspace", "cron", "maintain.last")
check(os.path.isfile(stamp) and open(stamp).read().strip() == today, "the day is stamped")

os.remove(report)
log = gateway(home, 3)
check(not os.path.exists(report), "restarted the same day: no second pass")
check("already had its pass today" in log, "and the log says why")

home = home_with({"at": "00:00", "auto": False})
gateway(home, 3)
check(not os.path.isdir(os.path.join(home, "workspace", "memory", "maintenance")),
      "maintenance.auto false: no pass")
home = home_with({"at": "00:00"})
report = os.path.join(home, "workspace", "memory", "maintenance", today + ".md")
gateway(home, 4, ["--no-tools"])
check(os.path.isfile(report), "a gateway started with --no-tools still runs the pass")

home = home_with({"at": "00:00"})
os.makedirs(os.path.join(home, "profiles"))
json.dump({"maintenance": {"keep_superseded_days": 7}}, open(os.path.join(home, "profiles", "keep7.json"), "w"))
report = os.path.join(home, "workspace", "memory", "maintenance", today + ".md")
gateway(home, 4, ["--profile", "keep7"])
check(os.path.isfile(report) and "superseded for more than 7 days" in open(report).read(),
      "a gateway started with --profile runs the pass with the profile's settings")
print("PASS")
