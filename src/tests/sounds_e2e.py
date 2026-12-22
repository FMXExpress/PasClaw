#!/usr/bin/env python3
"""Reply sounds through a real gateway: GET /v1/sounds, GET /v1/sounds/<kind>,
POST /v1/sounds/classify, the "sounds" setting saved through PUT
/v1/config, and the "beeps" voice engine on POST /v1/tts.

  - GET /v1/sounds lists the kinds and styles and the setting's defaults;
  - every kind is a valid 24 kHz 8-bit mono WAV, cacheable, the same bytes
    twice; droid with text is longer than the tones and capped; an unknown
    kind is a 404, an unknown style a 400; text over the cap is cut;
  - classify reads the signals first, then the final answer's words, and
    gives back the words the chatter says (no tool lines, no markdown);
  - the setting saved through PUT /v1/config is live at once and written
    to config.json only where it differs from the default;
  - tts.engine "beeps" is listed, needs no key and answers POST /v1/tts
    with a WAV that starts with the reply's earcon.

usage: sounds_e2e.py <pasclaw-binary>
"""
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

LOG = [None]


def fail(msg):
    print("FAIL: " + msg)
    if LOG[0] and os.path.exists(LOG[0]):
        print("---- gateway log (tail) ----\n" + "".join(open(LOG[0], errors="replace").readlines()[-20:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def call(base, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def js(base, method, path, body=None):
    code, _, raw = call(base, method, path, body)
    try:
        return code, json.loads(raw.decode())
    except ValueError:
        return code, {}


def wav_ms(b, what):
    if len(b) < 44 or b[0:4] != b"RIFF" or b[8:16] != b"WAVEfmt ":
        fail(what + ": not a WAV")
    fmt, ch, rate, _, _, bits = struct.unpack("<HHIIHH", b[20:36])
    if (fmt, ch, rate, bits) != (1, 1, 24000, 8):
        fail(what + ": format %r" % ((fmt, ch, rate, bits),))
    if b[36:40] != b"data" or struct.unpack("<I", b[40:44])[0] != len(b) - 44:
        fail(what + ": data size")
    if struct.unpack("<I", b[4:8])[0] != len(b) - 8:
        fail(what + ": RIFF size")
    return (len(b) - 44) // 24


def older_config(binary):
    """A config.json written before Droid had that name says "r2": the
    gateway starts with it as droid, and the next save writes droid."""
    home = tempfile.mkdtemp(prefix="pasclaw-sounds-e2e-old-")
    port = free_port()
    path = os.path.join(home, "config.json")
    with open(path, "w") as f:
        json.dump({"gateway": {"port": port, "bind_addr": "127.0.0.1"}, "sounds": {"style": "r2", "volume": 40}}, f)
    env = {k: v for k, v in os.environ.items() if k not in ("PASCLAW_PROFILE", "REPLICATE_API_TOKEN")}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    LOG[0] = os.path.join(home, "gateway.log")
    with open(LOG[0], "w") as lf:
        proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-tools"],
                                env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
    base = "http://127.0.0.1:%d" % port
    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway with an older config never answered /v1/health")
        code, j = js(base, "GET", "/v1/sounds")
        if code != 200 or (j.get("style"), j.get("volume")) != ("droid", 40):
            fail("a config.json that says r2 does not load as droid: %d %r" % (code, j))
        if json.load(open(path)).get("sounds", {}).get("style") != "r2":
            fail("the file changed before anything was saved")
        code, cfg = js(base, "GET", "/v1/config?source=file")
        if cfg.get("sounds", {}).get("style") != "droid":
            fail("Settings is shown the older name: %r" % cfg.get("sounds"))
        # a save that touches nothing of sounds
        code, j = js(base, "PUT", "/v1/config", cfg)
        if code != 200:
            fail("PUT /v1/config: %d %r" % (code, j))
        saved = json.load(open(path)).get("sounds")
        if saved != {"style": "droid", "volume": 40}:
            fail("the next save did not write droid: %r" % saved)
        ok("a config.json that says r2 loads as droid, and the next save writes droid")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(home, ignore_errors=True)


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "build/pasclaw")
    home = tempfile.mkdtemp(prefix="pasclaw-sounds-e2e-")
    port = free_port()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"gateway": {"port": port, "bind_addr": "127.0.0.1"}}, f)
    env = {k: v for k, v in os.environ.items() if k not in ("PASCLAW_PROFILE", "REPLICATE_API_TOKEN")}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    LOG[0] = os.path.join(home, "gateway.log")
    with open(LOG[0], "w") as lf:
        proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-tools"],
                                env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
    base = "http://127.0.0.1:%d" % port
    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway never answered /v1/health")

        code, j = js(base, "GET", "/v1/sounds")
        kinds = ["done", "yes", "no", "error", "question", "warning", "background"]
        if code != 200 or j.get("kinds") != kinds or j.get("styles") != ["tones", "droid"]:
            fail("GET /v1/sounds: %d %r" % (code, j))
        if (j.get("style"), j.get("volume"), j.get("on_reply"), j.get("on_ask"), j.get("on_failed"), j.get("on_background")) != \
           ("tones", 60, True, True, True, True):
            fail("the defaults: %r" % j)
        ok("GET /v1/sounds: the kinds, the styles and the defaults")

        seen = {}
        for k in kinds:
            code, h, b = call(base, "GET", "/v1/sounds/" + k)
            if code != 200 or h.get("Content-Type", "").split(";")[0] != "audio/wav":
                fail("GET /v1/sounds/%s: %d %r" % (k, code, h))
            if "max-age=86400" not in h.get("Cache-Control", ""):
                fail("%s is not cacheable: %r" % (k, h.get("Cache-Control")))
            ms = wav_ms(b, k)
            if not 150 <= ms <= 600:
                fail("%s is %d ms" % (k, ms))
            if call(base, "GET", "/v1/sounds/" + k)[2] != b:
                fail(k + " differs the second time")
            if b in seen.values():
                fail(k + " is the same as another kind")
            seen[k] = b
            q = urllib.parse.urlencode({"style": "droid", "text": "Yes, all the tests passed."})
            code, h, dr = call(base, "GET", "/v1/sounds/%s?%s" % (k, q))
            drms = wav_ms(dr, k + " droid")
            if code != 200 or drms <= ms + 300 or drms > ms + 110 + 1500 + 60 or dr[44:len(b)] != b[44:]:
                fail("%s droid: %d, %d ms against %d" % (k, code, drms, ms))
            # droid was called r2: an older client still asks by that name
            for old in ("r2", "R2"):
                q = urllib.parse.urlencode({"style": old, "text": "Yes, all the tests passed."})
                code, h, alias = call(base, "GET", "/v1/sounds/%s?%s" % (k, q))
                if code != 200 or alias != dr:
                    fail("%s style=%s is not style=droid: %d, %d bytes against %d" % (k, old, code, len(alias), len(dr)))
            if call(base, "GET", "/v1/sounds/%s?style=tones&text=hello" % k)[2] != b:
                fail(k + ": tones with text is not the tones")
        ok("every kind: a valid WAV of 150..600 ms, cacheable, deterministic, distinct; droid adds capped chatter, and style=r2 is the same bytes")

        code, _, b = call(base, "GET", "/v1/sounds/beep")
        if code != 404 or b"no sound called" not in b:
            fail("an unknown kind: %d %r" % (code, b[:200]))
        code, _, b = call(base, "GET", "/v1/sounds/yes?style=loud")
        if code != 400 or b"tones or droid" not in b or b"r2" in b:
            fail("an unknown style: %d %r" % (code, b[:200]))
        long_ = urllib.parse.quote("word " * 2000)
        code, _, b = call(base, "GET", "/v1/sounds/done?style=droid&text=" + long_)
        if code != 200 or wav_ms(b, "long") > 2200:
            fail("a long text: %d" % code)
        ok("an unknown kind is a 404, an unknown style a 400, a long text is capped")

        CALL, RES, ERR = "\u23fa", "\u23bf", "\u2717"
        cases = [
            ({"text": "Yes, it's done."}, "yes"),
            ({"text": "No, that file doesn't exist."}, "no"),
            ({"text": "No errors found; all 42 tests passed."}, "done"),
            ({"text": "The build failed with 3 errors."}, "error"),
            ({"text": "Should I also update the changelog?"}, "question"),
            ({"text": "Warning: this deletes the backups."}, "warning"),
            ({"text": "Let me check for errors.\n%s fs_read(x)\n  %s ok\nAll good." % (CALL, RES)}, "yes"),
            ({"text": "%s make()\n  %s %s exit 2\nFixed it." % (CALL, RES, ERR)}, "warning"),
            ({"text": "Yes, done.", "failed": True}, "error"),
            ({"text": "Done.", "asking": True}, "question"),
            ({"text": "Done.", "tool_failed": True}, "warning"),
            ({"text": "", "background": True}, "background"),
            ({"text": ""}, "done"),
        ]
        for body, want in cases:
            code, j = js(base, "POST", "/v1/sounds/classify", body)
            if code != 200 or j.get("kind") != want:
                fail("classify %r: %d %r, want %s" % (body, code, j, want))
        code, j = js(base, "POST", "/v1/sounds/classify",
                     {"text": "%s fs_read(a)\n  %s 3 lines\n## Done\n\nThe **build** passed.\n```\nmake x\n```" % (CALL, RES)})
        if j.get("say") != "Done. The build passed.":
            fail("what the chatter says: %r" % j)
        code, _, _ = call(base, "POST", "/v1/sounds/classify", None)
        if code != 400:
            fail("classify with no body: %d" % code)
        ok("classify: the signals first, then the final answer's words; say is plain words")

        code, cfg = js(base, "GET", "/v1/config")
        cfg["sounds"] = {"style": "droid", "volume": 35, "on_background": False}
        code, j = js(base, "PUT", "/v1/config", cfg)
        if code != 200:
            fail("PUT /v1/config: %d %r" % (code, j))
        code, j = js(base, "GET", "/v1/sounds")
        if (j.get("style"), j.get("volume"), j.get("on_background"), j.get("on_reply")) != ("droid", 35, False, True):
            fail("the saved setting is not live: %r" % j)
        saved = json.load(open(os.path.join(home, "config.json")))
        if saved.get("sounds") != {"style": "droid", "volume": 35, "on_background": False}:
            fail("config.json: %r" % saved.get("sounds"))
        ok("the sounds setting saves through PUT /v1/config, live, only what differs")

        # a client from before the rename saves the style as r2: taken, and
        # written and reported as droid
        code, cfg = js(base, "GET", "/v1/config?source=file")
        cfg["sounds"] = {"style": "r2", "volume": 35}
        code, j = js(base, "PUT", "/v1/config", cfg)
        if code != 200:
            fail("PUT /v1/config with r2: %d %r" % (code, j))
        code, j = js(base, "GET", "/v1/sounds")
        if j.get("style") != "droid":
            fail("a saved r2 is not reported as droid: %r" % j)
        saved = json.load(open(os.path.join(home, "config.json")))
        if saved.get("sounds") != {"style": "droid", "volume": 35}:
            fail("config.json after saving r2: %r" % saved.get("sounds"))
        ok("a style saved as r2 is written and reported as droid")

        code, st = js(base, "GET", "/v1/tts")
        if "beeps" not in st.get("engines", []):
            fail("beeps is not listed: %r" % st.get("engines"))
        code, st = js(base, "POST", "/v1/tts/config", {"engine": "beeps"})
        if code != 200 or st.get("engine") != "beeps" or not st.get("available") or st.get("sends_to") != "":
            fail("tts engine beeps: %d %r" % (code, st))
        code, h, b = call(base, "POST", "/v1/tts", {"text": "No, that file does not exist."})
        if code != 200 or h.get("Content-Type") != "audio/wav":
            fail("POST /v1/tts with beeps: %d %r" % (code, b[:200]))
        ms = wav_ms(b, "beeps")
        if b[44:len(seen["no"])] != seen["no"][44:] or ms <= wav_ms(seen["no"], "no") + 300:
            fail("beeps does not start with the no earcon and chatter (%d ms)" % ms)
        code, _, b2 = call(base, "POST", "/v1/tts", {"text": "Should I push it?"})
        if code != 200 or b2[44:len(seen["question"])] != seen["question"][44:]:
            fail("beeps for a question")
        ok("tts.engine beeps: listed, no key, POST /v1/tts answers the earcon then chatter")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(home, ignore_errors=True)
    older_config(binary)
    print("sounds e2e: OK")


if __name__ == "__main__":
    main()
