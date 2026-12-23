#!/usr/bin/env python3
"""A turn its client stopped asks nobody anything (against the real gateway).

A desktop client stops a turn by closing its chat stream: the Stop button,
or Esc pressed twice. The gateway already refused the next tool once the
stream was gone, but a tool that needs a person's say-so went on to ask for
it: the question went up on every desktop (Needs you, a notification) for a
turn nobody was running any more, and stayed until it timed out. Allowed in
that time, the tool ran with nobody there.

Against the real binary on free ports, with a fake OpenAI-compatible
provider whose model calls write_file with the path the user names, an
"ask" rule for write_file, and a desktop on the event feed. Checked:

  - a turn left alone is asked about, and allowed it writes the file (the
    feed and the rule work, so the checks below mean something);
  - a stream closed as the tool call is announced -- the stop landing
    between the announcement and the question, which is where a client
    that was told to stop earlier acts on it (it lets go of the stream at
    its next byte, and the announcement is that byte): no question goes
    up at all, nothing is pending, and the file is never written -- also
    when the close arrives a round trip (120 ms) after the announcement;
  - a stream closed while the question is up: the question is withdrawn
    without waiting out the timeout, and the file is never written;
  - a stream closed before the model has answered: no question at all.

usage: stop_before_ask_e2e.py <pasclaw-binary>
"""
import http.client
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

