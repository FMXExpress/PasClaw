#!/usr/bin/env python3
"""Session stats are written while a turn runs, not only when it ends.

A 35-minute build turn showed no tokens and no cost until it was over:
meta.stats was saved once, at the end of the turn. Now every model call
adds what it spent to the session file at once, and the end of the turn
adds only the rest.

Against the real binary, with a fake OpenAI-compatible provider this
script runs (11 input and 7 output tokens a call). Each turn is a tool
call and then an answer; when the answer is asked for, the fake reads the
session file -- the turn is still running then -- and the script checks
what it held. Checked:

  - `pasclaw agent -m ... --session S`, on a new session and on one with
    a turn behind it: the first call's tokens are in the file while the
    turn runs, and at the end every token, tool call and turn is counted
    exactly once;
  - a gateway turn on a named session (/v1/chat/completions with
    X-PasClaw-Session): the same, and no endpoint bucket gets them;
  - /v1/responses, whose counters go to its endpoint bucket: the named
    session's file is not touched while the turn runs, and the bucket
    gets the whole turn, once.

usage: running_stats_e2e.py <pasclaw-binary>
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

IN, OUT = 11, 7
LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-20:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def stats_in(path):
    """(input, output, tool_calls, turns) of a session file; None if absent."""
    if not os.path.exists(path):
        return None
    with open(path) as f:
        st = (json.load(f).get("meta") or {}).get("stats") or {}
    return (st.get("input_tokens", 0), st.get("output_tokens", 0),
            st.get("tool_calls", 0), st.get("turns", 0))


class Provider(http.server.BaseHTTPRequestHandler):
    """A turn is: a tool call, then (peeking at Provider.watch) an answer."""
    calls = 0
    watch = None      # session file to read when the answer is asked for
    seen = []         # what it held each time

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or []
        last = msgs[-1] if msgs else {}
        Provider.calls += 1
        if last.get("role") == "tool":
            Provider.seen.append(stats_in(Provider.watch) if Provider.watch else None)
            message, finish = {"role": "assistant", "content": "finished the step"}, "stop"
        else:
            message, finish = {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_%d" % Provider.calls, "type": "function",
                 "function": {"name": "write_file",
                              "arguments": json.dumps({"path": "n%d.txt" % Provider.calls,
                                                       "content": "x"})}}]}, "tool_calls"
        out = json.dumps({"id": "c1", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": finish, "message": message}],
                          "usage": {"prompt_tokens": IN, "completion_tokens": OUT}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def expect(got, want, what):
    if got != want:
        fail("%s:\n  got  %s\n  want %s" % (what, got, want))


class Home:
    def __init__(self, binary):
        global LOG
        self.binary = binary
        self.home = tempfile.mkdtemp(prefix="pasclaw-running-stats-e2e-")
        self.ws = os.path.join(self.home, "ws")
        os.makedirs(self.ws)
        self.sessions = os.path.join(self.home, "workspace", "sessions")
        pport = free_port()
        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        cfg = {"providers": [{"name": "fake", "kind": "openai",
                              "api_base": "http://127.0.0.1:%d/v1" % pport,
                              "api_key": "sk-test", "model": "m"}],
               "default_provider": "fake", "default_model": "m",
               "stats_collection_enabled": True,
               "sandbox": {"workspace": self.ws},
               "gateway": {"port": self.port, "bind_addr": "127.0.0.1"}}
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        self.env = dict(os.environ, PASCLAW_HOME=self.home)
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "w")
        self.proc = None

    def path(self, sid):
        return os.path.join(self.sessions, sid + ".json")

    def watch(self, sid):
        Provider.watch, Provider.seen = self.path(sid), []

    def cli_turn(self, text, sid):
        r = subprocess.run([self.binary, "agent", "-m", text, "--session", sid, "--quiet"],
                           env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=120)
        if r.returncode != 0 or "finished the step" not in r.stdout:
            fail("the CLI turn did not finish: %d %s %s" % (r.returncode, r.stdout[-300:], r.stderr[-300:]))

    def start_gateway(self):
        self.proc = subprocess.Popen([self.binary, "gateway", "--port", str(self.port),
                                      "--addr", "127.0.0.1"],
                                     env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
                                     stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("gateway never answered /v1/health")

    def post(self, path, body, sid):
        r = urllib.request.Request(self.base + path, data=json.dumps(body).encode(), method="POST")
        r.add_header("Content-Type", "application/json")
        r.add_header("X-PasClaw-Session", sid)
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            status, text = resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            status, text = e.code, e.read().decode("utf-8", "replace")
        if status != 200 or "finished the step" not in text:
            fail("%s did not answer: %d %s" % (path, status, text[:300]))

    def bucket_stats(self, prefix):
        out = [0, 0, 0, 0]
        if not os.path.isdir(self.sessions):
            return tuple(out)
        for n in os.listdir(self.sessions):
            if n.startswith(prefix) and n.endswith(".json"):
                st = stats_in(os.path.join(self.sessions, n))
                out = [a + b for a, b in zip(out, st)]
        return tuple(out)

    def close(self):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.log.close()
        self.httpd.shutdown()
        shutil.rmtree(self.home, ignore_errors=True)


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    h = Home(os.path.abspath(sys.argv[1]))
    try:
        # ---- the command line, a new session ----
        h.watch("cli1")
        h.cli_turn("write a note", "cli1")
        expect(Provider.seen, [(IN, OUT, 0, 0)],
               "cli1 while its turn ran (the first call's tokens, no turn counted yet)")
        expect(stats_in(h.path("cli1")), (2 * IN, 2 * OUT, 1, 1), "cli1 after its turn")
        # ---- ...and a second turn on it ----
        h.watch("cli1")
        h.cli_turn("another note", "cli1")
        expect(Provider.seen, [(3 * IN, 3 * OUT, 1, 1)], "cli1 while its second turn ran")
        expect(stats_in(h.path("cli1")), (4 * IN, 4 * OUT, 2, 2), "cli1 after two turns")
        print("  ok: pasclaw agent --session -- the file shows the turn's tokens while it runs, "
              "and each is counted once")

        h.start_gateway()
        # ---- a gateway turn on a named session ----
        h.watch("web1")
        h.post("/v1/chat/completions",
               {"model": "m", "messages": [{"role": "user", "content": "write a note"}]}, "web1")
        expect(Provider.seen, [(IN, OUT, 0, 0)], "web1 while its gateway turn ran")
        expect(stats_in(h.path("web1")), (2 * IN, 2 * OUT, 1, 1), "web1 after its turn")
        expect(h.bucket_stats("_gateway_v1_chat"), (0, 0, 0, 0),
               "the chat endpoint buckets (the turn is counted in its session)")
        print("  ok: a gateway turn on a named session -- written while it runs, counted once, "
              "and not in a bucket")

        # ---- /v1/responses: its counters go to the endpoint bucket ----
        h.watch("resp1")
        before = stats_in(h.path("resp1"))
        h.post("/v1/responses", {"model": "m", "input": "write a note"}, "resp1")
        expect(Provider.seen, [before], "resp1's file while a /v1/responses turn ran (untouched)")
        expect(h.bucket_stats("_gateway_v1_responses"), (2 * IN, 2 * OUT, 1, 1),
               "the /v1/responses bucket after the turn")
        print("  ok: /v1/responses -- the session file is left alone, the bucket gets the turn once")
        print("running_stats_e2e: OK")
    finally:
        h.close()


if __name__ == "__main__":
    main()
