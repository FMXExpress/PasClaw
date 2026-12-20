#!/usr/bin/env python3
"""
The voice engines that need no cloud key, through a real gateway:

  - sherpa-onnx (Kokoro, Piper; Parakeet, Moonshine): the download of a
    voice and of a speech model from a stand-in for Hugging Face and
    GitHub (PASCLAW_SHERPA_MIRROR), speaking and listening through
    stand-ins for sherpa-onnx's two programs (PASCLAW_SHERPA_DIR), and
    that Automatic stays the Darian voice built in once something is
    downloaded, and that a voice or server saved on Automatic chooses its
    engine;
  - a Wyoming server (a stand-in that speaks the protocol): asking what it
    offers, speaking and listening through it;
  - what is refused: unknown engines, voices and models; Off stays off.

No model, no network. usage: voice_engines_e2e.py <pasclaw-binary>
"""

import http.server
import json
import os
import shutil
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

LOG = [None]
FETCHED = []          # paths the stand-in mirror was asked for
WY = {"events": [], "pcm": 0}


def fail(msg):
    print("FAIL: " + msg)
    if LOG[0] and os.path.exists(LOG[0]):
        with open(LOG[0], errors="replace") as f:
            print("--- gateway log (tail) ---\n" + f.read()[-2500:])
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def call(base, method, path, body=None, ctype="application/json"):
    data = None
    if body is not None:
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
    req = urllib.request.Request(base + path, data=data, method=method, headers={"content-type": ctype})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.headers.get("content-type", ""), r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("content-type", ""), e.read()


def js(base, method, path, body=None, ctype="application/json"):
    code, _, raw = call(base, method, path, body, ctype)
    try:
        return code, json.loads(raw.decode(errors="replace"))
    except ValueError:
        return code, {}


