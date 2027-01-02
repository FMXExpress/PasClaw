#!/usr/bin/env python3
"""Guided runs end to end: the real gateway and `pasclaw agent`, a fake model.

A fake OpenAI-compatible provider (a port in 18780-18789) plays a cheap
model that writes a file, makes an edit whose old_text is not in the file,
and says "done" without running anything. With `"profile": "guided"`:

  - a rule fires on a scripted failing tool result: the edit_file error
    comes back to the model with the guide's note and the closest lines of
    the file, numbered;
  - the finish gate sends the model back once, because no test ran after
    the edit; the model runs the visible test and says done again;
  - the self-review runs as a fresh request -- the system prompt with the
    verdict format and one user message holding only the brief and the
    diff, no tools, no history, the same model -- and answers "fail";
  - the issues come back to the main conversation as exactly one repair
    turn; the model fixes the file; the turn ends (no second review);
  - /v1/chat's reply and /v1/stats carry the rule firing, the gate and the
    review (with its tokens).

The guided runs set "guide": {"enabled": true} on top of the profile, as
the profile alone is "enabled": "auto" and the fake is a hosted provider.
The gateway's turn lands in <workspace>/guide/turns.jsonl.

Then the same through `pasclaw agent -q -m` (local loop): the guide's
stats line on stderr. The profile alone on an ollama provider pointed at
the fake: guided. The profile alone on the hosted one: none of it, and the
log says why. And stock (no profile): none of it happens.

usage: guide_e2e.py <pasclaw-binary>
"""
import glob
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
import urllib.request

BRIEF = ("Write calc.py with divide(a, b) returning a / b. It must raise "
         "ValueError when b is zero. test_calc.py is the visible test.")
BUGGY = "def divide(a, b):\n    return a / b\n"
FIXED = ("def divide(a, b):\n    if b == 0:\n        raise ValueError('b is zero')\n"
         "    return a / b\n")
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


def port_in_range():
    for p in range(18780, 18790):
        s = socket.socket()
        try:
            s.bind(("127.0.0.1", p))
            s.close()
            return p
        except OSError:
            s.close()
    fail("no free port in 18780-18789")


def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        c = "".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


def call(cid, name, args):
    return {"role": "assistant", "content": None, "tool_calls": [{
        "id": cid, "type": "function",
        "function": {"name": name, "arguments": json.dumps(args)}}]}


class Fake(http.server.BaseHTTPRequestHandler):
    main = []      # requests with tools
    reviews = []   # the self-review requests
    other = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages", [])
        system = " ".join(text_of(m) for m in msgs if m.get("role") == "system")
        usage = {"prompt_tokens": 100, "completion_tokens": 10}
        if not body.get("tools") and "VERDICT" in system:
            with Fake.lock:
                Fake.reviews.append(body)
            msg = {"role": "assistant", "content":
                   "VERDICT: fail\n- calc.py: divide(1, 0) raises ZeroDivisionError, "
                   "not ValueError (the brief asks: raise ValueError when b is zero)"}
            usage = {"prompt_tokens": 321, "completion_tokens": 45}
            fin = "stop"
        elif not body.get("tools"):
            with Fake.lock:
                Fake.other.append(body)
            msg, fin = {"role": "assistant", "content": "ok"}, "stop"
        else:
            with Fake.lock:
                Fake.main.append(body)
            last = msgs[-1] if msgs else {}
            lt = text_of(last)
            fin = "tool_calls"
            if last.get("role") == "tool":
                cid = last.get("tool_call_id", "")
                if cid == "w1":
                    msg = call("e1", "edit_file", {"path": "calc.py",
                               "old_text": "def divide(x, y):\n    return x / y",
                               "new_text": "def divide(x, y):\n    return x // y"})
                else:
                    msg, fin = {"role": "assistant", "content": "done"}, "stop"
            elif "no test or build command has passed" in lt:
                msg = call("t1", "shell_exec", {"command": "python3 test_calc.py"})
            elif "A fresh review" in lt:
                msg = call("w2", "write_file", {"path": "calc.py", "content": FIXED})
            else:
                msg = call("w1", "write_file", {"path": "calc.py", "content": BUGGY})
        out = json.dumps({"id": "c", "object": "chat.completion", "model": body.get("model", "m"),
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": usage}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def reset():
    Fake.main.clear()
    Fake.reviews.clear()
    Fake.other.clear()


def make_home(pport, profile, guide=None, kind="openai"):
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-guide-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "test_calc.py"), "w") as f:
        f.write("from calc import divide\nassert divide(6, 3) == 2\nprint('ok')\n")
    cfg = {
        "providers": [{"name": "fake", "kind": kind,
                       "api_base": ("http://127.0.0.1:%d" if kind == "ollama"
                                    else "http://127.0.0.1:%d/v1") % pport,
                       "api_key": "sk-test", "model": "cheap-model"}],
        "default_provider": "fake", "default_model": "cheap-model",
        "sandbox": {"workspace": ws},
        "max_iterations": 30,
        "self_improving_skills": {"distiller": {"enabled": False}},
    }
    if profile:
        cfg["profile"] = profile
    if guide is not None:
        cfg["guide"] = guide
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    return home, ws


