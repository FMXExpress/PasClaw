#!/usr/bin/env python3
"""Relay worker streams: heartbeat, reconnect, and an answer after a drop.

Runs the real gateway with the relay provider. This script is the worker,
speaking the HTTP protocol directly so it can drop and reopen streams at
exact moments:

  1. an idle /v1/relay/poll stream gets a `: ping` comment within
     RelayHeartbeatMs (15 s), so a worker's read timeout never fires while
     it is busy answering slowly;
  2. the worker takes a request on stream A, opens stream B under the same
     worker id, then A closes: the worker must stay registered (B still
     receives new work) and its answer to the first request must reach the
     waiting chat;
  3. the worker takes a request on stream B, B closes and the gateway
     unregisters the worker (the request goes back to pending), and only
     then the worker POSTs its answer: the answer must be taken and reach
     the waiting chat, not be dropped as "unknown id (late?)".

usage: relay_reconnect_e2e.py <pasclaw-binary>
"""
import http.client
import json
import os
import queue
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

LOGS = []


def fail(msg):
    print("FAIL: " + msg)
    for path in LOGS:
        if os.path.exists(path):
            with open(path, errors="replace") as f:
                print("---- %s (tail) ----\n%s" % (os.path.basename(path),
                                                 "".join(f.readlines()[-30:])))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Stream:
    """One /v1/relay/poll connection; lines land in self.lines."""

    def __init__(self, port, token, worker_id):
        self.conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
        self.conn.request("GET", "/v1/relay/poll", headers={
            "Authorization": "Bearer " + token,
            "X-Relay-Worker-Id": worker_id,
            "X-Relay-Capabilities": "e2e-model",
            "Accept": "text/event-stream"})
        self.resp = self.conn.getresponse()
        if self.resp.status != 200:
            fail("poll answered HTTP %d" % self.resp.status)
        self.lines = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        try:
            while True:
                line = self.resp.readline()
                if not line:
                    break
                self.lines.put((time.time(), line.decode("utf-8", "replace").rstrip("\r\n")))
        except Exception:
            pass

    def next_matching(self, pred, timeout, what):
        end = time.time() + timeout
        while time.time() < end:
            try:
                _, line = self.lines.get(timeout=max(0.05, end - time.time()))
            except queue.Empty:
                break
            if pred(line):
                return line
        fail("timed out waiting for " + what)

    def next_request(self, what):
        line = self.next_matching(lambda l: l.startswith("data:"), 30, what)
        return json.loads(line[5:].strip())

    def close(self):
        try:
            self.resp.fp.raw._sock.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass


def wait_log(path, needle, timeout, what):
    end = time.time() + timeout
    while time.time() < end:
        with open(path, errors="replace") as f:
            if needle in f.read():
                return
        time.sleep(0.2)
    fail("timed out waiting for the gateway to log " + what)


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-relay-reconn-")
    procs = []
    try:
        ws = os.path.join(home, "ws")
        os.makedirs(ws)
        port = free_port()
        base = "http://127.0.0.1:%d" % port
        cfg = {
            "providers": [{"name": "relay", "kind": "relay", "api_base": "", "api_key": "",
                           "model": "e2e-model"}],
            "default_provider": "relay", "default_model": "e2e-model",
            "relay_wait_timeout_ms": 120000,
            "sandbox": {"workspace": ws},
            "gateway": {"port": port, "bind_addr": "127.0.0.1"},
        }
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(cfg, f)
        env = dict(os.environ, PASCLAW_HOME=home)
        for k in ("PASCLAW_GATEWAY_TOKEN", "PASCLAW_RELAY_TOKEN", "PASCLAW_GATEWAY_URL"):
            env.pop(k, None)
        glog = os.path.join(home, "gateway.log")
        LOGS.append(glog)
        gw = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"],
                              env=env, cwd=home, stdin=subprocess.DEVNULL,
                              stdout=open(glog, "w"), stderr=subprocess.STDOUT)
        procs.append(gw)
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")
        tok = json.loads(urllib.request.urlopen(base + "/v1/relay/worker-token").read())
        token = tok.get("token") or tok.get("worker_token") or list(tok.values())[0]

        results = {}

        def chat(key, prompt):
            body = json.dumps({"model": "e2e-model",
                               "messages": [{"role": "user", "content": prompt}]}).encode()
            r = urllib.request.Request(base + "/v1/chat/completions", data=body, method="POST")
            r.add_header("Content-Type", "application/json")
            try:
                results[key] = json.loads(urllib.request.urlopen(r, timeout=180).read())
            except Exception as e:
                results[key] = {"error": str(e)}

        def respond(req_id, text):
            body = json.dumps({"content": text, "finish_reason": "stop",
                               "usage": {"prompt_tokens": 5, "completion_tokens": 3}}).encode()
            r = urllib.request.Request(base + "/v1/relay/respond/" + req_id, data=body,
                                       method="POST")
            r.add_header("Content-Type", "application/json")
            r.add_header("Authorization", "Bearer " + token)
            urllib.request.urlopen(r, timeout=10).read()

        def reply_text(key, timeout):
            end = time.time() + timeout
            while key not in results and time.time() < end:
                time.sleep(0.1)
            if key not in results:
                fail("chat %s never finished" % key)
            got = results[key]
            try:
                return got["choices"][0]["message"]["content"]
            except Exception:
                fail("chat %s: unexpected reply %s" % (key, json.dumps(got)[:600]))

        # ---- 1. heartbeat on an idle stream ----
        a = Stream(port, token, "w")
        t0 = time.time()
        a.next_matching(lambda l: l.startswith(":"), 25, "a `: ping` heartbeat on an idle stream")
        print("  ok: idle stream got a heartbeat after %.1fs" % (time.time() - t0))

        # ---- 2. reconnect under the same id while answering ----
        threading.Thread(target=chat, args=("one", "first question"), daemon=True).start()
        req1 = a.next_request("the first request on stream A")
        b = Stream(port, token, "w")
        time.sleep(0.5)
        a.close()
        wait_log(glog, "closed a stream; 1 still open", 30,
                 "stream A closing while stream B stays open")
        st = json.loads(urllib.request.urlopen(base + "/v1/relay/status").read())
        if '"w"' not in json.dumps(st):
            fail("worker w left /v1/relay/status after its old stream closed: %s" % st)
        respond(req1["id"], "answer one")
        if reply_text("one", 30) != "answer one":
            fail("chat one got %r" % results["one"])
        print("  ok: answer sent after a reconnect reached the chat")

        # ---- 3. answer after the only stream dropped ----
        threading.Thread(target=chat, args=("two", "second question"), daemon=True).start()
        req2 = b.next_request("the second request on stream B (same worker id)")
        b.close()
        wait_log(glog, "relay: worker w unregistered", 30, "worker w unregistered")
        respond(req2["id"], "answer two")
        if reply_text("two", 30) != "answer two":
            fail("chat two got %r" % results["two"])
        with open(glog, errors="replace") as f:
            log = f.read()
        if "after its worker's stream dropped" not in log:
            fail("the gateway did not say it took the late answer")
        print("  ok: answer sent after the stream dropped reached the chat")
        print("ok - relay reconnect e2e passed")
    finally:
        for p in procs:
            try:
                p.send_signal(signal.SIGTERM)
                p.wait(timeout=10)
            except Exception:
                p.kill()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
