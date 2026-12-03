#!/usr/bin/env python3
"""ask_agent on the gateway's /mcp, against the real binary and a fake model.

An external MCP host asks PasClaw's agent a question and gets the agent's
answer back -- a full turn with its tools, memory, workspace and AGENTS.md
rules. Driven over HTTP JSON-RPC exactly as a host would, with a scripted
OpenAI-compatible provider standing in for the model (no real provider is
ever called):

  1. On by default, off when turned off: a plain `pasclaw gateway` (and
     `pasclaw serve`) lists it; --no-mcp-ask-agent, or gateway.mcp_ask_agent
     false in config.json, takes it away (neither listed nor callable, no
     turn run); --mcp-ask-agent turns it back on over the config; the
     --mcp-port listener offers it too, and an "ask" raised by a turn there
     reaches the desktop feed and is approved through the MAIN listener's
     /v1/permissions/<id>. With a gateway token it is offered behind the
     bearer, like every other route: no bearer, 401.
  2. On a default gateway:
     - tools/list has ask_agent with its inputSchema (question required);
     - a call without a question is a tool error, and no turn runs;
     - a question gets the model's answer as the text result, plus the
       mcp-* session it ran in; the model saw PasClaw's composed system
       prompt (the workspace's AGENTS.md rules, MEMORY.md, the MCP note)
       and the tool registry;
     - the session is on disk with the question and the answer, and a
       second call with "session" continues it (the model sees turn one);
     - the agent's own tools run: the model's write_file lands in the
       workspace;
     - an "ask" permission rule with nobody to ask is refused at once --
       the call answers, it does not hang;
     - a call whose timeout runs out is a tool error within the timeout,
       and the turn really stops at its next step (no more model calls),
       its transcript saying why;
     - a named standing agent answers with its own role, in its own
       conversation, and the roster records the run; an unknown agent and
       agent+session together are tool errors.
  3. Shutdown waits for in-flight turns instead of freeing under them: a
     default-agent turn and a standing agent's turn, both past their call's
     timeout and still inside a model call, are told to stop, finish their
     step and save their transcripts (each saying why it stopped) before
     the gateway exits cleanly.

usage: mcp_ask_agent_e2e.py <pasclaw-binary>
"""
import http.client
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
import urllib.parse
import urllib.request

REQUESTS = []
REQ_LOCK = threading.Lock()
LOG = None
RULES_MARK = "RULES-MARK-31337"
MEMORY_MARK = "MEMORY-MARK-4242"
CODEWORD = "AZURE-7"


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-40:]))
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
        c = " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c


def system_of(body):
    return "\n".join(text(m) for m in body.get("messages") or [] if m.get("role") == "system")


def tool_names(body):
    return [(t.get("function") or {}).get("name") for t in body.get("tools") or []]


def last_user(body):
    users = [text(m) for m in body.get("messages") or [] if m.get("role") == "user"]
    return users[-1] if users else ""


def requests_for(word):
    with REQ_LOCK:
        return [b for b in REQUESTS if word in last_user(b)]


def call(name, args, n):
    return {"role": "assistant", "content": None,
            "tool_calls": [{"id": "call%d" % n, "type": "function",
                            "function": {"name": name, "arguments": json.dumps(args)}}]}, "tool_calls"


