#!/usr/bin/env python3
"""A conversation that builds an app is linked to its project, on the wire.

Against the real binary, with a fake OpenAI-compatible provider whose model
answers "BUILD <project>" by calling the `project` tool with action="app"
(an index.html), and "WRITE <project>" by calling write_file into
projects/<project>/app/. A passive reader is subscribed to
/v1/desktop/events?passive=1 the whole time. Checked:

  - every chat's tool list carries `project`, and its description carries
    the app rules (pasclaw.js, the one-origin rule);
  - a turn in session S whose model calls `project app` writes the app
    (GET /v1/apps/<p> servable and ready, with the keyed url the UI frames
    it from, /apps/<p>/~<key>/, which serves the page as /apps/<p>/ does;
    the tool result the model sees says /apps/<p>/, without the key),
    and links S to the project: GET /v1/sessions/S and the session list
    report "project", and the feed carries session-project and app-updated
    for S;
  - a turn in another session whose model only calls write_file into the
    app folder links that session too, and app-updated names it;
  - a desktop-<project> conversation reports its project without any link;
    a plain chat reports none;
  - a passive reader is not a desktop: a permissions "ask" with no desktop
    connected is refused at once rather than waiting on it.

usage: app_link_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

LOG = None
APP_HTML = "<!doctype html><title>Link demo</title><p id=v>linked app v1</p>"
REQUESTS = []


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-20:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def text(m):
    c = m.get("content") or ""
    if isinstance(c, list):
        c = " ".join(p.get("text", "") for p in c)
    return c.split("\n\n[current date/time")[0].strip()


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        REQUESTS.append(body)
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        if last.get("role") == "tool":
            msg, fin = {"role": "assistant", "content": "done: " + text(last)[:60]}, "stop"
        else:
            q = text(last)
            verb, _, proj = q.partition(" ")
            if verb == "BUILD":
                args = {"action": "app", "name": proj, "kind": "html", "title": "Link Demo",
                        "files": {"index.html": APP_HTML}}
                call = {"name": "project", "arguments": json.dumps(args)}
            elif verb == "LIST":
                call = {"name": "list_dir", "arguments": json.dumps({"path": "."})}
            elif verb == "WRITE":
                args = {"path": "projects/%s/app/extra.css" % proj, "content": "p{color:red}"}
                call = {"name": "write_file", "arguments": json.dumps(args)}
            else:
                call = None
            if call:
                msg = {"role": "assistant", "content": None,
                       "tool_calls": [{"id": "c%d" % len(REQUESTS), "type": "function", "function": call}]}
                fin = "tool_calls"
            else:
                msg, fin = {"role": "assistant", "content": "answer to " + q}, "stop"
        out = json.dumps({"id": "x", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 3, "completion_tokens": 3}}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return 0
    binary = os.path.abspath(sys.argv[1])
    pport, gport = free_port(), free_port()
    prov = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=prov.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-app-link-")
    LOG = os.path.join(home, "gateway.log")
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d/v1" % pport,
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   # An "ask" rule for a harmless tool: with no desktop
                   # connected it must be refused at once.
                   "permissions": [{"tool": "list_dir", "effect": "ask"}],
                   "permissions_ask_timeout_sec": 30,
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
    env = dict(os.environ, PASCLAW_HOME=home)
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                          cwd=home, env=env, stdout=open(LOG, "w"), stderr=subprocess.STDOUT)
    base = "http://127.0.0.1:%d" % gport
    events = []
    try:
        def call(method, path, body=None, headers=None, timeout=60):
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(base + path, data=data, method=method,
                                         headers=dict({"content-type": "application/json"}, **(headers or {})))
            try:
                with urllib.request.urlopen(req, timeout=timeout) as r:
                    raw = r.read().decode()
                    return r.status, (json.loads(raw) if raw.strip().startswith(("{", "[")) else raw)
            except urllib.error.HTTPError as e:
                raw = e.read().decode()
                try:
                    return e.code, json.loads(raw)
                except ValueError:
                    return e.code, raw

        for _ in range(80):
            try:
                if call("GET", "/v1/health")[0] == 200:
                    break
            except OSError:
                pass
            time.sleep(0.1)
        else:
            fail("the gateway did not come up")

        def reader():
            req = urllib.request.Request(base + "/v1/desktop/events?passive=1")
            with urllib.request.urlopen(req, timeout=120) as r:
                for raw in r:
                    line = raw.decode(errors="replace").strip()
                    if line.startswith("data:"):
                        try:
                            events.append(json.loads(line[5:].strip()))
                        except ValueError:
                            pass
        threading.Thread(target=reader, daemon=True).start()
        for _ in range(50):
            if any(e.get("type") == "hello" for e in events):
                break
            time.sleep(0.1)
        hello = [e for e in events if e.get("type") == "hello"]
        if not hello:
            fail("no hello frame on the passive feed")
        if hello[0].get("client"):
            fail("a passive reader was given a desktop client id: %r" % hello[0])
        ok("a passive reader gets the feed, with no desktop client id")

        st, j = call("POST", "/v1/projects", {"title": "Link Demo", "name": "link-demo"})
        if st != 200 or j.get("name") != "link-demo":
            fail("project create: %s %r" % (st, j))

        def turn(session, q):
            st, j = call("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": q}]},
                         {"X-PasClaw-Session": session})
            if st != 200:
                fail("turn %r in %s: %s %r" % (q, session, st, j))
            return j

        def wait_event(pred, what, secs=8):
            t0 = time.time()
            while time.time() - t0 < secs:
                if any(pred(e) for e in list(events)):
                    return
                time.sleep(0.05)
            fail("no %s on the feed; got %r" % (what, [e for e in events if e.get("type") != "ping"]))

        # ---- the tool and its rules in every chat ----
        turn("plain-chat", "hello")
        tools = (REQUESTS[-1].get("tools") or [])
        proj = [t for t in tools if (t.get("function") or {}).get("name") == "project"]
        if not proj:
            fail("an ordinary chat's tool list has no project tool: %r" %
                 [(t.get("function") or {}).get("name") for t in tools])
        desc = proj[0]["function"].get("description", "")
        if "pasclaw.js" not in desc or "another origin" not in desc or '"app"' not in json.dumps(proj[0]):
            fail("the project tool does not carry the app rules: %r" % desc[:300])
        ok("every chat is offered `project`, with the app rules in its description")

        # ---- project app links the session ----
        turn("chat-s1", "BUILD link-demo")
        st, app = call("GET", "/v1/apps/link-demo")
        url = app.get("url", "") if isinstance(app, dict) else ""
        if st != 200 or not (app.get("servable") and app.get("ready") and
                             re.match(r"^/apps/link-demo/~[0-9a-f]{32}/$", url)):
            fail("the app after the turn: %s %r" % (st, app))
        for path in ("/apps/link-demo/", url):
            st, page = call("GET", path)
            if st != 200 or "linked app v1" not in str(page):
                fail("%s serves: %s %r" % (path, st, str(page)[:200]))
        ok("the model's `project app` wrote a servable app, served at /apps/link-demo/ and at the "
           "keyed url GET /v1/apps answers (%s)" % url)
        seen = [m.get("content") or "" for b in REQUESTS for m in (b.get("messages") or [])
                if m.get("role") == "tool" and "link-demo" in str(m.get("content"))]
        if not seen or '"/apps/link-demo/"' not in str(seen[-1]) or url.split("/")[3] in str(seen[-1]):
            fail("the tool result the model saw: %r" % (seen[-1:] or "none"))
        ok("the tool result the model sees has the plain /apps/link-demo/, not the frame key")
        st, s1 = call("GET", "/v1/sessions/chat-s1")
        if st != 200 or s1.get("project") != "link-demo":
            fail("GET /v1/sessions/chat-s1 project: %s %r" % (st, {k: s1.get(k) for k in ("id", "project", "error")}))
        st, lst = call("GET", "/v1/sessions")
        row = [s for s in lst.get("sessions", []) if s.get("id") == "chat-s1"]
        if not row or row[0].get("project") != "link-demo":
            fail("the session list's chat-s1: %r" % row)
        plain = [s for s in lst.get("sessions", []) if s.get("id") == "plain-chat"]
        if not plain or "project" in plain[0]:
            fail("a plain chat should report no project: %r" % plain)
        ok("the session reports its project, in GET /v1/sessions/<id> and the list; a plain chat none")
        wait_event(lambda e: e.get("type") == "session-project" and e.get("project") == "link-demo"
                   and e.get("session") == "chat-s1", "session-project for chat-s1")
        wait_event(lambda e: e.get("type") == "app-updated" and e.get("project") == "link-demo"
                   and e.get("session") == "chat-s1", "app-updated for chat-s1")
        ok("the feed carried session-project and app-updated for chat-s1")

        # ---- a file tool writing into the app folder links too ----
        turn("chat-s2", "WRITE link-demo")
        if not os.path.exists(os.path.join(home, "workspace", "projects", "link-demo", "app", "extra.css")):
            fail("write_file did not land in the app folder")
        st, s2 = call("GET", "/v1/sessions/chat-s2")
        if s2.get("project") != "link-demo":
            fail("a write_file into the app did not link chat-s2: %r" % s2.get("project"))
        wait_event(lambda e: e.get("type") == "app-updated" and e.get("session") == "chat-s2",
                   "app-updated for chat-s2")
        ok("write_file into projects/link-demo/app/ links its session and publishes app-updated")

        # ---- desktop-<project> is implicitly linked ----
        turn("desktop-link-demo", "hello from the desktop")
        st, d = call("GET", "/v1/sessions/desktop-link-demo")
        if d.get("project") != "link-demo":
            fail("desktop-link-demo reports %r" % d.get("project"))
        ok("a desktop-<project> conversation reports its project with no link")

        # ---- a passive reader is not someone to ask ----
        t0 = time.time()
        turn("plain-chat", "LIST .")
        took = time.time() - t0
        tool_msgs = [m for m in REQUESTS[-1].get("messages", []) if m.get("role") == "tool"]
        if took > 15 or not tool_msgs or "answer" not in text(tool_msgs[-1]).lower():
            fail("an ask with only a passive reader connected took %.0fs and answered %r" %
                 (took, [text(m)[:120] for m in tool_msgs]))
        ok("an ask with only a passive reader connected is refused at once (%.1fs): it is not a desktop" % took)
    finally:
        gw.terminate()
        try:
            gw.wait(timeout=10)
        except subprocess.TimeoutExpired:
            gw.kill()
        prov.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("app link e2e: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