def tool_result(req, cid):
    for m in req.get("messages", []):
        if m.get("role") == "tool" and m.get("tool_call_id") == cid:
            return text_of(m)
    return None


def check_guided_flow(ws):
    # the rule on the failing edit_file result
    after_e1 = [r for r in Fake.main if tool_result(r, "e1") is not None]
    if not after_e1:
        fail("no request carried the edit_file result")
    res = tool_result(after_e1[0], "e1")
    if "[guide] old_text was not found in calc.py" not in res:
        fail("the edit_file failure has no guide note: %r" % res[:600])
    if "    1: def divide(a, b):" not in res:
        fail("the note does not show the closest lines, numbered: %r" % res[:600])
    ok("rule edit-mismatch fired on the failing edit_file result, with the closest lines")

    gate = [r for r in Fake.main
            if "no test or build command has passed" in text_of(r["messages"][-1])]
    if len(gate) != 1:
        fail("expected one gate nudge, the model saw %d" % len(gate))
    ok("the finish gate sent the model back once (no test after the edit)")

    if len(Fake.reviews) != 1:
        fail("expected one self-review request, got %d" % len(Fake.reviews))
    rv = Fake.reviews[0]
    roles = [m.get("role") for m in rv["messages"]]
    if roles != ["system", "user"]:
        fail("the review is not a fresh conversation: roles %r" % roles)
    if rv.get("tools"):
        fail("the review was offered tools")
    if rv.get("model") != Fake.main[0].get("model"):
        fail("the review used another model: %r vs %r" % (rv.get("model"), Fake.main[0].get("model")))
    user = text_of(rv["messages"][1])
    for want in ("## Brief", "raise ValueError when b is zero", "## Diff", "+def divide(a, b):"):
        if want not in user:
            fail("the review message lacks %r:\n%s" % (want, user[:1500]))
    for bad in ("exit=", "[guide]", "done"):
        if bad in user:
            fail("the review message carries the main conversation (%r):\n%s" % (bad, user[:1500]))
    ok("the self-review ran fresh: system + one user message (brief + diff), no tools, same model")

    rep = [r for r in Fake.main if "A fresh review" in text_of(r["messages"][-1])]
    if len(rep) != 1:
        fail("expected one repair turn, got %d" % len(rep))
    if "raises ZeroDivisionError" not in text_of(rep[0]["messages"][-1]):
        fail("the repair turn lacks the reviewer's issue")
    with open(os.path.join(ws, "calc.py")) as f:
        if "raise ValueError" not in f.read():
            fail("the repair did not land")
    ok("the fail verdict became exactly one repair turn in the main conversation; it landed")


def gateway_run(binary, pport):
    reset()
    home, ws = make_home(pport, "guided", {"enabled": True})
    gport = port_in_range()
    base = "http://127.0.0.1:%d" % gport
    env = dict(os.environ, PASCLAW_HOME=home)
    for k in ("PASCLAW_GATEWAY_TOKEN", "PASCLAW_PROFILE"):
        env.pop(k, None)
    glog = os.path.join(home, "gateway.log")
    LOGS.append(glog)
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1"],
                          env=env, cwd=home, stdin=subprocess.DEVNULL,
                          stdout=open(glog, "w"), stderr=subprocess.STDOUT)
    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")
        body = json.dumps({"message": BRIEF}).encode()
        r = urllib.request.Request(base + "/v1/chat", data=body, method="POST")
        r.add_header("Content-Type", "application/json")
        reply = json.loads(urllib.request.urlopen(r, timeout=180).read())
        check_guided_flow(ws)
        g = reply.get("guide")
        if not g:
            fail("/v1/chat has no guide object: %r" % reply)
        if g.get("rule_fires", {}).get("edit-mismatch") != 1:
            fail("rule_fires: %r" % g.get("rule_fires"))
        want = {"gate_fired": True, "gate_nudges": 1, "review_runs": 1,
                "review_verdict": "fail", "repair_turns": 1,
                "review_input_tokens": 321, "review_output_tokens": 45}
        for k, v in want.items():
            if g.get(k) != v:
                fail("/v1/chat guide.%s = %r, want %r (%r)" % (k, g.get(k), v, g))
        ok("/v1/chat reports the firing, the gate and the review: %s" % json.dumps(g["rule_fires"]))
        st = json.loads(urllib.request.urlopen(base + "/v1/stats", timeout=10).read())
        sg = st.get("guide") or {}
        if sg.get("turns") != 1 or sg.get("review", {}).get("runs") != 1 \
                or sg.get("review", {}).get("repair_turns") != 1 \
                or sg.get("review", {}).get("input_tokens") != 321 \
                or sg.get("rule_fires", {}).get("edit-mismatch") != 1 \
                or sg.get("gate_turns_fired") != 1:
            fail("/v1/stats guide: %r" % sg)
        if st.get("input_tokens", 0) < 321:
            fail("/v1/stats input_tokens leave out the review: %r" % st.get("input_tokens"))
        ok("/v1/stats has the guide totals and counts the review's tokens")
        logs = glob.glob(os.path.join(home, "*", "guide", "turns.jsonl"))
        if len(logs) != 1:
            fail("no per-model guide log under %s: %r" % (home, logs))
        with open(logs[0]) as f:
            rows = [json.loads(l) for l in f if l.strip()]
        if len(rows) != 1 or rows[0].get("model") != "cheap-model" \
                or rows[0].get("provider") != "openai" or rows[0].get("review") != "fail" \
                or rows[0].get("fires") != 2 or rows[0].get("gate_nudges") != 1:
            fail("guide turn log: %r" % rows)
        ok("the turn is in the per-model guide log: %s" % json.dumps(rows[0]))
    finally:
        gw.terminate()
        try:
            gw.wait(10)
        except subprocess.TimeoutExpired:
            gw.kill()
    return home


