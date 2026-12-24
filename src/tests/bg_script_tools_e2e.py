#!/usr/bin/env python3
"""An execute_code script sent to the background keeps calling tools -- against the real gateway.

A stand-in OpenAI-compatible provider is the model (it calls execute_code with
the script the prompt carries), a stand-in code-mode MCP server
(tool_client_mcp.py) supplies the tools, and for the container case a stand-in
`docker` CLI runs `exec` on this machine. No real model, no Docker daemon.

Every case runs a script that calls a tool, waits for a file, and calls tools
again; the test sends it to the background (POST /v1/background/detach) while
it waits, then lets it go on.

  local backend, `tool` through this executable:
    - the calls after the send work, the job's record lists them, the model is
      told they go on, the output reaches the chat's next turn, and the channel
      (run/<info file>) is gone when the job ends;
    - a deny rule still refuses; a rule added after the send (policies.json)
      applies to the calls after it;
    - the chat put in plan mode after the send: a tool that changes something
      is refused;
    - a tool that needs asking: the question goes out on the event feed with
      the job's handle; allowed there, the call runs; unanswered, it is refused
      when the time is up and never runs; with nobody on the feed it is refused
      at once;
    - stopping the chat's next turn does not touch the script's calls;
      stopping the job ends them; deleting the chat stops the job;
  docker backend (the stand-in CLI), `tool` through the script's own client:
    - the calls after the send work there too.

usage: bg_script_tools_e2e.py <pasclaw-binary>
"""
import base64
import http.client
import http.server
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
STANDIN = os.path.join(HERE, "tool_client_mcp.py")
LOG = None
REQUESTS = []
TOOL_RESULTS = []
LOCK = threading.Lock()
GATEWAYS = []

FAKE_DOCKER = """#!/bin/sh
case "$1" in
  info) echo 99.0; exit 0;;
  run) echo fakecontainer; exit 0;;
  exec)
    shift
    dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -e) export "$2"; shift 2;;
        -w) dir="$2"; shift 2;;
        *) break;;
      esac
    done
    shift
    [ -n "$dir" ] && [ -d "$dir" ] && cd "$dir"
    exec "$@";;
esac
exit 0
"""


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.stdout.flush()
    for g in GATEWAYS:     # leave no gateway of ours behind
        try:
            g.proc.kill()
            g.proc.wait(timeout=5)
        except Exception:
            pass
        shutil.rmtree(g.home, ignore_errors=True)
    os._exit(1)


