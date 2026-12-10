#!/usr/bin/env python3
"""A model list cached without a model's window is fetched again, once.

A provider's model list is cached for good. One saved before lists
recorded context windows (2026-12-01), or before a model was released,
gives that model no window, so compaction stayed at the 80K it uses for an
unknown one and the Context panel said "of the compaction point" -- with
Gemini 4 Neon, whose list gives 1,048,576. This runs the real gateway
against a fake OpenAI-style provider whose list gives windows, with a
stale cache in place:

  - /v1/context fetches the list again and reports the listed window, and
    the compaction threshold that follows from it;
  - once per provider: asking again, or for a model the list does not
    name, fetches nothing more;
  - a chat turn, with no /v1/context before it, fetches it too -- in the
    background, the turn not waiting -- so the turn's compaction follows
    the window;
  - a list that records windows (its "windows" mark) and names the model
    with none is that provider's answer, and is not fetched again; one
    that does not name the model is;
  - with context_window set in the config, nothing is fetched.

usage: context_window_refresh_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

LISTED = {"big-model": 400000, "small-model": 32000}


def fail(msg, home=None):
    print("FAIL: " + msg)
    if home and os.path.exists(os.path.join(home, "gateway.log")):
        with open(os.path.join(home, "gateway.log"), errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    lists = 0
    lock = threading.Lock()

    def log_message(self, *a):
        pass

    def send_json(self, obj):
        out = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        if self.path.endswith("/models"):
            with Provider.lock:
                Provider.lists += 1
            return self.send_json({"object": "list", "data": [
                {"id": m, "object": "model", "owned_by": "fake", "context_window": w}
                for m, w in LISTED.items()]})
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        self.send_json({"id": "x", "object": "chat.completion", "model": "big-model",
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})


def threshold_for(window):
    """PasClaw.Agent.Compact.ThresholdForWindow: the window less a fifth
    of it, the reserve at least 16K and at most half."""
    reserve = max(window // 5, 16000)
    reserve = min(reserve, window // 2)
    return window - reserve


class Gateway:
    def __init__(self, binary, api, context_window=0, cache="stale"):
        self.home = tempfile.mkdtemp(prefix="pasclaw-window-refresh-")
        d = os.path.join(self.home, "cache", "models")
        os.makedirs(d)
        if cache == "stale":
            # saved before windows were recorded: names, no windows, no mark
            body = {"fetched_at": 1764000000, "models": [{"id": m} for m in LISTED]}
        elif cache == "no-window":
            # recorded with windows, and the provider gave this model none
            body = {"fetched_at": int(time.time()), "windows": True,
                    "models": [{"id": m} for m in LISTED]}
        else:
            # recorded with windows, before big-model was released
            body = {"fetched_at": int(time.time()), "windows": True,
                    "models": [{"id": "small-model", "context_window": 32000}]}
        with open(os.path.join(d, "fakeprov.json"), "w") as f:
            json.dump(body, f)
        self.cache_path = os.path.join(d, "fakeprov.json")
        cfg = {"providers": [{"name": "fakeprov", "kind": "openai", "api_base": api,
                              "api_key": "sk-test", "model": "big-model"}],
               "default_provider": "fakeprov", "default_model": "big-model"}
        if context_window:
            cfg["context_window"] = context_window
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        env = dict(os.environ, PASCLAW_HOME=self.home, PASCLAW_GATEWAY_TOKEN="", NO_COLOR="1")
        self.log = open(os.path.join(self.home, "gateway.log"), "w")
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1"],
                                     env=env, cwd=self.home, stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(150):
            if self.proc.poll() is not None:
                fail("the gateway exited", self.home)
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=2)
                return
            except Exception:
                time.sleep(0.2)
        fail("the gateway did not start", self.home)

    def post(self, path, body):
        r = urllib.request.Request(self.base + path, data=json.dumps(body).encode(),
                                   headers={"Content-Type": "application/json"}, method="POST")
        return json.load(urllib.request.urlopen(r, timeout=60))

    def context(self, model):
        return self.post("/v1/context", {"model": model, "messages": [{"role": "user", "content": "hi"}]})

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.log.close()
        shutil.rmtree(self.home, ignore_errors=True)


def main():
    if len(sys.argv) != 2:
        fail("usage: context_window_refresh_e2e.py <pasclaw-binary>")
    binary = os.path.abspath(sys.argv[1])
    port = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Provider)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    api = "http://127.0.0.1:%d/v1" % port
    try:
        # 1. the panel's count fetches the list again, once
        g = Gateway(binary, api)
        try:
            start = Provider.lists
            j = g.context("big-model")
            if j.get("window") != {"tokens": 400000, "source": "provider"}:
                fail("/v1/context did not report the listed window: %r" % j.get("window"), g.home)
            want = threshold_for(400000)
            if j.get("compaction", {}).get("threshold_tokens") != want:
                fail("the compaction threshold is not the window's (%d): %r" % (want, j.get("compaction")), g.home)
            if Provider.lists - start != 1:
                fail("the list was fetched %d times, not once" % (Provider.lists - start), g.home)
            g.context("big-model")
            g.context("not-listed-model")
            if Provider.lists - start != 1:
                fail("fetched again after the first time: %d fetches" % (Provider.lists - start), g.home)
            with open(os.path.join(g.home, "cache", "models", "fakeprov.json")) as f:
                cached = {m["id"]: m.get("context_window") for m in json.load(f)["models"]}
            if cached.get("big-model") != 400000:
                fail("the refreshed list was not cached with its windows: %r" % cached, g.home)
        finally:
            g.close()
        print("  ok: a cached list with no window is fetched again: the listed window, its threshold, once per provider")

        # 2. a turn before any count: its compaction gets the window too, in the background
        g = Gateway(binary, api)
        try:
            start = Provider.lists
            j = g.post("/v1/chat/completions", {"model": "big-model",
                                                "messages": [{"role": "user", "content": "hello"}]})
            if "ok" not in json.dumps(j):
                fail("the turn did not answer: %r" % j, g.home)
            for _ in range(100):
                with open(g.cache_path) as f:
                    if "400000" in f.read():
                        break
                time.sleep(0.1)
            else:
                fail("a turn did not fetch the list (%d fetches)" % (Provider.lists - start), g.home)
            j = g.context("big-model")
            if j.get("window", {}).get("tokens") != 400000 or Provider.lists - start != 1:
                fail("after the turn: window %r, %d fetches" % (j.get("window"), Provider.lists - start), g.home)
        finally:
            g.close()
        print("  ok: a turn fetches it as well, in the background, so its compaction follows the window")

        # 3. a list that records windows and gives this model none: the provider's answer
        g = Gateway(binary, api, cache="no-window")
        try:
            start = Provider.lists
            j = g.context("big-model")
            if j.get("window", {}).get("source") != "compaction" or Provider.lists != start:
                fail("a list that gives the model no window was fetched again: %r, %d fetches"
                     % (j.get("window"), Provider.lists - start), g.home)
        finally:
            g.close()
        # 4. ... and one that does not name the model: fetched
        g = Gateway(binary, api, cache="missing")
        try:
            start = Provider.lists
            j = g.context("big-model")
            if j.get("window") != {"tokens": 400000, "source": "provider"} or Provider.lists - start != 1:
                fail("a list without the model was not fetched again: %r, %d fetches"
                     % (j.get("window"), Provider.lists - start), g.home)
        finally:
            g.close()
        print("  ok: a list that names the model with no window is left alone; one without the model is fetched")

        # 5. context_window in the config: nothing to learn, nothing fetched
        g = Gateway(binary, api, context_window=200000)
        try:
            start = Provider.lists
            j = g.context("big-model")
            if j.get("window") != {"tokens": 200000, "source": "config"}:
                fail("the config's window was not used: %r" % j.get("window"), g.home)
            if Provider.lists != start:
                fail("fetched the list with context_window set", g.home)
        finally:
            g.close()
        print("  ok: with context_window set, nothing is fetched")
    finally:
        srv.shutdown()
    print("context_window_refresh_e2e: OK")


if __name__ == "__main__":
    main()
