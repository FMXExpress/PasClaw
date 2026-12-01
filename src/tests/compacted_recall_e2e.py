#!/usr/bin/env python3
"""A fact from a compacted-away turn is found after compaction, on the wire.

Against the real binary, with a fake OpenAI-compatible provider whose model
is scripted. One server-held conversation (session_context):

  1. "REMEMBER ..." states a fact (a port number) once.
  2. "FILL ..." turns grow the history past compaction.threshold_tokens, so
     a turn's loop compacts: the summariser (the fake, answering the summary
     request) writes a summary that leaves the fact out.
  3. Checked: the fact is gone from the live session file, still in the
     transcript log.
  4. "ASKPORT", a turn that does not compact itself: the summary the
     earlier compaction left is carried into its prompt with the pointer
     to the record, and session_search / session_read are in its tools (no
     tool_search needed). The model searches the record, reads the message
     the hit names, and answers with the fact.
  5. The gateway restarted, "ASKPORT" again: a conversation compacted in an
     earlier process still has the summary, the pointer and the tools.
  6. `pasclaw agent --session <id> -m` on the same conversation, in a turn
     that compacts: the CLI's turn reaches the transcript log once, with
     its reply, and nothing already there is written again.

The scripted model only searches when the pointer and the tools are in the
request, so the answer is right only when all three parts work: the record
indexed message by message, session_read on the record, and the pointer
with the tools loaded.

usage: compacted_recall_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

FACT = "47213"
SESSION = "recall-e2e"
REQUESTS = []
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
    p = s.getsockname()[1]
    s.close()
    return p


def text(m):
    c = m.get("content") or ""
    if isinstance(c, list):
        c = " ".join(p.get("text", "") for p in c)
    return c


def system_of(body):
    return "\n".join(text(m) for m in body.get("messages") or [] if m.get("role") == "system")


def tool_names(body):
    return [(t.get("function") or {}).get("name") for t in body.get("tools") or []]


def call(name, args):
    return {"role": "assistant", "content": None,
            "tool_calls": [{"id": "c%d" % len(REQUESTS), "type": "function",
                            "function": {"name": name, "arguments": json.dumps(args)}}]}, "tool_calls"


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        REQUESTS.append(body)
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        users = [text(m) for m in msgs if m.get("role") == "user"]
        asked = users[-1] if users else ""
        if not body.get("tools") and len(users) == 1 and "Goal:" in users[0]:
            # The compaction summariser: a summary that leaves the fact out.
            msg, fin = {"role": "assistant", "content":
                        "Goal: chat about a deployment. Progress: some notes taken; "
                        "the details are in the turns this replaces."}, "stop"
        elif last.get("role") == "tool" and asked.startswith("ASKPORT"):
            prev = msgs[-2] if len(msgs) > 1 else {}
            name = ((prev.get("tool_calls") or [{}])[0].get("function") or {}).get("name")
            got = text(last)
            if name == "session_search":
                # Read the snippets, as a model does: the hit that shows a
                # number, not the question just asked (which matches too).
                m = None
                for block in got.split("\n\n"):
                    if re.search(r"\b\d{5}\b", block.split("\n  read it:")[0]):
                        m = re.search(r'session_read session_id="([^"]+)" start=(\d+)', block)
                        if m:
                            break
                if not m:
                    msg, fin = {"role": "assistant", "content": "search found nothing: " + got[:200]}, "stop"
                else:
                    msg, fin = call("session_read", {"session_id": m.group(1),
                                                     "start": int(m.group(2)), "count": 1})
            else:
                m = re.search(r"\b(\d{5})\b", got)
                msg, fin = {"role": "assistant",
                            "content": "The port is %s." % m.group(1) if m else "not found: " + got[:200]}, "stop"
        elif last.get("role") == "user" and asked.startswith("ASKPORT"):
            if 'session_read session_id="' in system_of(body) and "session_search" in tool_names(body):
                msg, fin = call("session_search", {"query": "staging deploy port"})
            else:
                msg, fin = {"role": "assistant", "content": "I do not know the port."}, "stop"
        elif asked.startswith("REMEMBER"):
            msg, fin = {"role": "assistant", "content": "Noted."}, "stop"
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


# Compaction counts what a call sends -- the system prompt (~2K) and the
# tool definitions (~5K) as well as the history -- so the threshold sits
# above those, and the history is what crosses it.
def main():
    global LOG
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    prov = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=prov.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-recall-")
    LOG = os.path.join(home, "gateway.log")

    def start_gateway():
        gport = free_port()
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"providers": [{"name": "fake", "kind": "openai",
                                      "api_base": "http://127.0.0.1:%d/v1" % pport,
                                      "api_key": "sk-test", "model": "m"}],
                       "default_provider": "fake", "default_model": "m",
                       "compaction": {"threshold_tokens": 10000, "recent_turns": 2,
                                      "retain_budget_tokens": 400},
                       "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
        env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="")
        gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                              cwd=home, env=env, stdout=open(LOG, "a"), stderr=subprocess.STDOUT)
        base = "http://127.0.0.1:%d" % gport
        for _ in range(100):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=2)
                return gw, base
            except OSError:
                time.sleep(0.1)
        fail("the gateway did not come up")

    def turn(base, q):
        req = urllib.request.Request(base + "/v1/chat/completions", method="POST",
                                     data=json.dumps({"session_context": True, "stream": False,
                                                      "messages": [{"role": "user", "content": q}]}).encode(),
                                     headers={"content-type": "application/json", "X-PasClaw-Session": SESSION})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                j = json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            fail("turn %r: %s %s" % (q[:20], e.code, e.read()[:300]))
        return ((j.get("choices") or [{}])[0].get("message") or {}).get("content") or ""

    live = os.path.join(home, "workspace", "sessions", SESSION + ".json")
    record = os.path.join(home, "workspace", "sessions", SESSION + ".log.jsonl")
    gw, base = start_gateway()
    try:
        turn(base, "REMEMBER this: the staging deploy port is %s." % FACT)
        filler = "lorem ipsum dolor sit amet " * 90
        compacted = False
        for i in range(8):
            turn(base, "FILL %d %s" % (i, filler))
            if os.path.exists(live) and FACT not in open(live, errors="replace").read():
                compacted = True
                break
        if not compacted:
            fail("the conversation was never compacted past the fact")
        if not os.path.exists(record) or FACT not in open(record, errors="replace").read():
            fail("the transcript log does not keep the fact")
        ok("a turn compacted the fact out of the live session file; the transcript log keeps it")

        n0 = len(REQUESTS)
        answer = turn(base, "ASKPORT what was the staging deploy port?")
        mine = REQUESTS[n0:]
        # The turn's own model calls; a compaction at its start sends the
        # summariser first (no tools).
        turn_calls = [b for b in mine if b.get("tools")]
        if not turn_calls:
            fail("the ASKPORT turn made no model call with tools")
        first = turn_calls[0]
        if len(turn_calls) != len(mine):
            fail("the ASKPORT turn compacted again; it should run on the summary the "
                 "earlier compaction left, carried into this turn")
        sysp = system_of(first)
        if 'session_read session_id="%s"' % SESSION not in sysp:
            fail("the summary's pointer to the record is not in the prompt: %r" % sysp[-600:])
        if FACT in sysp:
            fail("the fact is in the prompt -- the test would prove nothing")
        names = tool_names(first)
        if "session_search" not in names or "session_read" not in names:
            fail("session_search / session_read not loaded after the compaction: %r" % names)
        ok("after compaction the prompt points at the record, and session_search / session_read are loaded")
        hits = [text(b["messages"][-1]) for b in mine if b["messages"][-1].get("role") == "tool"]
        if len(hits) < 2 or FACT not in hits[0] or not re.search(r"message \[\d+\] \(user\)", hits[0]):
            fail("session_search did not find the fact by message: %r" % hits[:1])
        if FACT not in hits[1]:
            fail("session_read at the hit's number did not return the fact: %r" % hits[1:2])
        if FACT not in answer:
            fail("the model's answer does not have the fact: %r" % answer)
        ok("the model searched the record, read the message the hit named, and answered %r" % answer)
    finally:
        gw.terminate()
        gw.wait(timeout=20)

    # A new process: the tools are loaded again from the summary in the prompt.
    gw, base = start_gateway()
    try:
        n0 = len(REQUESTS)
        answer = turn(base, "ASKPORT once more, what was the staging deploy port?")
        if any(not b.get("tools") for b in REQUESTS[n0:]):
            fail("the turn after the restart compacted; it should resume on the carried summary")
        first = [b for b in REQUESTS[n0:] if b.get("tools")][0]
        if 'session_read session_id="%s"' % SESSION not in system_of(first):
            fail("after a restart the carried summary lost its pointer")
        names = tool_names(first)
        if "session_search" not in names or "session_read" not in names:
            fail("after a restart the compacted conversation lost its tools: %r" % names)
        if FACT not in answer:
            fail("after a restart the answer does not have the fact: %r" % answer)
        ok("after a gateway restart the compacted conversation still finds it: %r" % answer)
    finally:
        gw.terminate()
        gw.wait(timeout=20)
    # The CLI on the same conversation (pasclaw agent --session <id> -m),
    # in a turn big enough to compact: its turn reaches the record, and
    # nothing already there is written again.
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    r = subprocess.run([binary, "agent", "--session", SESSION, "-m",
                        "CLITURN zebra-marker " + "lorem ipsum dolor sit amet " * 420],
                       cwd=home, env=env, capture_output=True, text=True, timeout=180)
    out = r.stdout + r.stderr
    if r.returncode != 0:
        fail("the CLI turn failed: %s" % out[-600:])
    if "compact:" not in out:
        fail("the CLI turn did not compact; this check needs its compaction hook: %s" % out[-400:])
    lines = [json.loads(l) for l in open(record, errors="replace") if l.strip()]
    texts = [text(m) for m in lines]
    if sum(1 for t in texts if "zebra-marker" in t) != 1:
        fail("the CLI turn is not in the record exactly once: %d" % sum(1 for t in texts if "zebra-marker" in t))
    for needle in ("REMEMBER this", "ASKPORT once more"):
        n = sum(1 for t in texts if t.startswith(needle))
        if n != 1:
            fail("%r is in the record %d times after the CLI turn" % (needle, n))
    after = texts[[i for i, t in enumerate(texts) if "zebra-marker" in t][0] + 1:]
    if not any(t.strip() for t in after):
        fail("the CLI turn's reply is not in the record after its question")
    ok("a CLI turn on the conversation, compacting, is in the record once, with its reply; "
       "nothing earlier is written twice")
    print("compacted recall e2e: all checks passed")


if __name__ == "__main__":
    main()