class Provider(http.server.BaseHTTPRequestHandler):
    """The scripted model. What it does is keyed on the question (the last
    user message); a tool result as the last message means a tool ran."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with REQ_LOCK:
            REQUESTS.append(body)
            n = len(REQUESTS)
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        asked = last_user(body)
        after_tool = last.get("role") == "tool"
        if 'You are "slowpoke"' in system_of(body):
            # A standing agent that never finishes on its own.
            time.sleep(2.5)
            msg, fin = call("memory_search", {"query": "slowpoke"}, n)
        elif 'You are "helper"' in system_of(body):
            msg, fin = {"role": "assistant", "content": "helper here, answering: " + asked.split("\n")[0]}, "stop"
        elif "SLOWTOOLS" in asked:
            # Slow, and never finished: every round asks for another tool,
            # so only a stop ends the turn before the iteration cap.
            time.sleep(2.5)
            msg, fin = call("memory_search", {"query": "slow"}, n)
        elif "WRITENOTE" in asked:
            if after_tool:
                msg, fin = {"role": "assistant", "content": "I wrote mcp-note.txt."}, "stop"
            else:
                msg, fin = call("write_file", {"path": "mcp-note.txt",
                                               "content": "written through ask_agent"}, n)
        elif "APPROVEME" in asked:
            if after_tool:
                msg, fin = {"role": "assistant", "content": "append_file said: " + text(last)[:300]}, "stop"
            else:
                msg, fin = call("append_file", {"path": "approved.txt", "content": "approved"}, n)
        elif "APPENDNOTE" in asked:
            if after_tool:
                msg, fin = {"role": "assistant", "content": "append_file said: " + text(last)[:300]}, "stop"
            else:
                msg, fin = call("append_file", {"path": "asked.txt", "content": "x"}, n)
        elif "REMEMBER" in asked:
            seen = any(CODEWORD in text(m) for m in msgs[:-1])
            msg, fin = {"role": "assistant", "content":
                        "Earlier I said the codeword was " + CODEWORD + "." if seen
                        else "I have no earlier turn."}, "stop"
        elif "CODEWORD" in asked:
            msg, fin = {"role": "assistant", "content": "The codeword is " + CODEWORD + "."}, "stop"
        else:
            msg, fin = {"role": "assistant", "content": "ok"}, "stop"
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


class Gateway:
    def __init__(self, binary, home, pport, flags=(), gateway_cfg=None, token="",
                 addr="127.0.0.1", command="gateway"):
        global LOG
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        self.token = token
        gw = {"port": self.port, "bind_addr": addr}
        gw.update(gateway_cfg or {})
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"providers": [{"name": "fake", "kind": "openai",
                                      "api_base": "http://127.0.0.1:%d/v1" % pport,
                                      "api_key": "sk-test", "model": "m"}],
                       "default_provider": "fake", "default_model": "m",
                       "permissions": [{"tool": "append_file", "effect": "ask"}],
                       "gateway": gw}, f)
        LOG = os.path.join(home, "gateway.log")
        self.log_start = os.path.getsize(LOG) if os.path.exists(LOG) else 0
        argv = [binary, command, "--port", str(self.port), "--addr", addr, "--no-mcp"] + list(flags)
        env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN=token)
        self.proc = subprocess.Popen(argv, cwd=home, env=env, stdin=subprocess.DEVNULL,
                                     stdout=open(LOG, "a"), stderr=subprocess.STDOUT)
        for _ in range(120):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=2).read()
                return
            except OSError:
                time.sleep(0.1)
        self.stop()
        fail("the gateway did not come up")

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()

    def log(self):
        with open(LOG, errors="replace") as f:
            f.seek(self.log_start)
            return f.read()

    def post(self, path, obj, timeout=60, bearer=True, expect=200):
        headers = {"content-type": "application/json"}
        if bearer and self.token:
            headers["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(self.base + path, method="POST", data=json.dumps(obj).encode(),
                                     headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                code, body = r.status, r.read().decode()
        except urllib.error.HTTPError as e:
            code, body = e.code, e.read().decode(errors="replace")
        if code != expect:
            fail("POST %s: %s (expected %s) %s" % (path, code, expect, body[:300]))
        return json.loads(body or "{}")

    def tool_names(self):
        return [t["name"] for t in self.rpc("tools/list")["result"]["tools"]]

    def get(self, path):
        with urllib.request.urlopen(self.base + path, timeout=30) as r:
            return json.loads(r.read().decode())

    def rpc(self, method, params=None, timeout=60):
        body = {"jsonrpc": "2.0", "id": 7, "method": method}
        if params is not None:
            body["params"] = params
        return self.post("/mcp", body, timeout)

    def ask(self, args, timeout=60):
        """tools/call ask_agent -> (texts, is_error, raw)."""
        r = self.rpc("tools/call", {"name": "ask_agent", "arguments": args}, timeout)
        if "result" not in r:
            fail("ask_agent %r: no result: %r" % (args, r))
        res = r["result"]
        return [c.get("text", "") for c in res.get("content") or []], bool(res.get("isError")), r


class DesktopFeed:
    """A desktop on a listener's event feed (not passive, so the gateway
    counts it and sends asks to it), answering each permission_request it
    sees through ANSWER_BASE's /v1/permissions/<id>."""

    def __init__(self, base, answer_base, answer="allow"):
        self.asks, self.statuses = [], []
        self.answer_base, self.answer = answer_base, answer
        self.ready = threading.Event()
        u = urllib.parse.urlparse(base)
        self.conn = http.client.HTTPConnection(u.hostname, u.port, timeout=120)
        self.conn.request("GET", "/v1/desktop/events")
        self.resp = self.conn.getresponse()
        threading.Thread(target=self.run, daemon=True).start()
        if not self.ready.wait(10):
            fail("the desktop event feed never said hello")

    def run(self):
        try:
            while True:
                line = self.resp.readline()
                if not line:
                    return
                line = line.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                ev = json.loads(line[5:].strip())
                if ev.get("type") == "hello":
                    self.ready.set()
                elif ev.get("type") == "permission_request":
                    ask = ev.get("ask") or {}
                    self.asks.append(ask)
                    req = urllib.request.Request(
                        self.answer_base + "/v1/permissions/" + ask.get("id", ""), method="POST",
                        data=json.dumps({"answer": self.answer}).encode(),
                        headers={"content-type": "application/json"})
                    try:
                        with urllib.request.urlopen(req, timeout=10) as r:
                            self.statuses.append(r.status)
                    except urllib.error.HTTPError as e:
                        self.statuses.append(e.code)
        except (OSError, ValueError, AttributeError, http.client.HTTPException):
            return  # the feed closed (close() below, or the gateway stopping)

    def close(self):
        try:
            self.conn.close()
        except OSError:
            pass