LOG = None
DELAY = {"s": 0.0}      # how long the model takes to answer
EVENTS = []             # the desktop feed, as it arrives
LOCK = threading.Lock()


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    """"write <path>" -> write_file(path, content). After the tool result:
    a short answer."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        if last.get("role") == "tool":
            msg, fin = {"role": "assistant", "content": "done"}, "stop"
        else:
            text = last.get("content")
            if isinstance(text, list):
                text = " ".join(p.get("text", "") for p in text if isinstance(p, dict))
            path = ((text or "").strip().splitlines() or [""])[0].partition(" ")[2]
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c1", "type": "function",
                "function": {"name": "write_file",
                             "arguments": json.dumps({"path": path, "content": "one\n"})}}]}
            fin = "tool_calls"
        time.sleep(DELAY["s"])
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            frames = [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}]
            out = ("".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n").encode()
            ctype = "text/event-stream"
        else:
            out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                              "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                              "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
            ctype = "application/json"
        try:
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except OSError:
            pass

    def log_message(self, *a):
        pass


def main():
    global LOG
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-stop-before-ask-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai",
                                  "api_base": "http://127.0.0.1:%d/v1" % pport,
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "sandbox": {"workspace": ws},
                   "permissions": [{"tool": "write_file", "effect": "ask"}],
                   # long: an abandoned question must go because its turn
                   # was stopped, not because the clock ran out
                   "permissions_ask_timeout_sec": 40,
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
    LOG = os.path.join(home, "gateway.log")
    base = "http://127.0.0.1:%d" % gport
    log = open(LOG, "a")
    proc = subprocess.Popen(
        [binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
        env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)

    def api(method, path, body=None):
        req = urllib.request.Request(base + path, method=method,
                                     data=None if body is None else json.dumps(body).encode())
        req.add_header("Content-Type", "application/json")
        try:
            r = urllib.request.urlopen(req, timeout=30)
            return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            text = e.read().decode("utf-8", "replace")
            try:
                return e.code, json.loads(text)
            except ValueError:
                return e.code, {"raw": text}

    def written(name):
        return os.path.exists(os.path.join(ws, name))

    def feed():
        # a desktop: not passive, so the gateway has somebody to ask
        with urllib.request.urlopen(base + "/v1/desktop/events", timeout=300) as r:
            for raw in r:
                line = raw.decode("utf-8", "replace").strip()
                if line.startswith("data:"):
                    try:
                        ev = json.loads(line[5:].strip())
                    except ValueError:
                        continue
                    with LOCK:
                        EVENTS.append(ev)

    def events(kind, since):
        with LOCK:
            return [e for e in EVENTS[since:] if e.get("type") == kind]

    def mark():
        with LOCK:
            return len(EVENTS)

    def wait_for(pred, secs):
        t0 = time.time()
        while time.time() - t0 < secs:
            v = pred()
            if v:
                return v
            time.sleep(0.05)
        return pred()

    def pending():
        return api("GET", "/v1/permissions")[1].get("pending", [])

    def turn(prompt, stop_at=None, timeout=60, linger=0.0):
        """A streamed turn as a desktop client sends it (asks go to the
        feed, not into the stream). stop_at: 'call' closes the stream on
        the tool call's line, 'connected' on the first line, a number
        after that many seconds; linger: how long after that line the
        close takes to happen. Returns the lines read."""
        conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=timeout)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"model": "m", "stream": True,
                                 "messages": [{"role": "user", "content": prompt}]}),
                     {"Content-Type": "application/json"})
        resp = conn.getresponse()
        lines = []
        if isinstance(stop_at, (int, float)):
            threading.Timer(stop_at, lambda: conn.sock and conn.sock.shutdown(socket.SHUT_RDWR)).start()
        try:
            while True:
                line = resp.readline()
                if not line:
                    break
                line = line.decode("utf-8", "replace").rstrip("\r\n")
                lines.append(line)
                if stop_at == "connected" and line.startswith(": connected"):
                    break
                if stop_at == "call" and line.startswith(": pasclaw-tool ") and '"t":"call"' in line.replace(" ", ""):
                    break
                if line == "data: [DONE]":
                    break
        except OSError:
            pass
        if linger:
            time.sleep(linger)
        conn.close()
        return lines

    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")
        threading.Thread(target=feed, daemon=True).start()
        if not wait_for(lambda: events("hello", 0), 8):
            fail("the desktop feed never said hello")

        # ---- the ordinary case: asked, allowed, written ----
        m = mark()
        done = {}
        t = threading.Thread(target=lambda: done.setdefault("lines", turn("write a.txt")), daemon=True)
        t.start()
        asked = wait_for(lambda: events("permission_request", m), 10)
        if not asked:
            fail("a write with an ask rule was not asked about on the desktop feed")
        ask = asked[0].get("ask") or {}
        st, j = api("POST", "/v1/permissions/" + ask.get("id", ""), {"answer": "allow"})
        if st != 200:
            fail("answering the ask: %d %r" % (st, j))
        t.join(20)
        if not written("a.txt"):
            fail("allowed, the write should have run")
        print("  ok: a turn left alone is asked about on the desktop feed; allowed, it writes")

        # ---- stopped as the call is announced ----
        m = mark()
        lines = turn("write b.txt", stop_at="call")
        if not any(l.startswith(": pasclaw-tool ") for l in lines):
            fail("the stream never announced the tool call: %r" % lines[-5:])
        t0 = time.time()
        gone = wait_for(lambda: not pending(), 5)
        if not gone:
            fail("stopped at the tool call: the question is still up %.1f s after the client "
                 "stopped the turn: %r" % (time.time() - t0, pending()))
        time.sleep(1.5)
        asked = events("permission_request", m)
        if asked:
            fail("stopped at the tool call: the question went up anyway (shown, then taken "
                 "back, is still shown): %r" % asked[0])
        if written("b.txt"):
            fail("stopped at the tool call: the file was written with nobody there")
        print("  ok: stopped as the call is announced: no question went up, nothing pending, "
              "nothing written")

        # ---- the same, with the close a round trip behind the announcement ----
        # (a client on another machine: the gateway's look at the stream, made
        # as soon as it has written the announcement, finds it still open)
        m = mark()
        turn("write b2.txt", stop_at="call", linger=0.12)
        time.sleep(1.5)
        asked = events("permission_request", m)
        if asked:
            fail("stopped at the tool call, the close 120 ms behind it: the question went up "
                 "anyway (shown, then taken back, is still shown): %r" % asked[0])
        if pending():
            fail("stopped at the tool call, the close 120 ms behind it: still pending: %r" % pending())
        if written("b2.txt"):
            fail("stopped at the tool call, the close 120 ms behind it: the file was written")
        print("  ok: the same with the close 120 ms behind the announcement: no question went up")

        # ---- stopped while the question is up ----
        m = mark()
        done = {}
        conn_box = {}

        def held():
            conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=60)
            conn_box["c"] = conn
            conn.request("POST", "/v1/chat/completions",
                         json.dumps({"model": "m", "stream": True,
                                     "messages": [{"role": "user", "content": "write c.txt"}]}),
                         {"Content-Type": "application/json"})
            try:
                resp = conn.getresponse()
                while resp.readline():
                    pass
            except (OSError, http.client.HTTPException, AttributeError, ValueError):
                pass        # the socket was shut under the read: that is the test

        threading.Thread(target=held, daemon=True).start()
        asked = wait_for(lambda: events("permission_request", m), 10)
        if not asked:
            fail("the third turn was not asked about")
        aid = (asked[0].get("ask") or {}).get("id", "")
        t0 = time.time()
        try:
            conn_box["c"].sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        conn_box["c"].close()
        if not wait_for(lambda: [e for e in events("permission_resolved", m) if e.get("id") == aid], 6):
            fail("stopped on the question: it is still up %.1f s later (it would wait out the "
                 "whole timeout): %r" % (time.time() - t0, pending()))
        took = time.time() - t0
        if pending():
            fail("stopped on the question: still listed as pending: %r" % pending())
        time.sleep(1.0)
        if written("c.txt"):
            fail("stopped on the question: the file was written")
        print("  ok: stopped while the question is up: withdrawn in %.1f s, not at the timeout"
              % took)

        # ---- stopped before the model answered ----
        DELAY["s"] = 1.5
        m = mark()
        turn("write d.txt", stop_at="connected")
        time.sleep(3.5)
        DELAY["s"] = 0.0
        if events("permission_request", m) or pending():
            fail("stopped before the model answered: a question went up anyway: %r"
                 % events("permission_request", m))
        if written("d.txt"):
            fail("stopped before the model answered: the file was written")
        print("  ok: stopped before the model answered: no question at all")
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        log.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("stop_before_ask_e2e: all checks passed")


if __name__ == "__main__":
    main()
