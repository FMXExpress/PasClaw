#!/usr/bin/env python3
"""Reading aloud: GET /v1/tts, POST /v1/tts, POST /v1/tts/config.

A fake Replicate answers the MiniMax speech prediction and serves the audio
file. Against a real gateway:

  - with no key, the status says reading aloud is unavailable and why, and
    POST /v1/tts is a 503 with the same words (no call is made);
  - a key saved through POST /v1/tts/config works at once (no restart), is
    written to config.json, and never comes back: not from the status, not
    from GET /v1/config (masked);
  - POST /v1/tts returns the audio bytes as audio/mpeg; Replicate saw the
    Bearer key, the configured voice and the text cleaned for speaking
    (no code block, no markdown marks, no link target);
  - a voice in the request wins over the configured one;
  - a prediction that is not finished is polled until it is; one that
    failed is a 502 carrying Replicate's error; a refused key is a 503;
  - engine "off" stops it (503) and "auto" brings it back; an unknown
    engine is a 400; empty text is a 400;
  - a key only in REPLICATE_API_TOKEN works too, and the status names
    where it came from.

usage: tts_e2e.py <pasclaw-binary>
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
import urllib.error
import urllib.request

AUDIO = b"ID3\x04\x00fake-mp3-bytes-" + bytes(range(256)) * 8
KEYS = ("r8_cfgkey_q7", "r8_envkey_q7")
HITS = []          # (method, path, authorization, body)
STATE = {"mode": "done", "polls": 0, "port": 0}


class Replicate(http.server.BaseHTTPRequestHandler):
    def _json(self, code, obj):
        out = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        body = self.rfile.read(n).decode()
        HITS.append(("POST", self.path, self.headers.get("Authorization", ""), body))
        base = "http://127.0.0.1:%d" % STATE["port"]
        if self.path != "/v1/models/minimax/speech-2.8-turbo/predictions":
            return self._json(404, {"detail": "no such model"})
        if STATE["mode"] == "refuse":
            return self._json(401, {"title": "Unauthenticated", "detail": "You did not pass a valid authentication token"})
        if STATE["mode"] == "fail":
            return self._json(201, {"id": "p1", "status": "failed", "error": "text contains a blocked word"})
        if STATE["mode"] == "stuck":
            return self._json(201, {"id": "p3", "status": "processing", "output": None,
                                    "urls": {"get": base + "/v1/predictions/p3"}})
        if STATE["mode"] == "slow":
            STATE["polls"] = 0
            return self._json(201, {"id": "p2", "status": "processing", "output": None,
                                    "urls": {"get": base + "/v1/predictions/p2"}})
        return self._json(201, {"id": "p0", "status": "succeeded", "output": base + "/out/speech.mp3"})

    def do_GET(self):
        HITS.append(("GET", self.path, self.headers.get("Authorization", ""), ""))
        base = "http://127.0.0.1:%d" % STATE["port"]
        if self.path == "/v1/predictions/p3":
            time.sleep(4)          # a slow poll, and never finished
            return self._json(200, {"id": "p3", "status": "processing",
                                    "urls": {"get": base + "/v1/predictions/p3"}})
        if self.path == "/v1/predictions/p2":
            STATE["polls"] += 1
            if STATE["polls"] < 2:
                return self._json(200, {"id": "p2", "status": "processing",
                                        "urls": {"get": base + "/v1/predictions/p2"}})
            return self._json(200, {"id": "p2", "status": "succeeded", "output": base + "/out/speech.mp3"})
        if self.path == "/out/speech.mp3":
            self.send_response(200)
            self.send_header("Content-Type", "audio/mpeg")
            self.send_header("Content-Length", str(len(AUDIO)))
            self.end_headers()
            self.wfile.write(AUDIO)
            return
        self._json(404, {"detail": "not found"})

    def log_message(self, *a):
        pass


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


LOG = [None]


def fail(msg):
    print("FAIL: " + msg)
    if LOG[0] and os.path.exists(LOG[0]):
        print("---- gateway log (tail) ----\n" + "".join(open(LOG[0], errors="replace").readlines()[-20:]))
    sys.exit(1)


def call(base, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return r.status, r.headers.get("Content-Type", ""), r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", ""), e.read()


def js(base, method, path, body=None):
    code, _, raw = call(base, method, path, body)
    text = raw.decode(errors="replace")
    for k in KEYS:
        if k in text:
            fail("a key came back from %s %s: %s" % (method, path, text[:300]))
    try:
        return code, json.loads(text)
    except ValueError:
        return code, {}


class Gateway:
    def __init__(self, binary, home, **extra_env):
        self.port = free_port()
        self.home = home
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


def posts():
    return [h for h in HITS if h[0] == "POST"]


def main():
    binary = os.path.abspath(sys.argv[1])
    fake_port = free_port()
    STATE["port"] = fake_port
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", fake_port), Replicate)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    fake = "http://127.0.0.1:%d" % fake_port

    home = tempfile.mkdtemp(prefix="pasclaw-tts-e2e-")
    home2 = tempfile.mkdtemp(prefix="pasclaw-tts-e2e-env-")
    gw = gw2 = None
    try:
        gw = Gateway(binary, home, REPLICATE_API_BASE=fake)
        b = gw.base

        # -- nothing set up: the Darian voice built in ---------------------
        code, st = js(b, "GET", "/v1/tts")
        if code != 200 or st.get("available") is not True or st.get("engine") != "darian" \
                or st.get("voice") != "clear" or st.get("sends_to") != "" or "darian" not in st.get("engines", []) \
                or st.get("darian_voices") != ["clear", "nano", "pico"]:
            fail("status with nothing set up: %d %r" % (code, {k: st.get(k) for k in ("engine", "available", "voice", "reason")}))
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "The light is on.\n\u23fa shell_exec(ls)\n\u23bf 3 files"})
        if code != 200 or not ctype.startswith("audio/wav") or raw[:4] != b"RIFF" or raw[8:12] != b"WAVE" \
                or len(raw) < 44 + 2 * 12000 or posts():
            fail("speaking with the Darian voice: %d %s %d bytes" % (code, ctype, len(raw)))
        rate = int.from_bytes(raw[24:28], "little")
        if rate != 24000:
            fail("the Darian voice's rate: %d" % rate)
        code, ctype, raw2 = call(b, "POST", "/v1/tts", {"text": "The light is on."})
        if code != 200 or raw2 != raw:
            fail("the tool lines were spoken, or the voice is not the same each time: %d %d/%d bytes" % (code, len(raw2), len(raw)))
        code, j = js(b, "POST", "/v1/tts", {"text": "\u041f\u0440\u0438\u0432\u0435\u0442, \u043a\u0430\u043a \u0434\u0435\u043b\u0430?"})
        if code != 400 or "English" not in j.get("error", ""):
            fail("text that is not English: %d %r" % (code, j))
        code, st = js(b, "POST", "/v1/tts/config", {"darian_voice": "loud"})
        if code != 400:
            fail("an unknown darian voice should be refused: %d %r" % (code, st))
        code, st = js(b, "POST", "/v1/tts/config", {"darian_voice": "pico"})
        if code != 200 or st.get("voice") != "pico" or st.get("engine") != "darian":
            fail("picking the pico voice: %d %r" % (code, st.get("voice")))
        code, ctype, raw3 = call(b, "POST", "/v1/tts", {"text": "The light is on."})
        if code != 200 or raw3 == raw or raw3[:4] != b"RIFF":
            fail("pico should speak, and not as clear does: %d" % code)
        print("  ok: nothing set up -> the Darian voice built in: WAV at 24 kHz, no call made, tool lines not spoken,"
              " English only, the voice picked is used")

        # -- no key --------------------------------------------------------
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "replicate", "darian_voice": ""})
        if code != 200 or st.get("setting") != "replicate":
            fail("choosing replicate: %d %r" % (code, st))
        code, st = js(b, "GET", "/v1/tts")
        if code != 200 or st.get("available") is not False or st.get("has_key") is not False \
                or "Replicate API key" not in st.get("reason", "") or st.get("engine") != "off" \
                or "Wise_Woman" not in st.get("voices", []):
            fail("status with no key: %d %r" % (code, st))
        code, j = js(b, "POST", "/v1/tts", {"text": "Hello."})
        if code != 503 or "Replicate API key" not in j.get("error", "") or posts():
            fail("speaking with no key: %d %r hits=%r" % (code, j, HITS))
        if j.get("setup") is not True or "Hello" not in j.get("text", ""):
            fail("nothing set up should say so and carry the text: %r" % (j,))
        print("  ok: no key -> unavailable with the reason, 503, no call made")
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "auto"})
        if code != 200 or st.get("setting") != "":
            fail("back to automatic: %d %r" % (code, st))

        # -- a key saved from a client works at once ------------------------
        # on Automatic, a new key saved without an engine chooses replicate
        # (Automatic itself is the Darian voice, whatever keys there are)
        code, st = js(b, "POST", "/v1/tts/config", {"replicate_api_key": "r8_cfgkey_q7", "voice": "Deep_Voice_Man"})
        if code != 200 or st.get("available") is not True or st.get("engine") != "replicate" \
                or st.get("setting") != "replicate" or st.get("automatic") != "darian" \
                or st.get("key_source") != "config.json" or st.get("voice") != "Deep_Voice_Man":
            fail("saving the key: %d %r" % (code, st))
        disk = json.load(open(os.path.join(home, "config.json")))
        if disk.get("tts", {}).get("replicate_api_key") != "r8_cfgkey_q7" or disk["tts"].get("voice") != "Deep_Voice_Man" \
                or disk["tts"].get("engine") != "replicate":
            fail("config.json after saving: %r" % disk.get("tts"))
        code, cfg = js(b, "GET", "/v1/config")
        shown = (cfg.get("tts") or {}).get("replicate_api_key", "")
        if code != 200 or not shown or shown.startswith("r8_"):
            fail("GET /v1/config should show the key masked: %d %r" % (code, cfg.get("tts")))
        print("  ok: a saved key is live, on disk, and masked in GET /v1/config")

        # -- speak ----------------------------------------------------------
        text = ("## Result\n\nThe build **passed**. See [the log](https://example.com/log/123).\n\n"
                "```pascal\nWriteLn('secret-code-line');\n```\n\n- next: `make test`\n")
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": text})
        if code != 200 or not ctype.startswith("audio/mpeg") or raw != AUDIO:
            fail("speaking: %d %s %d bytes (%r)" % (code, ctype, len(raw), raw[:200]))
        p = posts()[-1]
        inp = json.loads(p[3]).get("input", {})
        said = inp.get("text", "")
        if p[2] != "Bearer r8_cfgkey_q7" or inp.get("voice_id") != "Deep_Voice_Man" or inp.get("audio_format") != "mp3":
            fail("what Replicate was sent: auth=%r input=%r" % (p[2][:12], inp))
        for bad in ("secret-code-line", "**", "example.com", "```", "##", "`"):
            if bad in said:
                fail("the spoken text still has %r: %r" % (bad, said))
        for good in ("Result.", "The build passed.", "the log", "Code omitted.", "next: make test."):
            if good not in said:
                fail("the spoken text lost %r: %r" % (good, said))
        print("  ok: audio bytes back; Replicate saw the key, the voice and speakable text")

        code, _, raw = call(b, "POST", "/v1/tts", {"text": "Hi there.", "voice": "Calm_Woman"})
        if code != 200 or json.loads(posts()[-1][3])["input"]["voice_id"] != "Calm_Woman":
            fail("a voice in the request: %d" % code)
        print("  ok: a voice in the request wins")

        # -- not finished yet: polled ---------------------------------------
        STATE["mode"] = "slow"
        code, ctype, raw = call(b, "POST", "/v1/tts", {"text": "Wait for it."})
        if code != 200 or raw != AUDIO or STATE["polls"] < 2:
            fail("a prediction still processing: %d polls=%d %r" % (code, STATE["polls"], raw[:200]))
        polled = [h for h in HITS if h[1] == "/v1/predictions/p2"]
        if not polled or polled[-1][2] != "Bearer r8_cfgkey_q7":
            fail("the poll did not carry the key")
        audio_gets = [h for h in HITS if h[1] == "/out/speech.mp3"]
        if any(h[2] for h in audio_gets):
            fail("the audio download carried the key (it goes to a file host)")
        print("  ok: an unfinished prediction is polled; the file fetch carries no key")

        # never finished, and each poll takes 4 s: the 45 s deadline is by the
        # clock (counting only the sleeps between polls it ran for minutes)
        STATE["mode"] = "stuck"
        t0 = time.time()
        code, j = js(b, "POST", "/v1/tts", {"text": "Never done."})
        took = time.time() - t0
        if code != 502 or "did not finish in time" not in j.get("error", "") or took > 60:
            fail("a prediction that never finishes: %d %r after %.0f s" % (code, j, took))
        print("  ok: a prediction that never finishes gives up at the deadline (%.0f s), slow polls included" % took)

        STATE["mode"] = "fail"
        code, j = js(b, "POST", "/v1/tts", {"text": "Bad."})
        if code != 502 or "blocked word" not in j.get("error", ""):
            fail("a failed prediction: %d %r" % (code, j))
        STATE["mode"] = "refuse"
        code, j = js(b, "POST", "/v1/tts", {"text": "Bad key."})
        if code != 503 or "did not accept the API key" not in j.get("error", ""):
            fail("a refused key: %d %r" % (code, j))
        STATE["mode"] = "done"
        print("  ok: failed -> 502 with Replicate's error; refused key -> 503")

        # -- off / auto / bad input -----------------------------------------
        n = len(posts())
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "off"})
        if code != 200 or st.get("available") is not False or st.get("setting") != "off":
            fail("engine off: %d %r" % (code, st))
        code, j = js(b, "POST", "/v1/tts", {"text": "Hello."})
        if code != 503 or "turned off" not in j.get("error", "") or len(posts()) != n:
            fail("speaking while off: %d %r" % (code, j))
        if "setup" in j or "text" in j:
            fail("turned off is a choice: no setup offer and no text for a client's own voice: %r" % (j,))
        code, st = js(b, "POST", "/v1/stt/config", {"engine": "off"})
        if code != 200:
            fail("dictation off: %d %r" % (code, st))
        code, j = js(b, "POST", "/v1/stt", {"audio": "stand-in"})
        if code != 503 or "setup" in j:
            fail("dictating while off should be a plain 503: %d %r" % (code, j))
        js(b, "POST", "/v1/stt/config", {"engine": "auto"})
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "auto"})
        if code != 200 or st.get("available") is not True or st.get("replicate_voice") != "Deep_Voice_Man" \
                or st.get("has_key") is not True or st.get("engine") != "darian" or st.get("sends_to") != "":
            fail("engine auto again (voice and key kept, and Automatic is darian): %d %r" % (code, st))
        # the Windows voices: accepted as a setting anywhere, and on a PasClaw
        # that is not on Windows the status and the route say there are none
        if os.name != "nt":
            code, st = js(b, "POST", "/v1/tts/config", {"engine": "windows", "windows_voice": "Microsoft Zira"})
            if code != 200 or st.get("available") is not False or st.get("setting") != "windows" \
                    or st.get("windows_available") is not False or st.get("windows_voices") != [] \
                    or "runs on" not in st.get("reason", ""):
                fail("engine windows off Windows: %d %r" % (code, st))
            if json.load(open(os.path.join(home, "config.json")))["tts"].get("windows_voice") != "Microsoft Zira":
                fail("windows_voice was not saved")
            code, j = js(b, "POST", "/v1/tts", {"text": "Hello."})
            if code != 503 or "Windows voices" not in j.get("error", "") or len(posts()) != n:
                fail("speaking with engine windows off Windows: %d %r" % (code, j))
            code, st = js(b, "POST", "/v1/tts/config", {"engine": "auto"})
            if code != 200 or st.get("engine") != "darian":
                fail("back to automatic: %d %r" % (code, st))
            print("  ok: engine windows is saved anywhere; off Windows it says there are no such voices, and nothing is called")
        code, j = js(b, "POST", "/v1/tts/config", {"engine": "piper"})
        if code != 400:
            fail("an unknown engine: %d %r" % (code, j))
        code, j = js(b, "POST", "/v1/tts", {"text": "   \n"})
        if code != 400 or len(posts()) != n:
            fail("empty text: %d %r" % (code, j))
        # the masked value sent back keeps the key
        # (and, being no new key, it leaves Automatic as it is)
        code, st = js(b, "POST", "/v1/tts/config", {"replicate_api_key": shown, "voice": ""})
        disk = json.load(open(os.path.join(home, "config.json")))
        if code != 200 or disk.get("tts", {}).get("replicate_api_key") != "r8_cfgkey_q7" \
                or st.get("replicate_voice") != "Wise_Woman" or st.get("setting") != "" or st.get("engine") != "darian":
            fail("the masked key sent back: %d %r disk=%r" % (code, st, disk.get("tts")))
        # a request that names Automatic is taken as it says, key or not
        code, st = js(b, "POST", "/v1/tts/config", {"engine": "auto", "replicate_api_key": "r8_cfgkey_q7"})
        if code != 200 or st.get("setting") != "" or st.get("engine") != "darian":
            fail("engine auto named with a key: %d %r" % (code, st))
        print("  ok: off stops it, auto restores it, bad engine and empty text are 400s, masked key is kept")
        gw.stop()

        # -- key from the environment ---------------------------------------
        gw2 = Gateway(binary, home2, REPLICATE_API_BASE=fake, REPLICATE_API_TOKEN="r8_envkey_q7")
        # a key in the environment alone does not send Automatic to the cloud
        code, st = js(gw2.base, "GET", "/v1/tts")
        if code != 200 or st.get("available") is not True or st.get("key_source") != "env:REPLICATE_API_TOKEN" \
                or st.get("engine") != "darian" or st.get("sends_to") != "":
            fail("status with the key in the environment: %d %r" % (code, st))
        n2 = len(posts())
        code, ctype, raw = call(gw2.base, "POST", "/v1/tts", {"text": "From the environment."})
        if code != 200 or not ctype.startswith("audio/wav") or len(posts()) != n2:
            fail("Automatic with the environment's key should be darian, with no call: %d %s" % (code, ctype))
        if "tts" in json.load(open(os.path.join(home2, "config.json"))):
            fail("the environment's key was written to config.json")
        # chosen, Replicate speaks with it
        code, st = js(gw2.base, "POST", "/v1/tts/config", {"engine": "replicate"})
        if code != 200 or st.get("engine") != "replicate" or st.get("key_source") != "env:REPLICATE_API_TOKEN":
            fail("choosing replicate with the key in the environment: %d %r" % (code, st))
        code, ctype, raw = call(gw2.base, "POST", "/v1/tts", {"text": "From the environment."})
        if code != 200 or raw != AUDIO or posts()[-1][2] != "Bearer r8_envkey_q7":
            fail("speaking with the environment's key: %d" % code)
        if "replicate_api_key" in json.load(open(os.path.join(home2, "config.json"))).get("tts", {}):
            fail("the environment's key was written to config.json")
        print("  ok: REPLICATE_API_TOKEN alone leaves Automatic on darian; chosen, Replicate uses it, and it is not written to config.json")
        print("OK")
    finally:
        for g in (gw, gw2):
            if g:
                g.stop()
        srv.shutdown()
        shutil.rmtree(home, ignore_errors=True)
        shutil.rmtree(home2, ignore_errors=True)


if __name__ == "__main__":
    main()
