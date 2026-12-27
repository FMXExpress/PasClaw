#!/usr/bin/env python3
"""Studio's question cards against the real gateway.

A tool that must ask the person before it runs, asked the way Studio is
asked: PasClaw.Client.Asks -- the unit Studio keeps its cards in -- in a
stand-in client (client_asks_e2e_client.pas) that sends a chat turn the
way Studio does and listens to the event feed the way Studio does. A
stand-in OpenAI-compatible provider is the model ("write <file>" calls
write_file, which a rule asks about; "RUN <base64>" runs a bash script
with execute_code), a stand-in code-mode MCP server (tool_client_mcp.py)
gives a script a tool that asks (stand__danger). No real model. Checked:

  a turn's question, in the turn's own stream (X-PasClaw-Asks: inline)
    - allowed (once, for the chat) from the card: the file is written and
      the card says what was decided; denied: it is not;
    - unanswered: refused when the time is up, the card says nobody;
    - answered elsewhere (another client posts the answer): the card says
      so, and the call goes as that answer said;
    - the turn stopped while it asks: the question is taken back, the
      card says so, the tool never runs;
  Studio's event feed (PasClaw.Client.Computer, computer off)
    - it is one passive connection: with only it there, a turn of a client
      that draws no questions is refused at once instead of waiting;
    - a background job's question comes on it in the job's name, is
      answered from the card (allow: the call runs), and goes;
    - one asked before the feed connected is found by the catch-up on
      connecting (GET /v1/permissions) and answered;
    - one answered by someone else goes from the board.

usage: client_asks_e2e.py <pasclaw-binary> <client-binary>
"""
import base64
import http.client
import http.server
import json
import os
import queue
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
CHILDREN = []
GATEWAY = []
TOOL_RESULTS = []
LOCK = threading.Lock()


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.stdout.flush()
    for c in CHILDREN:
        try:
            c.kill()
        except Exception:
            pass
    for g in GATEWAY:
        try:
            g.kill()
            g.wait(5)
        except Exception:
            pass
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
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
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
            verb, _, rest = ((text or "").strip().splitlines() or [""])[0].partition(" ")
            if verb == "write":
                name, args = "write_file", {"path": rest, "content": "written\n"}
            elif verb == "RUN":
                name, args = "execute_code", {"lang": "bash", "code": base64.b64decode(rest).decode()}
            else:
                name = None
            if name:
                msg = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "c1", "type": "function",
                    "function": {"name": name, "arguments": json.dumps(args)}}]}
                fin = "tool_calls"
            else:
                msg, fin = {"role": "assistant", "content": "nothing to do"}, "stop"
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            frames = [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}]
            out = ("".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n").encode()
            ctype = "text/event-stream"
        else:
            out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                              "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                              "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
            ctype = "application/json"
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


class Child:
    """The stand-in client: its lines, as they come."""

    def __init__(self, args, stdin=False):
        self.proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     stdin=subprocess.PIPE if stdin else subprocess.DEVNULL, text=True)
        CHILDREN.append(self.proc)
        self.lines = []
        self.q = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            line = line.rstrip("\n")
            self.lines.append(line)
            self.q.put(line)
        self.q.put(None)

    def wait_for(self, prefix, secs=20):
        t0 = time.time()
        for line in list(self.lines):
            if line.startswith(prefix):
                return line
        while time.time() - t0 < secs:
            try:
                line = self.q.get(timeout=0.2)
            except queue.Empty:
                continue
            if line is None:
                break
            if line.startswith(prefix):
                return line
        fail("the client never printed %r; it printed: %r" % (prefix, self.lines))

    def has(self, prefix):
        return [l for l in self.lines if l.startswith(prefix)]

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.proc.wait(15)
        except Exception:
            self.proc.kill()


