#!/usr/bin/env python3
"""The web UI's update, end to end on Linux: GET/POST /v1/update and POST
/v1/update/restart on a real gateway, against a fake GitHub API.

The "new release" is this very binary with a marker appended (an ELF runs
with trailing bytes), so the restart can be seen to run the new file.
Checked:
  - GET /v1/update says what there is: the version running, the latest
    release, that it is newer, the platform's tarball, and that this
    PasClaw can install it;
  - restart before an install is refused (409);
  - POST /v1/update replaces the binary on disk with the tarball's, byte
    for byte, and says a restart is next; the running gateway still
    answers, as the old binary;
  - POST /v1/update/restart answers 202, then the gateway comes back in
    the same process (same pid, never exited) running the new file;
  - in a container (PASCLAW_IN_CONTAINER=1) GET says why it cannot
    install, naming the image, and POST refuses with 409, binary untouched.

usage: update_gateway_e2e.py <pasclaw-binary>
"""
import http.client
import io
import json
import os
import platform
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import hashlib
import http.server

STATE = {"release": None, "files": {}}
LOGS = []


def fail(msg):
    print("FAIL: " + msg)
    for log in LOGS:
        if os.path.exists(log):
            print("---- %s (tail) ----" % os.path.basename(log))
            print("".join(open(log, errors="replace").readlines()[-25:]))
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path == "/repos/FMXExpress/PasClaw/releases/latest":
            body, ctype = json.dumps(STATE["release"]).encode(), "application/json"
        elif self.path.startswith("/dl/") and self.path[4:] in STATE["files"]:
            body, ctype = STATE["files"][self.path[4:]], "application/octet-stream"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    arch = {"x86_64": "x86_64", "amd64": "x86_64",
            "aarch64": "aarch64", "arm64": "aarch64"}.get(platform.machine().lower())
    if arch is None or not sys.platform.startswith("linux"):
        print("update_gateway_e2e: skipped (Linux x86_64/aarch64 only)")
        return
    src = os.path.abspath(sys.argv[1])
    work = tempfile.mkdtemp(prefix="pasclaw-update-gw-")
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    api = "http://127.0.0.1:%d" % srv.server_address[1]

    marker = b"\n#pasclaw-update-gateway-e2e-v99\n"
    new_bin = open(src, "rb").read() + marker
    name = "pasclaw-99.0.0-linux-%s.tar.gz" % arch
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        info = tarfile.TarInfo("pasclaw-99.0.0-linux-%s/pasclaw" % arch)
        info.size = len(new_bin)
        info.mode = 0o755
        t.addfile(info, io.BytesIO(new_bin))
    tgz = buf.getvalue()
    STATE["files"] = {name: tgz}
    STATE["release"] = {"tag_name": "v99.0.0", "html_url": "https://example.invalid/v99.0.0",
                        "assets": [{"name": "PasClaw-99.0.0-x64-setup.zip", "size": 1,
                                    "browser_download_url": api + "/dl/none"},
                                   {"name": name, "size": len(tgz), "browser_download_url": api + "/dl/" + name,
                                    "digest": "sha256:" + hashlib.sha256(tgz).hexdigest()}]}

    procs = []

    def start(tag, extra_env):
        home = os.path.join(work, tag)
        bindir = os.path.join(home, "bin")
        os.makedirs(bindir)
        target = os.path.join(bindir, "pasclaw")
        shutil.copy2(src, target)
        port = free_port()
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"providers": [{"name": "f", "kind": "openai", "api_base": "http://127.0.0.1:9/v1",
                                      "api_key": "k", "model": "m"}],
                       "default_provider": "f", "default_model": "m",
                       "gateway": {"port": port, "bind_addr": "127.0.0.1"}}, f)
        env = {k: v for k, v in os.environ.items()
               if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy",
                                    "pasclaw_gateway_token", "pasclaw_in_container")}
        env.update(PASCLAW_HOME=home, HOME=home, TMPDIR=os.path.join(home, "tmp"),
                   PASCLAW_UPDATE_API=api, NO_COLOR="1")
        env.update(extra_env)
        os.makedirs(env["TMPDIR"])
        log = os.path.join(home, "gateway.log")
        LOGS.append(log)
        p = subprocess.Popen([target, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
                             cwd=home, env=env, stdout=open(log, "w"), stderr=subprocess.STDOUT)
        procs.append(p)
        return p, port, target, log

    def req(port, method, path, timeout=60):
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        c.request(method, path, body=b"" if method == "POST" else None,
                  headers={"Content-Type": "application/json"} if method == "POST" else {})
        r = c.getresponse()
        raw = r.read().decode("utf-8", "replace")
        c.close()
        try:
            return r.status, json.loads(raw)
        except ValueError:
            return r.status, raw

    def up(port, secs=20):
        t0 = time.time()
        while time.time() - t0 < secs:
            try:
                if req(port, "GET", "/v1/health", timeout=2)[0] == 200:
                    return True
            except OSError:
                pass
            time.sleep(0.1)
        return False

    try:
        gw, port, target, log = start("host", {})
        if not up(port):
            fail("the gateway did not come up")
        st, j = req(port, "GET", "/v1/update")
        if st != 200 or j.get("latest") != "v99.0.0" or j.get("available") is not True \
                or j.get("asset") != name or j.get("can_install") is not True \
                or j.get("can_restart") is not True or not j.get("current"):
            fail("GET /v1/update: %d %s" % (st, j))
        ok("GET /v1/update: %s running, v99.0.0 out, %s, installable here" % (j["current"], name))

        st, j = req(port, "POST", "/v1/update/restart")
        if st != 409:
            fail("restart before an install should be 409, got %d %s" % (st, j))
        ok("a restart before an install is refused")

        st, j = req(port, "POST", "/v1/update")
        if st != 200 or j.get("ok") is not True or j.get("restart") is not True or j.get("checked") is not True:
            fail("POST /v1/update: %d %s" % (st, j))
        if open(target, "rb").read() != new_bin:
            fail("the binary on disk is not the release's")
        if req(port, "GET", "/v1/health")[0] != 200:
            fail("the gateway stopped answering after the install")
        ok("POST /v1/update: the binary replaced byte for byte, sha256 checked, a restart next; still answering")

        pid = gw.pid
        st, j = req(port, "POST", "/v1/update/restart")
        if st != 202 or j.get("restarting") is not True:
            fail("POST /v1/update/restart: %d %s" % (st, j))
        t0 = time.time()
        while time.time() - t0 < 20 and open(log, errors="replace").read().count("Gateway up.") < 2:
            time.sleep(0.2)
        if open(log, errors="replace").read().count("Gateway up.") < 2:
            fail("the gateway did not start again")
        if not up(port):
            fail("the restarted gateway does not answer")
        if gw.poll() is not None:
            fail("the process exited (code %s): a restart should keep it" % gw.returncode)
        exe = open("/proc/%d/exe" % pid, "rb").read()
        if not exe.endswith(marker):
            fail("the process does not run the new binary")
        ok("POST /v1/update/restart: back in the same process (pid %d), running the new binary" % pid)

        gw2, port2, target2, _ = start("container", {"PASCLAW_IN_CONTAINER": "1"})
        if not up(port2):
            fail("the container gateway did not come up")
        st, j = req(port2, "GET", "/v1/update")
        if st != 200 or j.get("available") is not True or j.get("can_install") is not False \
                or "container" not in j.get("blocker", "") or "docker pull" not in j.get("blocker", ""):
            fail("GET /v1/update in a container: %d %s" % (st, j))
        st2, j2 = req(port2, "POST", "/v1/update")
        if st2 != 409 or "container" not in str(j2.get("error", "")) or open(target2, "rb").read() != open(src, "rb").read():
            fail("POST /v1/update in a container: %d %s" % (st2, j2))
        ok("in a container: shown, not installable (%s...), and POST refuses" % j["blocker"][:60])
    finally:
        for p in procs:
            p.terminate()
            try:
                p.wait(10)
            except subprocess.TimeoutExpired:
                p.kill()
        srv.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    print("update gateway e2e: OK")


if __name__ == "__main__":
    main()