def main():
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    prov = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=prov.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-ask-agent-")
    ws = os.path.join(home, "workspace")
    os.makedirs(os.path.join(ws, "memory"))
    with open(os.path.join(ws, "AGENTS.md"), "w") as f:
        f.write("# Rules\n\n" + RULES_MARK + "\n")
    with open(os.path.join(ws, "memory", "MEMORY.md"), "w") as f:
        f.write("# Memory\n\n" + MEMORY_MARK + "\n")
    sessions = os.path.join(ws, "sessions")

    try:
        # ---- 1. on by default; off when turned off; behind the token when there is one ----
        for what, kw in (("--no-mcp-ask-agent", {"flags": ["--no-mcp-ask-agent"]}),
                         ("gateway.mcp_ask_agent=false", {"gateway_cfg": {"mcp_ask_agent": False}})):
            gw = Gateway(binary, home, pport, **kw)
            try:
                names = gw.tool_names()
                if "ask_agent" in names:
                    fail("ask_agent listed with %s: %r" % (what, names))
                if "memory_search" not in names:
                    fail("the read-only surface is missing memory_search: %r" % names)
                r = gw.rpc("tools/call", {"name": "ask_agent", "arguments": {"question": "CODEWORD?"}})
                if (r.get("error") or {}).get("code") != -32601:
                    fail("ask_agent callable with %s: %r" % (what, r))
                if requests_for("CODEWORD"):
                    fail("a refused ask_agent still reached the model")
            finally:
                gw.stop()
        ok("turned off (--no-mcp-ask-agent, or gateway.mcp_ask_agent=false): not listed, "
           "not callable, no turn run")

        gw = Gateway(binary, home, pport, flags=["--mcp-ask-agent"],
                     gateway_cfg={"mcp_ask_agent": False})
        try:
            if "ask_agent" not in gw.tool_names():
                fail("--mcp-ask-agent did not turn it on over gateway.mcp_ask_agent=false")
        finally:
            gw.stop()
        ok("--mcp-ask-agent turns it back on over the config")

        gw = Gateway(binary, home, pport, addr="0.0.0.0", token="sk-ask-agent-e2e-0123456789")
        try:
            r = gw.post("/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                 "params": {"name": "ask_agent", "arguments": {"question": "CODEWORD?"}}},
                        bearer=False, expect=401)
            if requests_for("CODEWORD"):
                fail("an ask_agent call without the bearer reached the model")
            if "ask_agent" not in gw.tool_names():
                fail("ask_agent not offered on a listener that requires the token")
        finally:
            gw.stop()
        ok("with a gateway token: offered behind the bearer; a call without it is a 401 and runs no turn")

        gw = Gateway(binary, home, pport, command="serve")
        try:
            if "ask_agent" not in gw.tool_names():
                fail("`pasclaw serve` does not offer ask_agent by default")
        finally:
            gw.stop()
        mport = free_port()
        gw = Gateway(binary, home, pport, flags=["--mcp-port", str(mport)])
        try:
            main_base = gw.base
            gw.base = "http://127.0.0.1:%d" % mport
            for _ in range(50):
                try:
                    urllib.request.urlopen(gw.base + "/v1/health", timeout=2).read()
                    break
                except OSError:
                    time.sleep(0.1)
            if "ask_agent" not in gw.tool_names():
                fail("the --mcp-port listener does not offer ask_agent by default")
            # A desktop on the MAIN listener's feed; the turn runs from the
            # companion; its append_file "ask" must be answerable there.
            feed = DesktopFeed(main_base, main_base, "allow")
            try:
                texts, is_err, _ = gw.ask({"question": "APPROVEME please", "timeout_sec": 30})
            finally:
                feed.close()
            if not feed.asks or feed.asks[0].get("tool") != "append_file":
                fail("the companion turn's ask never reached the desktop feed: %r" % feed.asks)
            if feed.statuses != [200]:
                fail("approving the companion turn's ask on the main listener: %r "
                     "(404 = the ask is held where the desktop cannot answer it)" % feed.statuses)
            if is_err or "refused" in texts[0] or not os.path.exists(os.path.join(ws, "approved.txt")):
                fail("the approved append_file did not run: %r" % texts)
            gw.base = main_base
        finally:
            gw.stop()
        ok("`pasclaw serve`, and the --mcp-port listener, offer it by default too")
        ok("an ask from a --mcp-port turn reaches the desktop feed and is approved on the "
           "main listener's /v1/permissions/<id>; the tool then runs")

        # ---- 2. a default gateway ----
        gw = Gateway(binary, home, pport)
        try:
            lst = gw.rpc("tools/list")
            tools = {t["name"]: t for t in lst["result"]["tools"]}
            if "ask_agent" not in tools:
                fail("ask_agent not listed by default: %r" % list(tools))
            schema = tools["ask_agent"].get("inputSchema") or {}
            if schema.get("required") != ["question"] or "question" not in (schema.get("properties") or {}):
                fail("ask_agent inputSchema: %r" % schema)
            if "write_file" in tools:
                fail("ask_agent brought the raw write tools onto /mcp")
            ok("by default: listed, inputSchema requires question; write tools still hidden")

            n0 = len(REQUESTS)
            texts, is_err, _ = gw.ask({})
            if not is_err or "question" not in texts[0]:
                fail("a call without a question is not a tool error: %r" % texts)
            if len(REQUESTS) != n0:
                fail("a call without a question ran a turn")
            ok("no question -> tool error, no turn")

            texts, is_err, _ = gw.ask({"question": "CODEWORD: what is it?"})
            if is_err:
                fail("ask_agent failed: %r" % texts)
            if texts[0] != "The codeword is %s." % CODEWORD:
                fail("the answer is not the model's: %r" % texts)
            if len(texts) < 2 or "session: mcp-" not in texts[1]:
                fail("the result does not name its session: %r" % texts)
            sid = texts[1].split("session: ", 1)[1].split()[0]
            first = requests_for("CODEWORD")
            if len(first) != 1:
                fail("expected one model call for the question, got %d" % len(first))
            sysp = system_of(first[0])
            for mark, what in ((RULES_MARK, "the workspace's AGENTS.md rules"),
                               (MEMORY_MARK, "MEMORY.md"),
                               ("ask_agent", "the MCP caller note")):
                if mark not in sysp:
                    fail("the system prompt lacks %s (%s): %r" % (what, mark, sysp[-800:]))
            if "write_file" not in tool_names(first[0]):
                fail("the turn was not offered the agent's tools: %r" % tool_names(first[0]))
            ok("answer %r returned; the turn had AGENTS.md, MEMORY.md and the tool registry" % texts[0])

            path = os.path.join(sessions, sid + ".json")
            if not os.path.exists(path):
                fail("the session %s was not saved (%s)" % (sid, os.listdir(sessions) if os.path.isdir(sessions) else "-"))
            saved = open(path, errors="replace").read()
            if "CODEWORD: what is it?" not in saved or CODEWORD not in saved:
                fail("the saved session lacks the question or the answer")
            texts, is_err, _ = gw.ask({"question": "REMEMBER what you said?", "session": sid})
            if is_err or "Earlier I said the codeword was %s." % CODEWORD != texts[0]:
                fail("the continued session did not carry turn one: %r" % texts)
            if sid not in texts[1]:
                fail("the continued call names another session: %r" % texts)
            ok("session %s saved; a second call with it continues the conversation" % sid)

            texts, is_err, _ = gw.ask({"question": "WRITENOTE please"})
            note = os.path.join(ws, "mcp-note.txt")
            if is_err or texts[0] != "I wrote mcp-note.txt.":
                fail("the write turn: %r" % texts)
            if not os.path.exists(note) or open(note).read() != "written through ask_agent":
                fail("write_file did not write the workspace file")
            ok("the agent's write_file ran and wrote the workspace")

            t0 = time.time()
            texts, is_err, _ = gw.ask({"question": "APPENDNOTE please", "timeout_sec": 30})
            took = time.time() - t0
            if is_err or "nobody answered" not in texts[0]:
                fail("the ask-gated call was not refused for want of an answer: %r" % texts)
            if took > 10:
                fail("an ask with nobody to ask held the call %.1f s" % took)
            if os.path.exists(os.path.join(ws, "asked.txt")):
                fail("the ask-gated append_file ran anyway")
            ok("an \"ask\" rule with nobody to ask is refused at once (%.1f s), not waited on" % took)

            t0 = time.time()
            texts, is_err, _ = gw.ask({"question": "SLOWTOOLS go", "session": "slow-1", "timeout_sec": 1})
            took = time.time() - t0
            if not is_err or "within 1 s" not in texts[0] or "mcp-slow-1" not in texts[0]:
                fail("a run past its timeout is not a tool error naming the session: %r" % texts)
            if took > 4:
                fail("the call outlived its 1 s timeout: %.1f s" % took)
            time.sleep(4.5)
            slow = len(requests_for("SLOWTOOLS"))
            time.sleep(3)
            if len(requests_for("SLOWTOOLS")) != slow or slow > 2:
                fail("the timed-out turn kept calling the model (%d, then %d calls)"
                     % (slow, len(requests_for("SLOWTOOLS"))))
            saved = open(os.path.join(sessions, "mcp-slow-1.json"), errors="replace").read()
            if "time limit ran out" not in saved:
                fail("the stopped turn's transcript does not say why it stopped")
            ok("timeout: tool error after %.1f s; the turn stopped after %d model call(s), "
               "its transcript says why" % (took, slow))

            r = gw.post("/v1/agents", {"name": "helper", "role": "You answer status questions."})
            if r.get("name") != "helper":
                fail("could not create the agent: %r" % r)
            texts, is_err, _ = gw.ask({"question": "AGENTQ how are things?", "agent": "helper"})
            if is_err or not texts[0].startswith("helper here, answering: AGENTQ how are things?"):
                fail("the named agent did not answer with its own role: %r" % texts)
            if len(texts) != 1:
                fail("a named agent's answer carries a session block: %r" % texts)
            if not os.path.exists(os.path.join(sessions, "agent-helper.json")):
                fail("the agent's turn is not in its own conversation")
            roster = {a.get("name"): a for a in gw.get("/v1/agents").get("agents", [])}
            state = roster.get("helper", {})
            if "done" not in json.dumps(state):
                fail("the roster does not record the run: %r" % state)
            ok("agent \"helper\" answered with its role, in agent-helper, and the roster records it")

            texts, is_err, _ = gw.ask({"question": "q", "agent": "nobody-here"})
            if not is_err or "no such agent" not in texts[0]:
                fail("an unknown agent is not a tool error: %r" % texts)
            texts, is_err, _ = gw.ask({"question": "q", "agent": "helper", "session": sid})
            if not is_err or "not both" not in texts[0]:
                fail("agent and session together is not a tool error: %r" % texts)
            ok("unknown agent, and agent+session together, are tool errors")
        finally:
            gw.stop()

        # ---- 3. shutdown waits for in-flight turns ----
        gw = Gateway(binary, home, pport)
        rc = None
        try:
            r = gw.post("/v1/agents", {"name": "slowpoke", "role": "You work slowly."})
            if r.get("name") != "slowpoke":
                fail("could not create the slow agent: %r" % r)
            texts, is_err, _ = gw.ask({"question": "SLOWTOOLS drain", "session": "drain-1",
                                       "timeout_sec": 1})
            if not is_err or "within 1 s" not in texts[0]:
                fail("the slow default turn did not time out: %r" % texts)
            texts, is_err, _ = gw.ask({"question": "keep going", "agent": "slowpoke",
                                       "timeout_sec": 1})
            if not is_err or "still working" not in texts[0]:
                fail("the slow agent turn did not time out: %r" % texts)
            # Both workers are now inside a 2.5 s model call; nobody waits on them.
            t0 = time.time()
            gw.proc.terminate()
            try:
                rc = gw.proc.wait(timeout=60)
            except subprocess.TimeoutExpired:
                fail("the gateway did not exit within 60 s of SIGTERM")
            took = time.time() - t0
        finally:
            if gw.proc.poll() is None:
                gw.stop()
        log = gw.log()
        if rc != 0:
            fail("the gateway did not exit cleanly after SIGTERM (exit %r)" % rc)
        if "ask_agent turn(s) to stop" not in log or "ask_agent turns stopped" not in log:
            fail("shutdown did not wait for the in-flight ask_agent turns")
        drained = open(os.path.join(sessions, "mcp-drain-1.json"), errors="replace").read()
        if "time limit ran out" not in drained:
            fail("the timed-out default turn did not finish its step and save before exit")
        path = os.path.join(sessions, "agent-slowpoke.json")
        agent = open(path, errors="replace").read() if os.path.exists(path) else ""
        if "the gateway shut down" not in agent:
            fail("the standing agent's turn was not stopped and saved before exit")
        ok("SIGTERM with two timed-out turns in flight: shutdown waited %.1f s for them to "
           "stop at their next step and save, then exited 0" % took)
    finally:
        prov.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("PASS")


if __name__ == "__main__":
    main()