def check(cond, msg):
    if not cond:
        fail(msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    """"RUN <base64 script>": execute_code (bash) with it. After a tool result: "done"."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with LOCK:
            REQUESTS.append(body)
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        if last.get("role") == "tool":
            with LOCK:
                TOOL_RESULTS.append(str(last.get("content")))
            msg, fin = {"role": "assistant", "content": "done"}, "stop"
        else:
            text = last.get("content")
            if isinstance(text, list):
                text = " ".join(p.get("text", "") for p in text if isinstance(p, dict))
            parts = ((text or "").strip().splitlines() or [""])[0].split(" ")
            if len(parts) == 2 and parts[0] == "RUN":
                args = {"lang": "bash", "code": base64.b64decode(parts[1]).decode("utf-8")}
                msg = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "c1", "type": "function",
                    "function": {"name": "execute_code", "arguments": json.dumps(args)}}]}
                fin = "tool_calls"
            else:
                msg, fin = {"role": "assistant", "content": "nothing to run"}, "stop"
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            frames = [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}]
            out = "".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n"
            self.reply(out.encode(), "text/event-stream")
        else:
            self.reply(json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                                   "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                                   "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode(),
                       "application/json")

    def reply(self, out, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


class Feed(threading.Thread):
    """A reader of the event feed, as the web UI's chat is: it collects the
    questions asked in a background job's name, and answers them when told to."""

    def __init__(self, gw):
        super().__init__(daemon=True)
        self.gw = gw
        self.asks = []
        self.resolved = {}
        self.answer = None
        self.conn = None
        self.up = threading.Event()

    def run(self):
        self.conn = http.client.HTTPConnection("127.0.0.1", self.gw.port, timeout=600)
        self.conn.request("GET", "/v1/desktop/events?passive=1")
        try:
            resp = self.conn.getresponse()
            self.up.set()
            while True:
                line = resp.readline()
                if not line:
                    return
                line = line.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                try:
                    ev = json.loads(line[5:].strip())
                except ValueError:
                    continue
                if ev.get("type") == "permission_request" and (ev.get("ask") or {}).get("job"):
                    self.asks.append(ev["ask"])
                    if self.answer:
                        self.gw.req("POST", "/v1/permissions/" + ev["ask"]["id"], {"answer": self.answer})
                elif ev.get("type") == "permission_resolved":
                    self.resolved[ev.get("id")] = ev.get("answer")
        except Exception:
            return

    def close(self):
        try:
            self.conn.sock.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass


class Gateway:
    def __init__(self, binary, pport, docker, route):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-bg-script-tools-e2e-"))
        self.ws = os.path.join(self.home, "ws")
        os.makedirs(self.ws)
        self.marks = os.path.join(self.home, "marks.txt")
        self.port = free_port()
        cfg = {"providers": [{"name": "fake", "kind": "openai",
                              "api_base": "http://127.0.0.1:%d/v1" % pport,
                              "api_key": "sk-test", "model": "m"}],
               "default_provider": "fake", "default_model": "m",
               "sandbox": {"workspace": self.ws},
               "permissions_ask_timeout_sec": 3,
               "permissions": [{"tool": "stand__locked", "effect": "deny"},
                               {"tool": "stand__danger", "effect": "ask"}],
               "gateway": {"port": self.port, "bind_addr": "127.0.0.1"},
               "mcp_servers": [{"name": "stand", "cmd": sys.executable,
                                "args": '"%s" --marks "%s"' % (STANDIN, self.marks),
                                "enabled": True, "codemode": True}]}
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": self.home,
               "PASCLAW_HOME": self.home, "NO_COLOR": "1"}
        if route:
            env["PASCLAW_TOOL_ROUTE"] = route
        if docker:
            cfg["shell_backend"] = "docker"
            # the stand-in "container" is this machine: the host's loopback is its own
            cfg["shell_backend_docker"] = {"network": "host"}
            fb = os.path.join(self.home, "fakebin")
            os.makedirs(fb)
            with open(os.path.join(fb, "docker"), "w") as f:
                f.write(FAKE_DOCKER)
            os.chmod(os.path.join(fb, "docker"), 0o755)
            env["PATH"] = fb + os.pathsep + env["PATH"]
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        global LOG
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "a")
        self.base = "http://127.0.0.1:%d" % self.port
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1"],
                                     env=env, cwd=self.home, stdin=subprocess.DEVNULL, stdout=self.log,
                                     stderr=subprocess.STDOUT)
        GATEWAYS.append(self)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

    def stop(self):
        try:
            self.proc.send_signal(signal.SIGTERM)
            self.proc.wait(timeout=10)
        except Exception:
            self.proc.kill()
        self.log.close()
        GATEWAYS.remove(self)
        shutil.rmtree(self.home, ignore_errors=True)

    def req(self, method, path, body=None, headers=None):
        data = json.dumps(body).encode() if body is not None else None
        h = {"Content-Type": "application/json"}
        h.update(headers or {})
        r = urllib.request.Request(self.base + path, method=method, data=data, headers=h)
        try:
            with urllib.request.urlopen(r, timeout=60) as resp:
                raw = resp.read()
                st = resp.status
        except urllib.error.HTTPError as e:
            raw, st = e.read(), e.code
        try:
            return st, json.loads(raw or b"{}")
        except ValueError:
            return st, {"raw": raw.decode("utf-8", "replace")}

    def jobs(self):
        return self.req("GET", "/v1/background")[1].get("jobs") or []

    def job(self, handle):
        return self.req("GET", "/v1/background/" + handle)[1]

    def marked(self):
        if not os.path.exists(self.marks):
            return []
        with open(self.marks) as f:
            return f.read().split()

    def run_files(self):
        d = os.path.join(self.home, "run")
        # the tool RPC's info files; gateway.json is the gateway's own
        return sorted(n for n in os.listdir(d) if n != "gateway.json") if os.path.isdir(d) else []

    def wait_done(self, handle, secs=30):
        t0 = time.time()
        while time.time() - t0 < secs:
            j = self.job(handle)
            if j.get("state") != "running":
                return j
            time.sleep(0.1)
        fail("job %s never ended: %r" % (handle, self.job(handle)))


