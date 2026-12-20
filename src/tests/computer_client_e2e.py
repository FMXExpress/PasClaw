#!/usr/bin/env python3
"""The screen_* tools on a CLIENT's computer, end to end.

The real gateway, a scripted model, and computer_client_e2e_client: a
program built on PasClaw.Client.Computer -- the unit Studio runs when "Let
PasClaw use this computer" is on -- working an X display this script starts
(Xvfb, with an xterm to type into and one titled like Studio's window).
The gateway's own computer use is OFF: everything the tools do here, they
do on the client's screen.

Checked:
  - no screen_* tool before the client connects; seven while it offers
    look and act, described as the client's computer; none once it is gone;
    two while it offers look only, and a click is then refused;
  - screen_capture: the client asks the person, captures ITS screen, scaled
    to the gateway's max_image_edge, and the picture reaches the model as an
    image of that size;
  - screen_click through that picture lands the client's real pointer on
    the screen pixel it stands for; screen_type and screen_key reach the
    xterm on the client's screen (read back from the file it writes);
  - the person at the client says no: refused, nothing typed; nobody
    answers: refused after the client's wait; "allow for this chat": the
    next call of that tool in the chat is not asked again;
  - a click on the window titled "PasClaw Studio" is refused by the
    client's own floor; a closing chord is refused by the gateway and never
    reaches the client;
  - Esc twice (the client's StopCurrentRun): the rest of that turn is
    refused without asking.

usage: computer_client_e2e.py <pasclaw-binary> <client-binary>
"""
import base64
import http.server
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

LOCK = threading.Lock()
MAIN_REQS = []
PROCS = []


def fail(msg, out=None):
    print("FAIL: " + msg)
    if out:
        print("---- output (tail) ----\n" + "\n".join(out.splitlines()[-40:]))
    cleanup()
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


def cleanup():
    for p in PROCS:
        try:
            p.terminate()
            p.wait(5)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def text_of(m):
    c = m.get("content") or ""
    if isinstance(c, list):
        c = "".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c


def tool_names(body):
    return [t.get("function", {}).get("name") for t in (body.get("tools") or [])]


def reply(handler, msg, finish):
    out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                      "choices": [{"index": 0, "finish_reason": finish, "message": msg}],
                      "usage": {"prompt_tokens": 5, "completion_tokens": 3}}).encode()
    handler.send_response(200)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(out)))
    handler.end_headers()
    handler.wfile.write(out)


class Main(http.server.BaseHTTPRequestHandler):
    """A user message "SCRIPT <json list of [tool, args]>" makes those calls,
    one a request; then it answers with every result, joined by " || "."""

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}"
        body = json.loads(raw)
        with LOCK:
            MAIN_REQS.append(body)
        msgs = body.get("messages") or []
        users = [i for i, m in enumerate(msgs) if m.get("role") == "user"
                 and text_of(m).startswith(("SCRIPT", "PLAIN"))]
        last = users[-1] if users else -1
        word = text_of(msgs[last]) if users else ""
        results = [text_of(m) for m in msgs[last + 1:] if m.get("role") == "tool"] if users else []
        # the gateway may add to the message after the script: read the list only
        script = json.JSONDecoder().raw_decode(word[len("SCRIPT"):].strip())[0] \
            if word.startswith("SCRIPT") else []
        if len(results) < len(script):
            name, args = script[len(results)]
            call = {"id": "t%d" % len(results), "type": "function",
                    "function": {"name": name, "arguments": json.dumps(args)}}
            return reply(self, {"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls")
        return reply(self, {"role": "assistant", "content": "final: " + " || ".join(results)}, "stop")

    def log_message(self, *a):
        pass


class Client:
    """The stand-in Studio: its output lines, and the person who answers."""

    def __init__(self, binary, gport, name, level, home, env):
        self.lines = []
        self.answer = "once"       # what the person says to the next question
        self.afile = os.path.join(home, "answer-%s-%s" % (name, level))
        if os.path.exists(self.afile):
            os.remove(self.afile)
        self.p = subprocess.Popen([binary, "http://127.0.0.1:%d" % gport, name, level, self.afile],
                                  env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True, bufsize=1)
        PROCS.append(self.p)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.p.stdout:
            line = line.rstrip("\n")
            with LOCK:
                self.lines.append(line)
            if line.startswith("ASK "):
                # whole or not at all: the client may read it at any moment
                with open(self.afile + ".tmp", "w") as f:
                    f.write(self.answer)
                os.replace(self.afile + ".tmp", self.afile)

    def asks(self):
        with LOCK:
            return [l[4:] for l in self.lines if l.startswith("ASK ")]

    def send(self, line):
        self.p.stdin.write(line + "\n")
        self.p.stdin.flush()

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()

    def out(self):
        with LOCK:
            return "\n".join(self.lines)


def get(port, path):
    return urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, path), timeout=10).read().decode()


