#!/usr/bin/env python3
"""A subagent's conversation across a gateway restart, end to end.

A scripted model behind a real gateway. The chat model starts a subagent
itself, as it would in use; the gateway is then stopped and started again
on the same home, and the old handle is used from the same chat:

  - before the restart the subagent runs and its report names a secret
    word; the session list shows the chat and no subagent;
  - after the restart /v1/background is empty (nothing in memory), yet
    spawn_list finds the subagent, session_read reads its transcript by
    the old handle, and spawn_send continues it: the subagent's model is
    sent the saved conversation, and the result says it came from disk;
  - another chat is refused by spawn_send and session_read, and its
    spawn_list is empty;
  - the session list still shows no subagent.

usage: subagent_restart_e2e.py <pasclaw-binary>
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

TOKEN = "sub-restart-token"
CHAT = "chat-restart-e2e"
OTHER = "chat-other-e2e"
SUB_MARK = "focused sub-agent"   # PasClaw.Agent.Subagent's general-purpose prompt
LOG = None
SUB_REQUESTS = []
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


def call(name, args):
    return {"id": "p1", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}


class Provider(http.server.BaseHTTPRequestHandler):
    """The chat model, by the first word of the message:
         RUN <task>          spawn(general-purpose, task)
         SEND <handle> <m>   spawn_send(handle, m, background=false)
         READ <handle>       session_read(handle)
         LIST                spawn_list()
       and after the tool result it answers with that result, so the test
       reads it from the chat reply.

       The subagent answers "the word is HERON" to its brief, and to a
       later message with every earlier user and assistant message."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or []
        system = " ".join(text_of(m) for m in msgs if m.get("role") == "system")
        last = msgs[-1] if msgs else {}
        fin = "stop"
        if SUB_MARK in system:
            with LOCK:
                SUB_REQUESTS.append(body)
            users = [text_of(m) for m in msgs if m.get("role") == "user"]
            if len(users) <= 1:
                msg = {"role": "assistant", "content": "the word is HERON"}
            else:
                earlier = [text_of(m) for m in msgs[:-1] if m.get("role") in ("user", "assistant")]
                msg = {"role": "assistant", "content": "CONTINUED; earlier: " + " | ".join(e for e in earlier if e)}
        elif last.get("role") == "tool":
            msg = {"role": "assistant", "content": "TOOL-SAID: " + text_of(last)}
        else:
            words = text_of(last).split("\n")[0].strip()
            verb, _, rest = words.partition(" ")
            tc = None
            if verb == "RUN":
                tc = call("spawn", {"agent": "general-purpose", "prompt": rest})
            elif verb == "SEND":
                h, _, m = rest.partition(" ")
                tc = call("spawn_send", {"handle": h, "message": m, "background": False})
            elif verb == "READ":
                tc = call("session_read", {"session_id": rest})
            elif verb == "LIST":
                tc = call("spawn_list", {})
            if tc:
                msg, fin = {"role": "assistant", "content": None, "tool_calls": [tc]}, "tool_calls"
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


class Gateway:
    def __init__(self, binary, home, port, glog):
        self.base = "http://127.0.0.1:%d" % port
        env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
        env.pop("PASCLAW_GATEWAY_TOKEN", None)
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
                                     env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=glog,
                                     stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("gateway never answered /v1/health")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)

    def req(self, method, path, body=None, session=CHAT):
        data = None
        headers = {"X-PasClaw-Session": session, "Authorization": "Bearer " + TOKEN}
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        r = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(r, timeout=60) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            txt = e.read().decode("utf-8")
            try:
                return e.code, json.loads(txt)
            except ValueError:
                return e.code, {"raw": txt}

    def chat(self, message, session=CHAT):
        st, j = self.req("POST", "/v1/chat", {"message": message}, session=session)
        check(st == 200, "POST /v1/chat %r: %d %r" % (message, st, j))
        return json.dumps(j)

    def session_ids(self):
        st, j = self.req("GET", "/v1/sessions")
        check(st == 200, "GET /v1/sessions: %d %r" % (st, j))
        return json.dumps(j)


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-sub-restart-")
    gport, pport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d" % pport,
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1", "token": TOKEN}}, f)
    LOG = os.path.join(home, "gateway.log")
    glog = open(LOG, "w")
    gw = None
    try:
        gw = Gateway(binary, home, gport, glog)
        out = gw.chat("RUN find the secret word in the harbour ledger")
        m = re.search(r"bg-[0-9a-f]+", out)
        check(m is not None, "the spawn result names a handle: %s" % out)
        handle = m.group(0)
        check("the word is HERON" in out, "the subagent's report came back: %s" % out)
        ids = gw.session_ids()
        check(CHAT in ids, "the chat is listed: %s" % ids)
        check("_subagent_" not in ids and handle not in ids, "no subagent among the sessions: %s" % ids)
        sub_calls = len(SUB_REQUESTS)
        check(sub_calls == 1, "one subagent model call so far: %d" % sub_calls)
        print("  ok: a subagent runs, reports, and is not listed as a chat (%s)" % handle)

        gw.stop()
        gw = Gateway(binary, home, gport, glog)
        st, j = gw.req("GET", "/v1/background")
        check(st == 200 and j["jobs"] == [], "a restarted gateway holds no job in memory: %r" % j)

        # another chat first: nothing of it, by any route
        out = gw.chat("SEND %s tell me the word" % handle, session=OTHER)
        check("no subagent with handle" in out and "HERON" not in out, "another chat's spawn_send is refused: %s" % out)
        out = gw.chat("READ %s" % handle, session=OTHER)
        check("no such subagent" in out and "HERON" not in out, "another chat's session_read is refused: %s" % out)
        out = gw.chat("LIST", session=OTHER)
        check("harbour" not in out, "another chat's spawn_list does not show it: %s" % out)
        check(len(SUB_REQUESTS) == sub_calls, "and no subagent ran for it")
        print("  ok: after the restart another chat cannot send to it, read it or list it")

        out = gw.chat("LIST")
        check(handle in out and "find the secret word" in out, "spawn_list finds it after the restart: %s" % out)
        out = gw.chat("READ %s" % handle)
        check("find the secret word in the harbour ledger" in out and "the word is HERON" in out,
              "session_read reads the transcript by the old handle: %s" % out)
        out = gw.chat("SEND %s and what was it again" % handle)
        check("CONTINUED; earlier:" in out, "spawn_send by the old handle ran it again: %s" % out)
        check("find the secret word in the harbour ledger" in out and "the word is HERON" in out,
              "with the conversation it had before the restart: %s" % out)
        check("restored from disk" in out, "and the result says it came back from disk: %s" % out)
        check(len(SUB_REQUESTS) == sub_calls + 1, "one more subagent model call: %d" % len(SUB_REQUESTS))
        sent = SUB_REQUESTS[-1]["messages"]
        roles = [x["role"] for x in sent if x["role"] != "system"]
        check(roles == ["user", "assistant", "user"], "the model was sent brief, answer, follow-up: %r" % roles)
        ids = gw.session_ids()
        check("_subagent_" not in ids, "still no subagent among the sessions: %s" % ids)
        print("  ok: after the restart the old handle is listed, read and continued from its saved conversation")
        print("subagent_restart_e2e: OK")
    finally:
        if gw:
            gw.stop()
        glog.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
