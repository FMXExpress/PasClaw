#!/usr/bin/env python3
"""POST /v1/suggest: a guess at the user's next message, against the real binary.

A scratch gateway with an OpenAI-compatible fake provider this script runs.
The fake answers a chat turn with a reply (and, in "cached" mode, reports
cache reads), and answers a suggestion request -- one that carries the
suggestion marker -- with whatever the test set. Checked:

  - no session, and a session that does not end in an assistant reply
    (the provider refused the turn), are skipped with their reasons and
    make no model call;
  - after two turns with no cache reads, "auto" is "recent": the fake gets
    the short instruction as the system prompt, one message with the
    user's earlier prompts and the last reply -- not the earlier reply, no
    tools -- thinking off, max_tokens 60; what it answered comes back
    cleaned (first line, quotes and a leading "User:" gone);
  - after a turn that read from the cache, "auto" is "session": the
    turn's own system prompt and tools, every stored message and the ask
    after them; an explicit "recent" still wins, and once the history is
    over prompt_suggestions.max_session_tokens (a live config change) it is
    "recent" again;
  - an answer that is only punctuation, or a tool call, is "model gave
    nothing";
  - a new turn on the session while a guess is being made: the guess
    answers "superseded", and the turn does not wait for it;
  - feedback counts in /v1/stats' prompt_suggestions (requested, made,
    accepted, per context); a second feedback for the same guess is not
    counted; /v1/stats/reset clears them;
  - prompt_suggestions.enabled false (saved live) answers "disabled";
  - on a relay gateway with no worker: "auto" and even "session" are
    "recent", and the guess gives up after 20 s ("timeout"), far under
    relay_wait_timeout_ms.

usage: suggest_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

GW_PORT, FAKE_PORT, RELAY_PORT = 18760, 18761, 18762
MARK = "[next-prompt suggestion request: not part of the conversation]"
EARLY = "EARLY-REPLY-7d1f the first answer"
LOGS = []


def fail(msg):
    print("FAIL: " + msg)
    for path in LOGS:
        if os.path.exists(path):
            with open(path, errors="replace") as f:
                print("---- %s (tail) ----\n%s" % (os.path.basename(path),
                                                 "".join(f.readlines()[-30:])))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


class Fake(http.server.BaseHTTPRequestHandler):
    lock = threading.Lock()
    suggest_reqs = []
    turn_reqs = []
    mode = "plain"          # plain | cached | refuse
    suggestion = '"User: run the tests again"\nand a second line'
    suggest_tool = False
    suggest_delay = 0.0
    turns = 0

    def send(self, status, body):
        out = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        self.send(200, {"object": "list", "data": [{"id": "m1", "object": "model"}]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages", [])
        last = msgs[-1].get("content") if msgs else ""
        if isinstance(last, list):
            last = " ".join(p.get("text", "") for p in last if isinstance(p, dict))
        if MARK in str(last):
            with Fake.lock:
                Fake.suggest_reqs.append(body)
            if Fake.suggest_delay:
                time.sleep(Fake.suggest_delay)
            msg = {"role": "assistant", "content": Fake.suggestion}
            if Fake.suggest_tool:
                msg = {"role": "assistant", "content": None, "tool_calls": [
                    {"id": "c1", "type": "function",
                     "function": {"name": "read_file", "arguments": "{\"path\":\"a\"}"}}]}
            self.send(200, {"id": "s", "object": "chat.completion", "model": "m1",
                            "choices": [{"index": 0, "finish_reason": "stop", "message": msg}],
                            "usage": {"prompt_tokens": 5, "completion_tokens": 3}})
            return
        with Fake.lock:
            Fake.turn_reqs.append(body)
            Fake.turns += 1
            n = Fake.turns
        if Fake.mode == "refuse":
            self.send(401, {"error": {"message": "Incorrect API key provided",
                                      "type": "invalid_request_error"}})
            return
        usage = {"prompt_tokens": 40, "completion_tokens": 6}
        if Fake.mode == "edit" and msgs and msgs[-1].get("role") != "tool":
            # the turn edits a file first: the working state changes after it
            usage["prompt_tokens_details"] = {"cached_tokens": 30}
            self.send(200, {"id": "e%d" % n, "object": "chat.completion", "model": "m1",
                            "choices": [{"index": 0, "finish_reason": "tool_calls",
                                         "message": {"role": "assistant", "content": None,
                                                     "tool_calls": [{"id": "w%d" % n, "type": "function",
                                                                     "function": {"name": "write_file",
                                                                                  "arguments": json.dumps({"path": "edited.txt", "content": "changed by the turn\n"})}}]}}],
                            "usage": usage})
            return
        if Fake.mode in ("cached", "edit"):
            usage["prompt_tokens_details"] = {"cached_tokens": 30}
        reply = EARLY if "First question" in str(last) else \
            "Reply number %d: the build is green." % n
        self.send(200, {"id": "c%d" % n, "object": "chat.completion", "model": "m1",
                        "choices": [{"index": 0, "finish_reason": "stop",
                                     "message": {"role": "assistant", "content": reply}}],
                        "usage": usage})

    def log_message(self, *a):
        pass


def call(base, method, path, body=None, headers=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    h = {"content-type": "application/json"}
    h.update(headers or {})
    req = urllib.request.Request(base + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


class Gateway:
    def __init__(self, binary, port, cfg, name):
        self.home = tempfile.mkdtemp(prefix="pasclaw-suggest-e2e-")
        os.makedirs(os.path.join(self.home, "ws"))
        cfg = dict(cfg)
        cfg.update({"sandbox": {"workspace": os.path.join(self.home, "ws")},
                    "gateway": {"port": port, "bind_addr": "127.0.0.1"},
                    "onboarding": {"done_at": "2026-12-01T09:00:00Z", "by": "cli"}})
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        self.log_path = os.path.join(self.home, name + ".log")
        LOGS.append(self.log_path)
        self.log = open(self.log_path, "w")
        self.base = "http://127.0.0.1:%d" % port
        env = dict(os.environ, PASCLAW_HOME=self.home, PASCLAW_PROFILE="")
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr",
                                      "127.0.0.1", "--no-mcp"],
                                     env=env, cwd=self.home, stdin=subprocess.DEVNULL,
                                     stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(100):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.1)
        fail("the gateway on port %d did not come up" % port)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.log.close()

    def req(self, method, path, body=None, session=None, timeout=60):
        h = {"X-PasClaw-Session": session} if session else {}
        return call(self.base, method, path, body, h, timeout)

    def turn(self, sid, history):
        st, j = self.req("POST", "/v1/chat/completions", {"messages": history}, sid)
        if st != 200:
            fail("the turn answered HTTP %d: %r" % (st, j))
        return j["choices"][0]["message"]["content"]

    def suggest(self, body, session=None, timeout=60):
        st, j = self.req("POST", "/v1/suggest", body, session, timeout)
        if st != 200:
            fail("/v1/suggest answered HTTP %d: %r" % (st, j))
        return j

    def set_suggestions(self, obj):
        st, cfg = self.req("GET", "/v1/config?source=file")
        cfg["prompt_suggestions"] = obj
        st, j = self.req("PUT", "/v1/config", cfg)
        if st != 200:
            fail("PUT /v1/config answered %d: %r" % (st, j))


def expect_skip(j, reason, what):
    if j.get("suggestion") != "" or j.get("skipped") != reason:
        fail("%s: want skipped %r, got %r" % (what, reason, j))
    for k in ("suggestion", "context", "messages"):
        if k not in j:
            fail("%s: the answer has no %r: %r" % (what, k, j))


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "build/pasclaw")
    fake = http.server.ThreadingHTTPServer(("127.0.0.1", FAKE_PORT), Fake)
    threading.Thread(target=fake.serve_forever, daemon=True).start()
    gw = relay = None
    try:
        gw = Gateway(binary, GW_PORT, {
            "providers": [{"name": "fake", "kind": "openai",
                           "api_base": "http://127.0.0.1:%d/v1" % FAKE_PORT,
                           "api_key": "sk-test", "model": "m1"}],
            "default_provider": "fake", "default_model": "m1"}, "gateway")

        # ---- nothing to guess after ----
        expect_skip(gw.suggest({}), "no session", "no session")
        expect_skip(gw.suggest({"session": "never-made"}), "no session", "an unknown session")
        Fake.mode = "refuse"
        st, _ = gw.req("POST", "/v1/chat/completions",
                       {"messages": [{"role": "user", "content": "hello?"}]}, "refused")
        j = gw.suggest({"session": "refused"})
        expect_skip(j, "last message not an assistant reply", "a refused turn")
        if Fake.suggest_reqs:
            fail("a skipped suggestion called the model")
        st, j = gw.req("POST", "/v1/suggest", {"session": "x", "context": "everything"})
        if st != 400:
            fail("an unknown context should be a 400, got %d" % st)
        ok("no session, an unknown one and a turn the provider refused are skipped, "
           "with no model call; an unknown context is a 400")

        # ---- recent: the last reply and the prompts, not the session ----
        Fake.mode = "plain"
        sid = "chat-1"
        h = [{"role": "user", "content": "First question about the build"}]
        a1 = gw.turn(sid, h)
        h += [{"role": "assistant", "content": a1},
              {"role": "user", "content": "now run the linter please"}]
        a2 = gw.turn(sid, h)
        j = gw.suggest({"session": sid})
        if j.get("suggestion") != "run the tests again" or j.get("context") != "recent":
            fail("want the cleaned guess from recent context, got %r" % j)
        if j.get("messages") != 4:
            fail("messages should count the 4 stored messages: %r" % j)
        if "skipped" in j:
            fail("a made suggestion carries no skipped: %r" % j)
        rq = Fake.suggest_reqs[-1]
        sysmsg = [m for m in rq["messages"] if m.get("role") == "system"]
        rest = [m for m in rq["messages"] if m.get("role") != "system"]
        if len(rest) != 1:
            fail("recent context should send one message, sent %d" % len(rest))
        text = rest[0]["content"]
        if not sysmsg or not sysmsg[0]["content"].startswith("Predict the user's next message"):
            fail("recent context's system prompt is the instruction: %r" % sysmsg)
        if "First question about the build" not in text or "now run the linter please" not in text:
            fail("the user's prompts are missing: %r" % text)
        if a2 not in text:
            fail("the last reply is missing: %r" % text)
        if EARLY in text:
            fail("recent context sent the earlier reply, i.e. more than it should")
        if rq.get("tools"):
            fail("recent context sent tools")
        if rq.get("max_tokens") != 60 and rq.get("max_completion_tokens") != 60:
            fail("max tokens should be 60: %r" % {k: rq.get(k) for k in ("max_tokens", "max_completion_tokens")})
        ok("after uncached turns auto is recent: instruction, prompts and the last reply only, "
           "no tools, 60 tokens; the answer cleaned to %r" % j["suggestion"])

        # ---- session: the turn's own request ----
        Fake.mode = "cached"
        h += [{"role": "assistant", "content": a2},
              {"role": "user", "content": "and the unit tests"}]
        a3 = gw.turn(sid, h)
        turn_req = Fake.turn_reqs[-1]
        n0 = len(Fake.suggest_reqs)
        j = gw.suggest({"session": sid})
        if j.get("context") != "session" or j.get("suggestion") != "run the tests again":
            fail("after a cached turn auto should be session: %r" % j)
        rq = Fake.suggest_reqs[n0]
        if not rq.get("tools"):
            fail("session context should send the turn's tools")
        names = lambda r: sorted(t["function"]["name"] for t in r.get("tools", []))
        if names(rq) != names(turn_req):
            fail("session context's tools differ from the turn's")
        tsys = [m["content"] for m in turn_req["messages"] if m["role"] == "system"]
        ssys = [m["content"] for m in rq["messages"] if m["role"] == "system"]
        if not ssys or ssys != tsys:
            fail("session context should send the turn's system prompt")
        # Codex review on #826: a turn that edits a file changes the working
        # state the prompt is composed from; the guess must still send the
        # prompt the turn itself was sent, or the cache misses from byte one.
        Fake.mode = "edit"
        he = h + [{"role": "assistant", "content": a3},
                  {"role": "user", "content": "now write the notes file"}]
        ne = len(Fake.turn_reqs)
        gw.turn(sid, he)
        edit_first = Fake.turn_reqs[ne]
        if not any(m.get("role") == "tool" for m in Fake.turn_reqs[-1]["messages"]):
            fail("the edit turn should have run its write_file call")
        n1 = len(Fake.suggest_reqs)
        je = gw.suggest({"session": sid})
        if je.get("context") != "session":
            fail("after the cached edit turn auto should be session: %r" % je)
        esys = [m["content"] for m in edit_first["messages"] if m["role"] == "system"]
        gsys = [m["content"] for m in Fake.suggest_reqs[n1]["messages"] if m["role"] == "system"]
        if not gsys or gsys != esys:
            fail("after a turn that edited a file the guess must send that turn's own "
                 "system prompt (cache prefix), not one composed again")
        ok("after a turn that edited a file, the guess still sends the turn's own system prompt")
        Fake.mode = "cached"

        body = [m for m in rq["messages"] if m["role"] != "system"]
        if len(body) != j["messages"] + 1:
            fail("session context sends the %d stored messages and the ask, sent %d"
                 % (j["messages"], len(body)))
        if EARLY not in json.dumps(body) or MARK not in body[-1]["content"]:
            fail("session context should send the whole history, then the ask")
        ok("after a cached turn auto is session: the turn's system prompt, tools and all "
           "%d messages, then the ask" % j["messages"])
        n0 = len(Fake.suggest_reqs)
        j = gw.suggest({"session": sid, "context": "recent"})
        if j.get("context") != "recent" or len([m for m in Fake.suggest_reqs[n0]["messages"]
                                                 if m["role"] != "system"]) != 1:
            fail("an explicit recent should win: %r" % j)
        gw.set_suggestions({"max_session_tokens": 10})
        j = gw.suggest({"session": sid})
        if j.get("context") != "recent":
            fail("over max_session_tokens auto should be recent: %r" % j)
        gw.set_suggestions({})
        ok("an explicit recent wins, and over max_session_tokens (saved live) auto is recent")

        # ---- nothing worth showing ----
        Fake.suggestion = '"..."'
        expect_skip(gw.suggest({"session": sid}), "model gave nothing", "a punctuation answer")
        Fake.suggestion = "run the tests again"
        Fake.suggest_tool = True
        expect_skip(gw.suggest({"session": sid}), "model gave nothing", "a tool call")
        Fake.suggest_tool = False
        ok("an answer that is only punctuation, or a tool call, is no suggestion")

        # ---- a new turn wins ----
        Fake.suggest_delay = 4.0
        out = {}
        th = threading.Thread(target=lambda: out.update(gw.suggest({"session": sid})))
        th.start()
        time.sleep(1.0)
        h += [{"role": "assistant", "content": a3},
              {"role": "user", "content": "ship it"}]
        t0 = time.time()
        a4 = gw.turn(sid, h)
        took = time.time() - t0
        th.join(15)
        Fake.suggest_delay = 0.0
        if took > 2.5:
            fail("the new turn waited for the guess (%.1f s)" % took)
        expect_skip(out, "superseded", "a guess overtaken by a turn")
        ok("a turn during a guess runs at once (%.2f s) and the guess answers superseded" % took)

        # ---- feedback and stats ----
        st, j0 = gw.req("POST", "/v1/stats/reset")
        st, s = gw.req("GET", "/v1/stats")
        ps = s.get("prompt_suggestions")
        if not ps or ps.get("requested") != 0:
            fail("/v1/stats/reset should clear prompt_suggestions: %r" % ps)
        j = gw.suggest({"session": sid})                       # session context (cached)
        st, fb = gw.req("POST", "/v1/suggest/feedback", {"session": sid, "accepted": True})
        st2, fb2 = gw.req("POST", "/v1/suggest/feedback", {"session": sid, "accepted": True})
        if fb != {"ok": True, "counted": True} or fb2 != {"ok": True, "counted": False}:
            fail("feedback: %r then %r" % (fb, fb2))
        gw.suggest({"session": sid, "context": "recent"})
        gw.req("POST", "/v1/suggest/feedback", {"session": sid, "accepted": False})
        Fake.suggestion = "..."
        gw.suggest({"session": sid, "context": "recent"})      # requested, not made
        Fake.suggestion = "run the tests again"
        st, s = gw.req("GET", "/v1/stats")
        ps = s["prompt_suggestions"]
        want = {"requested": 3, "made": 2, "accepted": 1, "ignored": 1}
        got = {k: ps.get(k) for k in want}
        if got != want:
            fail("prompt_suggestions totals: want %r, got %r" % (want, ps))
        bc = ps.get("by_context", {})
        if bc.get("session", {}).get("accepted") != 1 or bc.get("recent", {}).get("requested") != 2 \
                or bc.get("recent", {}).get("made") != 1 or bc.get("recent", {}).get("ignored") != 1:
            fail("prompt_suggestions by_context: %r" % bc)
        if "sessions" not in s or "input_tokens" not in s:
            fail("/v1/stats lost its other keys: %r" % list(s))
        ok("feedback counts once; /v1/stats prompt_suggestions %r, per context too" % got)

        # ---- disabled ----
        gw.set_suggestions({"enabled": False})
        n0 = len(Fake.suggest_reqs)
        expect_skip(gw.suggest({"session": sid}), "disabled", "disabled in config")
        if len(Fake.suggest_reqs) != n0:
            fail("a disabled suggestion called the model")
        gw.set_suggestions({})
        ok("prompt_suggestions.enabled false (saved live) answers disabled")
        gw.stop()
        gw = None

        # ---- the relay: recent only, 20 s at most ----
        relay = Gateway(binary, RELAY_PORT, {
            "providers": [{"name": "relay", "kind": "relay", "api_base": "", "api_key": "",
                           "model": "m1"}],
            "default_provider": "relay", "default_model": "m1",
            "relay_wait_timeout_ms": 120000}, "relay")
        st, _ = relay.req("PUT", "/v1/sessions/r1", {"messages": [
            {"role": "user", "content": "hi there"},
            {"role": "assistant", "content": "Hello. What shall we build?"}]})
        if st != 200:
            fail("seeding the relay session answered %d" % st)
        t0 = time.time()
        j = relay.suggest({"session": "r1", "context": "session"}, timeout=90)
        took = time.time() - t0
        if j.get("context") != "recent":
            fail("the relay never gets session context: %r" % j)
        expect_skip(j, "timeout", "a relay guess with no worker")
        if not (18 <= took <= 40):
            fail("a relay guess should give up after 20 s, took %.1f s" % took)
        ok("on the relay session is recent, and with no worker the guess gives up in %.1f s "
           "(timeout), not relay_wait_timeout_ms" % took)
    finally:
        for g in (gw, relay):
            if g is not None:
                g.stop()
        fake.shutdown()
    for g in LOGS:
        shutil.rmtree(os.path.dirname(g), ignore_errors=True)
    print("suggest_e2e: all checks passed")


if __name__ == "__main__":
    main()
