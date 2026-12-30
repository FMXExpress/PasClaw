#!/usr/bin/env python3
"""A relay session: estimated tokens, and a history that only grows.

Two bugs one relay-driven build session showed:

  - Token stats stayed at 0 for the whole session. A relay worker may
    leave `usage` out (docs/providers-relay.md), and PasClaw was meant to
    estimate it then, but nothing did: the session file, the running
    totals and the web UI all read 0 after 64 tool calls.
  - The second turn rewrote message 0. The turn clock
    ("[current date/time: ...]") was appended to the outbound copy of the
    latest user message only, so on turn 2 it moved to the new message and
    message 0 went out without it. Every request after that differed from
    the one before at its first message, which defeats any provider's
    prefix cache across turns.

Against the real binary: a gateway whose default provider is the relay,
turns sent as `pasclaw agent --attach` sends them (/v1/chat/completions
with X-PasClaw-Session and session_context, so the gateway holds the
history), and a relay worker this script runs (an SSE poll, then a POST per
request) that never sends `usage`. Two turns on one named session; the
first makes a tool call. Checked:

  - after turn 1 the session file has nonzero input and output tokens;
  - every request of turn 2 starts with turn 1's first request's message 0,
    byte for byte, and that message still carries its clock;
  - turn 2's own user message carries a clock too;
  - the session file stores the clock with the message (`clock`), and the
    message text a person reads has none.

usage: relay_usage_history_e2e.py <pasclaw-binary>
"""
import http.client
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

LOG = None
CLOCK = "[current date/time: "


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


class Worker:
    """A relay worker with no token counter: it never sends `usage`."""

    def __init__(self, port):
        self.port = port
        self.requests = []          # every request body, in order
        self.stop = False
        self.ready = threading.Event()
        threading.Thread(target=self.run, daemon=True).start()

    def answer(self, req):
        msgs = req.get("messages") or []
        last = msgs[-1] if msgs else {}
        users = [m for m in msgs if m.get("role") == "user"]
        # A worker whose own backend failed: an error, no usage.
        if any("backend is down" in (m.get("content") or "") for m in users):
            return {"error": "upstream backend unreachable"}
        # Turn 1 (one user message, nothing done yet): one tool call.
        if len(users) == 1 and last.get("role") == "user":
            return {"content": "", "finish_reason": "tool_calls",
                    "tool_calls": [{"id": "call_1", "type": "function",
                                    "function": {"name": "write_file",
                                                 "arguments": json.dumps(
                                                     {"path": "note.txt",
                                                      "content": "hello from the relay"})}}]}
        return {"content": "finished the step", "finish_reason": "stop"}

    def respond(self, rid, body):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        data = json.dumps(body)
        c.request("POST", "/v1/relay/respond/" + rid, body=data,
                  headers={"Content-Type": "application/json"})
        r = c.getresponse()
        r.read()
        c.close()
        if r.status != 200:
            print("worker: respond %s -> %d" % (rid, r.status))

    def run(self):
        while not self.stop:
            try:
                c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
                c.request("GET", "/v1/relay/poll",
                          headers={"Accept": "text/event-stream",
                                   "X-Relay-Worker-Id": "e2e-worker",
                                   "X-Relay-Capabilities": "relay-model"})
                r = c.getresponse()
                if r.status != 200:
                    time.sleep(0.3)
                    continue
                self.ready.set()
                buf = ""
                while not self.stop:
                    line = r.fp.readline()
                    if not line:
                        break
                    line = line.decode("utf-8", "replace").rstrip("\r\n")
                    if line.startswith("data:"):
                        buf += line[5:].strip()
                    elif line == "" and buf:
                        try:
                            req = json.loads(buf)
                        except ValueError:
                            req = None
                        buf = ""
                        if req and req.get("id"):
                            self.requests.append(req)
                            self.respond(req["id"], self.answer(req))
            except Exception:
                time.sleep(0.3)


