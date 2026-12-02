#!/usr/bin/env python3
"""A free-tier Gemini key works out of the box.

Google Search grounding is on by default, and a free-tier key has none:
Gemini refuses every grounded request from it with a 429 that names no
quota. PasClaw used to retry that 429 twice (750 ms, 1.5 s) and give up,
so a free key could not chat at all until the operator found the toggle.
And a real rate limit says how long to wait -- seconds for the per-minute
limit, hours for the daily one -- which the retry ignored.

Against the real binary and a fake Gemini this script runs (same refusal
bodies a free-tier key gets), through the gateway:

  - a free key: the first turn sends with google_search, is refused, sends
    the same request without it, and answers. The next turn sends without
    google_search from the start. The gateway says so once.
  - the per-minute limit asks for 2 s: the retry comes after 2 s, not
    after the 750 ms backoff, and the turn answers.
  - the daily cap asks for 34363 s: no retry, and the turn fails at once.

usage: gemini_free_key_e2e.py <pasclaw-binary>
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

REPLY = "hello from the fake gemini"
LOG = None

NO_GROUNDING = {"error": {
    "code": 429,
    "message": "You exceeded your current quota, please check your plan and billing details.",
    "status": "RESOURCE_EXHAUSTED",
    "details": [{"@type": "type.googleapis.com/google.rpc.Help",
                 "links": [{"description": "Learn more about Gemini API quotas",
                            "url": "https://aistudio.google.com/docs/rate-limits"}]}]}}


def limit(quota_id, delay):
    return {"error": {
        "code": 429,
        "message": "You exceeded your current quota. Please retry in %s." % delay,
        "status": "RESOURCE_EXHAUSTED",
        "details": [
            {"@type": "type.googleapis.com/google.rpc.QuotaFailure",
             "violations": [{"quotaMetric": "generativelanguage.googleapis.com/"
                                            "generate_content_free_tier_requests",
                             "quotaId": quota_id}]},
            {"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": delay}]}}


PER_MINUTE = limit("GenerateRequestsPerMinutePerProjectPerModel-FreeTier", "2s")
DAILY = limit("GenerateRequestsPerDayPerProjectPerModel-FreeTier", "34363s")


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


class Gemini(http.server.BaseHTTPRequestHandler):
    """generateContent. A request with google_search is refused the way a
    free-tier key is. Otherwise `mode` decides: "ok" answers; "minute"
    refuses the first request with the per-minute limit, then answers;
    "daily" refuses every request with the daily cap.

    Records (time, searched, is_turn) per request. A turn's request carries
    the loop's functionDeclarations; anything else the gateway asks the
    model (a title, say) doesn't, and is left out of the counts."""
    mode = "ok"
    minute_used = False
    seen = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        tools = body.get("tools") or []
        searched = any("google_search" in t for t in tools)
        is_turn = any("functionDeclarations" in t for t in tools)
        with Gemini.lock:
            Gemini.seen.append((time.time(), searched, is_turn))
            mode = Gemini.mode
            if searched:
                status, out = 429, NO_GROUNDING
            elif mode == "minute" and not Gemini.minute_used:
                Gemini.minute_used = True
                status, out = 429, PER_MINUTE
            elif mode == "daily":
                status, out = 429, DAILY
            else:
                status, out = 200, {
                    "candidates": [{"content": {"role": "model", "parts": [{"text": REPLY}]},
                                    "finishReason": "STOP"}],
                    "usageMetadata": {"promptTokenCount": 5, "candidatesTokenCount": 5}}
        data = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


def turns():
    with Gemini.lock:
        return [(t, s) for t, s, is_turn in Gemini.seen if is_turn]