class Mirror(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        FETCHED.append(self.path)
        body = ("stand-in for " + self.path).encode()
        self.send_response(200)
        self.send_header("content-type", "application/octet-stream")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def wav(seconds=0.2, rate=16000):
    n = int(rate * seconds) * 2
    h = b"RIFF" + (36 + n).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
    h += (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + rate.to_bytes(4, "little")
    h += (rate * 2).to_bytes(4, "little") + (2).to_bytes(2, "little") + (16).to_bytes(2, "little")
    return h + b"data" + n.to_bytes(4, "little") + bytes(n)


class Wyoming(socketserver.StreamRequestHandler):
    """Enough of a Wyoming server: describe, synthesize, transcribe."""

    def read_event(self):
        line = self.rfile.readline()
        if not line:
            return None
        head = json.loads(line)
        data = head.get("data") or {}
        if head.get("data_length"):
            data.update(json.loads(self.rfile.read(head["data_length"])))
        payload = self.rfile.read(head["payload_length"]) if head.get("payload_length") else b""
        return head["type"], data, payload

    def send(self, typ, data=None, payload=b""):
        d = json.dumps(data or {}).encode()
        head = {"type": typ, "version": "1.5.0", "data_length": len(d)}
        if payload:
            head["payload_length"] = len(payload)
        self.wfile.write(json.dumps(head).encode() + b"\n" + d + payload)
        self.wfile.flush()

    def handle(self):
        while True:
            ev = self.read_event()
            if ev is None:
                return
            typ, data, payload = ev
            WY["events"].append((typ, data))
            if typ == "describe":
                self.send("info", {
                    "tts": [{"name": "piper", "voices": [{"name": "en_US-amy-low"}, {"name": "de_DE-thorsten-medium"}]}],
                    "asr": [{"name": "faster-whisper", "models": [{"name": "tiny-int8"}]}]})
                return
            if typ == "synthesize":
                fmt = {"rate": 22050, "width": 2, "channels": 1}
                self.send("audio-start", fmt)
                self.send("audio-chunk", fmt, b"\x01\x02" * 500)
                self.send("audio-chunk", fmt, b"\x03\x04" * 500)
                self.send("audio-stop")
                return
            if typ == "audio-chunk":
                WY["pcm"] += len(payload)
            if typ == "audio-stop":
                self.send("transcript", {"text": "heard by the wyoming server"})
                return


class Gateway:
    def __init__(self, binary, home, **extra_env):
        self.port = free_port()
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"gateway": {"port": self.port, "bind_addr": "127.0.0.1"}}, f)
        env = {k: v for k, v in os.environ.items()
               if k not in ("PASCLAW_PROFILE", "REPLICATE_API_TOKEN", "REPLICATE_API_BASE")}
        env.update(PASCLAW_HOME=home, NO_COLOR="1", **extra_env)
        self.log = os.path.join(home, "gateway.log")
        LOG[0] = self.log
        with open(self.log, "w") as lf:
            self.proc = subprocess.Popen(
                [binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1", "--no-tools"],
                env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
        self.base = "http://127.0.0.1:%d" % self.port
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("the gateway never answered /v1/health")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def script(path, body):
    with open(path, "w") as f:
        f.write("#!/bin/sh\n" + body + "\n")
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)


def wait_download(b, path, what):
    for _ in range(120):
        code, st = js(b, "GET", path)
        dl = (st.get("sherpa") or {}).get("download") or {}
        if dl.get("error"):
            fail("download of %s: %s" % (what, dl["error"]))
        if not dl.get("active"):
            return st
        time.sleep(0.25)
    fail("the download of %s never finished" % what)


def main():
    if len(sys.argv) != 2:
        print("usage: voice_engines_e2e.py <pasclaw-binary>")
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    if os.name == "nt":
        print("  skip: the stand-in programs are shell scripts")
        print("OK")
        return
    home = tempfile.mkdtemp(prefix="pasclaw-voice-engines-e2e-")
    rt = os.path.join(home, "rt")
    os.makedirs(rt)
    # the voice program writes a WAV-looking file holding its arguments; the
    # listening one prints one result per audio file it was given
    script(os.path.join(rt, "sherpa-onnx-offline-tts"),
           'for a in "$@"; do case "$a" in --output-filename=*) out="${a#--output-filename=}";; esac; last="$a"; done\n'
           'printf "RIFFxxxxWAVEfmt said:[%s] args:[%s] ................" "$last" "$*" > "$out"')
    script(os.path.join(rt, "sherpa-onnx-offline"),
           'for a in "$@"; do case "$a" in --*) m="$m $a";; *) echo "{\\"text\\": \\" heard by sherpa\\"}";; esac; done; echo "$m" >&2')

    mirror = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Mirror)
    threading.Thread(target=mirror.serve_forever, daemon=True).start()
    wy = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Wyoming)
    wy.daemon_threads = True
    threading.Thread(target=wy.serve_forever, daemon=True).start()
    wy_addr = "127.0.0.1:%d" % wy.server_address[1]

    gw = Gateway(binary, home, PASCLAW_SHERPA_DIR=rt,
                 PASCLAW_SHERPA_MIRROR="http://127.0.0.1:%d" % mirror.server_address[1])
    b = gw.base
    try:
        # -- nothing downloaded ------------------------------------------------
        code, st = js(b, "GET", "/v1/tts")
        if code != 200 or "sherpa" not in st.get("engines", []) or "wyoming" not in st.get("engines", []):
            fail("the engines: %d %r" % (code, st.get("engines")))
        items = {i["name"]: i for i in st["sherpa"]["items"]}
        if set(items) != {"kokoro", "piper-amy", "piper-lessac", "piper-ryan"} or any(i["present"] for i in items.values()):
            fail("the voices to download: %r" % (items,))
        # nothing downloaded: Automatic is the Darian voice built in
        if len(st.get("sherpa_voices", [])) != 31 or st.get("sherpa_voice") != "" or st.get("engine") != "darian":
            fail("no voice yet: %r" % ({k: st.get(k) for k in ("sherpa_voice", "available", "engine")},))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "sherpa"})
        if code != 200 or st.get("available") or "download" not in st.get("reason", "").lower():
            fail("sherpa chosen with nothing downloaded: %d %r" % (code, st.get("reason")))
        code, j = js(b, "POST", "/v1/tts", {"text": "Hello."})
        if code != 503 or j.get("setup") is not True:
            fail("speaking with nothing downloaded: %d %r" % (code, j))
        js(b, "POST", "/v1/tts/config", {"engine": "auto"})
        for bad, path, body in (("voice model", "/v1/tts/model", {"name": "parakeet-v3"}),
                                ("voice model", "/v1/tts/model", {"name": "../x"}),
                                ("voice", "/v1/tts/config", {"sherpa_voice": "kokoro:nobody"}),
                                ("speech model", "/v1/stt/config", {"sherpa_model": "kokoro"}),
                                ("engine", "/v1/tts/config", {"engine": "espeak"})):
            code, j = js(b, "POST", path, body)
            if code != 400 or not j.get("error"):
                fail("a bad %s (%r) should be a 400: %d %r" % (bad, body, code, j))
        print("  ok: nothing downloaded: listed, not available, sherpa says to download; bad names are 400s")

        # -- download a voice, speak --------------------------------------------
        code, st = js(b, "POST", "/v1/tts/model", {"name": "piper-amy"})
        if code != 202:
            fail("starting the download: %d %r" % (code, st))
        st = wait_download(b, "/v1/tts", "piper-amy")
        items = {i["name"]: i for i in st["sherpa"]["items"]}
        if not items["piper-amy"]["present"] or items["kokoro"]["present"]:
            fail("after the download: %r" % (items,))
        want = ["/huggingface.co/csukuangfj/vits-piper-en_US-amy-low/resolve/main/en_US-amy-low.onnx",
                "/huggingface.co/csukuangfj/vits-piper-en_US-amy-low/resolve/main/tokens.txt",
                "/github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/lexicon-en-us.txt"]
        if FETCHED != want:
            fail("what was fetched: %r" % (FETCHED,))
        mdir = os.path.join(home, "cache", "sherpa-onnx", "models")
        for f in ("piper-amy/model.onnx", "piper-amy/tokens.txt", "shared/lexicon-en-us.txt"):
            if not os.path.isfile(os.path.join(mdir, f)):
                fail("not on disk: " + f)
        if [f for _, _, fs in os.walk(mdir) for f in fs if f.endswith(".part")]:
            fail("a .part file was left behind")
        # Automatic is the Darian voice built in: a download does not change it
        if st.get("engine") != "darian" or not st.get("available") or st.get("sherpa_voice") != "piper:amy" or st.get("sends_to") != "":
            fail("Automatic with a downloaded voice: %r" % ({k: st.get(k) for k in ("engine", "available", "sherpa_voice", "sends_to")},))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "sherpa"})
        if code != 200 or st.get("engine") != "sherpa" or st.get("voice") != "piper:amy" or st.get("sends_to") != "":
            fail("sherpa chosen with a downloaded voice: %r" % ({k: st.get(k) for k in ("engine", "available", "voice", "sends_to")},))
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "## Done\n\nThe **build** passed."})
        said = raw.decode(errors="replace")
        if code != 200 or ctype != "audio/wav" or not raw.startswith(b"RIFF"):
            fail("speaking: %d %s %r" % (code, ctype, raw[:80]))
        if "said:[Done. The build passed.]" not in said or "piper-amy/model.onnx" not in said or "shared/lexicon-en-us.txt" not in said:
            fail("what the voice program was given: " + said[:500])
        # a second Piper voice shares the lexicon: it is not fetched again
        del FETCHED[:]
        js(b, "POST", "/v1/tts/model", {"name": "piper-ryan"})
        st = wait_download(b, "/v1/tts", "piper-ryan")
        if any("lexicon" in p for p in FETCHED) or len(FETCHED) != 2:
            fail("the shared lexicon was fetched again: %r" % (FETCHED,))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "sherpa", "sherpa_voice": "piper:ryan"})
        if code != 200 or st.get("voice") != "piper:ryan":
            fail("choosing a voice: %d %r" % (code, st.get("voice")))
        code, _, raw = call(b, "POST", "/v1/tts", {"text": "Hi."})
        if code != 200 or b"piper-ryan/model.onnx" not in raw:
            fail("the chosen voice speaks: %d %r" % (code, raw[:200]))
        code, _, raw = call(b, "POST", "/v1/tts", {"text": "Hi.", "voice": "piper:amy"})
        if code != 200 or b"piper-amy/model.onnx" not in raw:
            fail("a downloaded voice named in the request speaks: %d %r" % (code, raw[:200]))
        code, _, raw = call(b, "POST", "/v1/tts", {"text": "Hi.", "voice": "kokoro:af_heart"})
        if code != 200 or b"piper-ryan/model.onnx" not in raw:
            fail("a voice not downloaded falls back to the chosen one: %d %r" % (code, raw[:200]))
        with open(os.path.join(home, "config.json")) as f:
            cfg = json.load(f)
        if cfg.get("tts") != {"engine": "sherpa", "sherpa_voice": "piper:ryan"}:
            fail("config.json: %r" % (cfg.get("tts"),))
        print("  ok: a voice downloads (its files, the shared lexicon once), Automatic stays darian, chosen it speaks the cleaned text")

        # -- download a speech model, listen --------------------------------------
        code, st = js(b, "GET", "/v1/stt")
        if st.get("available") or st.get("sherpa_model") != "" or "sherpa" not in st.get("engines", []):
            fail("dictation before a model: %r" % ({k: st.get(k) for k in ("available", "sherpa_model", "engines")},))
        del FETCHED[:]
        code, st = js(b, "POST", "/v1/stt/model", {"name": "moonshine-tiny"})
        if code != 202:
            fail("starting the model download: %d %r" % (code, st))
        st = wait_download(b, "/v1/stt", "moonshine-tiny")
        if len(FETCHED) != 5 or not all("sherpa-onnx-moonshine-tiny-en-int8" in p for p in FETCHED):
            fail("the model's files: %r" % (FETCHED,))
        if st.get("engine") != "sherpa" or not st.get("available") or st.get("sherpa_model") != "moonshine-tiny" or st.get("sends_to") != "":
            fail("Automatic with a downloaded model: %r" % ({k: st.get(k) for k in ("engine", "available", "sherpa_model")},))
        code, j = js(b, "POST", "/v1/stt", wav(), "audio/wav")
        if code != 200 or j.get("text") != "heard by sherpa":
            fail("listening: %d %r" % (code, j))
        code, j = js(b, "POST", "/v1/stt", b"not audio at all", "audio/wav")
        if code != 400:
            fail("something that is not audio: %d %r" % (code, j))
        print("  ok: a speech model downloads, Automatic uses it, and it listens")

        # -- a Wyoming server -------------------------------------------------------
        code, j = js(b, "POST", "/v1/voice/wyoming", {"address": wy_addr, "kind": "tts"})
        if code != 200 or not j.get("ok") or j.get("names") != ["en_US-amy-low", "de_DE-thorsten-medium"]:
            fail("asking the server for its voices: %d %r" % (code, j))
        code, j = js(b, "POST", "/v1/voice/wyoming", {"address": wy_addr, "kind": "asr"})
        if code != 200 or not j.get("ok") or j.get("names") != ["tiny-int8"]:
            fail("asking the server for its models: %d %r" % (code, j))
        code, j = js(b, "POST", "/v1/voice/wyoming", {"address": "127.0.0.1:%d" % free_port(), "kind": "tts"})
        if code != 200 or j.get("ok") or "Could not connect" not in j.get("error", ""):
            fail("a server that is not there: %d %r" % (code, j))
        code, j = js(b, "POST", "/v1/voice/wyoming", {"address": "unix:///tmp/x", "kind": "tts"})
        if j.get("ok") or "not a Wyoming server address" not in j.get("error", ""):
            fail("an address that is not one: %r" % (j,))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "wyoming"})
        if st.get("available") or "address" not in st.get("reason", ""):
            fail("wyoming chosen with no address: %r" % (st.get("reason"),))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "wyoming", "wyoming": wy_addr, "wyoming_voice": "en_US-amy-low"})
        if code != 200 or st.get("engine") != "wyoming" or not st.get("available") or wy_addr not in st.get("sends_to", ""):
            fail("wyoming with an address: %d %r" % (code, {k: st.get(k) for k in ("engine", "available", "sends_to")}))
        del WY["events"][:]
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "The **build** passed."})
        if code != 200 or ctype != "audio/wav" or not raw.startswith(b"RIFF") or raw[-2000:] != b"\x01\x02" * 500 + b"\x03\x04" * 500:
            fail("speaking through the server: %d %s %d bytes" % (code, ctype, len(raw)))
        if int.from_bytes(raw[24:28], "little") != 22050:
            fail("the WAV says the server's rate: %d" % int.from_bytes(raw[24:28], "little"))
        syn = [d for t, d in WY["events"] if t == "synthesize"]
        if len(syn) != 1 or syn[0].get("text") != "The build passed." or (syn[0].get("voice") or {}).get("name") != "en_US-amy-low":
            fail("what the server was asked to say: %r" % (syn,))
        code, st = js(b, "POST", "/v1/stt/config", {"engine": "wyoming", "wyoming": wy_addr, "language": "de"})
        if code != 200 or st.get("engine") != "wyoming" or not st.get("available"):
            fail("dictation through the server: %d %r" % (code, st))
        del WY["events"][:]
        WY["pcm"] = 0
        code, j = js(b, "POST", "/v1/stt", wav(0.5), "audio/wav")
        if code != 200 or j.get("text") != "heard by the wyoming server":
            fail("listening through the server: %d %r" % (code, j))
        tr = [d for t, d in WY["events"] if t == "transcribe"]
        if WY["pcm"] != 16000 or len(tr) != 1 or tr[0].get("language") != "de":
            fail("what the server was sent: %d bytes of audio, %r" % (WY["pcm"], tr))
        print("  ok: a Wyoming server: its voices and models are listed, it speaks and it listens; errors are said plainly")

        # -- off stays off; automatic comes back ---------------------------------------
        js(b, "POST", "/v1/tts/config", {"engine": "off"})
        code, j = js(b, "POST", "/v1/tts", {"text": "Hello."})
        if code != 503 or "setup" in j:
            fail("off with voices downloaded: %d %r" % (code, j))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "auto"})
        if st.get("engine") != "darian" or st.get("setting") != "" or st.get("sends_to") != "":
            fail("Automatic with a Wyoming address and a downloaded voice is still darian: %r" % (st.get("engine"),))
        # on Automatic, saving a server or a voice without an engine chooses it
        code, st = js(b, "POST", "/v1/tts/config", {"wyoming": wy_addr})
        if st.get("setting") != "wyoming" or st.get("engine") != "wyoming":
            fail("a Wyoming server saved on Automatic chooses wyoming: %r %r" % (st.get("setting"), st.get("engine")))
        js(b, "POST", "/v1/tts/config", {"engine": "auto"})
        code, st = js(b, "POST", "/v1/tts/config", {"sherpa_voice": "piper:ryan"})
        if st.get("setting") != "sherpa" or st.get("engine") != "sherpa" or st.get("voice") != "piper:ryan":
            fail("a voice saved on Automatic chooses sherpa: %r %r" % (st.get("setting"), st.get("voice")))
        with open(os.path.join(home, "config.json")) as f:
            if json.load(f).get("tts", {}).get("engine") != "sherpa":
                fail("the chosen engine is on disk")
        print("  ok: Off stays off; Automatic is darian with a server and a voice there; saving one on Automatic chooses it")
    finally:
        gw.stop()
        mirror.shutdown()
        wy.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("OK")


if __name__ == "__main__":
    main()
