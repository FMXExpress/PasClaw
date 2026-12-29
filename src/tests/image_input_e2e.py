#!/usr/bin/env python3
"""A picture posted to PasClaw's OpenAI routes reaches the model.

Against the real binary, once per provider kind (openai, anthropic,
gemini), with a stand-in model server this script runs that records every
request body it is sent:

  - /v1/chat/completions with an image_url part (a PNG data URL) and
    /v1/responses with an input_image part (a JPEG data URL): the upstream
    request carries the picture in that provider's own shape -- an
    image_url data URL (openai), a base64 image block (anthropic), an
    inlineData part (gemini) -- with the same bytes;
  - a server-held conversation (X-PasClaw-Session + session_context): the
    session file on disk names the saved picture and holds no base64, and
    the NEXT turn, which sends only text, still carries the picture
    upstream -- read back from the reference;
  - refusals are 400s with a message, and nothing goes upstream: an
    unsupported type, a malformed data URL, a loopback https URL, a
    file_id;
  - with the relay provider (whose workers take text only) a picture is a
    400 "this model does not accept images" on both routes.

No real model API is called.

usage: image_input_e2e.py <pasclaw-binary>
"""
import base64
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

PNG = b"\x89PNG\r\n\x1a\n" + b"IHDR-e2e-png-bytes"
JPEG = b"\xff\xd8\xff\xe0" + b"JFIF-e2e-jpeg-bytes"
PNG_B64 = base64.b64encode(PNG).decode()
JPEG_B64 = base64.b64encode(JPEG).decode()
REPLY = "a small test picture"
LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Model(http.server.BaseHTTPRequestHandler):
    bodies = []
    lock = threading.Lock()

    def send(self, body):
        out = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with Model.lock:
            Model.bodies.append(body)
        if "/messages" in self.path:
            self.send({"id": "m1", "type": "message", "role": "assistant", "model": "m",
                       "stop_reason": "end_turn", "content": [{"type": "text", "text": REPLY}],
                       "usage": {"input_tokens": 1, "output_tokens": 1}})
        elif "generateContent" in self.path:
            self.send({"modelVersion": "m", "candidates": [
                {"finishReason": "STOP", "content": {"role": "model", "parts": [{"text": REPLY}]}}]})
        else:
            self.send({"id": "c1", "object": "chat.completion", "model": "m",
                       "choices": [{"index": 0, "finish_reason": "stop",
                                    "message": {"role": "assistant", "content": REPLY}}],
                       "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})

    def log_message(self, *a):
        pass


class Gateway:
    def __init__(self, binary, kind):
        global LOG
        self.home = tempfile.mkdtemp(prefix="pasclaw-image-input-e2e-")
        os.makedirs(os.path.join(self.home, "ws"))
        Model.bodies = []
        pport = free_port()
        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Model)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        entry = {"name": "fake", "kind": kind, "model": "m"}
        if kind != "relay":
            entry["api_base"] = "http://127.0.0.1:%d" % pport + ("/v1" if kind == "openai" else "")
            entry["api_key"] = "sk-test"
        cfg = {
            "providers": [entry],
            "default_provider": "fake", "default_model": "m",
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

    def post(self, path, body, headers=None):
        r = urllib.request.Request(self.base + path, data=json.dumps(body).encode(),
                                   method="POST")
        r.add_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            r.add_header(k, v)
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace")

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


def images_upstream(kind, body):
    """[(mime, base64)] of the user pictures in one upstream request body."""
    out = []
    if kind == "openai":
        for m in body.get("messages", []):
            if m.get("role") != "user" or not isinstance(m.get("content"), list):
                continue
            for p in m["content"]:
                if p.get("type") == "image_url":
                    url = p["image_url"]["url"]
                    head, data = url.split(",", 1)
                    out.append((head[len("data:"):-len(";base64")], data))
    elif kind == "anthropic":
        for m in body.get("messages", []):
            if m.get("role") != "user":
                continue
            for p in m.get("content", []):
                if p.get("type") == "image":
                    out.append((p["source"]["media_type"], p["source"]["data"]))
    else:
        for c in body.get("contents", []):
            for p in c.get("parts", []):
                if "inlineData" in p:
                    out.append((p["inlineData"]["mimeType"], p["inlineData"]["data"]))
    return out


def chat_body(url, text="what is in this picture?", **extra):
    b = {"model": "m", "messages": [{"role": "user", "content": [
        {"type": "text", "text": text},
        {"type": "image_url", "image_url": {"url": url, "detail": "auto"}}]}]}
    b.update(extra)
    return b


def responses_body(part):
    return {"model": "m", "input": [{"role": "user", "content": [
        {"type": "input_text", "text": "and this one?"}, part]}]}


def expect_400(gw, kind, path, body, needle, what):
    before = len(Model.bodies)
    status, text = gw.post(path, body)
    if status != 400:
        fail("%s %s: %s -- got %d %s" % (kind, path, what, status, text[:300]))
    try:
        err = json.loads(text)["error"]
    except Exception:
        fail("%s %s: %s -- not an OpenAI error body: %s" % (kind, path, what, text[:300]))
    if needle not in err.get("message", "") or err.get("type") != "invalid_request_error":
        fail("%s %s: %s -- message %r lacks %r" % (kind, path, what, err.get("message"), needle))
    if len(Model.bodies) != before:
        fail("%s %s: %s -- a refused request still went upstream" % (kind, path, what))


def run_kind(binary, kind):
    gw = Gateway(binary, kind)
    try:
        png_url = "data:image/png;base64," + PNG_B64

        # /v1/chat/completions
        status, text = gw.post("/v1/chat/completions", chat_body(png_url))
        if status != 200:
            fail("%s chat: %d %s" % (kind, status, text[:300]))
        got = images_upstream(kind, Model.bodies[-1])
        if got != [("image/png", PNG_B64)]:
            fail("%s chat: upstream pictures %r, want the PNG" % (kind, [(m, d[:20]) for m, d in got]))

        # /v1/responses, a JPEG data URL as input_image's string image_url
        status, text = gw.post("/v1/responses", responses_body(
            {"type": "input_image", "image_url": "data:image/jpeg;base64," + JPEG_B64}))
        if status != 200:
            fail("%s responses: %d %s" % (kind, status, text[:300]))
        got = images_upstream(kind, Model.bodies[-1])
        if got != [("image/jpeg", JPEG_B64)]:
            fail("%s responses: upstream pictures %r, want the JPEG" % (kind, [(m, d[:20]) for m, d in got]))

        # a server-held conversation: a reference on disk, and the picture
        # still goes up on the next, text-only turn
        hdr = {"X-PasClaw-Session": "img-e2e-" + kind}
        status, text = gw.post("/v1/chat/completions", chat_body(png_url, session_context=True), hdr)
        if status != 200:
            fail("%s session turn 1: %d %s" % (kind, status, text[:300]))
        sess = os.path.join(gw.home, "workspace", "sessions", "img-e2e-%s.json" % kind)
        if not os.path.exists(sess):
            fail("%s: no session file at %s" % (kind, sess))
        raw = open(sess).read()
        if PNG_B64 in raw:
            fail("%s: the session file holds the picture's base64" % kind)
        doc = json.loads(raw)
        refs = [i for m in doc.get("messages", []) for i in m.get("images", [])]
        want = "img-" + __import__("hashlib").sha256(PNG).hexdigest() + ".png"
        if len(refs) != 1 or os.path.basename(refs[0].get("path", "")) != want or \
                refs[0].get("mime") != "image/png":
            fail("%s: session image references %r, want one %s" % (kind, refs, want))
        if not os.path.isfile(os.path.join(gw.home, "chat-images", want)):
            fail("%s: the saved picture is not in <home>/chat-images" % kind)
        status, text = gw.post("/v1/chat/completions", {
            "model": "m", "session_context": True,
            "messages": [{"role": "user", "content": "and what colour is it?"}]}, hdr)
        if status != 200:
            fail("%s session turn 2: %d %s" % (kind, status, text[:300]))
        got = images_upstream(kind, Model.bodies[-1])
        if got != [("image/png", PNG_B64)]:
            fail("%s session turn 2: the stored picture did not go up again: %r" % (kind, got))

        # refusals: a 400 that says why, nothing upstream
        expect_400(gw, kind, "/v1/chat/completions",
                   chat_body("data:image/bmp;base64," + PNG_B64), "unsupported image type", "a bmp")
        expect_400(gw, kind, "/v1/chat/completions",
                   chat_body("data:image/png;base64,@@@@"), "malformed data URL", "bad base64")
        expect_400(gw, kind, "/v1/chat/completions",
                   chat_body("https://127.0.0.1:%d/cat.png" % gw.port), "loopback (127.0.0.0/8)",
                   "a loopback URL")
        expect_400(gw, kind, "/v1/responses",
                   responses_body({"type": "input_image", "file_id": "file-123"}), "file_id",
                   "a file_id")
        expect_400(gw, kind, "/v1/responses",
                   {"model": "m", "input": [{"type": "input_image",
                                             "image_url": "data:image/gif;base64,AAAA"}]},
                   "not a PNG, JPEG, GIF or WebP", "a bad top-level input_image item")
        print("image_input_e2e: %s OK" % kind)
    finally:
        gw.stop()


def run_relay(binary):
    gw = Gateway(binary, "relay")
    try:
        png_url = "data:image/png;base64," + PNG_B64
        expect_400(gw, "relay", "/v1/chat/completions", chat_body(png_url),
                   "this model does not accept images", "relay chat")
        expect_400(gw, "relay", "/v1/responses",
                   responses_body({"type": "input_image", "image_url": png_url}),
                   "this model does not accept images", "relay responses")
        print("image_input_e2e: relay OK")
    finally:
        gw.stop()


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    for kind in ("openai", "anthropic", "gemini"):
        run_kind(binary, kind)
    run_relay(binary)
    print("image_input_e2e: OK")


if __name__ == "__main__":
    main()
