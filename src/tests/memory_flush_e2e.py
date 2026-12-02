#!/usr/bin/env python3
"""What a conversation said is saved to today's note before compaction drops it.

Against the real binary, with a fake OpenAI-compatible provider whose model
is scripted, through the gateway in server-held conversations
(session_context):

  1. A turn says something worth keeping ("my cat is Biscuit, deploys go to
     the Pi in the hall"); "FILL" turns grow the history until a turn's loop
     compacts it away.
  2. Checked: just before the summariser, the model was asked the flush
     question about the turns being dropped -- the Biscuit turn among them --
     and what it answered is in today's daily note, under a heading naming
     the conversation.
  3. Compacted again with the same answer: the note has each line once.
  4. A flush the provider refuses (HTTP 500): the conversation still
     compacts, and the note gains nothing from it.
  5. compaction.memory_flush false, after a restart: compaction, no flush.
  6. The web UI's memory search (/v1/memory/search) ranks as memory_search
     does: the same line in three old notes and a different one from
     yesterday, k=2 -- yesterday's first, the old line once.

usage: memory_flush_e2e.py <pasclaw-binary>
"""
import datetime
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

LINES = ["The user's cat is named Biscuit.",
         "Deploys go to the Raspberry Pi in the hall."]
REQUESTS = []
STATE = {"flush": "ok"}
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


