#!/usr/bin/env python3
"""Sending a running shell_exec command to the background, end to end.

A scripted model behind a real gateway. "RUN <json args>" makes the chat
model call shell_exec with those arguments; after the tool result it
answers with that result, so the test reads what the model was given.

  - an ordinary command answers as it always did: exit code on line 1, the
    cwd line, the output; a timeout_sec that expires is exit=124 with the
    timed-out note; a refused command is still refused; nothing is left on
    the Background list afterwards;
  - while a command runs it is on GET /v1/background as a shell job its
    turn waits on: "foreground" and "can_detach" true, with its command;
  - POST /v1/background/detach {"session"} sends it away: the turn's
    shell_exec call returns at once with a line saying which job it became
    (the turn ends long before the command does), the job is an ordinary
    background job from then on, finishes with its output and exit code,
    and that output reaches the model's next turn as a
    [background shell results] block;
  - POST /v1/background/<handle>/detach does the same for one handle, and
    a second detach of it is refused (409);
  - cancelling a command its turn is still waiting on kills it (the file
    it would have written after sleeping never appears) and the call
    answers exit=130.

usage: shell_detach_e2e.py <pasclaw-binary>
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

SESSION = "chat-shell-detach-e2e"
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
                    {"id": "c1", "type": "function", "function": {"name": "shell_exec", "arguments": rest}}]}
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
        """One chat turn that calls shell_exec; what the model was given."""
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


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("usage: shell_detach_e2e.py <pasclaw-binary>")
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    pport, gport = free_port(), free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-shell-detach-e2e-")
    LOG = os.path.join(home, "gateway.log")
    ws = os.path.join(home, "workspace")
    os.makedirs(ws)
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
        said = gw.run(command="echo plain-output")
        lines = said.split("\n")
        check(lines[0] == "exit=0" and lines[1].startswith("cwd=") and "plain-output" in said,
              "an ordinary command: %r" % said)
        said = gw.run(command="echo out; echo err 1>&2; exit 3")
        check(said.startswith("exit=3\ncwd=") and "out" in said and "err" in said, "exit code and merged output: %r" % said)
        t0 = time.time()
        said = gw.run(command="sleep 20", timeout_sec=1)
        check(said.startswith("exit=124\n") and "timed out after 1 s" in said and time.time() - t0 < 10,
              "timeout_sec: %r after %.1f s" % (said, time.time() - t0))
        said = gw.run(command="echo in-sub", cwd=".")
        check(said.startswith("exit=0\ncwd=" + ws), "an explicit cwd: %r" % said)
        said = gw.run(command="echo x", cwd="no-such-dir-q7")
        check("cwd does not exist" in said, "a missing cwd: %r" % said)
        check(gw.jobs() == [], "finished commands were left on the Background list: %r" % gw.jobs())
        print("  ok: ordinary commands answer as before (exit, cwd line, output, timeout, cwd rules) and leave no job behind")

        # -- on the list while it runs, then sent away ----------------------
        turn = Turn(gw, command="sleep 4; echo late-output-k3")
        j = gw.wait_running("late-output-k3")
        check(j.get("kind") == "shell" and j.get("foreground") is True and j.get("can_detach") is True
              and j.get("session") == SESSION and j["handle"].startswith("sh-"),
              "the running command on the list: %r" % j)
        handle = j["handle"]
        st, d = gw.req("POST", "/v1/background/detach", {"session": SESSION})
        check(st == 200 and d.get("detached") == [handle], "detach by session: %d %r" % (st, d))
        said = turn.done(3)
        check(turn.took < 3.5 and "sent this command to the background as job " + handle in said
              and "late-output-k3" not in said.replace("echo late-output-k3", ""),
              "the turn after the detach (%.1f s): %r" % (turn.took, said))
        j = gw.job(handle)
        check(j.get("state") == "running" and j.get("foreground") is False and j.get("can_detach") is False,
              "the job right after the detach: %r" % j)
        t0 = time.time()
        while gw.job(handle).get("state") == "running" and time.time() - t0 < 15:
            time.sleep(0.1)
        j = gw.job(handle)
        check(j.get("state") == "done" and j.get("exit_code") == 0 and "late-output-k3" in (j.get("output") or ""),
              "the job when it finished: %r" % j)
        # its output reaches the model on the next turn
        gw.req("POST", "/v1/chat", {"message": "anything new?"})
        with LOCK:
            seen = json.dumps(REQUESTS[-1])
        check("[background shell results]" in seen and "late-output-k3" in seen,
              "the next turn's request has no background shell results block")
        print("  ok: a running command is listed as its turn's; sent away, the turn ends at once, the job finishes, "
              "and its output reaches the next turn")

        # -- by handle, and only once ---------------------------------------
        turn = Turn(gw, command="sleep 3; echo second-one-p5")
        j = gw.wait_running("second-one-p5")
        st, d = gw.req("POST", "/v1/background/%s/detach" % j["handle"])
        check(st == 200 and d.get("detached") == [j["handle"]], "detach by handle: %d %r" % (st, d))
        st, d = gw.req("POST", "/v1/background/%s/detach" % j["handle"])
        check(st == 409, "a second detach: %d %r" % (st, d))
        said = turn.done(3)
        check("sent this command to the background as job " + j["handle"] in said, "the turn: %r" % said)
        print("  ok: detach by handle; a second one is refused")

        # -- cancelled while its turn waits: killed --------------------------
        marker = os.path.join(ws, "should-not-exist.txt")
        turn = Turn(gw, command="sleep 3; echo written > should-not-exist.txt")
        j = gw.wait_running("should-not-exist")
        st, d = gw.req("POST", "/v1/background/%s/cancel" % j["handle"])
        check(st == 200, "cancel: %d %r" % (st, d))
        said = turn.done(3)
        check(said.startswith("exit=130\n") and "stopped from the Background view" in said, "the cancelled call: %r" % said)
        time.sleep(3.5)
        check(not os.path.exists(marker), "the cancelled command went on and wrote its file")
        print("  ok: cancelling a command its turn waits on kills it; the call answers exit=130")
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