class Home:
    def __init__(self, binary):
        global LOG
        self.binary = binary
        self.home = tempfile.mkdtemp(prefix="pasclaw-relay-usage-e2e-")
        self.ws = os.path.join(self.home, "ws")
        os.makedirs(self.ws)
        self.sessions = os.path.join(self.home, "workspace", "sessions")
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        cfg = {"providers": [{"name": "relay", "kind": "relay", "api_base": "",
                              "api_key": "", "model": "relay-model"}],
               "default_provider": "relay", "default_model": "relay-model",
               "relay_wait_timeout_ms": 60000,
               "stats_collection_enabled": True,
               "sandbox": {"workspace": self.ws},
               "gateway": {"port": self.port, "bind_addr": "127.0.0.1"}}
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        self.env = dict(os.environ, PASCLAW_HOME=self.home)
        for k in ("PASCLAW_GATEWAY_TOKEN", "PASCLAW_RELAY_TOKEN"):
            self.env.pop(k, None)
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "w")
        self.proc = subprocess.Popen([self.binary, "gateway", "--port", str(self.port),
                                      "--addr", "127.0.0.1"],
                                     env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
                                     stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

    def path(self, sid):
        return os.path.join(self.sessions, sid + ".json")

    def turn_raw(self, text, sid):
        r = urllib.request.Request(self.base + "/v1/chat/completions",
                                   data=json.dumps({"model": "relay-model", "session_context": True,
                                                    "messages": [
                                       {"role": "user", "content": text}]}).encode(),
                                   method="POST")
        r.add_header("Content-Type", "application/json")
        r.add_header("X-PasClaw-Session", sid)
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace")

    def turn(self, text, sid):
        r = urllib.request.Request(self.base + "/v1/chat/completions",
                                   data=json.dumps({"model": "relay-model", "session_context": True,
                                                    "messages": [
                                       {"role": "user", "content": text}]}).encode(),
                                   method="POST")
        r.add_header("Content-Type", "application/json")
        r.add_header("X-PasClaw-Session", sid)
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            status, body = resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            status, body = e.code, e.read().decode("utf-8", "replace")
        if status != 200 or "finished the step" not in body:
            fail("the turn did not finish: %d %s" % (status, body[:300]))

    def close(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.log.close()
        shutil.rmtree(self.home, ignore_errors=True)


def stats_in(path):
    with open(path) as f:
        st = (json.load(f).get("meta") or {}).get("stats") or {}
    return st.get("input_tokens", 0), st.get("output_tokens", 0)


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    h = Home(os.path.abspath(sys.argv[1]))
    w = Worker(h.port)
    try:
        if not w.ready.wait(20):
            fail("the relay worker never connected")
        sid = "relay1"

        # ---- turn 1: a tool call, then the answer ----
        h.turn("write a note", sid)
        t1 = list(w.requests)
        if len(t1) < 2:
            fail("turn 1 made %d relay requests, expected a tool round and an answer" % len(t1))
        inp, out = stats_in(h.path(sid))
        if inp <= 0 or out <= 0:
            fail("after a relay turn whose worker sent no usage the session has "
                 "input_tokens=%d output_tokens=%d (want both > 0: estimated)" % (inp, out))
        print("  ok: a relay worker without usage still leaves estimated tokens "
              "(%d in, %d out) in the session" % (inp, out))

        m0 = json.dumps(t1[0]["messages"][0], sort_keys=True)
        if CLOCK not in t1[0]["messages"][0].get("content", ""):
            fail("turn 1's first request carries no clock on its user message")

        # ---- turn 2 on the same session ----
        h.turn("and another", sid)
        t2 = w.requests[len(t1):]
        if not t2:
            fail("turn 2 reached no worker")
        for i, req in enumerate(t2):
            got = json.dumps(req["messages"][0], sort_keys=True)
            if got != m0:
                fail("turn 2 request %d rewrote message 0:\n  turn 1: %s\n  turn 2: %s"
                     % (i + 1, m0[-160:], got[-160:]))
        print("  ok: every request of turn 2 sends message 0 exactly as turn 1 did, "
              "clock included")
        users = [m for m in t2[0]["messages"] if m.get("role") == "user"]
        if len(users) != 2 or CLOCK not in users[-1].get("content", ""):
            fail("turn 2's own user message went out without a clock: %r" %
                 [u.get("content", "")[-80:] for u in users])
        print("  ok: turn 2's user message carries its own clock")

        with open(h.path(sid)) as f:
            sess = json.load(f)
        msgs = sess.get("messages") or []
        stored = [m for m in msgs if m.get("role") == "user"]
        if len(stored) != 2 or not all(m.get("clock") for m in stored):
            fail("the session file does not keep each user message's clock: %r" %
                 [(m.get("content", "")[:30], m.get("clock")) for m in stored])
        if any(CLOCK in m.get("content", "") for m in stored):
            fail("a stored user message's text carries the clock")
        print("  ok: the session keeps each message's clock beside its text, not in it")

        # ---- a worker error is no inference: no estimated tokens ----
        n0 = len(w.requests)
        h.turn_raw("the backend is down", "relay2")
        if len(w.requests) == n0:
            fail("the failing turn reached no worker")
        inp, out = (0, 0)
        if os.path.exists(h.path("relay2")):
            inp, out = stats_in(h.path("relay2"))
        if inp or out:
            fail("a relay reply that was an error (no usage) recorded "
                 "input_tokens=%d output_tokens=%d (want 0: no inference ran)" % (inp, out))
        print("  ok: a worker's error reply records no estimated tokens")
        print("relay_usage_history_e2e: OK")
    finally:
        w.stop = True
        h.close()


if __name__ == "__main__":
    main()
