#!/usr/bin/env python3
"""A PUT of a chat with tool turns keeps the turns a client added.

The web UI and Studio save a chat by PUT /v1/sessions/<id> with the chat as
they show it: user and assistant messages only. For a chat whose stored
transcript has tool or system turns, the gateway keeps the stored messages
(they are what a resume needs) and used to take nothing from the body but
its tool_details, so a turn the client added that the gateway never saw --
a Gemini Live turn, spoken in the browser or Studio -- was answered 200 and
dropped: gone on reload, and never in the agent's context.

Against the real binary (`pasclaw gateway`) with a fake OpenAI-compatible
provider, checked:

  - a turn that ran read_file makes the chat rich (a tool message stored);
  - a PUT with that turn as the client shows it and a spoken turn after it
    keeps the tool turns and adds the spoken turn, after them;
  - the same PUT again adds nothing;
  - a spoken turn put before the question of a turn that was running
    (Studio's end-of-run save) goes in before that turn;
  - the chat's full record (?full=1) has the spoken turns;
  - the next turn sent with the session alone (session_context, as a
    project chat sends one) reaches the model with them.

usage: session_rich_put_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Provider(http.server.BaseHTTPRequestHandler):
    seen = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with Provider.lock:
            Provider.seen.append(body)
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        if last.get("role") == "user" and "read the notes" in str(last.get("content")):
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call1", "type": "function",
                "function": {"name": "read_file",
                             "arguments": json.dumps({"path": "notes.txt"})}}]}
            fin = "tool_calls"
        elif last.get("role") == "tool":
            msg, fin = {"role": "assistant", "content": "The notes say hello."}, "stop"
        else:
            msg, fin = {"role": "assistant", "content": "Noted."}, "stop"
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


def call(base, method, path, body=None, headers=None):
    data = None if body is None else json.dumps(body).encode()
    h = {"Content-Type": "application/json"}
    h.update(headers or {})
    req = urllib.request.Request(base + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, {}


def roles(msgs):
    return [m.get("role") for m in msgs]


def texts(msgs):
    return [str(m.get("content") or "") for m in msgs]


def main():
    global LOG
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    psrv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=psrv.serve_forever, daemon=True).start()

    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-rich-put-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "notes.txt"), "w") as f:
        f.write("hello\n")
    port = free_port()
    cfg = {
        "providers": [{"name": "fake", "kind": "openai",
                       "api_base": "http://127.0.0.1:%d/v1" % pport,
                       "api_key": "sk-test", "model": "m"}],
        "default_provider": "fake", "default_model": "m",
        "sandbox": {"workspace": ws},
        "gateway": {"port": port, "bind_addr": "127.0.0.1"},
    }
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "gateway.log")
    log = open(LOG, "w")
    proc = subprocess.Popen(
        [binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
        env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    try:
        base = "http://127.0.0.1:%d" % port
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

        sid = "rich-put-chat"
        # ---- a turn with a tool call makes the chat rich ----
        st, _ = call(base, "POST", "/v1/chat/completions",
                     {"messages": [{"role": "user", "content": "read the notes"}]},
                     {"X-PasClaw-Session": sid})
        if st != 200:
            fail("the tool turn answered HTTP %d" % st)
        st, s = call(base, "GET", "/v1/sessions/" + sid)
        stored = s.get("messages", [])
        if "tool" not in roles(stored):
            fail("the turn stored no tool message: %r" % roles(stored))
        ok("a turn that ran read_file stored %s" % roles(stored))
        n0 = len(stored)

        # ---- a spoken turn after it, saved as the client shows the chat ----
        flat = [{"role": "user", "content": "read the notes"},
                {"role": "assistant", "content": "Ran read_file.\nThe notes say hello."},
                {"role": "user", "content": "a spoken question"},
                {"role": "assistant", "content": "a spoken answer"}]
        st, _ = call(base, "PUT", "/v1/sessions/" + sid,
                     {"messages": flat, "tool_details": [None, None, None, None]})
        if st != 200:
            fail("the PUT answered HTTP %d" % st)
        st, s = call(base, "GET", "/v1/sessions/" + sid)
        got = s.get("messages", [])
        if got[:n0] != stored:
            fail("the stored messages changed: %r" % roles(got))
        if texts(got[n0:]) != ["a spoken question", "a spoken answer"] or \
           roles(got[n0:]) != ["user", "assistant"]:
            fail("the spoken turn was not added after the stored ones: %r" % texts(got))
        ok("the PUT kept the tool turns and added the spoken turn after them")

        st, _ = call(base, "PUT", "/v1/sessions/" + sid, {"messages": flat})
        st, s = call(base, "GET", "/v1/sessions/" + sid)
        if len(s.get("messages", [])) != n0 + 2:
            fail("the same PUT again changed the chat: %r" % texts(s.get("messages", [])))
        ok("the same PUT again adds nothing")

        # ---- a spoken turn said while a typed turn ran (Studio's aside rows) ----
        # The typed turn goes as the clients send one: the chat so far as
        # history, then the question. It runs a tool, so the chat is rich
        # again when the client saves it at the end of the run with the
        # spoken rows put before the question.
        st, _ = call(base, "POST", "/v1/chat/completions",
                     {"messages": flat + [{"role": "user", "content": "read the notes again"}]},
                     {"X-PasClaw-Session": sid})
        st, s = call(base, "GET", "/v1/sessions/" + sid)
        before = s.get("messages", [])
        if "tool" not in roles(before[len(flat):]):
            fail("the typed turn stored no tool message: %r" % roles(before))
        flat2 = flat + [{"role": "user", "content": "said aside"},
                        {"role": "assistant", "content": "an aside answer"},
                        {"role": "user", "content": "read the notes again"},
                        {"role": "assistant", "content": "Ran read_file.\nThe notes say hello."}]
        st, _ = call(base, "PUT", "/v1/sessions/" + sid, {"messages": flat2})
        st, s = call(base, "GET", "/v1/sessions/" + sid)
        got = s.get("messages", [])
        t = texts(got)
        if len(got) != len(before) + 2 or "said aside" not in t:
            fail("the end-of-run save lost or doubled turns: %r" % t)
        if not (t.index("said aside") < t.index("read the notes again")) or \
           t.count("read the notes again") != 1 or "tool" not in roles(got[t.index("read the notes again"):]):
            fail("the aside turn is not before the typed turn it was said during: %r" % t)
        ok("a turn said aside goes in before the typed turn, which keeps its tool work")

        st, rec = call(base, "GET", "/v1/sessions/" + sid + "?full=1")
        rt = texts(rec.get("messages", []))
        if "a spoken answer" not in rt or "an aside answer" not in rt:
            fail("the chat's record lacks the spoken turns: %r" % rt)
        ok("the chat's record has the spoken turns")

        with Provider.lock:
            start = len(Provider.seen)
        # a project chat's turn: only the new message, the gateway holding
        # the rest (session_context)
        st, _ = call(base, "POST", "/v1/chat/completions",
                     {"messages": [{"role": "user", "content": "and now?"}],
                      "session_context": True},
                     {"X-PasClaw-Session": sid})
        with Provider.lock:
            sent = Provider.seen[start:]
        if not sent:
            fail("the next turn never reached the model")
        ctx = texts(sent[0].get("messages", []))
        if "a spoken question" not in ctx or "an aside answer" not in ctx:
            fail("the next turn's context lacks the spoken turns: %r" % ctx)
        ok("the next turn reaches the model with the spoken turns")
        print("session_rich_put_e2e: OK")
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except Exception:
            proc.kill()
        psrv.shutdown()


if __name__ == "__main__":
    main()
