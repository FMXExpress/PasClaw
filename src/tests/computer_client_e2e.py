#!/usr/bin/env python3
"""The screen_* tools on a CLIENT's computer, end to end.

The real gateway, a scripted model, and computer_client_e2e_client: a
program built on PasClaw.Client.Computer -- the unit Studio runs when "Let
PasClaw use this computer" is on -- working an X display this script starts
(Xvfb, with an xterm to type into and one titled like Studio's window).
The gateway's own computer use is OFF: everything the tools do here, they
do on the client's screen.

Checked:
  - no screen_* tool before the client connects; ten while it offers
    look and act, described as the client's computer; none once it is gone;
    the four that look while it offers look only;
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
  - a conversation the host stopped before its turn reached the client
    (StopConversation): that turn's requests are refused unasked, however
    long after the stop they arrive; the host's next turn works (TurnOver,
    TurnBegun); another conversation's stop refuses nothing; a stop is
    forgotten a moment after its turn ended. A question queued for the
    host behind an Esc twice is closed (AskOpen) and never drawn;
  - Esc twice (the client's StopCurrentRun): the rest of that turn is
    refused without asking;
  - screen_do: raise + type + enter + capture is ONE question at the client
    (the whole list in it), types into the window it raised, and sends the
    model one picture, of that window; a click through the cropped picture
    lands on the right screen pixel;
  - a 1-pixel nudge of the real pointer does not pause the agent, a
    40-pixel move does;
  - a screen_capture in the same reply as an action that did not run is
    skipped and says so; in the next reply it is taken;
  - capture_after returns the picture in the action's own result;
  - look only: screen_wait asks and waits at the client, sends nothing;
  - the mouse-and-keyboard switch turned off while an approved batch runs:
    the step after it is not done; the client closed while a batch waits
    for the screen: it closes in under 1.5 s and the next step is not done.

usage: computer_client_e2e.py <pasclaw-binary> <client-binary>
"""
import base64
import http.server
import json
import re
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
    one a request (["MULTI", [[tool, args], ...]] makes several in one); then
    it answers with every result, joined by " || "."""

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
        # ["MULTI", [[tool, args], ...]] is several calls in ONE reply
        done = len(results)
        for name, args in script:
            calls = args if name == "MULTI" else [[name, args]]
            if done >= len(calls):
                done -= len(calls)
                continue
            tcs = [{"id": "t%d-%d" % (len(results), k), "type": "function",
                    "function": {"name": n, "arguments": json.dumps(a)}}
                   for k, (n, a) in enumerate(calls)]
            return reply(self, {"role": "assistant", "content": None, "tool_calls": tcs}, "tool_calls")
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

    def count(self, word):
        with LOCK:
            return self.lines.count(word)

    def say(self, line, answer):
        n = self.count(answer)
        self.send(line)
        if not wait_for(lambda: self.count(answer) > n, 5):
            fail("the client did not take %r" % line, self.out())

    def stopconv(self, session):
        self.say("stopconv " + session, "STOPPEDCONV")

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


def images_sent():
    """How many pictures the newest request to the model carried."""
    with LOCK:
        body = MAIN_REQS[-1] if MAIN_REQS else {}
    return json.dumps(body).count("data:image/png;base64,")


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
        if not wait_for(lambda: len(screen_tools(gport)) == 11, 10):
            fail("a client offering act did not bring eleven tools: %r" % screen_tools(gport), c.out())
        tools = json.loads(get(gport, "/v1/tools"))
        if 'kims-pc' not in json.dumps(tools):
            fail("the tools' descriptions do not name the client's computer")
        ok("eleven tools (screen_point too) while the client offers look and act, described as \"kims-pc\"")

        # 2b. screen_point reaches the client; this stand-in has no overlay
        #     (PasClaw.Client.Computer's own host), so it says it cannot draw
        r = script(gport, [["screen_point", {"marks": [{"kind": "box", "x": 10, "y": 10,
                                                         "width": 50, "height": 20}]}]])
        if "cannot draw on its screen" not in r:
            fail("screen_point did not reach the client, or was not refused there: " + r[:600], c.out())
        ok("screen_point: sent to the client; a client with nothing to draw with says so")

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

        # 7a. the host stopped its own chat before this computer was asked for
        #     anything (Esc twice in the Desktop, the strip not up yet): the
        #     turn's first request is refused, and nobody is asked
        c.answer = "once"
        n_asks = len(c.asks())
        c.stopconv("cu-client-e2e")
        # the model takes its time: the stop is 6 s old when the turn's
        # first request reaches this computer, and it still holds -- the
        # host's stream for the turn has not ended
        time.sleep(6.0)
        r = script(gport, [["screen_capture", {}], ["screen_capture", {}]])
        if r.count("pressed Esc twice") < 2:
            fail("a turn stopped before its first request was not refused, twice: " + r[:800], c.out())
        if len(c.asks()) != n_asks:
            fail("a turn stopped before its first request still asked: %r" % c.asks()[n_asks:])
        # the host's stream ended, and it sends the next turn: that one works
        c.say("turnover cu-client-e2e", "TURNOVER")
        c.say("turnbegun cu-client-e2e", "TURNBEGUN")
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("the host's next turn after a stopped one is stopped too: " + r[:600])
        # another chat's stop refuses nothing here
        c.stopconv("some-other-chat")
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("a stop for another conversation refused this one: " + r[:600])
        # a request just behind the stream's end is still the stopped turn's;
        # one long after it is somebody's new turn
        c.stopconv("cu-client-e2e")
        c.say("turnover cu-client-e2e", "TURNOVER")
        r = script(gport, [["screen_windows", {}]])
        if "pressed Esc twice" not in r:
            fail("a request right behind a stopped turn's end was served: " + r[:600])
        c.stopconv("cu-client-e2e")
        c.say("turnover cu-client-e2e", "TURNOVER")
        time.sleep(2.6)     # past the stand-in's 2 s (the programs keep it 30 s)
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("a stop whose turn ended longer ago than it is kept still refused a new turn: " + r[:600])
        ok("a conversation stopped before its turn reached the client: refused unasked however "
           "late the request; the host's next turn works; another conversation's does; "
           "a stop is forgotten a moment after its turn ended")

        # 7a2. several chats stopped at once (the Desktop's "stop everything"),
        #      before any of their requests arrived: each stays stopped, not
        #      only the one stopped last
        c.say("turnbegun some-other-chat", "TURNBEGUN")
        n_asks = len(c.asks())
        c.stopconv("cu-client-e2e")
        c.stopconv("chat-b")
        c.stopconv("chat-c")
        r = script(gport, [["screen_capture", {}]])
        if "pressed Esc twice" not in r:
            fail("the first of three stopped conversations was served once two more "
                 "were stopped: " + r[:600], c.out())
        if len(c.asks()) != n_asks:
            fail("the first of three stopped conversations still asked: %r" % c.asks()[n_asks:])
        # another chat's stream ending, or its next turn, is its own business
        c.say("turnover chat-c", "TURNOVER")
        c.say("turnbegun chat-b", "TURNBEGUN")
        r = script(gport, [["screen_windows", {}]])
        if "pressed Esc twice" not in r:
            fail("another conversation's turn ending or beginning lifted this one's stop: " + r[:600])
        # far more stops than are kept: the newest still hold
        for i in range(80):
            c.stopconv("flood-%d" % i)
        c.stopconv("cu-client-e2e")
        r = script(gport, [["screen_windows", {}]])
        if "pressed Esc twice" not in r:
            fail("a stop made after many others did not hold: " + r[:600])
        c.say("turnbegun cu-client-e2e", "TURNBEGUN")
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("this conversation's next turn is still stopped: " + r[:600])
        ok("three conversations stopped together each stay stopped; one's turn ending or "
           "beginning lifts only its own stop; a flood of stops leaves the newest standing")

        # 7b. Esc twice handled before the host got to draw a queued question:
        #     the question is closed, and is not drawn
        c.answer = "none"
        n_asks = len(c.asks())
        c.send("queue")
        box = {}
        t = threading.Thread(target=lambda: box.setdefault(
            "r", script(gport, [["screen_capture", {}]])), daemon=True)
        t.start()
        if not wait_for(lambda: "QUEUED" in c.out(), 10):
            fail("the question never reached the host's queue", c.out())
        n_stop = c.count("STOPPED")
        c.send("stop")
        if not wait_for(lambda: c.count("STOPPED") > n_stop, 5):
            fail("the client did not take the stop", c.out())
        c.send("draw")
        if not wait_for(lambda: "ASKDROPPED" in c.out() or len(c.asks()) > n_asks, 5):
            fail("the host never reached the queued question", c.out())
        t.join(15)
        c.send("unqueue")
        if len(c.asks()) != n_asks or "ASKDROPPED" not in c.out():
            fail("a question queued behind Esc twice was drawn anyway: %r" % c.asks()[n_asks:], c.out())
        if "pressed Esc twice" not in box.get("r", ""):
            fail("the stopped request was not refused: " + box.get("r", "")[:600], c.out())
        wait_for(lambda: "DRAWING" in c.out(), 5)
        c.answer = "once"
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("the turn after it is stopped: " + r[:600])
        ok("Esc twice handled before a queued question is drawn: the question is closed, never drawn")

        # 8. allow for this chat: asked once, then not
        c.answer = "session"
        n_asks = len(c.asks())
        r = script(gport, [["screen_capture", {}], ["screen_capture", {}]])
        if len(c.asks()) - n_asks != 1 or r.count("Screenshot of the whole screen") != 2:
            fail("allow for this chat: expected one question for two captures: %r / %s"
                 % (c.asks()[n_asks:], r[:300]))
        ok("allow for this chat: two captures, one question")

        # 8a. a batch: ONE question for the whole list, one picture, of one window
        c.answer = "once"
        r = script(gport, [["screen_windows", {}]])
        m = re.search(r'id (\d+) [^\n]*?\\?"cu-target\\?"', r)
        if not m:
            fail("the window list does not name cu-target with an id: " + r[:600])
        wid = m.group(1)
        time.sleep(0.4)
        n_asks = len(c.asks())
        n_imgs = images_sent()
        r = script(gport, [["screen_do", {"actions": [
            {"do": "raise", "window": wid},
            {"do": "type", "text": "typed by one batch"},
            {"do": "key", "keys": "enter"},
            {"do": "capture", "window": wid}]}]])
        new = c.asks()[n_asks:]
        if len(new) != 1:
            fail("a batch asked %d times, not once: %r / %s" % (len(new), new, r[:600]), c.out())
        q = new[0]
        for part in ("do these 4 steps", "1) bring window " + wid, "2) type \"typed by one batch\"",
                     "3) press enter", "4) take a screenshot of window " + wid):
            if part not in q:
                fail("the batch's question does not show %r: %s" % (part, q))
        if "All 4 steps done" not in r:
            fail("the batch did not run to its end: " + r[:900], c.out())
        if "The foreground window is " + wid not in r:
            fail("the batch's result does not name the foreground window: " + r[:900])
        if not wait_for(lambda: "typed by one batch" in open(out_txt).read(), 5):
            fail("the batch's typing did not reach the xterm it raised: %r" % open(out_txt).read(), c.out())
        if r.count("Saved: ") != 1:
            fail("a batch returned %d pictures, not one: %s" % (r.count("Saved: "), r[:900]))
        img = last_image_sent()
        if img is None or png_size(img) != (tg["WIDTH"], tg["HEIGHT"]):
            fail("the batch's picture is not the window's %dx%d: %r"
                 % (tg["WIDTH"], tg["HEIGHT"], png_size(img) if img else None))
        want = "the region %dx%d at (%d, %d)" % (tg["WIDTH"], tg["HEIGHT"], tg["X"], tg["Y"])
        if want not in r or "screen pixel (%d + ix, %d + iy)" % (tg["X"], tg["Y"]) not in r:
            fail("the cropped picture's result does not state its mapping (%s): %s" % (want, r[:900]))
        ok("screen_do: raise + type + enter + capture asked ONCE at the client, typed into the "
           "window it raised, and sent one %dx%d picture of that window" % (tg["WIDTH"], tg["HEIGHT"]))

        # 8b. a click through the window's picture lands on the right screen pixel;
        #     a 1-pixel nudge of the pointer does not pause the agent, 40 pixels do
        time.sleep(0.4)
        r = script(gport, [["screen_click", {"x": 30, "y": 20}]])
        loc = xdo(xenv, "getmouselocation", "--shell")
        px = int([l for l in loc.splitlines() if l.startswith("X=")][0][2:])
        py = int([l for l in loc.splitlines() if l.startswith("Y=")][0][2:])
        if (px, py) != (tg["X"] + 30, tg["Y"] + 20):
            fail("a click at (30, 20) of the window's picture landed at (%d, %d), not (%d, %d): %s"
                 % (px, py, tg["X"] + 30, tg["Y"] + 20, r[:500]), c.out())
        xdo(xenv, "mousemove_relative", "--", "1", "0")
        r = script(gport, [["screen_move", {"x": 40, "y": 20}]])
        if "Pointer moved" not in r:
            fail("a 1-pixel nudge paused the agent: " + r[:500], c.out())
        xdo(xenv, "mousemove_relative", "--", "40", "0")
        r = script(gport, [["screen_move", {"x": 50, "y": 20}]])
        if "the person took over" not in r:
            fail("a 40-pixel move did not pause the agent: " + r[:500], c.out())
        time.sleep(0.5)
        ok("a click through the cropped picture landed at (%d, %d); a 1-pixel nudge did not pause "
           "the agent, a 40-pixel move did" % (px, py))

        # 8c. a screenshot asked for in the same reply as an action that did not
        #     run is not taken; one asked for in the next reply is
        n_imgs = images_sent()
        r = script(gport, [["MULTI", [["screen_key", {"keys": "ctrl+w"}], ["screen_capture", {}]]],
                           ["screen_capture", {}]])
        parts = r.split(" || ")
        if len(parts) != 3 or "Refused: ctrl+w" not in parts[0]:
            fail("expected three results, the first a refusal: " + r[:900])
        if "Skipped: no screenshot was taken" not in parts[1] or "screen_key" not in parts[1]:
            fail("the capture after a refused action was not skipped: " + parts[1][:600])
        if "Saved: " in parts[1]:
            fail("the skipped capture carries a picture: " + parts[1][:600])
        if "Screenshot of the whole screen" not in parts[2]:
            fail("the capture of the next reply was not taken: " + parts[2][:600])
        r = script(gport, [["MULTI", [["screen_move", {"x": 60, "y": 60}], ["screen_capture", {}]]]])
        parts = r.split(" || ")
        if len(parts) != 2 or "Pointer moved" not in parts[0] or "Screenshot of the whole screen" not in parts[1]:
            fail("a capture after an action that DID run was not taken: " + r[:900], c.out())
        ok("a screen_capture in the same reply as a refused action is skipped (and says so); "
           "after one that ran, or in the next reply, it is taken")

        # 8d. capture_after: the picture in the action's own result -- or none
        r = script(gport, [["screen_move", {"x": 70, "y": 70}],
                           ["screen_key", {"keys": "shift+f24", "capture_after": True}]])
        last = r.split(" || ")[-1]
        if "Pressed shift+f24" not in last or last.count("Saved: ") != 1:
            fail("capture_after did not return the action and one picture: " + last[:700], c.out())
        ok("capture_after: the key press and its screenshot in one result")

        # 8e. the offer taken away while an approved batch runs: the mouse-and-
        #     keyboard switch turned off mid-batch stops it before its next step
        c.answer = "once"
        time.sleep(0.5)
        n_asks = len(c.asks())

        def after_answer(cl, what, delay=1.0):
            done0 = sum(1 for l in cl.out().splitlines() if l == "ASKDONE")

            def go():
                if wait_for(lambda: sum(1 for l in cl.out().splitlines() if l == "ASKDONE") > done0, 15):
                    time.sleep(delay)
                    what()
            threading.Thread(target=go, daemon=True).start()

        after_answer(c, lambda: c.send("look"))
        r = script(gport, [["screen_do", {"actions": [
            {"do": "type", "text": "before the switch\n", "window": wid},
            {"do": "wait_ms", "ms": 2000}, {"do": "wait_ms", "ms": 2000},
            {"do": "type", "text": "AFTER THE SWITCH\n"}]}]])
        if "no longer offered" not in r and "went away" not in r:
            fail("switching control off mid-batch did not stop it: " + r[:900], c.out())
        # the gateway hears at once that the offer went; what counts is what the
        # client does afterwards, so give the batch's two pauses time to pass
        time.sleep(5.0)
        typed = open(out_txt).read() if os.path.exists(out_txt) else ""
        if "before the switch" not in typed:
            fail("the batch's first step did not type before the switch: %r" % typed, c.out())
        if "AFTER THE SWITCH" in typed:
            fail("the batch went on typing after control was switched off: %r" % typed)
        look = ["screen_capture", "screen_point", "screen_read", "screen_wait", "screen_windows"]
        if not wait_for(lambda: screen_tools(gport) == look, 10):
            fail("after the switch the offer is not look only: %r" % screen_tools(gport), c.out())
        ok("control switched off mid-batch: the step after it was not done, and the offer is look only")

        # 8f. Studio closing while an approved batch waits for the screen: the
        #     wait ends at once, not at its limit, and the step after it is not done
        c3 = Client(cbin, gport, "kims-other-pc", "act", home, cenv)
        if not wait_for(lambda: "screen_do" in screen_tools(gport), 10):
            fail("a second client offering act did not bring screen_do back: %r" % screen_tools(gport), c3.out())
        c3.answer = "once"
        script(gport, [["screen_capture", {}]])     # a first look, and its quiet period
        time.sleep(0.8)
        t_close = [0.0]

        def close_now():
            t_close[0] = time.time()
            c3.p.stdin.close()
        after_answer(c3, close_now)
        t0 = time.time()
        r = script(gport, [["screen_do", {"actions": [
            {"do": "wait_idle", "until": "change", "timeout_ms": 40000},
            {"do": "type", "text": "AFTER THE CLOSE\n"}]}]])
        took = time.time() - t0
        if not wait_for(lambda: "CLOSED" in c3.out(), 5):
            fail("the client did not finish closing: " + r[:400], c3.out())
        if took > 15 or t_close[0] == 0:
            fail("closing during a 40 s wait took %.1f s to end the call: %s" % (took, r[:400]), c3.out())
        c3.p.wait(10)
        closed_in = time.time() - t_close[0]
        if closed_in > 1.5:
            fail("the client took %.1f s to close during a wait" % closed_in, c3.out())
        if "no longer offered" not in r and "went away" not in r:
            fail("the batch's result does not say the computer went: " + r[:600])
        if "AFTER THE CLOSE" in open(out_txt).read():
            fail("the batch went on typing after the client closed: %r" % open(out_txt).read())
        ok("closing the client during a batch's 40 s wait ended it in %.1f s; the step after it was not done"
           % closed_in)
        c.close()

        # 9. gone, then look only
        if not wait_for(lambda: screen_tools(gport) == [], 10):
            fail("the tools stayed after the client went: %r" % screen_tools(gport))
        ok("the client gone: no screen_* tool")
        c2 = Client(cbin, gport, "viewer", "look", home, cenv)
        look = ["screen_capture", "screen_point", "screen_read", "screen_wait", "screen_windows"]
        if not wait_for(lambda: screen_tools(gport) == look, 10):
            fail("look only did not offer exactly the four that look and screen_point: %r" % screen_tools(gport), c2.out())
        r = script(gport, [["screen_windows", {}]])
        if "cu-target" not in r:
            fail("look only: the window list is not the client's: " + r[:400])
        # waiting is looking: asked there, done there, no picture sent
        n_asks = len(c2.asks())
        r = script(gport, [["screen_wait", {"stable_ms": 300, "timeout_ms": 6000}]])
        if "did not change at all" not in r and "stopped changing" not in r:
            fail("look only: screen_wait did not wait for a still screen: " + r[:500], c2.out())
        new = c2.asks()[n_asks:]
        if len(new) != 1 or "until it stops changing" not in new[0] or "Nothing of it is sent" not in new[0]:
            fail("look only: the wait's question: %r" % new)
        # a wait with a picture is a batch of two steps that only look: allowed at "look"
        r = script(gport, [["screen_wait", {"stable_ms": 300, "timeout_ms": 6000, "capture_after": True}]])
        if "Screenshot of the whole screen" not in r:
            fail("look only: a wait with capture_after was not done: " + r[:600], c2.out())
        r = script(gport, [["screen_read", {}]])
        if "not supported here" not in r:
            fail("look only: screen_read on Linux should say it is not supported: " + r[:400])
        c2.close()
        ok("look only: the four tools that look; screen_wait asks and waits at the client; "
           "screen_read says it is not supported on this platform")
    finally:
        cleanup()
        srv.shutdown()
        if os.environ.get("CU_CLIENT_KEEP") != "1":
            shutil.rmtree(home, ignore_errors=True)
    print("computer_client_e2e: all passed")


if __name__ == "__main__":
    main()
