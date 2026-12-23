#!/usr/bin/env python3
"""A turn that ends because its client went away says so.

A streamed /v1/chat/completions turn whose client closes the connection is
stopped by the gateway: the next tool is refused ("client gone -- <tool> not
run") and the round after that ends the turn. The turn then ended with the
model's last response still asking for tools, which is also how a turn that
ran out of steps looks, so the log said

    chat/completions: tool loop hit MaxIterations=25 (1 pending tool call(s) ...

for a turn that had used two or three of its 25 steps, and the stream's
last frame carried finish_reason "length".

Against the real binary (`pasclaw gateway`) with a fake OpenAI-compatible
provider this script runs, which asks for read_file on every call that lets
it. Checked:

  - a client that closes after the first tool result: the log says the
    client disconnected, does not name the step limit, and the turn stopped
    well short of it; the session keeps what ran;
  - a turn that really runs out of steps (the same provider, a client that
    stays): the log names the limit as before, the reply carries the
    step-limit notice and finish_reason is "length".

usage: client_gone_e2e.py <pasclaw-binary>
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
import urllib.request

LIMIT = 6
SUMMARY = "Finished: read notes.txt. Unfinished: the rest. Next: carry on."
LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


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
        # A model takes a moment; a client's close has arrived by the time
        # it answers, which is the order the refusal depends on.
        time.sleep(0.4)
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


def provider_calls():
    with Provider.lock:
        return len(Provider.seen)


def read_log():
    with open(LOG, errors="replace") as f:
        return f.read()


def wait_log(needle, start, what, secs=30):
    t0 = time.time()
    while time.time() - t0 < secs:
        text = read_log()[start:]
        if needle in text:
            return text
        time.sleep(0.1)
    fail("the log never said %r (%s)" % (needle, what))


def main():
    global LOG
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    psrv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=psrv.serve_forever, daemon=True).start()

    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-client-gone-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "notes.txt"), "w") as f:
        f.write("the notes\n")
    port = free_port()
    cfg = {
        "providers": [{"name": "fake", "kind": "openai",
                       "api_base": "http://127.0.0.1:%d/v1" % pport,
                       "api_key": "sk-test", "model": "m"}],
        "default_provider": "fake", "default_model": "m",
        "sandbox": {"workspace": ws},
        "gateway": {"port": port, "bind_addr": "127.0.0.1"},
        "max_iterations": LIMIT,
    }
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "gateway.log")
    log = open(LOG, "w")
    proc = subprocess.Popen(
        [binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
        env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    try:
        base = "http://127.0.0.1:%d" % port
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

        # ---- 1. the client goes away after the first tool result ----
        start = len(read_log())
        before = provider_calls()
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"stream": True,
                                 "messages": [{"role": "user", "content": "do the work"}]}),
                     {"Content-Type": "application/json",
                      "X-PasClaw-Session": "gone-chat"})
        resp = conn.getresponse()
        if resp.status != 200:
            fail("the streamed turn answered HTTP %d" % resp.status)
        seen = b""
        t0 = time.time()
        while b"the notes" not in seen:
            if time.time() - t0 > 30:
                fail("the stream never carried the first tool result: %r" % seen[-400:])
            chunk = resp.read1(4096)
            if not chunk:
                fail("the stream ended before the first tool result: %r" % seen[-400:])
            seen += chunk
        # Close hard, as a browser's aborted fetch or a killed client does.
        conn.sock.shutdown(socket.SHUT_RDWR)
        conn.close()

        text = wait_log("client disconnected", start,
                        "the end of a turn whose client went away")
        time.sleep(0.5)
        text = read_log()[start:]
        if "MaxIterations" in text or "step limit" in text:
            fail("a turn its client left was logged as a step-limit stop:\n" +
                 "\n".join(l for l in text.splitlines()
                           if "MaxIterations" in l or "step limit" in l))
        ok("the log says the client disconnected, and does not name the step limit")
        made = provider_calls() - before
        if made >= LIMIT:
            fail("the turn should have stopped short of its %d steps; the provider "
                 "was called %d times" % (LIMIT, made))
        ok("the turn stopped after %d of its %d steps, with no wrap-up call" % (made, LIMIT))

        with urllib.request.urlopen(base + "/v1/sessions/gone-chat?full=1", timeout=10) as r:
            sess = r.read().decode("utf-8", "replace")
        if "the notes" not in sess:
            fail("the session should keep the tool that ran: " + sess[:400])
        if "step limit" in sess or "-step limit" in sess:
            fail("the session should not name the step limit: " + sess[:600])
        ok("the session keeps what ran, with no word of a step limit")

        # ---- 2. a turn that really runs out of steps is as before ----
        start = len(read_log())
        before = provider_calls()
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"stream": True,
                                 "messages": [{"role": "user", "content": "do the work"}]}),
                     {"Content-Type": "application/json"})
        resp = conn.getresponse()
        body = resp.read().decode("utf-8", "replace")
        conn.close()
        made = provider_calls() - before
        if made != LIMIT + 1:
            fail("a capped turn: want %d provider calls (%d steps and the wrap-up), got %d"
                 % (LIMIT + 1, LIMIT, made))
        if "[stopped at the %d-step limit" % LIMIT not in body:
            fail("a capped turn's reply should name the %d-step limit: %r" % (LIMIT, body[-400:]))
        if '"finish_reason":"length"' not in body.replace(" ", ""):
            fail("a capped turn should end with finish_reason length: %r" % body[-400:])
        text = wait_log("tool loop hit MaxIterations=%d" % LIMIT, start, "a capped turn")
        if "client disconnected" in text:
            fail("a capped turn was logged as a client disconnect")
        ok("a turn that runs out of steps: the limit in the log, the notice, finish_reason length")

        # and not streamed: the same reply
        start = len(read_log())
        r = urllib.request.Request(base + "/v1/chat/completions",
                                   data=json.dumps({"messages": [{"role": "user", "content": "do the work"}]}).encode(),
                                   method="POST", headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(r, timeout=120) as resp:
            reply = json.loads(resp.read())
        ch = reply["choices"][0]
        if ch["finish_reason"] != "length" or \
           "[stopped at the %d-step limit" % LIMIT not in ch["message"]["content"]:
            fail("a capped turn, not streamed: %r" % ch)
        wait_log("tool loop hit MaxIterations=%d" % LIMIT, start, "a capped turn, not streamed")
        ok("and the same when it is not streamed")
        print("client_gone_e2e: all passed")
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        log.close()
        psrv.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
