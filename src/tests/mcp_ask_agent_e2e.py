#!/usr/bin/env python3
"""ask_agent on the gateway's /mcp, against the real binary and a fake model.

An external MCP host asks PasClaw's agent a question and gets the agent's
answer back -- a full turn with its tools, memory, workspace and AGENTS.md
rules. Driven over HTTP JSON-RPC exactly as a host would, with a scripted
OpenAI-compatible provider standing in for the model (no real provider is
ever called):

  1. A gateway without --mcp-ask-agent: ask_agent is neither listed nor
     callable (the read-only default surface is unchanged).
  2. With --mcp-ask-agent:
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

usage: mcp_ask_agent_e2e.py <pasclaw-binary>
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
        if 'You are "helper"' in system_of(body):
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
    def __init__(self, binary, home, pport, ask_agent):
        global LOG
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"providers": [{"name": "fake", "kind": "openai",
                                      "api_base": "http://127.0.0.1:%d/v1" % pport,
                                      "api_key": "sk-test", "model": "m"}],
                       "default_provider": "fake", "default_model": "m",
                       "permissions": [{"tool": "append_file", "effect": "ask"}],
                       "gateway": {"port": self.port, "bind_addr": "127.0.0.1"}}, f)
        LOG = os.path.join(home, "gateway.log")
        argv = [binary, "gateway", "--port", str(self.port), "--addr", "127.0.0.1", "--no-mcp"]
        if ask_agent:
            argv.append("--mcp-ask-agent")
        env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="")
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

    def post(self, path, obj, timeout=60):
        req = urllib.request.Request(self.base + path, method="POST", data=json.dumps(obj).encode(),
                                     headers={"content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read().decode() or "{}")
        except urllib.error.HTTPError as e:
            fail("POST %s: %s %s" % (path, e.code, e.read()[:300]))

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
        # ---- 1. off by default ----
        gw = Gateway(binary, home, pport, ask_agent=False)
        try:
            lst = gw.rpc("tools/list")
            names = [t["name"] for t in lst["result"]["tools"]]
            if "ask_agent" in names:
                fail("ask_agent listed without --mcp-ask-agent: %r" % names)
            if "memory_search" not in names:
                fail("the read-only surface is missing memory_search: %r" % names)
            r = gw.rpc("tools/call", {"name": "ask_agent", "arguments": {"question": "CODEWORD?"}})
            if (r.get("error") or {}).get("code") != -32601:
                fail("ask_agent callable without --mcp-ask-agent: %r" % r)
            if requests_for("CODEWORD"):
                fail("a refused ask_agent still reached the model")
            ok("without --mcp-ask-agent: not listed, not callable, no turn run")
        finally:
            gw.stop()

        # ---- 2. offered ----
        gw = Gateway(binary, home, pport, ask_agent=True)
        try:
            lst = gw.rpc("tools/list")
            tools = {t["name"]: t for t in lst["result"]["tools"]}
            if "ask_agent" not in tools:
                fail("ask_agent not listed with --mcp-ask-agent: %r" % list(tools))
            schema = tools["ask_agent"].get("inputSchema") or {}
            if schema.get("required") != ["question"] or "question" not in (schema.get("properties") or {}):
                fail("ask_agent inputSchema: %r" % schema)
            if "write_file" in tools:
                fail("--mcp-ask-agent exposed the raw write tools too")
            ok("with --mcp-ask-agent: listed, inputSchema requires question; write tools still hidden")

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
    finally:
        prov.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("PASS")


if __name__ == "__main__":
    main()
