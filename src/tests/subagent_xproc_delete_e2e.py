#!/usr/bin/env python3
"""A chat deleted by ANOTHER process while a gateway holds its subagents.

A scripted model behind a real gateway; the deletes are done by the CLI
(`pasclaw session delete`) as a second process on the same home, and in
the last part by the gateway while a CLI turn holds the subagent.

  1. Running. A background subagent is held in the middle of a model call.
     The CLI deletes its chat. Then, before the subagent takes another
     step:
       - the files are gone and a deletion marker is left;
       - a new chat that takes the same id cannot reach the job by its
         handle (spawn_status), though the gateway still holds it.
     The model call is let go. The subagent stops at that step: it makes
     no further model call, ends cancelled, writes nothing back, and the
     next turn of the same-id chat is not handed its result.
  2. Finished. A subagent that finished and is still held in memory; the
     CLI deletes its chat; a new chat of the same id cannot continue it
     (spawn_send), wait for it or list it, and no model call is made.
  3. The other way round. A `pasclaw agent` turn in a second process waits
     on a subagent held mid-call; the gateway deletes that chat
     (DELETE /v1/sessions/<id>); the CLI's subagent stops at its next step.

usage: subagent_xproc_delete_e2e.py <pasclaw-binary> [--observe]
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

TOKEN = "sub-xproc-token"
SUB_MARK = "focused sub-agent"   # PasClaw.Agent.Subagent's general-purpose prompt
LOG = None
LOCK = threading.Lock()
SUB_CALLS = {}      # brief's first word -> how many model calls that subagent made
CHAT_REQUESTS = []  # (session-ish text of the request, whole body) for chat-model calls
GATES = {}          # name -> threading.Event; a subagent whose brief starts HOLD-<name> waits on it
ENTERED = {}        # name -> threading.Event; set when that subagent's call is being held


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway.log (tail) ----\n" + "".join(f.readlines()[-40:]))
    for g in GATES.values():
        g.set()
    sys.exit(1)


OBSERVE = "--observe" in sys.argv   # report every failed check and go on (to see what a build does)
FAILED = []


def check(cond, msg):
    if cond:
        return
    if OBSERVE:
        FAILED.append(msg)
        print("  NOT SO: " + msg[:400])
    else:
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
         BG <task>           spawn_background(general-purpose, task)
         RUN <task>          spawn(general-purpose, task)
         SEND <handle> <m>   spawn_send(handle, m, background=false)
         STATUS <handle>     spawn_status(handle)
         WAIT <handle>       spawn_wait(handle)
         LIST                spawn_list()
       and after the tool result it answers with that result.

       The subagent: its first model call asks for a tool (a step), its
       second answers "the word is HERON". A brief that starts HOLD-<name>
       has its FIRST call held until the test opens that gate; a follow-up
       answers CONTINUED with the earlier messages."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or []
        system = " ".join(text_of(m) for m in msgs if m.get("role") == "system")
        last = msgs[-1] if msgs else {}
        fin = "stop"
        if SUB_MARK in system:
            users = [text_of(m) for m in msgs if m.get("role") == "user"]
            key = users[0].split()[0] if users and users[0].split() else "?"
            with LOCK:
                SUB_CALLS[key] = SUB_CALLS.get(key, 0) + 1
                n = SUB_CALLS[key]
            if len(users) > 1:
                earlier = [text_of(m) for m in msgs[:-1] if m.get("role") in ("user", "assistant")]
                msg = {"role": "assistant", "content": "CONTINUED; earlier: " + " | ".join(e for e in earlier if e)}
            elif last.get("role") == "tool":
                msg = {"role": "assistant", "content": "the word is HERON"}
            else:
                if key.startswith("HOLD-") and n == 1:
                    name = key[5:]
                    ENTERED[name].set()
                    GATES[name].wait(60)
                msg, fin = {"role": "assistant", "content": None,
                            "tool_calls": [call("no_such_tool_for_a_step", {})]}, "tool_calls"
        elif last.get("role") == "tool":
            msg = {"role": "assistant", "content": "TOOL-SAID: " + text_of(last)}
        else:
            with LOCK:
                CHAT_REQUESTS.append(json.dumps(body))
            words = text_of(last).split("\n")[0].strip()
            verb, _, rest = words.partition(" ")
            tc = None
            if verb == "BG":
                tc = call("spawn_background", {"agent": "general-purpose", "prompt": rest})
            elif verb == "RUN":
                tc = call("spawn", {"agent": "general-purpose", "prompt": rest})
            elif verb == "SEND":
                h, _, m = rest.partition(" ")
                tc = call("spawn_send", {"handle": h, "message": m, "background": False})
            elif verb == "STATUS":
                tc = call("spawn_status", {"handle": rest})
            elif verb == "WAIT":
                tc = call("spawn_wait", {"handle": rest})
            elif verb == "LIST":
                tc = call("spawn_list", {})
            if tc:
                msg, fin = {"role": "assistant", "content": None, "tool_calls": [tc]}, "tool_calls"
            else:
                msg = {"role": "assistant", "content": "hello"}
        out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except OSError:
            pass

    def log_message(self, *a):
        pass


def gate(name):
    GATES[name] = threading.Event()
    ENTERED[name] = threading.Event()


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

    def req(self, method, path, body=None, session=None):
        data = None
        headers = {"Authorization": "Bearer " + TOKEN}
        if session:
            headers["X-PasClaw-Session"] = session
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

    def chat(self, message, session):
        st, j = self.req("POST", "/v1/chat", {"message": message}, session=session)
        check(st == 200, "POST /v1/chat %r: %d %r" % (message, st, j))
        return json.dumps(j)

    def job(self, handle):
        st, j = self.req("GET", "/v1/background/" + handle)
        check(st == 200, "GET /v1/background/%s: %d %r" % (handle, st, j))
        return j.get("job", j)

    def wait_ended(self, handle, secs=20):
        j = {}
        for _ in range(secs * 10):
            j = self.job(handle)
            if j.get("finished_at") or (j.get("state") in ("done", "failed") ) or \
               (j.get("state") == "cancelled" and not j.get("stopping")):
                return j
            time.sleep(0.1)
        fail("job %s never ended: %r" % (handle, j))


def cli(binary, home, args, timeout=60):
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    env.pop("PASCLAW_GATEWAY_TOKEN", None)
    p = subprocess.run([binary] + args, env=env, cwd=home, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def sessions_dir(home):
    return os.path.join(home, "workspace", "sessions")


def sub_files(home):
    d = sessions_dir(home)
    return sorted(f for f in os.listdir(d) if f.startswith("_subagent_")) if os.path.isdir(d) else []


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-sub-xproc-")
    gport, pport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    httpd.daemon_threads = True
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

        # ---- 1. running when the CLI deletes its chat --------------------
        chat = "chat-xproc-run"
        gate("a")
        out = gw.chat("BG HOLD-a dig in the harbour ledger", chat)
        m = re.search(r"bg-[0-9a-f]+", out)
        check(m is not None, "spawn_background names a handle: %s" % out)
        h = m.group(0)
        check(ENTERED["a"].wait(15), "the subagent's model call is being held")
        check(gw.job(h).get("state") == "running", "the gateway holds it, running: %r" % gw.job(h))
        rec = "_subagent_%s.sub" % h
        check(rec in sub_files(home), "its record is on disk: %r" % sub_files(home))
        check(os.path.exists(os.path.join(sessions_dir(home), chat + ".json")), "and its chat is saved")

        code, o = cli(binary, home, ["session", "delete", chat])
        check(code == 0 and "deleted session" in o, "the CLI deletes the chat: %d %s" % (code, o))
        left = sub_files(home)
        check(rec not in left, "the record went with the chat: %r" % left)
        check(left == ["_subagent_%s.gone" % h], "and only a deletion marker is left: %r" % left)

        # a new chat takes the id while the job is still held in the model call
        out = gw.chat("STATUS " + h, chat)
        check("no job with handle" in out and "harbour" not in out,
              "a new chat of the same id cannot reach the held job: %s" % out)
        out = gw.chat("LIST", chat)
        check("harbour" not in out and h not in out, "nor list it: %s" % out)
        check(SUB_CALLS.get("HOLD-a") == 1, "the subagent has made one model call: %r" % SUB_CALLS)

        GATES["a"].set()
        j = gw.wait_ended(h)
        check(j.get("state") == "cancelled", "the subagent ended cancelled, not %r" % j.get("state"))
        time.sleep(0.5)
        check(SUB_CALLS.get("HOLD-a") == 1,
              "it stopped at its next step: no model call after the delete (%r)" % SUB_CALLS)
        check(sub_files(home) == ["_subagent_%s.gone" % h], "its end wrote nothing back: %r" % sub_files(home))
        before = len(CHAT_REQUESTS)
        out = gw.chat("hello there", chat)
        sent = "".join(CHAT_REQUESTS[before:])
        check("HERON" not in sent and h not in sent,
              "the same-id chat's next turn is handed nothing of it: %s" % sent[-600:])
        print("  ok: a running subagent whose chat the CLI deleted stops at its next step, "
              "is out of reach of a same-id chat at once, and writes nothing (%s)" % h)

        # ---- 2. finished and still held when the CLI deletes its chat ----
        chat = "chat-xproc-done"
        out = gw.chat("RUN FIN count the gulls", chat)
        m = re.search(r"bg-[0-9a-f]+", out)
        check(m is not None and "the word is HERON" in out, "a subagent ran and reported: %s" % out)
        h2 = m.group(0)
        check(gw.job(h2).get("state") == "done", "the gateway still holds it: %r" % gw.job(h2))
        calls = SUB_CALLS.get("FIN")
        code, o = cli(binary, home, ["session", "delete", chat])
        check(code == 0, "the CLI deletes the chat: %d %s" % (code, o))
        out = gw.chat("SEND %s and again" % h2, chat)
        check("CONTINUED" not in out and "HERON" not in out and "no subagent with handle" in out,
              "a same-id chat cannot continue it from the gateway's memory: %s" % out)
        out = gw.chat("WAIT " + h2, chat)
        check("HERON" not in out and "no job with handle" in out, "nor read its result: %s" % out)
        out = gw.chat("LIST", chat)
        check("gulls" not in out, "nor list it: %s" % out)
        check(SUB_CALLS.get("FIN") == calls, "and no subagent model call was made for it")
        check(not [f for f in sub_files(home) if h2 in f and not f.endswith(".gone")],
              "nothing of it is back on disk: %r" % sub_files(home))
        print("  ok: a finished subagent the gateway still holds is out of reach once the CLI deleted its chat (%s)" % h2)

        # ---- 3. the gateway deletes a chat a CLI turn is working in -------
        chat = "chat-xproc-cli"
        code, o = cli(binary, home, ["agent", "--session", chat, "-m", "hello"])
        check(code == 0, "a CLI turn makes the chat: %d %s" % (code, o[-300:]))
        gate("c")
        # An interactive `pasclaw agent`: the kind of CLI turn whose
        # subagents are saved (a one-shot `-m` turn has no chat to own one).
        env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
        env.pop("PASCLAW_GATEWAY_TOKEN", None)
        clog = open(os.path.join(home, "cli.log"), "w+", errors="replace")
        repl = subprocess.Popen([binary, "agent", "--session", chat, "--no-mcp"], env=env, cwd=home,
                                stdin=subprocess.PIPE, stdout=clog, stderr=subprocess.STDOUT)
        try:
            repl.stdin.write(b"RUN HOLD-c weigh the anchor\n")
            repl.stdin.flush()
            check(ENTERED["c"].wait(20), "the CLI turn's subagent is being held in its model call")
            recs = [f for f in sub_files(home) if f.endswith(".sub")]
            check(len(recs) == 1, "the CLI's subagent is recorded: %r" % sub_files(home))
            st, j = gw.req("DELETE", "/v1/sessions/" + chat)
            check(st == 200, "the gateway deletes the chat: %d %r" % (st, j))
            check(not [f for f in sub_files(home) if f.endswith(".sub")],
                  "and its subagent's record: %r" % sub_files(home))
            GATES["c"].set()
            time.sleep(3)
            repl.stdin.write(b"/quit\n")
            repl.stdin.flush()
            repl.stdin.close()
            try:
                repl.wait(timeout=30)
            except subprocess.TimeoutExpired:
                fail("the CLI did not quit")
        finally:
            if repl.poll() is None:
                repl.kill()
                repl.wait(timeout=5)
            clog.seek(0)
            cout = clog.read()
            clog.close()
        check(SUB_CALLS.get("HOLD-c") == 1,
              "the CLI's subagent stopped at its next step (%r): %s" % (SUB_CALLS, cout[-600:]))
        check("the word is HERON" not in cout, "and reported nothing: %s" % cout[-600:])
        check(not [f for f in sub_files(home) if f.endswith(".sub")],
              "no subagent record is written back: %r" % sub_files(home))
        print("  ok: the other way round -- the gateway deletes the chat, the CLI turn's subagent stops")
        if FAILED:
            print("subagent_xproc_delete_e2e: %d check(s) failed" % len(FAILED))
            sys.exit(1)
        print("subagent_xproc_delete_e2e: OK")
    finally:
        for g in GATES.values():
            g.set()
        if gw:
            gw.stop()
        glog.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
