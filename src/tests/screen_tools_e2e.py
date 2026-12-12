#!/usr/bin/env python3
"""The screen tools (ui_tree / ui_click / ui_type), end to end, against the
real gateway, a scripted fake model and a fake desktop.

The fake desktop is what the native desktop does on the wire: it reads
/v1/desktop/events (with ?ui=1 when it offers its screen), answers each
screen_request addressed to it with POST /v1/desktop/screen/<id>, and
answers permission questions with POST /v1/permissions/<id>.

Checked:
  - the tools are offered only while a desktop that offers its screen is
    connected: not before, not to a desktop that did not offer it, and not
    after it disconnects;
  - ui_tree is a round trip: the request reaches the desktop with the
    model's arguments, and the desktop's text is the tool result; it asks
    nobody;
  - ui_click looks before it asks: the desktop is asked to find the control
    (do: find), and a name that finds nothing goes back to the model with
    nobody asked; found, the question names the control the desktop found;
    denied, the desktop is never asked to click; allowed, the click carries
    that control's line ("expect");
  - the desktop's "Agent clicks and typing" switch (POST
    /v1/desktop/screen-auto) stops the question;
  - a desktop that says it cannot (ok:false) reaches the model as an error;
  - the answer and switch routes refuse ids nobody knows.

usage: screen_tools_e2e.py <pasclaw-binary>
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

MAIN_REQS = []
LOCK = threading.Lock()


def fail(msg, out=None):
    print("FAIL: " + msg)
    if out:
        print("---- output (tail) ----\n" + "\n".join(out.splitlines()[-40:]))
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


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


SCRIPT = {
    "TREE": ("ui_tree", {"window": "Chat"}),
    "CLICK": ("ui_click", {"name": "Send", "window": "bench -- Chat"}),
    "TYPE": ("ui_type", {"name": "Message", "text": "hello there", "submit": True}),
}


class Main(http.server.BaseHTTPRequestHandler):
    """Scripted on the first word of the user's message: TREE / CLICK / TYPE
    make that one call, then answer "final: <tool result>"; else plain."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with LOCK:
            MAIN_REQS.append(body)
        msgs = body.get("messages") or []
        users = [i for i, m in enumerate(msgs) if m.get("role") == "user"]
        word = text_of(msgs[users[-1]]).split()[0] if users else ""
        results = [text_of(m) for m in msgs[users[-1] + 1:] if m.get("role") == "tool"] if users else []
        if word in SCRIPT and not results:
            name, args = SCRIPT[word]
            call = {"id": "t1", "type": "function",
                    "function": {"name": name, "arguments": json.dumps(args)}}
            return reply(self, {"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls")
        if results:
            return reply(self, {"role": "assistant", "content": "final: " + results[-1]}, "stop")
        return reply(self, {"role": "assistant", "content": "plain answer"}, "stop")

    def log_message(self, *a):
        pass


class FakeDesktop:
    """Reads the event feed on a thread, as the native desktop does."""

    def __init__(self, port, screen):
        self.port = port
        self.client = None
        self.requests = []      # screen_request events addressed to us
        self.asks = []          # permission_request events
        # Every desktop sees every question; only the one that offers its
        # screen answers here, or two answers would race for each question.
        self.ask_answer = "deny" if screen else None
        self.screen_answer = {"ok": True}
        self.find_ok = True
        self.resp = None
        self.ready = threading.Event()
        url = "http://127.0.0.1:%d/v1/desktop/events" % port
        if screen:
            url += "?ui=1"
        self.url = url
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()
        if not self.ready.wait(10):
            fail("the fake desktop never got its hello")

    def post(self, path, body):
        req = urllib.request.Request("http://127.0.0.1:%d%s" % (self.port, path),
                                     data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json"})
        try:
            return urllib.request.urlopen(req, timeout=10).status
        except urllib.error.HTTPError as e:
            return e.code

    def run(self):
        try:
            self.resp = urllib.request.urlopen(self.url, timeout=120)
            while True:
                line = self.resp.readline()
                if not line:
                    return
                line = line.decode().strip()
                if not line.startswith("data:"):
                    continue
                ev = json.loads(line[5:].strip())
                t = ev.get("type")
                if t == "hello":
                    self.client = ev.get("client")
                    self.ready.set()
                elif t == "screen_request" and ev.get("client") == self.client:
                    self.requests.append(ev)
                    args = ev.get("args") or {}
                    if ev.get("do") == "find":
                        # what the real desktop answers: the one control's line
                        role = "memo" if args.get("for") == "type" else "button"
                        if self.find_ok:
                            ans = {"ok": True, "text": '%s "%s" in "bench -- Chat"' % (role, args.get("name"))}
                        else:
                            ans = {"ok": False, "error": 'Nothing on the screen is named "%s".' % args.get("name")}
                    else:
                        ans = dict(self.screen_answer)
                        if ans.get("ok"):
                            ans["text"] = "SCREEN do=%s args=%s" % (ev.get("do"), json.dumps(args, sort_keys=True))
                    threading.Thread(target=self.post, daemon=True,
                                     args=("/v1/desktop/screen/" + ev["id"], ans)).start()
                elif t == "permission_request" and self.ask_answer is not None:
                    ask = ev.get("ask") or {}
                    self.asks.append(ask)
                    threading.Thread(target=self.post, daemon=True,
                                     args=("/v1/permissions/" + ask.get("id", ""),
                                           {"answer": self.ask_answer})).start()
        except Exception:
            return

    def close(self):
        try:
            self.resp.close()
        except Exception:
            pass


def get_tools(port):
    return urllib.request.urlopen("http://127.0.0.1:%d/v1/tools" % port, timeout=10).read().decode()


def chat(port, message):
    req = urllib.request.Request("http://127.0.0.1:%d/v1/chat" % port,
                                 data=json.dumps({"message": message}).encode(),
                                 headers={"Content-Type": "application/json"})
    return urllib.request.urlopen(req, timeout=90).read().decode()


def last_main_with(word):
    with LOCK:
        for body in reversed(MAIN_REQS):
            msgs = body.get("messages") or []
            users = [m for m in msgs if m.get("role") == "user"]
            if users and text_of(users[-1]).startswith(word):
                return body
    return None


def wait_for(pred, secs=10):
    end = time.time() + secs
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.1)
    return pred()


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    mport = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", mport), Main)
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    home = tempfile.mkdtemp(prefix="pasclaw-screen-e2e-")
    cfg = {"providers": [{"name": "main", "kind": "openai", "api_base": "http://127.0.0.1:%d" % mport,
                          "api_key": "sk-test", "model": "main-model"}],
           "default_provider": "main", "default_model": "main-model",
           "auto_router": {"enabled": False}, "subagents_enabled": False}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    os.makedirs(os.path.join(home, "workspace"), exist_ok=True)

    gport = free_port()
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    env.pop("PASCLAW_PROFILE", None)
    log_path = os.path.join(home, "gateway.log")
    log = open(log_path, "w")
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                          env=env, cwd=os.path.join(home, "workspace"),
                          stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    desks = []
    try:
        for _ in range(80):
            try:
                urllib.request.urlopen("http://127.0.0.1:%d/v1/health" % gport, timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health", open(log_path).read())

        # 1. Not offered before a desktop connects, nor to one that does not offer its screen.
        if "ui_tree" in get_tools(gport):
            fail("ui_tree listed with no desktop connected")
        chat(gport, "PLAIN before any desktop")
        if any(n.startswith("ui_") for n in tool_names(last_main_with("PLAIN") or {})):
            fail("a chat with no desktop was offered the screen tools")
        plain = FakeDesktop(gport, screen=False)
        desks.append(plain)
        if "ui_tree" in get_tools(gport):
            fail("ui_tree listed for a desktop that did not offer its screen")
        ok("no screen tools with no desktop, or with one that did not offer its screen")

        # 2. Offered while a desktop offers its screen.
        desk = FakeDesktop(gport, screen=True)
        desks.append(desk)
        tools = get_tools(gport)
        if not all(n in tools for n in ("ui_tree", "ui_click", "ui_type")):
            fail("a desktop offering its screen did not bring the three tools: " + tools[:400])
        ok("a desktop that offers its screen brings ui_tree, ui_click and ui_type")

        # 3. ui_tree: a round trip, asks nobody.
        body = chat(gport, "TREE read the screen")
        if len(desk.requests) != 1 or desk.requests[0].get("do") != "tree" \
                or desk.requests[0].get("args") != {"window": "Chat"}:
            fail("ui_tree request at the desktop: %r" % desk.requests)
        if plain.requests:
            fail("the desktop that did not offer its screen was asked: %r" % plain.requests)
        if 'SCREEN do=tree args={\\"window\\": \\"Chat\\"}' not in body and \
                'SCREEN do=tree args={"window": "Chat"}' not in body:
            fail("the desktop's answer did not reach the model: " + body[:400])
        if desk.asks:
            fail("ui_tree asked the person: %r" % desk.asks)
        if "ui_tree" not in tool_names(last_main_with("TREE") or {}):
            fail("the chat's request did not list ui_tree")
        ok("ui_tree: the desktop gets the arguments, the model gets its answer, nobody is asked")

        # 4. ui_click, a name that finds nothing: looked up, nobody asked.
        desk.find_ok = False
        body = chat(gport, "CLICK a name that is not there")
        finds = [r for r in desk.requests if r.get("do") == "find"]
        if len(finds) != 1 or finds[0].get("args", {}).get("for") != "click":
            fail("the click did not look first: %r" % desk.requests)
        if desk.asks:
            fail("a name that finds nothing still asked the person: %r" % desk.asks)
        if any(r.get("do") == "click" for r in desk.requests):
            fail("a name that finds nothing was clicked: %r" % desk.requests)
        if "Nothing on the screen is named" not in body:
            fail("the lookup's error did not reach the model: " + body[:400])
        desk.find_ok = True
        ok("a name that finds nothing goes back to the model, and nobody is asked")

        # 5. ui_click, denied: asked about the control found, never clicked.
        desk.ask_answer = "deny"
        body = chat(gport, "CLICK the send button")
        if len(desk.asks) != 1 or desk.asks[0].get("tool") != "ui_click" \
                or 'click button "Send" in "bench -- Chat"' not in desk.asks[0].get("reason", "") \
                or '"Agent clicks and typing"' not in desk.asks[0].get("reason", ""):
            fail("ui_click's question should name the control found: %r" % desk.asks)
        if any(r.get("do") == "click" for r in desk.requests):
            fail("a denied click reached the desktop: %r" % desk.requests)
        if "declined" not in body:
            fail("the refusal did not reach the model: " + body[:400])
        ok("found, the question names the control the desktop found; denied, it is not clicked")

        # 6. ui_click, allowed: the click carries what the person allowed.
        desk.ask_answer = "allow"
        body = chat(gport, "CLICK the send button again")
        if len(desk.asks) != 2:
            fail("the second click was not asked: %r" % desk.asks)
        clicks = [r for r in desk.requests if r.get("do") == "click"]
        if len(clicks) != 1 or clicks[0].get("args", {}).get("name") != "Send" \
                or clicks[0].get("args", {}).get("expect") != 'button "Send" in "bench -- Chat"':
            fail("an allowed click should reach the desktop expecting the control allowed: %r asks=%r body=%s"
                 % (desk.requests, desk.asks, body[:500]))
        if "SCREEN do=click" not in body:
            fail("the click's answer did not reach the model: " + body[:400])
        ok("allowed, the click reaches the desktop carrying the control that was allowed")

        # 7. The switch: on, nobody is asked and nothing is looked up first.
        if desk.post("/v1/desktop/screen-auto", {"client": desk.client, "on": True}) != 200:
            fail("screen-auto on was refused")
        before = len(desk.requests)
        body = chat(gport, "TYPE into the box")
        if len(desk.asks) != 2:
            fail("with the switch on, ui_type still asked: %r" % desk.asks[2:])
        new = desk.requests[before:]
        if [r.get("do") for r in new] != ["type"] or new[0].get("args", {}).get("text") != "hello there" \
                or new[0].get("args", {}).get("submit") is not True or "expect" in new[0].get("args", {}):
            fail("with the switch on, ui_type should go straight to the desktop: %r" % new)
        ok("with \"Agent clicks and typing\" allowed, typing asks nobody and reaches the desktop")

        # 8. The desktop cannot: its error reaches the model.
        desk.screen_answer = {"ok": False, "error": "No control is named \"Send\"."}
        body = chat(gport, "CLICK something missing")
        if "No control is named" not in body:
            fail("the desktop's error did not reach the model: " + body[:400])
        desk.screen_answer = {"ok": True}
        ok("a desktop that cannot do it says why, and the model reads it")

        # 9. Routes refuse what nobody knows.
        if desk.post("/v1/desktop/screen/scr-99999", {"ok": True, "text": "x"}) != 404:
            fail("an answer to an unknown screen request was accepted")
        if desk.post("/v1/desktop/screen-auto", {"client": plain.client, "on": True}) != 404:
            fail("screen-auto accepted a desktop that does not offer its screen")
        ok("the answer and switch routes refuse ids nobody knows")

        # 10. Gone with the desktop.
        desk.close()
        if not wait_for(lambda: "ui_tree" not in get_tools(gport), 15):
            fail("ui_tree still listed after the desktop disconnected")
        ok("the tools go when the desktop disconnects")
    finally:
        for d in desks:
            d.close()
        gw.terminate()
        try:
            gw.wait(timeout=10)
        except subprocess.TimeoutExpired:
            gw.kill()
        log.close()
        srv.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("screen_tools_e2e: all checks passed")


if __name__ == "__main__":
    main()
