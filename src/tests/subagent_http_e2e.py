#!/usr/bin/env python3
"""A subagent's saved conversation is not a chat session over HTTP.

A real gateway with a stand-in model runs one subagent from a chat. Its
session id (_subagent_<handle>) is then tried on every HTTP route that
takes a session id, with the gateway token:

  - /v1/sessions/<id>: GET, GET .../export (JSON and Markdown), PUT
    (replace), DELETE, PUT .../pin -- each 404, in any letter case and
    percent-encoded;
  - as the caller's session (X-PasClaw-Session): /v1/chat,
    /v1/chat/completions, /v1/context, /v1/steer (header and body field)
    -- each 400;
  - /v1/sessions and /v1/sessions/search do not show it;
  - and afterwards the subagent's files are byte for byte what they were,
    the model was never called for the refused turns, and the chat can
    still read and continue its subagent;
  - DELETE of the chat removes its subagents' files, cancels one that is
    still running, and that one's end writes nothing back.

The same routes are checked against the ordinary chat first, so a refusal
is not just a route that never worked.

usage: subagent_http_e2e.py <pasclaw-binary>
"""
import glob
import hashlib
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

TOKEN = "sub-http-token"
CHAT = "chat-http-e2e"
SUB_MARK = "focused sub-agent"
LOG = None
CALLS = []
HOLD = threading.Event()
LOCK = threading.Lock()


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway.log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.exit(1)


def check(cond, msg):
    if not cond:
        fail(msg)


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


class Provider(http.server.BaseHTTPRequestHandler):
    """Chat model: "RUN <task>" -> spawn; "SEND <h> <m>" -> spawn_send;
    after a tool result it repeats the result; anything else "hello".
    Subagent: "the word is HERON", then "CONTINUED"."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or []
        with LOCK:
            CALLS.append(body)
        system = " ".join(text_of(m) for m in msgs if m.get("role") == "system")
        last = msgs[-1] if msgs else {}
        fin = "stop"
        if SUB_MARK in system:
            users = [m for m in msgs if m.get("role") == "user"]
            if users and text_of(users[0]).startswith("HOLD"):
                HOLD.wait(60)
            msg = {"role": "assistant", "content": "the word is HERON" if len(users) <= 1 else "CONTINUED"}
        elif last.get("role") == "tool":
            msg = {"role": "assistant", "content": "TOOL-SAID: " + text_of(last)}
        else:
            verb, _, rest = text_of(last).split("\n")[0].strip().partition(" ")
            args = None
            if verb == "RUN":
                name, args = "spawn", {"agent": "general-purpose", "prompt": rest}
            elif verb == "BG":
                name, args = "spawn_background", {"agent": "general-purpose", "prompt": rest}
            elif verb == "SEND":
                h, _, m = rest.partition(" ")
                name, args = "spawn_send", {"handle": h, "message": m, "background": False}
            if args:
                msg = {"role": "assistant", "content": None, "tool_calls": [
                    {"id": "p1", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}
                fin = "tool_calls"
            else:
                msg = {"role": "assistant", "content": "hello"}
        out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


BASE = ""


def req(method, path, body=None, session=None):
    headers = {"Authorization": "Bearer " + TOKEN}
    if session:
        headers["X-PasClaw-Session"] = session
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    r = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(r, timeout=60) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def digest(sessions_dir):
    out = {}
    for p in sorted(glob.glob(os.path.join(sessions_dir, "_subagent_*"))):
        with open(p, "rb") as f:
            out[os.path.basename(p)] = hashlib.sha256(f.read()).hexdigest()
    return out


def kept(sessions_dir):
    """digest() without the deletion markers a chat's delete leaves."""
    return {k: v for k, v in digest(sessions_dir).items() if not k.endswith(".gone")}