def main():
    global LOG
    if len(sys.argv) != 3 or not os.path.exists(sys.argv[1]) or not os.path.exists(sys.argv[2]):
        print("  skip: needs the pasclaw binary and the stand-in client")
        return
    if os.name == "nt":
        print("  skip: the scripts are POSIX shell")
        return
    binary, client = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-client-asks-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    marks = os.path.join(home, "marks.txt")
    cfg = {"providers": [{"name": "fake", "kind": "openai",
                          "api_base": "http://127.0.0.1:%d/v1" % pport,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "sandbox": {"workspace": ws},
           "permissions_ask_timeout_sec": 4,
           "permissions": [{"tool": "write_file", "effect": "ask"},
                           {"tool": "stand__danger", "effect": "ask"}],
           "gateway": {"port": gport, "bind_addr": "127.0.0.1"},
           "mcp_servers": [{"name": "stand", "cmd": sys.executable,
                            "args": '"%s" --marks "%s"' % (STANDIN, marks),
                            "enabled": True, "codemode": True}]}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "gateway.log")
    logf = open(LOG, "a")
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home,
           "PASCLAW_HOME": home, "NO_COLOR": "1", "PASCLAW_TOOL_ROUTE": "binary"}
    proc = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1"],
                            env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=logf, stderr=subprocess.STDOUT)
    GATEWAY.append(proc)
    base = "http://127.0.0.1:%d" % gport
    for _ in range(80):
        try:
            urllib.request.urlopen(base + "/v1/health", timeout=1).read()
            break
        except Exception:
            time.sleep(0.25)
    else:
        fail("gateway never answered /v1/health")

    def req(method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        r = urllib.request.Request(base + path, method=method, data=data,
                                   headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=60) as resp:
                raw, st = resp.read(), resp.status
        except urllib.error.HTTPError as e:
            raw, st = e.read(), e.code
        try:
            return st, json.loads(raw or b"{}")
        except ValueError:
            return st, {"raw": raw.decode("utf-8", "replace")}

    def turn(session, prompt, action):
        return Child([client, "turn", base, session, prompt, action])

    def card(c, ask_id):
        line = c.wait_for("CARD " + ask_id, 30)
        head, _, outcome = line.partition(" |")
        parts = head.split(" ")
        return {"state": parts[2], "answer": parts[3] if len(parts) > 3 else "",
                "byus": parts[4] == "1" if len(parts) > 4 else False, "outcome": outcome}

    def written(name):
        return os.path.exists(os.path.join(ws, name))

    def raw_turn(session, prompt):
        """A client that draws no questions: no X-PasClaw-Asks."""
        conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=60)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"model": "m", "stream": True,
                                 "messages": [{"role": "user", "content": prompt}]}),
                     {"Content-Type": "application/json", "X-PasClaw-Session": session})
        resp = conn.getresponse()
        while True:
            line = resp.readline()
            if not line or line.strip() == b"data: [DONE]":
                break
        conn.close()

    try:
        # ---- a turn's question, in its own stream ----
        c = turn("asks-1", "write once.txt", "allow")
        ask = c.wait_for("ASK ").split(" ")
        check(ask[2] == "write_file", "the question is not write_file's: %r" % ask)
        check(c.wait_for("ANSWERED " + ask[1]).endswith(" 200"), "the answer was not taken: %r" % c.lines)
        k = card(c, ask[1])
        check(k["state"] == "answered" and k["answer"] == "allow" and k["byus"] and k["outcome"] == "Allowed once",
              "allowed once: the card %r" % k)
        c.wait_for("DONE")
        check(written("once.txt"), "allowed once from the card, and the file was not written")

        c = turn("asks-1", "write chat.txt", "session")
        ask = c.wait_for("ASK ").split(" ")
        k = card(c, ask[1])
        check(k["state"] == "answered" and k["answer"] == "session" and k["outcome"] == "Allowed for this chat",
              "allowed for the chat: the card %r" % k)
        check(written("chat.txt"), "allowed for the chat, and the file was not written")

        c = turn("asks-2", "write denied.txt", "deny")
        ask = c.wait_for("ASK ").split(" ")
        k = card(c, ask[1])
        check(k["state"] == "answered" and k["answer"] == "deny" and k["outcome"] == "Denied", "denied: %r" % k)
        check(not written("denied.txt"), "denied from the card, and the file was written")
        print("  ok: a turn's question comes in its own stream; allowed once or for the chat from the card "
              "the tool runs, denied it does not, and the card says which")

        t0 = time.time()
        c = turn("asks-3", "write nobody.txt", "none")
        ask = c.wait_for("ASK ").split(" ")
        k = card(c, ask[1])
        took = time.time() - t0
        check(k["state"] == "nobody" and k["outcome"] == "No answer - not allowed" and 3 < took < 20,
              "unanswered (%.1f s): %r" % (took, k))
        check(not written("nobody.txt"), "unanswered, and the file was written")
        print("  ok: unanswered, it is refused when the time is up and the card says so")

        c = turn("asks-4", "write elsewhere.txt", "elsewhere")
        ask = c.wait_for("ASK ").split(" ")
        st, d = req("POST", "/v1/permissions/" + ask[1], {"answer": "allow"})
        check(st == 200, "another client's answer: %d %r" % (st, d))
        k = card(c, ask[1])
        check(k["state"] == "answered" and k["answer"] == "allow" and not k["byus"]
              and k["outcome"] == "Allowed once (answered elsewhere)", "answered elsewhere: %r" % k)
        check(written("elsewhere.txt"), "allowed elsewhere, and the file was not written")
        # and the card's own answer, too late now, is a 404 the board takes as "gone"
        st, _ = req("POST", "/v1/permissions/" + ask[1], {"answer": "deny"})
        check(st == 404, "an answer to a decided question: %d" % st)
        print("  ok: answered by another client, the card says so and the call goes as that answer said")

        c = turn("asks-5", "write stopped.txt", "stop")
        ask = c.wait_for("ASK ").split(" ")
        k = card(c, ask[1])
        check(k["state"] == "withdrawn" and "stopped" in k["outcome"], "stopped: %r" % k)
        t0 = time.time()
        while time.time() - t0 < 5:
            if not req("GET", "/v1/permissions")[1].get("pending"):
                break
            time.sleep(0.1)
        check(not req("GET", "/v1/permissions")[1].get("pending"), "a stopped turn's question is still pending")
        time.sleep(0.5)
        check(not written("stopped.txt"), "stopped while it asked, and the tool ran")
        print("  ok: the turn stopped while it asks: the question is taken back, the card says so, the tool never runs")

        # ---- Studio's event feed ----
        feed = Child([client, "feed", base, "allow"], stdin=True)
        feed.wait_for("LINK up")
        check(feed.wait_for("RESYNC ") == "RESYNC 0", "the first catch-up found questions: %r" % feed.lines)
        # one passive connection: a turn of a client that draws no questions
        # has nobody to ask and is refused at once, not left waiting
        t0 = time.time()
        raw_turn("asks-6", "write passive.txt")
        took = time.time() - t0
        check(took < 2.5 and not written("passive.txt"),
              "with only Studio's feed there, a question nobody can see waited (%.1f s): the feed is not passive" % took)
        check(not feed.has("JOBASK"), "a turn's question taken for a job's: %r" % feed.lines)
        print("  ok: Studio's feed is one passive connection: it is no desktop to put a turn's question to")

        # the stand-in MCP server connects in the background
        for _ in range(60):
            c = turn("warmup", "RUN " + base64.b64encode(b"tool --catalog stand\n").decode(), "none")
            c.wait_for("DONE", 30)
            with LOCK:
                if TOOL_RESULTS and "stand__danger" in TOOL_RESULTS[-1]:
                    break
            time.sleep(0.5)
        else:
            fail("the stand-in server's tools never reached the catalog")

        seq = [0]

        def bg_ask():
            """A script that asks for stand__danger, sent to the background. Returns its handle."""
            seq[0] += 1
            mark, go = os.path.join(ws, "first-%d" % seq[0]), os.path.join(ws, "go-%d" % seq[0])
            code = ("touch '%s'\nwhile [ ! -f '%s' ]; do sleep 0.1; done\n"
                    "tool stand__danger '{\"text\":\"x\"}'\necho; echo script-end\n") % (mark, go)
            session = "asks-bg-%d" % seq[0]
            t = threading.Thread(target=raw_turn, args=(session, "RUN " + base64.b64encode(code.encode()).decode()),
                                 daemon=True)
            t.start()
            t0 = time.time()
            while not os.path.exists(mark) and time.time() - t0 < 30:
                time.sleep(0.05)
            check(os.path.exists(mark), "the script never started")
            st, d = req("POST", "/v1/background/detach", {"session": session})
            check(st == 200 and len(d.get("detached") or []) == 1, "detach: %d %r" % (st, d))
            t.join(30)
            with open(go, "w") as f:
                f.write("go")
            return d["detached"][0]

        def wait_done(handle, secs=30):
            t0 = time.time()
            while time.time() - t0 < secs:
                j = req("GET", "/v1/background/" + handle)[1]
                if j.get("state") != "running":
                    return j
                time.sleep(0.1)
            fail("job %s never ended" % handle)

        def marked():
            if not os.path.exists(marks):
                return []
            with open(marks) as f:
                return f.read().split()

        handle = bg_ask()
        line = feed.wait_for("JOBASK ", 20).split(" ")
        check(line[2] == handle and line[3] == "stand__danger", "the job's question on the feed: %r" % line)
        check(feed.wait_for("ANSWERED " + line[1]).endswith(" 200"), "the job's answer: %r" % feed.lines)
        j = wait_done(handle)
        check("danger ran" in (j.get("output") or "") and marked().count("danger") == 1,
              "allowed from the card, the job's call did not run: %r" % j.get("output"))
        feed.wait_for("RESOLVED " + line[1])
        check(feed.lines[-1] == "SHOWN 0" or feed.wait_for("SHOWN 0"), "the job's question did not go: %r" % feed.lines)
        print("  ok: a background job's question comes on Studio's feed in the job's name; allowed from the card "
              "the call runs, and the card goes")
        feed.close()
        check(feed.has("CLOSED"), "the feed client did not close: %r" % feed.lines)

        # asked while Studio was away, found on connecting
        watcher = Child([client, "feed", base, "none"], stdin=True)   # someone there to ask
        watcher.wait_for("LINK up")
        handle = bg_ask()
        q = watcher.wait_for("JOBASK ", 20).split(" ")
        late = Child([client, "feed", base, "allow"], stdin=True)
        late.wait_for("LINK up")
        check(late.wait_for("RESYNC ") == "RESYNC 1", "the catch-up did not find the question: %r" % late.lines)
        check(late.wait_for("JOBASK " + q[1]) and late.wait_for("ANSWERED " + q[1]).endswith(" 200"),
              "the question found on connecting was not answered: %r" % late.lines)
        j = wait_done(handle)
        check("danger ran" in (j.get("output") or "") and marked().count("danger") == 2,
              "answered after the catch-up, the call did not run: %r" % j.get("output"))
        # the one that only watched: resolved elsewhere, it goes from its board
        watcher.wait_for("RESOLVED " + q[1])
        time.sleep(0.3)
        check(watcher.lines[-1] == "SHOWN 0", "answered elsewhere, the question stayed: %r" % watcher.lines)
        print("  ok: a question asked before Studio's feed connected is found on connecting and answered; "
              "another Studio sees it answered elsewhere and drops it")

        # denied elsewhere while the card is up (the Studio that answers yes has gone)
        late.close()
        handle = bg_ask()
        t0 = time.time()
        while len(watcher.has("JOBASK ")) < 2 and time.time() - t0 < 20:
            time.sleep(0.05)
        check(len(watcher.has("JOBASK ")) == 2, "the third question did not come: %r" % watcher.lines)
        q = watcher.has("JOBASK ")[-1].split(" ")
        st, _ = req("POST", "/v1/permissions/" + q[1], {"answer": "deny"})
        j = wait_done(handle)
        check("declined" in (j.get("output") or "") and marked().count("danger") == 2,
              "denied elsewhere, and it ran: %r" % j.get("output"))
        watcher.wait_for("RESOLVED " + q[1] + " deny")
        print("  ok: a job's question denied elsewhere goes from the card, and the call does not run")
        watcher.close()
    finally:
        for c in CHILDREN:
            try:
                c.kill()
            except Exception:
                pass
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
        logf.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