def agent_run(binary, pport, profile, guide=None, kind="openai"):
    reset()
    home, ws = make_home(pport, profile, guide, kind)
    log = os.path.join(home, "agent.err")
    LOGS.append(log)
    env = dict(os.environ, PASCLAW_HOME=home)
    env.pop("PASCLAW_PROFILE", None)
    with open(log, "w") as err:
        r = subprocess.run([binary, "agent", "-q", "-m", BRIEF], env=env, cwd=ws,
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err,
                           timeout=180)
    with open(log) as f:
        err_text = f.read()
    return home, ws, r.returncode, err_text


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.realpath(sys.argv[1])
    pport = port_in_range()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    homes = []
    try:
        print("gateway, profile guided")
        homes.append(gateway_run(binary, pport))

        print("pasclaw agent -q, profile guided")
        home, ws, code, err = agent_run(binary, pport, "guided", {"enabled": True})
        homes.append(home)
        if code != 0:
            fail("pasclaw agent exited %d" % code)
        check_guided_flow(ws)
        line = [l for l in err.splitlines() if l.startswith("guide: {")]
        if not line:
            fail("no guide stats line on stderr:\n" + err[-1500:])
        g = json.loads(line[-1][len("guide: "):])
        if g.get("repair_turns") != 1 or g.get("gate_nudges") != 1:
            fail("agent guide line: %r" % g)
        ok("the local loop prints the turn's guide stats on stderr")

        print("pasclaw agent -q, profile guided alone (\"auto\"), a local provider (ollama)")
        home, ws, code, err = agent_run(binary, pport, "guided", None, "ollama")
        homes.append(home)
        if code != 0:
            fail("pasclaw agent (auto, ollama) exited %d:\n%s" % (code, err[-1500:]))
        check_guided_flow(ws)
        ok("\"auto\" guides a turn on a local provider")

        print("pasclaw agent -q, profile guided alone (\"auto\"), a hosted provider")
        home, ws, code, err = agent_run(binary, pport, "guided")
        homes.append(home)
        if code != 0:
            fail("pasclaw agent (auto, hosted) exited %d" % code)
        if Fake.reviews or any("[guide]" in json.dumps(r) for r in Fake.main):
            fail("auto on a hosted provider ran guide parts")
        if "guide: {" in err:
            fail("auto on a hosted provider printed a guide line")
        if "guide: off for this turn" not in err or "openai is not a local provider" not in err:
            fail("auto on a hosted provider does not say why the guide is off:\n" + err[-1500:])
        ok("\"auto\" leaves a hosted model unguided, and says why")

        print("pasclaw agent -q, stock (no profile)")
        home, ws, code, err = agent_run(binary, pport, "")
        homes.append(home)
        if code != 0:
            fail("pasclaw agent (stock) exited %d" % code)
        if Fake.reviews or any("[guide]" in json.dumps(r) for r in Fake.main):
            fail("stock ran guide parts")
        if "guide: {" in err:
            fail("stock printed a guide line")
        ok("stock: no note, no gate, no review")
        print("PASS")
    finally:
        srv.shutdown()
        for h in homes:
            shutil.rmtree(h, ignore_errors=True)


if __name__ == "__main__":
    main()