def kind(body):
    """'flush', 'summary' or 'turn' -- which request this is."""
    users = [text(m) for m in body.get("messages") or [] if m.get("role") == "user"]
    if not body.get("tools") and len(users) == 1:
        if "about to be summarised and dropped" in users[0]:
            return "flush"
        if "Update the running record" in users[0]:
            return "summary"
    return "turn"


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        REQUESTS.append(body)
        k = kind(body)
        if k == "flush" and STATE["flush"] == "fail":
            out = b'{"error":{"message":"flush refused","type":"server_error"}}'
            self.send_response(500)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        if k == "flush":
            content = "\n".join("- " + l for l in LINES)
        elif k == "summary":
            content = "Goal: chat. Progress: notes taken; the details are in the turns this replaces."
        else:
            content = "ok"
        out = json.dumps({"id": "x", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": "stop",
                                       "message": {"role": "assistant", "content": content}}],
                          "usage": {"prompt_tokens": 3, "completion_tokens": 3}}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def main():
    global LOG
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    prov = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=prov.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-flush-")
    LOG = os.path.join(home, "gateway.log")
    sessions = os.path.join(home, "workspace", "sessions")
    note = os.path.join(home, "workspace", "memory",
                        datetime.date.today().strftime("%Y-%m-%d") + ".md")

    def start_gateway(flush_on=True):
        gport = free_port()
        compaction = {"threshold_tokens": 10000, "recent_turns": 2, "retain_budget_tokens": 400}
        if not flush_on:
            compaction["memory_flush"] = False
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump({"providers": [{"name": "fake", "kind": "openai",
                                      "api_base": "http://127.0.0.1:%d/v1" % pport,
                                      "api_key": "sk-test", "model": "m"}],
                       "default_provider": "fake", "default_model": "m",
                       "compaction": compaction,
                       "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
        env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="")
        gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1",
                               "--no-mcp"], cwd=home, env=env,
                              stdout=open(LOG, "a"), stderr=subprocess.STDOUT)
        base = "http://127.0.0.1:%d" % gport
        for _ in range(100):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=2)
                return gw, base
            except OSError:
                time.sleep(0.1)
        fail("the gateway did not come up")

    def stop(gw):
        gw.terminate()
        try:
            gw.wait(10)
        except subprocess.TimeoutExpired:
            gw.kill()

    def turn(base, session, q):
        req = urllib.request.Request(base + "/v1/chat/completions", method="POST",
                                     data=json.dumps({"session_context": True, "stream": False,
                                                      "messages": [{"role": "user", "content": q}]}).encode(),
                                     headers={"content-type": "application/json",
                                              "X-PasClaw-Session": session})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                r.read()
        except urllib.error.HTTPError as e:
            fail("turn %r: %s %s" % (q[:20], e.code, e.read()[:300]))

    def compact_away(base, session, marker):
        """Turns until the live session file no longer has marker; the
        requests those turns made."""
        n0 = len(REQUESTS)
        live = os.path.join(sessions, session + ".json")
        filler = "lorem ipsum dolor sit amet " * 90
        for i in range(10):
            turn(base, session, "FILL %d %s" % (i, filler))
            if os.path.exists(live) and marker not in open(live, errors="replace").read():
                return REQUESTS[n0:]
        fail("conversation %s was never compacted past %r" % (session, marker))

    def note_text():
        return open(note, errors="replace").read() if os.path.exists(note) else ""

    gw, base = start_gateway()
    try:
        # ---- the flush, then the summary; the lines in today's note ----
        turn(base, "flush-e2e", "REMEMBER my cat is Biscuit, and deploys go to the Pi in the hall.")
        made = compact_away(base, "flush-e2e", "Biscuit")
        kinds = [kind(b) for b in made]
        if "flush" not in kinds:
            fail("compaction made no flush request: %s" % kinds)
        fi, si = kinds.index("flush"), kinds.index("summary") if "summary" in kinds else -1
        if si < fi:
            fail("the flush should come right before the summary: %s" % kinds)
        if "Biscuit" not in text(made[fi]["messages"][-1]):
            fail("the flush was not shown the turn being dropped")
        t = note_text()
        if not all(l in t for l in LINES) or "conversation flush-e2e" not in t:
            fail("today's note lacks the flushed lines: %r" % t[-600:])
        ok("before the summary the model was asked what to keep, and the answer is in "
           "today's note under the conversation")

        # ---- compacted again, the same answer: nothing twice ----
        turn(base, "flush-e2e", "REMEMBER-2 a second stretch to compact.")
        made = compact_away(base, "flush-e2e", "REMEMBER-2")
        if "flush" not in [kind(b) for b in made]:
            fail("the second compaction made no flush request")
        t = note_text()
        if any(t.count(l) != 1 for l in LINES):
            fail("a line was saved twice: %r" % t[-800:])
        ok("a second compaction with the same answer adds nothing to the note")

        # ---- a refused flush: compaction goes on ----
        STATE["flush"] = "fail"
        before = note_text()
        turn(base, "flush-fail", "REMEMBER-3 the boiler code is 4417.")
        made = compact_away(base, "flush-fail", "REMEMBER-3")
        kinds = [kind(b) for b in made]
        if "flush" not in kinds or "summary" not in kinds:
            fail("expected a refused flush and a summary: %s" % kinds)
        if note_text() != before:
            fail("a refused flush changed the note")
        ok("a flush the provider refused: the conversation still compacted, the note is unchanged")
    finally:
        stop(gw)

    # ---- compaction.memory_flush false ----
    STATE["flush"] = "ok"
    gw, base = start_gateway(flush_on=False)
    try:
        turn(base, "flush-off", "REMEMBER-4 the off switch.")
        made = compact_away(base, "flush-off", "REMEMBER-4")
        kinds = [kind(b) for b in made]
        if "flush" in kinds or "summary" not in kinds:
            fail("with memory_flush false expected a summary and no flush: %s" % kinds)
        ok("compaction.memory_flush false: compaction, no flush")

        # ---- /v1/memory/search: recency and duplicates ----
        mem = os.path.dirname(note)
        today = datetime.date.today()
        old = [(today - datetime.timedelta(days=100 - i)).strftime("%Y-%m-%d") + ".md" for i in range(3)]
        for name in old:
            with open(os.path.join(mem, name), "w") as f:
                f.write("- The staging server is called kestrel and runs Debian.\n")
        recent = (today - datetime.timedelta(days=1)).strftime("%Y-%m-%d") + ".md"
        with open(os.path.join(mem, recent), "w") as f:
            f.write("- kestrel was rebooted after the kernel upgrade.\n")
        hits = json.loads(urllib.request.urlopen(base + "/v1/memory/search?k=2&q=kestrel",
                                                 timeout=30).read())["hits"]
        names = [os.path.basename(h["path"]) for h in hits]
        if not names or names[0] != recent or sum(n in old for n in names) != 1:
            fail("/v1/memory/search ordering: %s (want %s first, one of %s)" % (names, recent, old))
        ok("/v1/memory/search: yesterday's note first, the old line once")
    finally:
        stop(gw)
        prov.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("memory_flush_e2e: OK")


if __name__ == "__main__":
    main()
