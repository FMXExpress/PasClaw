#!/usr/bin/env python3
"""Repeat reads, the read-streak note and protected_paths, end to end.

A long build turn read the same files again and again: write_file's
content was elided from the history at once with a note to read the file
back, and every edit replaced the earlier reads of the file with a stub --
rewriting messages the provider had cached. It also read for most of its
first thirty steps before writing anything, and once changed an earlier
phase's test to fit its own change.

Against the real `pasclaw agent` with a fake OpenAI-compatible provider
this script runs. The fake asks for a fixed list of tool calls, one per
request, and keeps every request; the checks read the tool results the
model would have seen there:

  - reading back a file it just wrote gets a short note, not the text, and
    the request still carries the whole content of the write;
  - a range of a file it read whole earlier gets the note; after an edit
    changes the file, a read gets the text again;
  - a read made before an edit is still whole in every later request of
    the turn (nothing the provider cached is rewritten), and stubbed in the
    saved session;
  - "force":true gets the text;
  - write_file to a sandbox.protected_paths file is refused with the
    operator's message, and the file is unchanged;
  - after read_streak_nudge read-only calls in a row (reading shell
    commands included) one note is added, once;
  - repeat_read_skip false and read_streak_nudge 0 switch both off.

usage: readtrack_e2e.py <pasclaw-binary>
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

LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- agent output (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


BIG = "".join("<?php // line %d of the app file\n" % i for i in range(1, 121))
PLAN = [
    ("read_file", {"path": "notes.txt"}),                                     # 0
    ("write_file", {"path": "app.php", "content": BIG}),                      # 1
    ("read_file", {"path": "app.php"}),                                       # 2 own write
    ("read_file", {"path": "notes.txt", "start_line": 3, "end_line": 9}),     # 3 inside 0
    ("read_file", {"path": "notes.txt", "start_line": 3, "end_line": 9,
                   "force": True}),                                           # 4 force
    ("edit_file", {"path": "notes.txt", "old_text": "note 5\n",
                   "new_text": "NOTE 5\n"}),                                  # 5
    ("read_file", {"path": "notes.txt", "start_line": 1, "end_line": 15}),    # 6 changed
    ("write_file", {"path": "tests/p1_test.php", "content": "weakened"}),     # 7 protected
    ("read_file", {"path": "notes.txt", "start_line": 20, "end_line": 21}),   # 8  streak 1
    ("list_dir", {"path": "."}),                                              # 9  2
    ("grep_files", {"pattern": "line 7 ", "path": "app.php"}),                # 10 3
    ("shell_exec", {"command": "sed -n 1,3p app.php | head -2"}),             # 11 4
    ("read_file", {"path": "notes.txt", "start_line": 22, "end_line": 23}),   # 12 5 -> note at K=5
    ("read_file", {"path": "notes.txt", "start_line": 24, "end_line": 25}),   # 13 6
    ("read_file", {"path": "notes.txt", "start_line": 26, "end_line": 27}),   # 14 7
    ("read_file", {"path": "notes.txt", "start_line": 28, "end_line": 29}),   # 15 8
    ("read_file", {"path": "notes.txt", "start_line": 30, "end_line": 31}),   # 16 9
    ("read_file", {"path": "notes.txt", "start_line": 32, "end_line": 33}),   # 17 10
]


class Provider(http.server.BaseHTTPRequestHandler):
    seen = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with Provider.lock:
            Provider.seen.append(body)
        step = sum(1 for m in body.get("messages", [])
                   if m.get("role") == "assistant" and m.get("tool_calls"))
        if step < len(PLAN) and body.get("tool_choice") != "none":
            name, args = PLAN[step]
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call%d" % step, "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)}}]}
            fin = "tool_calls"
        else:
            msg, fin = {"role": "assistant", "content": "done"}, "stop"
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


def result(req, step):
    for m in req.get("messages", []):
        if m.get("role") == "tool" and m.get("tool_call_id") == "call%d" % step:
            c = m.get("content")
            if isinstance(c, list):
                c = "".join(p.get("text", "") for p in c if isinstance(p, dict))
            return c or ""
    return None


def args_in(req, step):
    for m in req.get("messages", []):
        for tc in m.get("tool_calls") or []:
            if tc.get("id") == "call%d" % step:
                return tc["function"]["arguments"]
    return None


def last_with(step):
    """The first request that carries the result of PLAN[step]."""
    for req in Provider.seen:
        if result(req, step) is not None:
            return req
    fail("no request carried the result of step %d" % step)


def run_agent(binary, pport, extra):
    global LOG
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-readtrack-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(os.path.join(ws, "tests"))
    with open(os.path.join(ws, "notes.txt"), "w") as f:
        f.write("".join("note %d\n" % i for i in range(1, 41)))
    with open(os.path.join(ws, "tests", "p1_test.php"), "w") as f:
        f.write("<?php // the phase 1 test\n")
    cfg = {
        "providers": [{"name": "fake", "kind": "openai",
                       "api_base": "http://127.0.0.1:%d/v1" % pport,
                       "api_key": "sk-test", "model": "m"}],
        "default_provider": "fake", "default_model": "m",
        "sandbox": {"workspace": ws, "protected_paths": ["tests/p1_test.php"]},
        "max_iterations": 40,
        "read_streak_nudge": 5,
    }
    cfg.update(extra)
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "agent.out")
    with open(LOG, "w") as log:
        r = subprocess.run([binary, "agent", "--no-color", "--session", "rt",
                            "-m", "build the app and its tests"],
                           env=dict(os.environ, PASCLAW_HOME=home), cwd=ws,
                           stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                           timeout=300)
    return home, ws, r.returncode


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.realpath(sys.argv[1])
    pport = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    homes = []
    try:
        print("on (read_streak_nudge 5)")
        home, ws, code = run_agent(binary, pport, {})
        homes.append(home)
        if code != 0:
            fail("pasclaw agent exited %d" % code)
        if len(Provider.seen) < len(PLAN) + 1:
            fail("only %d provider calls for %d steps" % (len(Provider.seen), len(PLAN)))

        r = last_with(2)
        if "unchanged since you wrote it" not in result(r, 2):
            fail("reading back its own write: %r" % result(r, 2)[:200])
        a = args_in(r, 1)
        if "line 120 of the app file" not in a or "<elided" in a:
            fail("the request after the write no longer carries its content: %r" % a[:200])
        ok("a read of the file it just wrote gets the note; the write's content is still in the request")

        r = last_with(3)
        if "unchanged since your read" not in result(r, 3):
            fail("a range of a file read whole earlier: %r" % result(r, 3)[:200])
        ok("a range of a file read whole earlier gets the note")
        if "note 9" not in result(last_with(4), 4):
            fail('"force":true: %r' % result(last_with(4), 4)[:200])
        ok('"force":true gets the text')
        if "NOTE 5" not in result(last_with(6), 6):
            fail("after the edit: %r" % result(last_with(6), 6)[:200])
        ok("after an edit changed the file, a read past its snippet gets the text")

        late = last_with(len(PLAN) - 1)
        if "note 40" not in (result(late, 0) or ""):
            fail("the read made before the edit was rewritten mid-turn: %r" % (result(late, 0) or "")[:200])
        ok("the read made before the edit is still whole in the turn's last request")

        res7 = result(last_with(7), 7)
        if "protected by the operator" not in res7:
            fail("write to a protected file: %r" % res7[:300])
        with open(os.path.join(ws, "tests", "p1_test.php")) as f:
            if "phase 1 test" not in f.read():
                fail("the protected file changed")
        ok("write_file to a protected path is refused and the file is unchanged")

        notes = [s for s in range(len(PLAN))
                 if "read-only calls in a row" in (result(late, s) or "")]
        if notes != [12]:
            fail("read-streak notes on steps %r, expected [12]" % notes)
        ok("one read-streak note, on the 5th read-only call in a row (reading shell command counted)")

        with open(os.path.join(home, "workspace", "sessions", "rt.json")) as f:
            saved = json.load(f)
        stub = [m for m in saved["messages"]
                if m.get("role") == "tool" and m.get("tool_call_id") == "call0"]
        if not stub or "superseded read_file" not in stub[0].get("content", ""):
            fail("the saved session does not stub the read the edit made stale: %r" % stub[:1])
        big = [tc for m in saved["messages"] for tc in (m.get("tool_calls") or [])
               if tc.get("id") == "call1"]
        if not big or "<elided" not in big[0]["function"]["arguments"]:
            fail("the saved session keeps the big write whole")
        ok("the saved session stubs the stale read and elides the big write")

        print("off (repeat_read_skip false, read_streak_nudge 0)")
        Provider.seen.clear()
        home, ws, code = run_agent(binary, pport, {"repeat_read_skip": False,
                                                    "read_streak_nudge": 0})
        homes.append(home)
        if code != 0:
            fail("pasclaw agent exited %d" % code)
        late = last_with(len(PLAN) - 1)
        if "line 7 of the app file" not in (result(late, 2) or ""):
            fail("repeat_read_skip false: %r" % (result(late, 2) or "")[:200])
        if any("read-only calls in a row" in (result(late, s) or "") for s in range(len(PLAN))):
            fail("read_streak_nudge 0 still added a note")
        ok("both switched off: the text every time, no note")
        print("PASS")
    finally:
        srv.shutdown()
        for h in homes:
            shutil.rmtree(h, ignore_errors=True)


if __name__ == "__main__":
    main()