class Turn(threading.Thread):
    """One streamed turn of chat `session` that runs `code` (or says `text`)."""

    def __init__(self, gw, session, code=None, text=None, mode=None):
        super().__init__(daemon=True)
        self.gw, self.session, self.mode = gw, session, mode
        self.prompt = text if code is None else "RUN " + base64.b64encode(code.encode()).decode()
        self.conn = None
        self.finished = threading.Event()
        with LOCK:
            self.n = len(TOOL_RESULTS)
        self.start()

    def run(self):
        body = {"model": "m", "stream": True, "messages": [{"role": "user", "content": self.prompt}]}
        if self.mode:
            body["mode"] = self.mode
        self.conn = http.client.HTTPConnection("127.0.0.1", self.gw.port, timeout=120)
        try:
            self.conn.request("POST", "/v1/chat/completions", json.dumps(body),
                              {"Content-Type": "application/json", "X-PasClaw-Session": self.session})
            resp = self.conn.getresponse()
            while True:
                line = resp.readline()
                if not line or line.strip() == b"data: [DONE]":
                    break
        except Exception:
            pass
        finally:
            try:
                self.conn.close()
            except Exception:
                pass
            self.finished.set()

    def abort(self):
        """The client stops the turn: it drops the stream."""
        try:
            self.conn.sock.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass

    def said(self, secs=20):
        check(self.finished.wait(secs), "the turn did not end within %d s" % secs)
        with LOCK:
            check(len(TOOL_RESULTS) > self.n, "the model was handed no tool result")
            return TOOL_RESULTS[-1]


SEQ = [0]


def script(gw, after, before="tool stand__echo '{\"text\":\"one\"}'"):
    """A script: `before`, then it waits for go-N, then `after`. Returns (code, mark, go)."""
    SEQ[0] += 1
    n = SEQ[0]
    mark, go = os.path.join(gw.ws, "first-%d" % n), os.path.join(gw.ws, "go-%d" % n)
    code = "%s\necho; touch '%s'\nwhile [ ! -f '%s' ]; do sleep 0.1; done\n%s\necho; echo script-end\n" % (
        before, mark, go, after)
    return code, mark, go


def send_away(gw, session, code, mark):
    """Start the turn, wait for the script's first part, send it to the background.
    Returns (handle, what the call answered)."""
    turn = Turn(gw, session, code=code)
    t0 = time.time()
    while not os.path.exists(mark) and time.time() - t0 < 30:
        time.sleep(0.05)
    check(os.path.exists(mark), "the script never got through its first part")
    st, d = gw.req("POST", "/v1/background/detach", {"session": session})
    check(st == 200 and len(d.get("detached") or []) == 1, "detach: %d %r" % (st, d))
    return d["detached"][0], turn.said()


def go(path):
    with open(path, "w") as f:
        f.write("go")


