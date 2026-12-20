#!/usr/bin/env python3
"""
Reading aloud and dictation through a model provider PasClaw already has
a key for, and Qwen3-TTS on Replicate, through a real gateway against
stand-ins for Gemini, an OpenAI-style speech server and Replicate:

  - with a Gemini provider, Automatic still reads aloud with the Darian
    voice built in (nothing sent anywhere); chosen, Gemini reads aloud with
    that provider's key, and Automatic dictation transcribes through it;
  - with an OpenAI provider, Automatic is still Darian; chosen, OpenAI
    reads aloud through /audio/speech; another OpenAI-compatible provider
    is not assumed to;
  - a speech server of one's own: its address, its own key, model, voice;
  - Qwen3-TTS as the Replicate model: its request, its speakers;
  - keys never come back; a refused key and a failing service say so.

No network. usage: voice_providers_e2e.py <pasclaw-binary>
"""

import base64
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
import urllib.error
import urllib.request

GKEY = "AIza-gemini-key-k7"
OKEY = "sk-openai-key-k7"
SKEY = "server-key-k7"
RKEY = "r8_replicate-key-k7"
KEYS = (GKEY, OKEY, SKEY, RKEY)
LOG = [None]
HITS = []
MODE = {"gemini": "ok"}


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


def wav(n=400):
    h = b"RIFF" + (36 + n).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
    h += (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + (16000).to_bytes(4, "little")
    h += (32000).to_bytes(4, "little") + (2).to_bytes(2, "little") + (16).to_bytes(2, "little")
    return h + b"data" + n.to_bytes(4, "little") + bytes(n)


class Fake(http.server.BaseHTTPRequestHandler):
    """Gemini, an OpenAI-style speech server and Replicate, by path."""

    def reply(self, code, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/qwen.wav":
            return self.reply(200, wav(), "audio/wav")
        self.reply(404, {})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {}
        HITS.append({"path": self.path, "body": body, "auth": self.headers.get("authorization", ""),
                     "goog": self.headers.get("x-goog-api-key", "")})
        if ":generateContent" in self.path:
            if self.headers.get("x-goog-api-key") != GKEY:
                return self.reply(403, {"error": {"message": "API key not valid."}})
            if MODE["gemini"] == "down":
                return self.reply(500, {"error": {"message": "internal trouble"}})
            if "responseModalities" in body.get("generationConfig", {}):
                if MODE["gemini"] == "pcm":
                    part = {"inlineData": {"mimeType": "audio/L16;codec=pcm;rate=24000", "data": base64.b64encode(b"\x05\x06" * 300).decode()}}
                else:
                    part = {"inlineData": {"mimeType": "audio/wav", "data": base64.b64encode(wav()).decode()}}
                return self.reply(200, {"candidates": [{"content": {"parts": [part]}}]})
            return self.reply(200, {"candidates": [{"content": {"parts": [
                {"text": "thinking about it", "thought": True}, {"text": " heard by gemini "}]}}]})
        if self.path.endswith("/audio/speech"):
            want = OKEY if self.path.startswith("/openai/") else SKEY
            if self.headers.get("authorization") != "Bearer " + want:
                return self.reply(401, {"error": {"message": "Incorrect API key provided."}})
            return self.reply(200, wav(600), "audio/wav")
        if self.path.endswith("/predictions"):
            return self.reply(201, {"id": "p", "status": "succeeded",
                                    "output": "http://127.0.0.1:%d/qwen.wav" % self.server.server_address[1]})
        self.reply(404, {})

    def log_message(self, *a):
        pass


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
    text = raw.decode(errors="replace")
    for k in KEYS:
        if k in text:
            fail("a key came back from %s %s: %s" % (method, path, text[:300]))
    try:
        return code, json.loads(text)
    except ValueError:
        return code, {}


class Gateway:
    def __init__(self, binary, providers, mcp=None, **env_more):
        self.home = tempfile.mkdtemp(prefix="pasclaw-voice-providers-e2e-")
        self.port = free_port()
        cfg = {"gateway": {"port": self.port, "bind_addr": "127.0.0.1"}, "providers": providers}
        if providers:
            cfg["default_provider"] = providers[0]["name"]
        if mcp:
            cfg["mcp_servers"] = mcp
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        env = {k: v for k, v in os.environ.items()
               if k not in ("PASCLAW_PROFILE", "REPLICATE_API_TOKEN", "REPLICATE_API_BASE")}
        env.update(PASCLAW_HOME=self.home, NO_COLOR="1", **env_more)
        self.log = os.path.join(self.home, "gateway.log")
        LOG[0] = self.log
        with open(self.log, "w") as lf:
            self.proc = subprocess.Popen(
                [binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1"] + ([] if mcp else ["--no-tools"]),
                env=env, cwd=self.home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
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
        with open(self.log, errors="replace") as f:
            log = f.read()
        for k in KEYS:
            if k in log:
                fail("a key is in the gateway log")
        shutil.rmtree(self.home, ignore_errors=True)


def main():
    if len(sys.argv) != 2:
        print("usage: voice_providers_e2e.py <pasclaw-binary>")
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    fake = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=fake.serve_forever, daemon=True).start()
    F = "http://127.0.0.1:%d" % fake.server_address[1]

    # -- a Gemini provider and nothing else --------------------------------------
    gw = Gateway(binary, [{"name": "gemini", "kind": "gemini", "api_key": GKEY, "api_base": F, "model": "m"}])
    b = gw.base
    try:
        code, st = js(b, "GET", "/v1/tts")
        if st.get("engine") != "darian" or not st.get("available") or st.get("setting") != "" or not st.get("has_gemini") \
                or st.get("sends_to") != "":
            fail("Automatic with a Gemini provider is darian: %r" % ({k: st.get(k) for k in ("engine", "available", "voice", "sends_to")},))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "gemini"})
        if st.get("engine") != "gemini" or not st.get("available") or st.get("setting") != "gemini" or not st.get("has_gemini") \
                or st.get("voice") != "Kore" or "Google" not in st.get("sends_to", "") or "gemini" not in st.get("engines", []):
            fail("gemini chosen with a Gemini provider: %r" % ({k: st.get(k) for k in ("engine", "available", "voice", "sends_to")},))
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "## Done\n\nThe **build** passed."})
        if code != 200 or ctype != "audio/wav" or raw != wav():
            fail("speaking through Gemini: %d %s %d bytes" % (code, ctype, len(raw)))
        h = HITS[-1]
        if h["goog"] != GKEY or "/v1beta/models/gemini-3.8-flash-tts:generateContent" not in h["path"]:
            fail("the Gemini request: %r %r" % (h["path"], h["goog"][:6]))
        gc = h["body"].get("generationConfig", {})
        if h["body"]["contents"][0]["parts"][0]["text"] != "Done. The build passed." or gc.get("responseModalities") != ["AUDIO"] \
                or gc["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"] != "Kore":
            fail("what Gemini was asked to say: %r" % (h["body"],))
        MODE["gemini"] = "pcm"
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "Hi."})
        if code != 200 or ctype != "audio/wav" or raw[:4] != b"RIFF" or int.from_bytes(raw[24:28], "little") != 24000 or raw[44:] != b"\x05\x06" * 300:
            fail("raw samples from Gemini come back as a WAV file: %d %s %r" % (code, ctype, raw[:12]))
        MODE["gemini"] = "ok"
        code, st = js(b, "POST", "/v1/tts/config", {"gemini_voice": "Puck", "gemini_model": "gemini-x-tts"})
        call(b, "POST", "/v1/tts", {"text": "Hi."})
        h = HITS[-1]
        if "gemini-x-tts" not in h["path"] or h["body"]["generationConfig"]["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"] != "Puck":
            fail("the chosen Gemini voice and model: %r" % (h["path"],))
        # dictation
        code, st = js(b, "GET", "/v1/stt")
        if st.get("engine") != "gemini" or not st.get("available") or "gemini" not in st.get("engines", []):
            fail("dictation, Automatic with a Gemini provider: %r" % ({k: st.get(k) for k in ("engine", "available")},))
        code, j = js(b, "POST", "/v1/stt?language=de", wav(), "audio/wav")
        h = HITS[-1]
        parts = h["body"]["contents"][0]["parts"]
        if code != 200 or j.get("text") != "heard by gemini":
            fail("transcribing through Gemini (a thought part is not the transcript): %d %r" % (code, j))
        if "gemini-flash-lite-latest" not in h["path"] or parts[1]["inlineData"]["mimeType"] != "audio/wav" \
                or base64.b64decode(parts[1]["inlineData"]["data"]) != wav() or "de" not in parts[0]["text"]:
            fail("what Gemini was sent to transcribe: %r" % (h["path"],))
        MODE["gemini"] = "down"
        code, j = js(b, "POST", "/v1/tts", {"text": "Hi again."})
        if code != 502 or "internal trouble" not in j.get("error", ""):
            fail("Gemini failing: %d %r" % (code, j))
        MODE["gemini"] = "ok"
        js(b, "POST", "/v1/tts/config", {"engine": "off"})
        code, j = js(b, "POST", "/v1/tts", {"text": "Hi."})
        if code != 503 or "setup" in j:
            fail("off stays off with a Gemini provider: %d %r" % (code, j))
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "openai"})
        if st.get("available") or "OpenAI" not in st.get("reason", ""):
            fail("openai chosen with no OpenAI provider and no server: %r" % (st.get("reason"),))
        print("  ok: a Gemini provider alone: Automatic reads aloud with darian; chosen, Gemini reads aloud, and Automatic dictation transcribes through it; voice, model, failures")
    finally:
        gw.stop()

    # -- a Gemini provider whose key is refused ------------------------------------
    gw = Gateway(binary, [{"name": "gemini", "kind": "gemini", "api_key": "AIza-wrong", "api_base": F}])
    try:
        js(gw.base, "POST", "/v1/tts/config", {"engine": "gemini"})
        code, j = js(gw.base, "POST", "/v1/tts", {"text": "Hi."})
        if code != 503 or "did not accept the API key" not in j.get("error", ""):
            fail("a refused Gemini key: %d %r" % (code, j))
        print("  ok: a refused key is a 503 that says so")
    finally:
        gw.stop()

    # -- OpenAI itself, another OpenAI-compatible provider, and a server of one's own --
    gw = Gateway(binary, [{"name": "groq", "kind": "openai", "api_key": "gsk-x", "api_base": "https://api.groq.com/openai/v1"}])
    try:
        code, st = js(gw.base, "GET", "/v1/tts")
        if st.get("engine") != "darian" or st.get("has_openai"):
            fail("another OpenAI-compatible provider is not assumed to speak: %r" % ({k: st.get(k) for k in ("engine", "available", "has_openai")},))
        code, st = js(gw.base, "POST", "/v1/tts/config", {"engine": "openai", "openai_base_url": F + "/mine/v1", "openai_api_key": SKEY,
                                                           "openai_model": "chatterbox", "openai_voice": "narrator"})
        if code != 200 or st.get("engine") != "openai" or not st.get("available") or st.get("voice") != "narrator" \
                or not st.get("openai_has_key") or F + "/mine/v1" not in st.get("sends_to", ""):
            fail("a speech server of one's own: %d %r" % (code, {k: st.get(k) for k in ("engine", "available", "voice", "sends_to")}))
        code, ctype, raw = call(gw.base, "POST", "/v1/tts", {"text": "The **build** passed."})
        h = HITS[-1]
        if code != 200 or ctype != "audio/wav" or raw != wav(600):
            fail("speaking through the server: %d %s %d" % (code, ctype, len(raw)))
        if h["path"] != "/mine/v1/audio/speech" or h["auth"] != "Bearer " + SKEY or \
                h["body"] != {"model": "chatterbox", "input": "The build passed.", "voice": "narrator", "response_format": "wav"}:
            fail("what the server was asked: %r %r" % (h["path"], h["body"]))
        with open(os.path.join(gw.home, "config.json")) as f:
            saved = json.load(f)["tts"]
        if saved.get("openai_api_key") != SKEY:
            fail("the server's key is saved: %r" % (list(saved),))
        code, cfg = js(gw.base, "GET", "/v1/config")
        js(gw.base, "POST", "/v1/tts/config", {"openai_api_key": "bad"})
        code, j = js(gw.base, "POST", "/v1/tts", {"text": "Hi."})
        if code != 503 or "did not accept the API key" not in j.get("error", ""):
            fail("a key the server refuses: %d %r" % (code, j))
        print("  ok: another OpenAI-compatible provider is not used; a speech server of one's own is, with its key, model and voice")
    finally:
        gw.stop()

    gw = Gateway(binary, [{"name": "openai", "kind": "openai", "api_key": OKEY, "api_base": ""}])
    try:
        code, st = js(gw.base, "GET", "/v1/tts")
        if st.get("engine") != "darian" or not st.get("has_openai") or st.get("sends_to") != "":
            fail("Automatic with an OpenAI provider is darian: %r" % ({k: st.get(k) for k in ("engine", "available", "voice", "sends_to")},))
        code, st = js(gw.base, "POST", "/v1/tts/config", {"engine": "openai"})
        if st.get("engine") != "openai" or not st.get("available") or not st.get("has_openai") or st.get("voice") != "alloy" \
                or "OpenAI" not in st.get("sends_to", ""):
            fail("openai chosen with an OpenAI provider: %r" % ({k: st.get(k) for k in ("engine", "available", "voice", "sends_to")},))
        print("  ok: an OpenAI provider alone: Automatic is darian; chosen, OpenAI reads aloud")
    finally:
        gw.stop()

    # A provider base saved without /v1 (https://api.openai.com) still reaches
    # /v1/audio/speech.
    gw = Gateway(binary, [{"name": "openai", "kind": "openai", "api_key": OKEY, "api_base": F + "/openai/api.openai.com/"}])
    try:
        js(gw.base, "POST", "/v1/tts/config", {"engine": "openai"})
        code, ctype, raw = call(gw.base, "POST", "/v1/tts", {"text": "Hi."})
        h = HITS[-1]
        if code != 200 or ctype != "audio/wav" or h["path"] != "/openai/api.openai.com/v1/audio/speech" \
                or h["auth"] != "Bearer " + OKEY:
            fail("an OpenAI provider base without /v1: %d %s %r" % (code, ctype, h["path"]))
        print("  ok: an OpenAI provider base saved without /v1 still reaches /v1/audio/speech")
    finally:
        gw.stop()

    # Gemini set up as an OpenAI-compatible provider at Google's address: the
    # key is a Gemini key all the same.
    gw = Gateway(binary, [{"name": "google", "kind": "openai", "api_key": GKEY,
                           "api_base": "https://generativelanguage.googleapis.com/v1beta/openai", "model": "m"}])
    try:
        code, st = js(gw.base, "GET", "/v1/tts")
        if not st.get("has_gemini") or st.get("engine") != "darian" or st.get("has_openai"):
            fail("Gemini as an OpenAI-compatible provider: %r" % ({k: st.get(k) for k in ("engine", "has_gemini", "has_openai")},))
        print("  ok: Gemini set up as an OpenAI-compatible provider is still a Gemini key for speech")
    finally:
        gw.stop()

    # -- Replicate through its MCP server, with no API key -----------------------------
    mlog = tempfile.mktemp(prefix="pasclaw-voice-mcp-", suffix=".log")
    fake_mcp = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_replicate_mcp.py")
    gw = Gateway(binary, [], mcp=[{"name": "replicate", "cmd": sys.executable,
                                   "args": "%s %s %s/qwen.wav" % (fake_mcp, mlog, F), "enabled": True}])
    try:
        st = {}
        for _ in range(80):
            code, st = js(gw.base, "GET", "/v1/tts")
            if st.get("replicate_mcp"):
                break
            time.sleep(0.25)
        # signed in, Automatic is still darian; chosen, Replicate speaks through MCP
        if not st.get("replicate_mcp") or st.get("engine") != "darian" or st.get("key_source") != "mcp:replicate":
            fail("Replicate signed in through MCP, Automatic: %r" % ({k: st.get(k) for k in ("engine", "available", "key_source", "replicate_mcp", "reason")},))
        code, st = js(gw.base, "POST", "/v1/tts/config", {"engine": "replicate"})
        if st.get("engine") != "replicate" or not st.get("available") or st.get("key_source") != "mcp:replicate":
            fail("Replicate signed in through MCP, no key: %r" % ({k: st.get(k) for k in ("engine", "available", "key_source", "replicate_mcp", "reason")},))
        before = len(HITS)
        code, ctype, raw = call(gw.base, "POST", "/v1/tts", {"text": "The **build** passed."})
        if code != 200 or ctype != "audio/wav" or raw != wav():
            fail("speaking through the MCP server: %d %s %r" % (code, ctype, raw[:200]))
        if any(h["path"].endswith("/predictions") for h in HITS[before:]):
            fail("with no key nothing should go to Replicate's API")
        with open(mlog) as f:
            calls = [json.loads(x) for x in f if x.strip()]
        if [c["tool"] for c in calls] != ["create_predictions", "get_predictions"] \
                or calls[0]["args"].get("version") != "minimax/speech-2.8-turbo" \
                or calls[0]["args"]["input"].get("text") != "The build passed." \
                or calls[1]["args"] != {"prediction_id": "pred1"}:
            fail("what the MCP server was asked: %r" % (calls,))
        # the same reply asked for again comes from what was kept: nothing new is run
        code, ctype, raw = call(gw.base, "POST", "/v1/tts", {"text": "The **build** passed."})
        with open(mlog) as f:
            again = [json.loads(x) for x in f if x.strip()]
        if code != 200 or raw != wav() or len(again) != len(calls):
            fail("the same reply again should come from the cache: %d, %d calls then, %d now" % (code, len(calls), len(again)))
        code, j = js(gw.base, "POST", "/v1/tts", {"text": "Please fall over."})
        if code == 200 or "the model fell over" not in j.get("error", ""):
            fail("a prediction that fails says why: %d %r" % (code, j))
        code, st2 = js(gw.base, "GET", "/v1/stt")
        if st2.get("engine") != "replicate" or not st2.get("available"):
            fail("dictation with Replicate through MCP: %r" % ({k: st2.get(k) for k in ("engine", "available", "reason")},))
        code, ctype, raw = call(gw.base, "POST", "/v1/stt", wav(), "audio/wav")
        j = json.loads(raw)
        with open(mlog) as f:
            calls = [json.loads(x) for x in f if x.strip()]
        made = [c for c in calls if c["tool"] == "create_predictions"][-1]["args"]
        if code != 200 or j.get("text") != "heard through mcp" or made.get("version") != "ver-incredibly-fast-whisper" \
                or not made["input"].get("audio", "").startswith("data:audio/wav;base64,"):
            fail("dictation through the MCP server: %d %r %r" % (code, j, {k: str(v)[:40] for k, v in made.get("input", {}).items()}))
        # an API key only: the MCP sign-in is then not used
        code, st = js(gw.base, "POST", "/v1/tts/config", {"replicate_via": "key"})
        if code != 200 or st.get("replicate_via") != "key" or st.get("has_key") or st.get("engine") == "replicate":
            fail("replicate_via key with no key: %d %r" % (code, {k: st.get(k) for k in ("replicate_via", "has_key", "engine")}))
        code, st = js(gw.base, "POST", "/v1/tts/config", {"replicate_via": "mcp", "engine": "replicate"})
        if code != 200 or st.get("engine") != "replicate" or not st.get("available") or st.get("key_source") != "mcp:replicate":
            fail("replicate_via mcp: %d %r" % (code, {k: st.get(k) for k in ("replicate_via", "engine", "available", "key_source")}))
        code, j = js(gw.base, "POST", "/v1/tts/config", {"replicate_via": "carrier pigeon"})
        if code != 400:
            fail("an unknown replicate_via should be refused: %d" % code)
        print("  ok: Replicate signed in through its MCP server, no API key: it speaks and takes dictation through the server; replicate_via picks key or mcp")
    finally:
        gw.stop()
        if os.path.exists(mlog):
            os.remove(mlog)

    # the MCP sign-in asked for, and no such server
    gw = Gateway(binary, [])
    try:
        code, st = js(gw.base, "POST", "/v1/tts/config", {"replicate_via": "mcp", "engine": "replicate"})
        if st.get("available") or "MCP" not in st.get("reason", ""):
            fail("replicate_via mcp with no server: %r" % ({k: st.get(k) for k in ("available", "reason")},))
        print("  ok: asked to use the MCP server with none connected: the reason says so")
    finally:
        gw.stop()

    # -- Qwen3-TTS on Replicate ------------------------------------------------------
    gw = Gateway(binary, [], REPLICATE_API_BASE=F, REPLICATE_API_TOKEN=RKEY)
    try:
        code, st = js(gw.base, "POST", "/v1/tts/config", {"replicate_model": "qwen3-tts"})
        if code != 200 or st.get("engine") != "replicate" or st.get("replicate_model") != "qwen3-tts" or st.get("voice") != "Serena" \
                or "Vivian" not in st.get("qwen_voices", []) or "Qwen3" not in st.get("sends_to", ""):
            fail("Qwen3-TTS chosen: %d %r" % (code, {k: st.get(k) for k in ("engine", "replicate_model", "voice", "sends_to")}))
        code, ctype, raw = call(gw.base, "POST", "/v1/tts", {"text": "The **build** passed."})
        h = [x for x in HITS if x["path"].endswith("/predictions")][-1]
        if code != 200 or ctype != "audio/wav" or raw != wav():
            fail("speaking with Qwen3-TTS: %d %s %d" % (code, ctype, len(raw)))
        if h["path"] != "/v1/models/qwen/qwen3-tts/predictions" or h["auth"] != "Bearer " + RKEY or \
                h["body"].get("input") != {"text": "The build passed.", "mode": "custom_voice", "speaker": "Serena", "language": "auto"}:
            fail("the Qwen3-TTS request: %r %r" % (h["path"], h["body"]))
        js(gw.base, "POST", "/v1/tts/config", {"voice": "Ryan"})
        call(gw.base, "POST", "/v1/tts", {"text": "Hi.", "voice": "Wise_Woman"})
        h = [x for x in HITS if x["path"].endswith("/predictions")][-1]
        if h["body"]["input"]["speaker"] != "Ryan":
            fail("a voice that is not one of Qwen's falls back to the chosen speaker: %r" % (h["body"]["input"],))
        code, j = js(gw.base, "POST", "/v1/tts/config", {"replicate_model": "espeak"})
        if code != 400:
            fail("an unknown Replicate model: %d %r" % (code, j))
        code, st = js(gw.base, "POST", "/v1/tts/config", {"replicate_model": ""})
        call(gw.base, "POST", "/v1/tts", {"text": "Hi."})
        h = [x for x in HITS if x["path"].endswith("/predictions")][-1]
        if "minimax/speech-2.8-turbo" not in h["path"] or "voice_id" not in h["body"]["input"]:
            fail("back to MiniMax: %r" % (h["path"],))
        print("  ok: Qwen3-TTS on Replicate: its request and speakers; MiniMax again when unset")
    finally:
        gw.stop()
        fake.shutdown()
    print("OK")


if __name__ == "__main__":
    main()
