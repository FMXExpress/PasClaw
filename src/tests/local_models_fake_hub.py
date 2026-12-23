#!/usr/bin/env python3
"""A stand-in for the Hugging Face hub, for local_models_tests.

    python3 -I local_models_fake_hub.py <port>

One repository, test/models, with:
  tiny-Q4_K_M.gguf      300000 bytes, with its SHA-256
  slow-Q4_K_M.gguf      the same bytes, sent slowly; honours Range
  norange-Q4_K_M.gguf   the same bytes; ignores Range (always 200, whole)
  badhash-Q4_K_M.gguf   the same bytes, listed with another file's hash
  gone-Q4_K_M.gguf      listed, but the file answers 404 with a page
  nohash-Q4_K_M.gguf    the same bytes, listed with a size and no hash
  Q4/parts-0000N-of-00003.gguf   three parts
File requests are answered with a redirect first, as the real hub does.
"""
import hashlib
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

DATA = bytes((i * 31 + (i >> 8)) & 0xFF for i in range(300000))
SHA = hashlib.sha256(DATA).hexdigest()
PARTS = [DATA[:1000], DATA[1000:3000], DATA[3000:6000]]


def sib(name, body, sha=None):
    return {"rfilename": name, "size": len(body),
            "lfs": {"sha256": sha or hashlib.sha256(body).hexdigest(), "size": len(body)}}


INFO = {
    "id": "test/models", "gated": False,
    "siblings": [
        {"rfilename": "README.md", "size": 10},
        sib("tiny-Q4_K_M.gguf", DATA),
        sib("slow-Q4_K_M.gguf", DATA),
        sib("norange-Q4_K_M.gguf", DATA),
        sib("badhash-Q4_K_M.gguf", DATA, "0" * 64),
        sib("gone-Q4_K_M.gguf", DATA),
        {"rfilename": "nohash-Q4_K_M.gguf", "size": len(DATA)},
        sib("Q4/parts-00001-of-00003.gguf", PARTS[0]),
        sib("Q4/parts-00002-of-00003.gguf", PARTS[1]),
        sib("Q4/parts-00003-of-00003.gguf", PARTS[2]),
    ],
}
FILES = {
    "tiny-Q4_K_M.gguf": DATA, "slow-Q4_K_M.gguf": DATA, "norange-Q4_K_M.gguf": DATA,
    "badhash-Q4_K_M.gguf": DATA, "nohash-Q4_K_M.gguf": DATA,
    "Q4/parts-00001-of-00003.gguf": PARTS[0],
    "Q4/parts-00002-of-00003.gguf": PARTS[1],
    "Q4/parts-00003-of-00003.gguf": PARTS[2],
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        if path == "/api/models":
            q = parse_qs(url.query).get("search", [""])[0]
            hits = [{"id": "test/models", "downloads": 42, "likes": 1, "gated": False}] \
                if q in "tiny models test" else []
            return self.send_json(200, hits)
        if path == "/api/models/test/models":
            return self.send_json(200, INFO)
        if path.startswith("/api/models/"):
            return self.send_json(404, {"error": "Repository not found"})
        prefix = "/test/models/resolve/main/"
        if path.startswith(prefix):
            self.send_response(302)
            self.send_header("Location", "/cdn/" + path[len(prefix):])
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path.startswith("/cdn/"):
            name = path[len("/cdn/"):]
            body = FILES.get(name)
            if body is None:
                page = b"<html>Entry not found</html>"
                self.send_response(404)
                self.send_header("Content-Length", str(len(page)))
                self.end_headers()
                self.wfile.write(page)
                return
            start = 0
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes=") and not name.startswith("norange"):
                start = int(rng[6:].split("-")[0] or 0)
                if start >= len(body):
                    self.send_response(416)
                    self.send_header("Content-Range", "bytes */%d" % len(body))
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(206)
                self.send_header("Content-Range",
                                 "bytes %d-%d/%d" % (start, len(body) - 1, len(body)))
            else:
                self.send_response(200)
            self.send_header("Content-Length", str(len(body) - start))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            try:
                if name.startswith("slow"):
                    for i in range(start, len(body), 8192):
                        self.wfile.write(body[i:i + 8192])
                        self.wfile.flush()
                        time.sleep(0.02)
                else:
                    self.wfile.write(body[start:])
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.send_json(404, {"error": "not found"})


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
