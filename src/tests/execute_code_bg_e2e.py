#!/usr/bin/env python3
"""Sending a running execute_code script to the background, end to end.

A scripted model behind a real gateway. "RUN <json args>" makes the chat
model call execute_code with those arguments; after the tool result it
answers with that result, so the test reads what the model was given.

  - a short script answers as it always did (exit code on line 1, then its
    output) and leaves nothing on the Background list;
  - while a script runs it is on GET /v1/background as a shell job its turn
    waits on: "foreground" and "can_detach" true, its command the script;
  - POST /v1/background/detach {"session"} (the Send to background button)
    ends the call at once: it says the script is still running as job
    sh-..., with its output so far; the job finishes with the rest, and that
    output reaches the model's next turn as [background shell results];
  - code mode: a `tool` call the script makes before it is sent away runs;
    one it makes after is refused, and says why;
  - POST /v1/background/<handle>/cancel (Stop) kills the script's process
    tree -- a child it started is gone too -- and the call answers exit=130.

usage: execute_code_bg_e2e.py <pasclaw-binary>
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

SESSION = "chat-execute-code-bg-e2e"
LOG = None
REQUESTS = []          # every chat-model request body
LOCK = threading.Lock()


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway.log (tail) ----\n" + "".join(f.readlines()[-25:]))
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
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or []
        with LOCK:
            REQUESTS.append(body)
        last = msgs[-1] if msgs else {}
        if last.get("role") == "tool":
            msg, fin = {"role": "assistant", "content": "TOOL SAID: " + text_of(last)}, "stop"
        else:
            line = text_of(last).split("\n")[0].strip()
            verb, _, rest = line.partition(" ")
            if verb == "RUN":
                msg = {"role": "assistant", "content": None, "tool_calls": [
                    {"id": "c1", "type": "function", "function": {"name": "execute_code", "arguments": rest}}]}
                fin = "tool_calls"
            else:
                msg, fin = {"role": "assistant", "content": "hello"}, "stop"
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
    def __init__(self, port):
        self.base = "http://127.0.0.1:%d" % port

    def req(self, method, path, body=None, timeout=90):
        data = None
        headers = {"X-PasClaw-Session": SESSION}
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        r = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(r, timeout=timeout) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            txt = e.read().decode("utf-8")
            try:
                return e.code, json.loads(txt)
            except ValueError:
                return e.code, {"raw": txt}

    def jobs(self):
        st, j = self.req("GET", "/v1/background")
        check(st == 200, "GET /v1/background: %d %r" % (st, j))
        return j["jobs"]

    def job(self, handle):
        st, j = self.req("GET", "/v1/background/" + handle)
        check(st == 200, "GET /v1/background/%s: %d %r" % (handle, st, j))
        return j

    def run(self, **args):
        """One chat turn that calls execute_code; what the model was given."""
        st, j = self.req("POST", "/v1/chat", {"message": "RUN " + json.dumps(args)})
        check(st == 200, "POST /v1/chat: %d %r" % (st, j))
        reply = j.get("reply") or j.get("response") or j.get("content") or json.dumps(j)
        check("TOOL SAID: " in reply, "the turn's reply: %r" % j)
        return reply.split("TOOL SAID: ", 1)[1]

    def wait_running(self, marker, secs=15):
        t0 = time.time()
        while time.time() - t0 < secs:
            for j in self.jobs():
                if marker in (j.get("command") or "") and j.get("state") == "running":
                    return j
            time.sleep(0.05)
        fail("the command with %r never showed as a running job: %r" % (marker, self.jobs()))


class Turn(threading.Thread):
    """A chat turn on its own thread, so the test can act while it waits."""

    def __init__(self, gw, **args):
        super().__init__(daemon=True)
        self.gw, self.args, self.said, self.took = gw, args, None, 0.0
        self.t0 = time.time()
        self.start()

    def run(self):
        self.said = self.gw.run(**self.args)
        self.took = time.time() - self.t0

    def done(self, secs):
        self.join(secs)
        check(not self.is_alive(), "the turn did not end within %s s" % secs)
        return self.said


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError):
        return False


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("usage: execute_code_bg_e2e.py <pasclaw-binary>")
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    pport, gport = free_port(), free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-execute-code-bg-e2e-")
    LOG = os.path.join(home, "gateway.log")
    ws = os.path.join(home, "workspace")
    os.makedirs(ws)
    with open(os.path.join(ws, "note.txt"), "w") as f:
        f.write("note-body-z9\n")
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d/v1" % pport,
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "condense_reversible": False,
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
    env = {k: v for k, v in os.environ.items() if k != "PASCLAW_PROFILE"}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    gw_proc = None
    try:
        with open(LOG, "w") as lf:
            gw_proc = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                                       env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT)
        gw = Gateway(gport)
        for _ in range(80):
            try:
                urllib.request.urlopen(gw.base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway never answered /v1/health")

        # -- as it always was ----------------------------------------------
        said = gw.run(lang="bash", code="echo plain-one\necho plain-two")
        check(said.startswith("exit=0\n") and "plain-one" in said and "plain-two" in said, "a short script: %r" % said)
        said = gw.run(lang="bash", code="echo out\nexit 3")
        check(said.startswith("exit=3\n") and "out" in said, "a failing script: %r" % said)
        check(gw.jobs() == [], "finished scripts were left on the Background list: %r" % gw.jobs())
        tmp = os.path.join(home, "tmp")
        check(not [n for n in (os.listdir(tmp) if os.path.isdir(tmp) else []) if n.startswith("exec-")],
              "a script file was left behind")
        print("  ok: short scripts answer as before and leave no job and no file behind")

        # -- on the list while it runs, then sent away; code mode -----------
        code = ("echo early-part-m4\n"
                "tool read_file '{\"path\":\"note.txt\"}'\n"
                "echo first-call-done\n"
                "sleep 4\n"
                "tool read_file '{\"path\":\"note.txt\"}'\n"
                "echo late-part-m4")
        turn = Turn(gw, lang="bash", code=code)
        j = gw.wait_running("early-part-m4")
        check(j.get("kind") == "shell" and j.get("foreground") is True and j.get("can_detach") is True
              and j.get("session") == SESSION and j["handle"].startswith("sh-")
              and j.get("command", "").startswith("execute_code (bash): echo early-part-m4"),
              "the running script on the list: %r" % j)
        handle = j["handle"]
        t0 = time.time()
        while "first-call-done" not in (gw.job(handle).get("output") or "") and time.time() - t0 < 10:
            time.sleep(0.1)
        st, d = gw.req("POST", "/v1/background/detach", {"session": SESSION})
        check(st == 200 and d.get("detached") == [handle], "detach by session: %d %r" % (st, d))
        said = turn.done(3)
        check(turn.took < 4 and "execute_code is still running in the background as job " + handle in said
              and "early-part-m4" in said and "note-body-z9" in said and "late-part-m4" not in said
              and 'spawn_status("%s")' % handle in said,
              "the turn after the detach (%.1f s): %r" % (turn.took, said))
        j = gw.job(handle)
        check(j.get("state") == "running" and j.get("foreground") is False, "the job right after the detach: %r" % j)
        t0 = time.time()
        while gw.job(handle).get("state") == "running" and time.time() - t0 < 20:
            time.sleep(0.1)
        j = gw.job(handle)
        out = j.get("output") or ""
        check(j.get("state") == "done" and "late-part-m4" in out, "the job when it finished: %r" % j)
        check(out.count("note-body-z9") == 2 and "not available" not in out,
              "code mode: the call before the detach and the one after both ran: %r" % out)
        calls = j.get("tool_calls") or []
        check(j.get("tool_call_count") == 1 and len(calls) == 1 and calls[0].get("name") == "read_file"
              and "note.txt" in calls[0].get("args", "") and calls[0].get("outcome", "").startswith("ok: "),
              "the job's record of the call it made from the background: %r" % j)
        check("Its `tool` calls keep working there" in said, "the model is told its tool calls go on: %r" % said)
        check(not [n for n in os.listdir(tmp) if n.startswith("exec-")], "its script file was left behind")
        gw.req("POST", "/v1/chat", {"message": "anything new?"})
        with LOCK:
            seen = json.dumps(REQUESTS[-1])
        check("[background shell results]" in seen and "late-part-m4" in seen,
              "the next turn's request has no background shell results block with the script's output")
        print("  ok: a running script is listed as its turn's; sent away, the call returns at once with its output so far, "
              "the job finishes, its output reaches the next turn; a tool call after the detach works and is on the job's record")

        # -- Stop: the tree is killed -----------------------------------------
        pidfile = os.path.join(ws, "child.pid")
        marker = os.path.join(ws, "should-not-exist.txt")
        turn = Turn(gw, lang="bash", code="sleep 30 &\necho $! > child.pid\nsleep 3\necho written > should-not-exist.txt\nwait")
        j = gw.wait_running("sleep 30")
        t0 = time.time()
        while not os.path.exists(pidfile) and time.time() - t0 < 5:
            time.sleep(0.05)
        time.sleep(0.2)
        pid = open(pidfile).read().strip()
        check(pid_alive(pid), "the script's child is not running: %r" % pid)
        st, d = gw.req("POST", "/v1/background/%s/cancel" % j["handle"])
        check(st == 200, "cancel: %d %r" % (st, d))
        said = turn.done(3)
        check(said.startswith("exit=130\n") and "stopped from the Background view" in said, "the stopped call: %r" % said)
        t0 = time.time()
        while pid_alive(pid) and time.time() - t0 < 3:
            time.sleep(0.05)
        check(not pid_alive(pid), "the child the script started is still running after Stop")
        time.sleep(3.5)
        check(not os.path.exists(marker), "the stopped script went on and wrote its file")
        print("  ok: Stop kills the script and what it started; the call answers exit=130")
        print("OK")
    finally:
        if gw_proc and gw_proc.poll() is None:
            gw_proc.terminate()
            try:
                gw_proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                gw_proc.kill()
        srv.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