def main():
    global LOG, BASE
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-sub-http-")
    gport, pport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d" % pport,
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1", "token": TOKEN}}, f)
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    env.pop("PASCLAW_GATEWAY_TOKEN", None)
    LOG = os.path.join(home, "gateway.log")
    glog = open(LOG, "w")
    BASE = "http://127.0.0.1:%d" % gport
    proc = None
    try:
        proc = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                                env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=glog, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(BASE + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

        st, out = req("POST", "/v1/chat", {"message": "RUN find the secret word"}, session=CHAT)
        check(st == 200 and "the word is HERON" in out, "the subagent ran: %d %s" % (st, out))
        handle = re.search(r"bg-[0-9a-f]+", out).group(0)
        sid = "_subagent_" + handle
        found = glob.glob(os.path.join(home, "**", sid + ".json"), recursive=True)
        check(len(found) == 1, "the subagent's session file exists: %r" % found)
        sdir = os.path.dirname(found[0])
        before = digest(sdir)
        check(len(before) >= 3, "its files: %r" % before)

        # The routes work for a chat, so a refusal below is a refusal.
        st, out = req("GET", "/v1/sessions/" + CHAT)
        check(st == 200 and "RUN find the secret word" in out, "GET a chat: %d %s" % (st, out[:200]))
        st, out = req("GET", "/v1/sessions/%s/export" % CHAT)
        check(st == 200, "export a chat: %d" % st)
        st, out = req("PUT", "/v1/sessions/%s/pin" % CHAT, {"pinned": True})
        check(st == 200, "pin a chat: %d %s" % (st, out[:200]))
        st, out = req("POST", "/v1/steer", {"text": "x"}, session=CHAT)
        check(st == 200, "steer a chat: %d %s" % (st, out[:200]))

        calls = len(CALLS)
        spellings = [sid, sid.upper().replace("BG-", "bg-"), "_Subagent_" + handle, "%5Fsubagent_" + handle]
        for s in spellings:
            for method, path, body in (
                    ("GET", "/v1/sessions/%s", None),
                    ("GET", "/v1/sessions/%s/export", None),
                    ("GET", "/v1/sessions/%s/export?format=md", None),
                    ("PUT", "/v1/sessions/%s", {"title": "mine now", "messages": [{"role": "user", "content": "OVERWRITTEN"}]}),
                    ("PUT", "/v1/sessions/%s/pin", {"pinned": True}),
                    ("DELETE", "/v1/sessions/%s", None)):
                st, out = req(method, path % s, body)
                check(st == 404, "%s %s: %d, want 404 (%s)" % (method, path % s, st, out[:200]))
                check("HERON" not in out and "secret word" not in out, "%s %s leaks nothing: %s" % (method, path % s, out[:200]))
        print("  ok: /v1/sessions/<subagent id> is 404 for read, export, replace, pin and delete")

        for s in spellings[:3]:
            for path, body in (("/v1/chat", {"message": "INTRUDER says hello"}),
                               ("/v1/chat/completions", {"model": "m", "messages": [{"role": "user", "content": "INTRUDER says hello"}]}),
                               ("/v1/steer", {"text": "INTRUDER steers"}),
                               ("/v1/context", {"model": "m", "messages": [{"role": "user", "content": "x"}]})):
                st, out = req("POST", path, body, session=s)
                check(st == 400, "POST %s as session %s: %d, want 400 (%s)" % (path, s, st, out[:200]))
            st, out = req("GET", "/v1/sessions", session=s)
            check(st == 400, "any route with the subagent id as the caller's session: %d" % st)
        st, out = req("POST", "/v1/steer", {"text": "INTRUDER steers", "session": sid})
        check(st == 400, "steer with the id in the body: %d %s" % (st, out[:200]))
        check(len(CALLS) == calls, "no model call was made for a refused turn: %d -> %d" % (calls, len(CALLS)))
        print("  ok: a subagent id as the caller's session is 400 on chat, completions, steer and context")

        st, out = req("GET", "/v1/sessions")
        check(st == 200 and CHAT in out and "_subagent_" not in out and handle not in out, "the list: %s" % out[:300])
        st, out = req("GET", "/v1/sessions/search?q=HERON")
        check(st in (200, 503) and "_subagent_" not in out, "search: %d %s" % (st, out[:300]))
        check(digest(sdir) == before, "the subagent's files are unchanged: %r -> %r" % (before, digest(sdir)))
        check(not glob.glob(os.path.join(sdir, "_SUBAGENT_*")) and not glob.glob(os.path.join(sdir, "_Subagent_*")),
              "no look-alike session file was made")
        print("  ok: not listed, not searched, and its files are untouched")

        st, out = req("POST", "/v1/chat", {"message": "SEND %s again" % handle}, session=CHAT)
        check(st == 200 and "CONTINUED" in out, "its own chat still continues it: %d %s" % (st, out[:300]))
        print("  ok: the owning chat still reaches it through its tools")

        # Deleting a chat takes its subagents, a running one included.
        st, out = req("POST", "/v1/chat", {"message": "BG HOLD the line"}, session=CHAT)
        check(st == 200, "a background subagent starts: %d %s" % (st, out[:200]))
        running = re.search(r"bg-[0-9a-f]+", out).group(0)
        for _ in range(100):
            if os.path.exists(os.path.join(sdir, "_subagent_%s.sub" % running)):
                break
            time.sleep(0.05)
        else:
            fail("the running subagent was never recorded")
        st, out = req("DELETE", "/v1/sessions/" + CHAT)
        check(st == 200, "DELETE the chat: %d %s" % (st, out[:200]))
        # What is left is one deletion marker per conversation (a time, for
        # other processes that hold it), and nothing of the conversations.
        check(kept(sdir) == {}, "its subagents' files went with it: %r" % digest(sdir))
        markers = sorted(digest(sdir))
        check(markers and all(m.endswith(".gone") for m in markers), "leaving only markers: %r" % markers)
        st, out = req("GET", "/v1/background/" + running)
        j = json.loads(out)
        check(st == 200 and j["state"] == "cancelled", "the running one was told to stop: %d %s" % (st, out[:300]))
        HOLD.set()
        for _ in range(200):
            st, out = req("GET", "/v1/background/" + running)
            j = json.loads(out)
            if j.get("finished_at"):
                break
            time.sleep(0.05)
        else:
            fail("the cancelled subagent never ended: %s" % out[:300])
        time.sleep(0.3)
        check(kept(sdir) == {} and sorted(digest(sdir)) == markers,
              "and its end wrote nothing back: %r" % digest(sdir))
        st, out = req("POST", "/v1/chat", {"message": "SEND %s hello" % handle}, session=CHAT)
        check(st == 200 and "no subagent with handle" in out and "HERON" not in out,
              "a new chat under the old id does not inherit them: %d %s" % (st, out[:300]))
        print("  ok: DELETE of a chat stops its running subagent and nothing is written back")
        print("subagent_http_e2e: OK")
    finally:
        HOLD.set()
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
        glog.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