class Gateway:
    def __init__(self, binary):
        global LOG
        self.home = tempfile.mkdtemp(prefix="pasclaw-gemini-free-e2e-")
        os.makedirs(os.path.join(self.home, "ws"))
        pport = free_port()
        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Gemini)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        # No gemini_server_tools: google_search stays at its default, on.
        cfg = {
            "providers": [{"name": "gemini", "kind": "gemini",
                           "api_base": "http://127.0.0.1:%d" % pport,
                           "api_key": "free-tier-test-key", "model": "gemini-3.1-flash-lite"}],
            "default_provider": "gemini", "default_model": "gemini-3.1-flash-lite",
            "sandbox": {"workspace": os.path.join(self.home, "ws")},
            "gateway": {"port": self.port, "bind_addr": "127.0.0.1"},
        }
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "w")
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(self.port),
                                      "--addr", "127.0.0.1"],
                                     env=dict(os.environ, PASCLAW_HOME=self.home),
                                     cwd=self.home, stdin=subprocess.DEVNULL,
                                     stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        self.stop()
        fail("gateway never answered /v1/health")

    def chat(self, text, session):
        """(status, reply text or error body, seconds taken)."""
        r = urllib.request.Request(self.base + "/v1/chat/completions",
                                   data=json.dumps({"messages": [{"role": "user", "content": text}]}).encode(),
                                   method="POST")
        r.add_header("Content-Type", "application/json")
        r.add_header("X-PasClaw-Session", session)
        t0 = time.time()
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            body = json.loads(resp.read())
            return resp.status, body["choices"][0]["message"]["content"], time.time() - t0
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace"), time.time() - t0

    def log_text(self):
        self.log.flush()
        with open(LOG, errors="replace") as f:
            return f.read()

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.log.close()
        self.httpd.shutdown()
        shutil.rmtree(self.home, ignore_errors=True)


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    gw = Gateway(os.path.abspath(sys.argv[1]))
    try:
        # ---- a free key: refused with search, answered without ----
        status, text, _ = gw.chat("hi there", "free-1")
        if status != 200 or REPLY not in text:
            fail("a free key's first turn: HTTP %d %s" % (status, text[:300]))
        seen = [s for _, s in turns()]
        if seen != [True, False]:
            fail("first turn's requests (True = with google_search): %s, want [True, False]" % seen)
        print("  ok: a free key's first turn is refused with google_search, sent without, answered")

        n = len(turns())
        status, text, _ = gw.chat("and again", "free-2")
        if status != 200 or REPLY not in text:
            fail("a free key's second turn: HTTP %d %s" % (status, text[:300]))
        seen = [s for _, s in turns()[n:]]
        if seen != [False]:
            fail("second turn's requests: %s, want one without google_search" % seen)
        notes = gw.log_text().count("has no Google Search grounding")
        if notes != 1:
            fail("the gateway said the key has no grounding %d times, want once" % notes)
        print("  ok: the next turn sends without google_search from the start; said once in the log")

        # ---- the per-minute limit: wait what it asks ----
        Gemini.mode = "minute"
        n = len(turns())
        status, text, _ = gw.chat("rate limited", "minute")
        if status != 200 or REPLY not in text:
            fail("a per-minute limit: HTTP %d %s" % (status, text[:300]))
        tries = turns()[n:]
        if len(tries) != 2:
            fail("a per-minute limit: %d requests, want 2" % len(tries))
        gap = tries[1][0] - tries[0][0]
        if gap < 1.9:
            fail("the retry came %.2f s after the 429 that asked for 2 s" % gap)
        print("  ok: the per-minute limit's 2 s is waited (%.2f s), then the turn answers" % gap)

        # ---- the daily cap: no retry ----
        Gemini.mode = "daily"
        n = len(turns())
        status, text, took = gw.chat("over the daily cap", "daily")
        tries = turns()[n:]
        if status == 200:
            fail("the daily cap answered 200: %s" % text[:300])
        if len(tries) != 1:
            fail("the daily cap: %d requests, want 1 (no retry for a 34363 s wait)" % len(tries))
        if took > 5:
            fail("the daily cap took %.1f s to fail" % took)
        if "asks to wait 34363 s" not in gw.log_text():
            fail("the log doesn't say why there was no retry")
        print("  ok: the daily cap (34363 s) is not retried; the turn fails in %.1f s" % took)
    finally:
        gw.stop()
    print("gemini_free_key_e2e: OK")


if __name__ == "__main__":
    main()