def chat(port, message, timeout=90):
    req = urllib.request.Request("http://127.0.0.1:%d/v1/chat" % port,
                                 data=json.dumps({"message": message}).encode(),
                                 headers={"Content-Type": "application/json",
                                          "X-PasClaw-Session": "cu-client-e2e"})
    return json.loads(urllib.request.urlopen(req, timeout=timeout).read().decode())


def reply_text(r):
    return r.get("reply") or r.get("content") or r.get("response") or json.dumps(r)


def script(port, calls, timeout=90):
    return reply_text(chat(port, "SCRIPT " + json.dumps(calls), timeout))


def screen_tools(port):
    t = json.loads(get(port, "/v1/tools"))
    names = []
    for x in (t if isinstance(t, list) else t.get("tools", [])):
        n = x.get("name") if isinstance(x, dict) else x
        if n and n.startswith("screen_"):
            names.append(n)
    return sorted(names)


def wait_for(pred, secs=10):
    end = time.time() + secs
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.1)
    return pred()


def png_size(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", data[16:24])


def last_image_sent():
    """The newest PNG the gateway sent the model, from its requests."""
    with LOCK:
        bodies = list(MAIN_REQS)
    for body in reversed(bodies):
        s = json.dumps(body)
        i = s.rfind("data:image/png;base64,")
        if i >= 0:
            j = s.find('"', i)
            return base64.b64decode(s[i + len("data:image/png;base64,"):j])
    return None


def xdo(env, *args):
    return subprocess.run(["xdotool"] + list(args), env=env, capture_output=True, text=True).stdout


def geometry(env, title):
    for _ in range(50):
        ids = xdo(env, "search", "--name", "^" + title + "$").split()
        if ids:
            g = {}
            for line in xdo(env, "getwindowgeometry", "--shell", ids[0]).splitlines():
                k, _, v = line.partition("=")
                g[k] = int(v) if v.isdigit() else v
            return g
        time.sleep(0.1)
    fail("no window titled " + title)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    cbin = os.path.abspath(sys.argv[2])
    for tool in ("Xvfb", "xdotool", "xterm", "import"):
        if not shutil.which(tool):
            print("  skip: computer_client_e2e needs " + tool)
            return
    display = os.environ.get("CU_CLIENT_DISPLAY", ":261")
    home = tempfile.mkdtemp(prefix="pasclaw-cu-client-e2e-")
    xenv = dict(os.environ, DISPLAY=display)
    xenv.pop("WAYLAND_DISPLAY", None)
    xenv.pop("XDG_SESSION_ID", None)
    xenv["XDG_SESSION_TYPE"] = "x11"
    xv = subprocess.Popen(["Xvfb", display, "-screen", "0", "1024x768x24", "-nolisten", "tcp"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    PROCS.append(xv)
    time.sleep(1.0)
    if xv.poll() is not None:
        fail("Xvfb did not start on " + display)
    out_txt = os.path.join(home, "typed.txt")
    own_txt = os.path.join(home, "own.txt")
    PROCS.append(subprocess.Popen(["xterm", "-T", "cu-target", "-geometry", "60x8+40+60",
                                   "-e", "sh", "-c", "cat > " + out_txt], env=xenv,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    PROCS.append(subprocess.Popen(["xterm", "-T", "PasClaw Studio", "-geometry", "40x6+560+420",
                                   "-e", "sh", "-c", "cat > " + own_txt], env=xenv,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    tg = geometry(xenv, "cu-target")
    og = geometry(xenv, "PasClaw Studio")

    mport = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", mport), Main)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    cfg = {"providers": [{"name": "main", "kind": "openai", "api_base": "http://127.0.0.1:%d" % mport,
                          "api_key": "sk-test", "model": "main-model"}],
           "default_provider": "main", "default_model": "main-model",
           "auto_router": {"enabled": False}, "subagents_enabled": False,
           "computer_use": {"enabled": False, "quiet_ms": 300, "max_image_edge": 800}}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    os.makedirs(os.path.join(home, "workspace"), exist_ok=True)
    gport = free_port()
    genv = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    genv.pop("PASCLAW_PROFILE", None)
    genv.pop("DISPLAY", None)      # the gateway has no screen of its own here
    log_path = os.path.join(home, "gateway.log")
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                          env=genv, cwd=os.path.join(home, "workspace"), stdin=subprocess.DEVNULL,
                          stdout=open(log_path, "w"), stderr=subprocess.STDOUT)
    PROCS.append(gw)
    for _ in range(80):
        try:
            get(gport, "/v1/health")
            break
        except Exception:
            time.sleep(0.25)
    else:
        fail("gateway never answered /v1/health", open(log_path).read())

    cenv = dict(xenv)
    cenv.pop("PASCLAW_HOME", None)
    try:
        # 1. nothing before a client offers its computer
        if screen_tools(gport):
            fail("screen tools listed with no client: %r" % screen_tools(gport))
        chat(gport, "PLAIN no client yet")
        if any(n.startswith("screen_") for n in tool_names(MAIN_REQS[-1])):
            fail("the model was offered screen tools with no client")
        ok("no screen_* tool before a client offers its computer")

        # 2. the client offers look and act
        c = Client(cbin, gport, "kims-pc", "act", home, cenv)
        if not wait_for(lambda: len(screen_tools(gport)) == 7, 10):
            fail("a client offering act did not bring seven tools: %r" % screen_tools(gport), c.out())
        tools = json.loads(get(gport, "/v1/tools"))
        if 'kims-pc' not in json.dumps(tools):
            fail("the tools' descriptions do not name the client's computer")
        ok("seven tools while the client offers look and act, described as \"kims-pc\"")

        # 3. a screenshot of the client's screen, asked there, scaled, to the model
        r = script(gport, [["screen_capture", {}]])
        if "the screen of \\\"kims-pc\\\"" not in r and 'the screen of "kims-pc"' not in r:
            fail("the capture result does not name the client: " + r[:600], c.out())
        if "Screenshot of the whole screen (1024x768)" not in r or "Image size: 800x600" not in r:
            fail("the capture is not the client's 1024x768 screen scaled to 800: " + r[:600])
        img = last_image_sent()
        if img is None or png_size(img) != (800, 600):
            fail("the model did not get an 800x600 PNG: %r" % (png_size(img) if img else None))
        if not any("screenshot" in a for a in c.asks()):
            fail("the person at the client was not asked about the screenshot: %r" % c.asks())
        ok("screen_capture: asked at the client, its 1024x768 screen scaled to 800x600, sent to the model as an image")

        # 4. click through the picture, type, press enter
        tx, ty = tg["X"] + 120, tg["Y"] + 40
        ix, iy = tx * 800 // 1024, ty * 600 // 768
        time.sleep(0.4)
        n_asks = len(c.asks())
        r = script(gport, [["screen_capture", {}], ["screen_click", {"x": ix, "y": iy}],
                           ["screen_type", {"text": "hello from the agent"}],
                           ["screen_key", {"keys": "enter"}]])
        loc = xdo(xenv, "getmouselocation", "--shell")
        px = int([l for l in loc.splitlines() if l.startswith("X=")][0][2:])
        py = int([l for l in loc.splitlines() if l.startswith("Y=")][0][2:])
        if abs(px - tx) > 2 or abs(py - ty) > 2:
            fail("the click landed at (%d, %d), not (%d, %d): %s" % (px, py, tx, ty, r[:600]), c.out())
        if not wait_for(lambda: "hello from the agent" in open(out_txt).read(), 5):
            fail("the typing did not reach the client's xterm: %r / %s" % (open(out_txt).read(), r[:800]), c.out())
        if len(c.asks()) - n_asks != 4:
            fail("expected four questions at the client (capture, click, type, key): %r" % c.asks()[n_asks:])
        if not any("click the left button at (%d, %d)" % (px, py) in a for a in c.asks()):
            fail("the click's question does not say where: %r" % c.asks()[n_asks:])
        ok("screen_click landed on the client's pointer at (%d, %d); screen_type + enter reached its xterm" % (px, py))

        # 5. no, nobody, and allow for this chat
        c.answer = "deny"
        before = open(out_txt).read()
        r = script(gport, [["screen_type", {"text": "should not arrive"}]])
        if "said no" not in r:
            fail("a no at the client is not the result: " + r[:400], c.out())
        c.answer = "none"
        t0 = time.time()
        r = script(gport, [["screen_type", {"text": "nor this"}]])
        if "nobody answered" not in r or time.time() - t0 < 3.5:
            fail("an unanswered question is not a no after the wait (%.1f s): %s" % (time.time() - t0, r[:400]), c.out())
        time.sleep(0.3)
        if open(out_txt).read() != before:
            fail("something was typed after a no: %r" % open(out_txt).read())
        ok("a no at the client refuses; an unanswered question is a no after the wait; nothing typed")

        # 6. the client's own floor: a window titled like Studio's; a chord the gateway refuses
        c.answer = "once"
        ox, oy = (og["X"] + 60) * 800 // 1024, (og["Y"] + 30) * 600 // 768
        n_asks = len(c.asks())
        r = script(gport, [["screen_capture", {}], ["screen_click", {"x": ox, "y": oy}],
                           ["screen_key", {"keys": "ctrl+w"}]])
        if "PasClaw's own windows" not in r:
            fail("a click on the window titled \"PasClaw Studio\" was not refused: " + r[:800], c.out())
        if "Refused: ctrl+w" not in r:
            fail("ctrl+w was not refused: " + r[:800])
        if any("ctrl+w" in a for a in c.asks()[n_asks:]):
            fail("the client was asked about ctrl+w, which should never have left the gateway")
        ok("a click on a window titled \"PasClaw Studio\" is refused at the client; ctrl+w never leaves the gateway")

        # 7. Esc twice at the client: the rest of the turn is refused, unasked
        c.answer = "none"
        n_asks = len(c.asks())

        def stop_when_asked():
            if wait_for(lambda: len(c.asks()) > n_asks, 10):
                c.send("stop")
        threading.Thread(target=stop_when_asked, daemon=True).start()
        r = script(gport, [["screen_capture", {}], ["screen_capture", {}]])
        if r.count("pressed Esc twice") < 2:
            fail("after Esc twice the turn was not refused, twice: " + r[:800], c.out())
        if len(c.asks()) - n_asks != 1:
            fail("after Esc twice the person was asked again: %r" % c.asks()[n_asks:])
        c.answer = "once"
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("the next turn is not stopped: " + r[:600])
        ok("Esc twice at the client refuses the rest of that turn without asking; the next turn works")

        # 8. allow for this chat: asked once, then not
        c.answer = "session"
        n_asks = len(c.asks())
        r = script(gport, [["screen_capture", {}], ["screen_capture", {}]])
        if len(c.asks()) - n_asks != 1 or r.count("Screenshot of the whole screen") != 2:
            fail("allow for this chat: expected one question for two captures: %r / %s"
                 % (c.asks()[n_asks:], r[:300]))
        ok("allow for this chat: two captures, one question")

        # 9. gone, then look only
        c.close()
        if not wait_for(lambda: screen_tools(gport) == [], 10):
            fail("the tools stayed after the client went: %r" % screen_tools(gport))
        ok("the client gone: no screen_* tool")
        c2 = Client(cbin, gport, "viewer", "look", home, cenv)
        if not wait_for(lambda: screen_tools(gport) == ["screen_capture", "screen_windows"], 10):
            fail("look only did not offer exactly the two that look: %r" % screen_tools(gport), c2.out())
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("look only: the window list is not the client's: " + r[:400])
        c2.close()
        ok("look only: screen_capture and screen_windows, and the list is the client's")
    finally:
        cleanup()
        srv.shutdown()
        if os.environ.get("CU_CLIENT_KEEP") != "1":
            shutil.rmtree(home, ignore_errors=True)
    print("computer_client_e2e: all passed")


if __name__ == "__main__":
    main()
