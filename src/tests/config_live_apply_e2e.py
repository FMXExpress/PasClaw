#!/usr/bin/env python3
"""PUT /v1/config says what it applied now and what waits for a restart.

A real gateway, started with reading aloud set to the built-in beeps and a
provider that needs no network to build. Through PUT /v1/config (what the web
UI's Settings and Studio's config editor send):

  - beeps -> darian: the answer lists tts.engine under applied_now, not under
    after_restart, and its note does not ask for a restart; GET /v1/tts then
    says darian and the next POST /v1/tts speaks with it (other audio than
    the beeps gave, no restart in between);
  - dictation auto -> off: stt.engine applied now, and POST /v1/stt is the
    plain "turned off" 503 at once;
  - a sounds change and the ask-before level: applied now;
  - gateway.log_level with them: after_restart, and the note names it;
  - a default_provider the gateway cannot build: applied is false (the
    provider swap failed, as before), default_provider waits for a restart,
    and the voice change saved with it is still applied now -- the note no
    longer says everything waits for a restart.

Needs no network and no downloads.
usage: config_live_apply_e2e.py <pasclaw-binary>
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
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


def call(base, method, path, body=None, raw=None, ctype="application/json"):
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(base + path, data=data, method=method, headers={"Content-Type": ctype})
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return r.status, r.headers.get("Content-Type", ""), r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", ""), e.read()


def js(base, method, path, body=None, **kw):
    code, _, raw = call(base, method, path, body, **kw)
    try:
        return code, json.loads(raw.decode(errors="replace"))
    except ValueError:
        return code, {}


def main():
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-config-live-e2e-")
    port = free_port()
    cfg_path = os.path.join(home, "config.json")
    cfg = {
        "providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:9/v1",
                       "api_key": "sk-x", "model": "m"}],
        "default_provider": "fake", "default_model": "m",
        "gateway": {"port": port, "bind_addr": "127.0.0.1", "log_level": "info"},
        "tts": {"engine": "beeps"},
    }
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    env = {k: v for k, v in os.environ.items()
           if k not in ("PASCLAW_PROFILE", "REPLICATE_API_TOKEN", "REPLICATE_API_BASE")}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    LOG[0] = os.path.join(home, "gateway.log")
    proc = None
    try:
        with open(LOG[0], "w") as lf:
            proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
                                    env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
        b = "http://127.0.0.1:%d" % port
        for _ in range(80):
            try:
                urllib.request.urlopen(b + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway never answered /v1/health")

        code, st = js(b, "GET", "/v1/tts")
        if code != 200 or st.get("engine") != "beeps":
            fail("the gateway should start on beeps: %d %r" % (code, st.get("engine")))
        if "darian" not in st.get("engines", []) or not st.get("darian_available"):
            print("  skip: this build has no Darian voice")
            return
        say = {"text": "Hello there, this is a test of reading aloud."}
        code, ctype, beeps = call(b, "POST", "/v1/tts", say)
        if code != 200 or not beeps.startswith(b"RIFF"):
            fail("beeps should speak a WAV: %d %s %r" % (code, ctype, beeps[:60]))

        def put(c):
            code, j = js(b, "PUT", "/v1/config", c)
            if code != 200 or not j.get("saved"):
                fail("PUT /v1/config: %d %r" % (code, j))
            return j

        # ---- beeps -> darian, applied now ----
        c = json.load(open(cfg_path))
        c["tts"]["engine"] = "darian"
        j = put(c)
        if j.get("applied") is not True:
            fail("the provider swap should go through: %r" % j)
        if j.get("applied_now") != ["tts.engine"] or j.get("after_restart") != []:
            fail("a voice engine change is applied now: %r" % j)
        if "restart" in j.get("note", ""):
            fail("the note should not ask for a restart for a voice change: %r" % j.get("note"))
        if "tts.engine" not in j.get("note", ""):
            fail("the note should name what applied: %r" % j.get("note"))
        code, st = js(b, "GET", "/v1/tts")
        if st.get("engine") != "darian":
            fail("GET /v1/tts after the save: %r" % st.get("engine"))
        code, ctype, darian = call(b, "POST", "/v1/tts", say)
        if code != 200 or not darian.startswith(b"RIFF") or darian == beeps:
            fail("the next POST /v1/tts should speak with darian, not the beeps: %d %s %d bytes (beeps %d)"
                 % (code, ctype, len(darian), len(beeps)))
        ok("tts.engine beeps -> darian: applied_now, no restart in the note, the next /v1/tts speaks darian")

        # ---- dictation off, a sound, ask-before, and log_level (restart) ----
        c = json.load(open(cfg_path))
        c["stt"] = {"engine": "off"}
        c["sounds"] = {"volume": 30}
        c["permissions_ask_before"] = "always"
        c["gateway"]["log_level"] = "debug"
        j = put(c)
        want_now = sorted(["stt.engine", "sounds.volume", "permissions_ask_before"])
        if sorted(j.get("applied_now", [])) != want_now:
            fail("applied_now: %r (want %r)" % (j.get("applied_now"), want_now))
        if j.get("after_restart") != ["gateway.log_level"]:
            fail("after_restart: %r" % j.get("after_restart"))
        note = j.get("note", "")
        if "after a restart: gateway.log_level" not in note or "applied now:" not in note:
            fail("the note should split the two: %r" % note)
        code, st = js(b, "GET", "/v1/stt")
        if st.get("engine") != "off":
            fail("GET /v1/stt after the save: %r" % st.get("engine"))
        code, k = js(b, "POST", "/v1/stt", raw=b"RIFF0000WAVE", ctype="audio/wav")
        if code != 503:
            fail("dictation turned off should be a 503 at once: %d %r" % (code, k))
        code, sn = js(b, "GET", "/v1/sounds")
        if code != 200 or sn.get("volume") != 30:
            fail("GET /v1/sounds after the save: %d %r" % (code, sn))
        ok("stt.engine off, sounds.volume and ask-before applied now; gateway.log_level after a restart")

        # ---- a provider that cannot be built: voice still applied ----
        c = json.load(open(cfg_path))
        c["default_provider"] = "nobody"
        c["tts"]["engine"] = "beeps"
        j = put(c)
        if j.get("applied") is not False:
            fail("a provider that cannot be built: applied should be false: %r" % j)
        if j.get("applied_now") != ["tts.engine"] or j.get("after_restart") != ["default_provider"]:
            fail("with the provider swap failed, the voice is still live: %r" % j)
        note = j.get("note", "")
        if "restart pasclaw for changes to take effect" in note or "provider could not be switched live" not in note:
            fail("the note after a failed swap: %r" % note)
        code, st = js(b, "GET", "/v1/tts")
        if st.get("engine") != "beeps":
            fail("the voice should be beeps again even though the provider swap failed: %r" % st.get("engine"))
        ok("a failed provider swap: applied false, default_provider after a restart, tts.engine still applied now")
        print("config_live_apply_e2e: OK")
    finally:
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