def basic(gw, session, what, live=True):
    code, mark, gofile = script(gw, "tool stand__echo '{\"text\":\"two\"}'\necho\ntool stand__echo '{\"text\":\"three\"}'")
    handle, said = send_away(gw, session, code, mark)
    # a container's output arrives whole at the end, so there is none to show yet there
    check("still running in the background as job " + handle in said and ("echo:one" in said or not live),
          what + ": the call after the send: %r" % said)
    check("Its `tool` calls keep working there" in said and "refused from now on" not in said,
          what + ": the model is not told the truth about the script's tool calls: %r" % said)
    check(len(gw.run_files()) >= 1, what + ": the channel's info file is not there while the job runs")
    j = gw.job(handle)
    check(j.get("tools_on") is True and j.get("tool_call_count") == 0, what + ": the job right after the send: %r" % j)
    go(gofile)
    j = gw.wait_done(handle)
    out = j.get("output") or ""
    check(j.get("state") == "done" and "echo:one" in out and "echo:two" in out and "echo:three" in out and "script-end" in out,
          what + ": the tool calls after the send did not work: %r" % j)
    calls = j.get("tool_calls") or []
    check(j.get("tool_call_count") == 2 and [c.get("name") for c in calls] == ["stand__echo", "stand__echo"]
          and "two" in calls[0].get("args", "") and all(c.get("outcome", "").startswith("ok: ") for c in calls),
          what + ": the job's record of its calls: %r" % calls)
    check(gw.run_files() == [], what + ": the channel outlived its job: %r" % gw.run_files())
    with open(LOG, errors="replace") as f:
        log = f.read()
    check("background job %s: script tool call stand__echo -> ok" % handle in log, what + ": the calls are not in the log")
    t = Turn(gw, session, text="anything new?")
    check(t.finished.wait(20), what + ": the next turn did not end")
    with LOCK:
        seen = json.dumps(REQUESTS[-1])
    check("[background shell results]" in seen and "echo:three" in seen,
          what + ": the script's output did not reach the chat's next turn")
    print("  ok: %s: tool calls after the send work, are on the job's record and in the log; "
          "the output reaches the chat; the channel goes with the job" % what)


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    if os.name == "nt":
        print("  skip: the scripts and the stand-in docker CLI are POSIX shell")
        return
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()

    # ---------------- local backend, through this executable ----------------
    gw = Gateway(binary, pport, docker=False, route="binary")
    try:
        S = "bgscript-chat-1"
        # the stand-in MCP server connects in the background
        for _ in range(60):
            t = Turn(gw, "warmup", code="tool --catalog stand\n")
            if "stand__echo" in t.said(30):
                break
            time.sleep(0.5)
        else:
            fail("the stand-in server's tools never reached the catalog")
        check(gw.jobs() == [] or all(j.get("state") != "running" for j in gw.jobs()), "jobs left from the warm-up")

        basic(gw, S, "local backend, pasclaw __tool")

        # ---- a deny rule; a rule added after the send ----
        code, mark, gofile = script(gw, "tool stand__locked '{\"text\":\"x\"}'\necho\ntool stand__echo '{\"text\":\"late\"}'")
        handle, _ = send_away(gw, S, code, mark)
        with open(os.path.join(gw.home, "policies.json"), "w") as f:
            json.dump({"permissions": [{"tool": "stand__echo", "effect": "deny"}]}, f)
        time.sleep(1.2)   # the file's time stamp has a second's grain
        go(gofile)
        j = gw.wait_done(handle)
        os.remove(os.path.join(gw.home, "policies.json"))
        out = j.get("output") or ""
        check("locked ran" not in out and "locked" not in gw.marked(), "a denied tool ran from the background: %r" % out)
        check("echo:late" not in out and out.count("refused") >= 2 and "echo:one" in out,
              "a rule added after the send did not apply (echo ran before it, must not after): %r" % out)
        calls = j.get("tool_calls") or []
        check(len(calls) == 2 and all(c.get("outcome", "").startswith("refused") for c in calls),
              "the refusals on the job's record: %r" % calls)
        time.sleep(1.2)
        print("  ok: a deny rule refuses a background call, and so does a rule added after the script was sent away")

        # ---- plan mode after the send ----
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        t = Turn(gw, S, text="let us only plan now", mode="plan")
        check(t.finished.wait(20), "the plan-mode turn did not end")
        go(gofile)
        j = gw.wait_done(handle)
        out = j.get("output") or ""
        check("needs build mode" in out and "danger" not in gw.marked(),
              "the chat went to plan mode, and a changing tool still ran from the background: %r" % out)
        t = Turn(gw, S, text="and build again", mode="build")
        check(t.finished.wait(20), "the build-mode turn did not end")
        print("  ok: the chat put in plan mode after the send: a tool that changes something is refused")

        # ---- a tool that needs asking ----
        # nobody on the feed: refused at once
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        t0 = time.time()
        go(gofile)
        j = gw.wait_done(handle)
        out = j.get("output") or ""
        check("nobody answered" in out and "danger" not in gw.marked() and time.time() - t0 < 2.5,
              "nobody to ask: not refused at once (%.1f s): %r" % (time.time() - t0, out))
        feed = Feed(gw)
        feed.start()
        check(feed.up.wait(10), "the event feed did not open")
        time.sleep(0.3)
        # someone there, who does not answer: refused when the time is up
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        t0 = time.time()
        go(gofile)
        j = gw.wait_done(handle)
        took = time.time() - t0
        out = j.get("output") or ""
        check(len(feed.asks) == 1 and feed.asks[0].get("job") == handle and feed.asks[0].get("tool") == "stand__danger"
              and feed.asks[0].get("session") == S, "the question on the feed, in the job's name: %r" % feed.asks)
        check("nobody answered" in out and "danger" not in gw.marked() and 2.5 < took < 12,
              "unanswered: not refused when the time was up (%.1f s): %r" % (took, out))
        check(feed.resolved.get(feed.asks[0]["id"]) == "nobody", "the question was not taken back: %r" % feed.resolved)
        # allowed
        feed.answer = "allow"
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        go(gofile)
        j = gw.wait_done(handle)
        out = j.get("output") or ""
        check("danger ran" in out and gw.marked().count("danger") == 1 and len(feed.asks) == 2
              and feed.asks[1].get("job") == handle, "allowed on the feed, the call did not run: %r %r" % (out, feed.asks))
        check((j.get("tool_calls") or [{}])[0].get("outcome", "").startswith("ok: "), "its record: %r" % j.get("tool_calls"))
        # denied
        feed.answer = "deny"
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        go(gofile)
        j = gw.wait_done(handle)
        check("declined" in (j.get("output") or "") and gw.marked().count("danger") == 1,
              "denied on the feed, and it ran: %r" % j.get("output"))
        feed.answer = None
        print("  ok: a tool that needs asking is put on the event feed in the job's name: allowed it runs, "
              "denied or unanswered it does not, and with nobody there it is refused at once")

        # ---- the turn's Stop is nothing to the script ----
        code, mark, gofile = script(gw, "tool stand__echo '{\"text\":\"after the stop\"}'")
        handle, _ = send_away(gw, S, code, mark)
        nxt = Turn(gw, S, code="sleep 20\necho never")
        t0 = time.time()
        while time.time() - t0 < 10 and not [x for x in gw.jobs() if x.get("foreground") and x.get("state") == "running"]:
            time.sleep(0.1)
        nxt.abort()
        check(nxt.finished.wait(15), "the stopped turn did not end")
        t0 = time.time()
        while time.time() - t0 < 10 and [x for x in gw.jobs() if x.get("foreground") and x.get("state") == "running"]:
            time.sleep(0.1)
        check(gw.job(handle).get("state") == "running", "stopping the chat's turn stopped the background script")
        go(gofile)
        j = gw.wait_done(handle)
        check(j.get("state") == "done" and "echo:after the stop" in (j.get("output") or ""),
              "after the chat's turn was stopped, the background script's tool call did not work: %r" % j)
        print("  ok: stopping the chat's current turn does not stop a background script or its tool calls")

        # ---- stopping the job ----
        code, mark, gofile = script(gw, "tool stand__danger '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        st, d = gw.req("POST", "/v1/background/%s/cancel" % handle)
        check(st == 200, "cancel: %d %r" % (st, d))
        j = gw.wait_done(handle)
        go(gofile)
        time.sleep(0.5)
        check(j.get("state") == "cancelled" and gw.marked().count("danger") == 1 and gw.run_files() == [],
              "the stopped job: %r, marks %r, run %r" % (j.get("state"), gw.marked(), gw.run_files()))
        # ---- deleting the chat ----
        code, mark, gofile = script(gw, "tool stand__echo '{\"text\":\"x\"}'")
        handle, _ = send_away(gw, S, code, mark)
        other, mark2, gofile2 = script(gw, "tool stand__echo '{\"text\":\"other chat\"}'")
        handle2, _ = send_away(gw, "bgscript-chat-2", other, mark2)
        st, d = gw.req("DELETE", "/v1/sessions/" + S)
        check(st in (200, 404), "delete the chat: %d %r" % (st, d))
        j = gw.wait_done(handle, 10)
        check(j.get("state") == "cancelled", "the deleted chat's script was not stopped: %r" % j.get("state"))
        check(gw.job(handle2).get("state") == "running", "another chat's script was stopped with it")
        go(gofile2)
        j = gw.wait_done(handle2)
        check("echo:other chat" in (j.get("output") or ""), "the other chat's script: %r" % j)
        check(gw.run_files() == [], "channels left behind: %r" % gw.run_files())
        print("  ok: stopping the job ends its script and its channel; deleting the chat stops its scripts and no one else's")
        feed.close()
    finally:
        gw.stop()

    # ---------------- docker backend (stand-in CLI), the script's own client ----------------
    gw = Gateway(binary, pport, docker=True, route="client")
    try:
        last = ""
        for _ in range(40):
            t = Turn(gw, "warmup", code="tool --catalog stand\n")
            last = t.said(30)
            if "stand__echo" in last:
                break
            time.sleep(0.5)
        else:
            fail("docker: the stand-in server's tools never reached the catalog: %r" % last[:700])
        j0 = [x for x in gw.jobs() if x.get("state") == "running"]
        check(j0 == [], "docker: jobs left from the warm-up: %r" % j0)
        basic(gw, "bgscript-docker-1", "docker backend (stand-in CLI), the script's own client", live=False)
    finally:
        gw.stop()
    httpd.shutdown()
    print("bg_script_tools_e2e: OK")


if __name__ == "__main__":
    main()
