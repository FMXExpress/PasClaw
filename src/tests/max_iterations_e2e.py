#!/usr/bin/env python3
"""max_iterations: the step limit of a turn, from config, changed live.

The gateway's step limit could only be set with `pasclaw serve --max-iter`;
`pasclaw gateway` had no way at all, and the notice a capped turn ends with
told people to raise "max_iterations in config", a key that did not exist.

Against the real binary (`pasclaw gateway`) with a fake OpenAI-compatible
provider this script runs, which asks for read_file on every call that lets
it and writes a summary when tools are switched off. A turn therefore makes
exactly limit + 1 provider calls, and the reply names the limit. Checked:

  - max_iterations in config.json is the limit at start;
  - PUT /v1/config with another value: the answer lists max_iterations
    under applied_now (not after_restart) and its note does not ask for a
    restart; the very next turn runs with the new limit;
  - setting it back to 0 returns to the gateway's default of 25;
  - a value out of range, text, a fraction: 400, and nothing is saved;
  - the notice says how to raise it in words that are true;
  - `pasclaw gateway --max-iter N` wins over the key, and a later save
    does not replace it while that process runs;
  - `pasclaw agent -m`: --max-iterations, then the key, then its own 8.

usage: max_iterations_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

SUMMARY = "Finished: read notes.txt. Unfinished: the rest. Next: carry on."
LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Provider(http.server.BaseHTTPRequestHandler):
    seen = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with Provider.lock:
            Provider.seen.append(body)
            n = len(Provider.seen)
        if body.get("tool_choice") == "none":
            msg, fin = {"role": "assistant", "content": SUMMARY}, "stop"
        else:
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call%d" % n, "type": "function",
                "function": {"name": "read_file",
                             "arguments": json.dumps({"path": "notes.txt"})}}]}
            fin = "tool_calls"
        out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


class Gateway:
    def __init__(self, binary, pport, extra_cfg=None, flags=None):
        global LOG
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-max-iterations-e2e-"))
        ws = os.path.join(self.home, "ws")
        os.makedirs(ws)
        with open(os.path.join(ws, "notes.txt"), "w") as f:
            f.write("the notes\n")
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        cfg = {
            "providers": [{"name": "fake", "kind": "openai",
                           "api_base": "http://127.0.0.1:%d/v1" % pport,
                           "api_key": "sk-test", "model": "m"}],
            "default_provider": "fake", "default_model": "m",
            "sandbox": {"workspace": ws},
            "gateway": {"port": self.port, "bind_addr": "127.0.0.1"},
        }
        cfg.update(extra_cfg or {})
        self.cfg_path = os.path.join(self.home, "config.json")
        with open(self.cfg_path, "w") as f:
            json.dump(cfg, f)
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "w")
        self.proc = subprocess.Popen(
            [binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1", "--no-mcp"]
            + (flags or []),
            env=dict(os.environ, PASCLAW_HOME=self.home), cwd=self.home,
            stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        self.stop()
        fail("gateway never answered /v1/health")

    def http(self, method, path, body=None, raw=None):
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        r = urllib.request.Request(self.base + path, data=data, method=method)
        r.add_header("Content-Type", "application/json")
        try:
            resp = urllib.request.urlopen(r, timeout=180)
            return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace")

    def saved(self):
        with open(self.cfg_path) as f:
            return json.load(f)

    def turn(self):
        """Run one capped turn: (provider calls it made, the reply)."""
        with Provider.lock:
            n = len(Provider.seen)
        status, text = self.http("POST", "/v1/chat/completions",
                                 {"messages": [{"role": "user", "content": "do the work"}]})
        if status != 200:
            fail("a turn answered HTTP %d: %s" % (status, text[:300]))
        with Provider.lock:
            made = len(Provider.seen) - n
        return made, json.loads(text)["choices"][0]["message"]["content"]

    def expect_limit(self, limit, what):
        made, content = self.turn()
        if made != limit + 1:
            fail("%s: want %d provider calls (%d steps and the wrap-up), got %d"
                 % (what, limit + 1, limit, made))
        if "[stopped at the %d-step limit" % limit not in content:
            fail("%s: the reply should name the %d-step limit: %r" % (what, limit, content[-300:]))
        return content

    def put(self, change):
        c = self.saved()
        c.update(change)
        status, text = self.http("PUT", "/v1/config", c)
        return status, (json.loads(text) if text.strip().startswith("{") else {"raw": text})

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(5)
        self.log.close()
        shutil.rmtree(self.home, ignore_errors=True)


def agent_calls(binary, pport, extra_cfg, flags):
    """The steps one `pasclaw agent -m` turn takes under this config and these
    flags: the provider calls it makes with tools on."""
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-max-iterations-agent-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "notes.txt"), "w") as f:
        f.write("the notes\n")
    cfg = {"providers": [{"name": "fake", "kind": "openai",
                          "api_base": "http://127.0.0.1:%d/v1" % pport,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "sandbox": {"workspace": ws}}
    cfg.update(extra_cfg)
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    with Provider.lock:
        n = len(Provider.seen)
    try:
        r = subprocess.run([binary, "agent", "-m", "do the work", "--quiet", "--no-mcp"] + flags,
                           env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    # The steps only: calls that may use tools. After the turn the CLI makes
    # calls of its own with tools off (the wrap-up, and its skill distiller).
    with Provider.lock:
        made = len([b for b in Provider.seen[n:] if b.get("tools") and b.get("tool_choice") != "none"])
    return made, r.stdout + r.stderr


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()

    gw = Gateway(binary, pport, {"max_iterations": 2})
    try:
        # ---- the key is the limit at start ----
        content = gw.expect_limit(2, "max_iterations 2 in config.json")
        for word in ("Steps per turn in Settings", "max_iterations", "--max-iter"):
            if word not in content:
                fail("the notice should say how to raise the limit (%r): %r" % (word, content[-300:]))
        if "pasclaw serve" in content:
            fail("the notice still ties --max-iter to `pasclaw serve`: %r" % content[-300:])
        print("  ok: max_iterations in config.json is the step limit at start, and the "
              "notice names Settings, the key and the flag")

        # ---- a save changes it for the next turn, no restart ----
        pid = gw.proc.pid
        status, j = gw.put({"max_iterations": 4})
        if status != 200 or not j.get("saved"):
            fail("PUT max_iterations 4: %d %r" % (status, j))
        if "max_iterations" not in (j.get("applied_now") or []):
            fail("the save should list max_iterations as applied now: %r" % j)
        if "max_iterations" in (j.get("after_restart") or []):
            fail("max_iterations is listed as waiting for a restart: %r" % j)
        note = j.get("note", "")
        if "max_iterations" not in note or "restart" in note.lower():
            fail("the save note should say it applied now, without a restart: %r" % note)
        gw.expect_limit(4, "after PUT max_iterations 4")
        if gw.proc.poll() is not None or gw.proc.pid != pid:
            fail("the gateway restarted")
        if gw.saved().get("max_iterations") != 4:
            fail("config.json does not hold the saved limit: %r" % gw.saved().get("max_iterations"))
        print("  ok: PUT /v1/config changes the limit for the next turn with no restart, "
              "and says applied now")

        # ---- bad values: 400, nothing saved, nothing changed ----
        for bad, shown in ((1001, "1001"), (-1, "-1"), (5000, "5000"), ("12", '"12"'),
                           (2.5, "2.5"), (True, "true"), (None, "null")):
            status, j = gw.put({"max_iterations": bad})
            if status != 400:
                fail("PUT max_iterations %s should be a 400, got %d %r" % (shown, status, j))
            if "max_iterations" not in json.dumps(j):
                fail("the 400 for %s does not name the key: %r" % (shown, j))
            if gw.saved().get("max_iterations") != 4:
                fail("a refused value (%s) was saved: %r" % (shown, gw.saved().get("max_iterations")))
        gw.expect_limit(4, "after the refused saves")
        print("  ok: out of range, text, a fraction, a boolean and null are each a 400; "
              "nothing is saved and the limit stays")

        # ---- the ends of the range are accepted; 0 is the default again ----
        status, j = gw.put({"max_iterations": 1})
        if status != 200:
            fail("PUT max_iterations 1: %d %r" % (status, j))
        gw.expect_limit(1, "after PUT max_iterations 1")
        status, j = gw.put({"max_iterations": 1000})
        if status != 200:
            fail("PUT max_iterations 1000 (the ceiling): %d %r" % (status, j))
        status, j = gw.put({"max_iterations": 0})
        if status != 200 or "max_iterations" not in (j.get("applied_now") or []):
            fail("PUT max_iterations 0: %d %r" % (status, j))
        if "max_iterations" in gw.saved():
            fail("0 should leave the key out of config.json: %r" % gw.saved().get("max_iterations"))
        gw.expect_limit(25, "after PUT max_iterations 0")
        print("  ok: 1 and 1000 are accepted; 0 goes back to the gateway's default of 25")
    finally:
        gw.stop()

    # ---- no key at all: the default ----
    gw = Gateway(binary, pport)
    try:
        gw.expect_limit(25, "no max_iterations and no flag")
        print("  ok: with no key and no flag the gateway's limit is 25")
    finally:
        gw.stop()

    # ---- `pasclaw gateway --max-iter` wins over the key, and over a save ----
    gw = Gateway(binary, pport, {"max_iterations": 2}, ["--max-iter", "3"])
    try:
        gw.expect_limit(3, "`gateway --max-iter 3` with max_iterations 2")
        status, j = gw.put({"max_iterations": 5})
        if status != 200:
            fail("PUT under --max-iter: %d %r" % (status, j))
        gw.expect_limit(3, "`gateway --max-iter 3` after a save of 5")
        if gw.saved().get("max_iterations") != 5:
            fail("the save under --max-iter was not written: %r" % gw.saved().get("max_iterations"))
        print("  ok: `pasclaw gateway --max-iter 3` wins over the key, and a save does not "
              "replace the flag while that process runs")
    finally:
        gw.stop()

    # ---- `pasclaw agent`: flag, then the key, then its own default of 8 ----
    try:
        for cfg, flags, limit, what in (
                ({}, [], 8, "no key, no flag: the agent's own 8"),
                ({"max_iterations": 3}, [], 3, "max_iterations 3"),
                ({"max_iterations": 3}, ["--max-iterations", "2"], 2, "--max-iterations 2 over the key"),
                ({"max_iterations": 3}, ["--max-iterations", "8"], 8,
                 "--max-iterations 8, the default spelled out, over the key")):
            made, out = agent_calls(binary, pport, cfg, flags)
            if made != limit:
                fail("pasclaw agent, %s: want %d steps, got %d\n%s"
                     % (what, limit, made, out[-400:]))
            if "[stopped at the %d-step limit" % limit not in out:
                fail("pasclaw agent, %s: the notice should name %d steps: %r" % (what, limit, out[-400:]))
            if "max_iterations" not in out or "--max-iterations" not in out:
                fail("pasclaw agent's notice should name the flag and the key: %r" % out[-400:])
        print("  ok: `pasclaw agent` takes --max-iterations, then max_iterations, then its own 8")
    finally:
        httpd.shutdown()
    print("max_iterations e2e: all checks passed")


if __name__ == "__main__":
    main()
