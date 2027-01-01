#!/usr/bin/env python3
"""The terminal's next-prompt guess, against the real binary in a pseudo-terminal.

An OpenAI-compatible fake provider this script runs answers chat turns, and
answers a suggestion request (one carrying the suggestion marker) with a
guess. Checked:

  - `pasclaw agent` (local, no gateway) at a terminal: after a turn the next
    prompt shows the guess dim in the empty line; the fake was sent the
    "recent" request (the instruction as the system prompt, one message,
    max_tokens 60, no tools); Tab then Enter sends the guess as the next
    turn;
  - Enter on an empty line sends nothing, and the guess is shown again;
  - `pasclaw tui` in line mode: the same guess after a turn, Tab takes it;
  - piped (stdin not a terminal): no suggestion request is ever made;
  - `pasclaw agent --attach` to a gateway: the guess comes from the
    gateway's /v1/suggest and is shown dim; Right then Enter sends it, and
    the gateway counts it taken (/v1/stats prompt_suggestions.accepted);
  - prompt_suggestions.enabled false: no request, no guess.

Ports 18772 (gateway) and 18773 (provider).
usage: suggest_terminal_e2e.py <pasclaw-binary>
"""
import http.server
import json
import os
import pty
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

GW_PORT, FAKE_PORT = 18772, 18773
MARK = "[next-prompt suggestion request: not part of the conversation]"
GUESS = "now run the unit tests"
DIM = "\x1b[2m"
STATE = {"turns": [], "asks": []}
FAILURES = []


def ok(msg):
    print("  ok: " + msg)


def fail(msg):
    print("FAIL: " + msg)
    FAILURES.append(msg)


def text(c):
    if isinstance(c, list):
        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        msgs = body.get("messages") or []
        last = msgs[-1] if msgs else {}
        usage = {"prompt_tokens": 3, "completion_tokens": 3}
        if MARK in text(last.get("content")):
            STATE["asks"].append(body)
            if STATE.get("slow"):
                time.sleep(STATE["slow"])
            out = {"id": "s", "object": "chat.completion", "model": "m", "usage": usage,
                   "choices": [{"index": 0, "finish_reason": "stop",
                                "message": {"role": "assistant", "content": '"' + GUESS + '"'}}]}
            return self.reply(out)
        q = text(last.get("content")).split("\n\n[current date/time")[0].strip()
        STATE["turns"].append(q)
        content = "answer %d" % len(STATE["turns"])
        if not body.get("stream"):
            return self.reply({"id": "c", "object": "chat.completion", "model": "m", "usage": usage,
                               "choices": [{"index": 0, "finish_reason": "stop",
                                            "message": {"role": "assistant", "content": content}}]})
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        for o in ({"choices": [{"index": 0, "delta": {"role": "assistant", "content": content}}]},
                  {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                  {"choices": [], "usage": usage}):
            self.wfile.write(b"data: " + json.dumps(o).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")

    def reply(self, out):
        raw = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


class Pty:
    """A child on a pseudo-terminal; everything it printed, kept."""

    def __init__(self, argv, env, cwd):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(cwd)
            os.execve(argv[0], argv, env)
        self.out = ""

    def pump(self, secs=0.1):
        end = time.time() + secs
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], 0.05)
            if r:
                try:
                    data = os.read(self.fd, 65536)
                except OSError:
                    return
                if not data:
                    return
                self.out += data.decode("utf-8", "replace")

    def wait_for(self, what, secs=20, since=0):
        end = time.time() + secs
        while time.time() < end:
            if what in self.out[since:]:
                return True
            self.pump(0.1)
        return False

    def send(self, s):
        os.write(self.fd, s.encode())

    def close(self):
        try:
            os.kill(self.pid, 9)
        except OSError:
            pass
        try:
            os.waitpid(self.pid, 0)
        except OSError:
            pass
        try:
            os.close(self.fd)
        except OSError:
            pass


def until(fn, secs=15):
    end = time.time() + secs
    while time.time() < end:
        try:
            if fn():
                return True
        except Exception:
            pass
        time.sleep(0.1)
    return False


def get(url):
    with urllib.request.urlopen(url, timeout=10) as r:
        return json.loads(r.read() or b"{}")


def main():
    binary = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else ""
    if not binary or not os.path.exists(binary):
        print("  skip: needs the pasclaw binary")
        return 0
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", FAKE_PORT), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-suggest-terminal-e2e-")
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    cfg = {
        "providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d/v1" % FAKE_PORT,
                       "api_key": "sk-test", "model": "m"}],
        "default_provider": "fake", "default_model": "m", "context_window": 64000,
        "auto_router": {"enabled": False}, "memory_distill_enabled": False,
        "onboarding": {"done_at": "2026-12-01T09:00:00Z", "by": "cli"},
        "sandbox": {"workspace": ws}, "gateway": {"port": GW_PORT, "bind_addr": "127.0.0.1"},
    }

    def write_cfg():
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(cfg, f)
    write_cfg()
    env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_PROFILE="", TERM="xterm", NO_COLOR="")
    gw = None
    procs = []
    try:
        print("-- pasclaw agent, at a terminal")
        p = Pty([binary, "agent", "--no-mcp"], env, ws)
        procs.append(p)
        if not p.wait_for("> ", 30):
            fail("no prompt: " + p.out[-500:])
            return 1
        mark = len(p.out)
        p.send("first question\r")
        if not p.wait_for(DIM + GUESS, 20, mark):
            fail("the guess was not shown dim after the turn: " + repr(p.out[mark:][-600:]))
        else:
            ok("after a turn the next prompt shows the guess dim in the empty line")
        if len(STATE["asks"]) != 1:
            fail("expected one suggestion request, got %d" % len(STATE["asks"]))
        else:
            a = STATE["asks"][0]
            msgs = a.get("messages") or []
            sys_msgs = [m for m in msgs if m.get("role") == "system"]
            users = [m for m in msgs if m.get("role") == "user"]
            if not (sys_msgs and "Predict the user's next message" in text(sys_msgs[0].get("content"))):
                fail("the instruction was not the system prompt: %r" % msgs[:1])
            elif len(users) != 1 or "first question" not in text(users[0].get("content")):
                fail("expected one user message with the recent prompts: %r" % users)
            elif a.get("tools"):
                fail("tools were sent with the suggestion request")
            elif (a.get("max_tokens") or a.get("max_completion_tokens")) != 60:
                fail("max tokens: %r" % (a.get("max_tokens") or a.get("max_completion_tokens")))
            else:
                ok("the fake was sent the recent request: the instruction, one message, 60 tokens, no tools")

        mark = len(p.out)
        nturns = len(STATE["turns"])
        p.send("\r")
        p.pump(1.0)
        if len(STATE["turns"]) != nturns:
            fail("Enter on an empty line sent a turn")
        elif DIM + GUESS not in p.out[mark:]:
            fail("the guess did not come back after an empty Enter: " + repr(p.out[mark:][-300:]))
        else:
            ok("Enter on the empty line sends nothing, and the guess is shown again")

        mark = len(p.out)
        p.send("\t")
        p.pump(0.3)
        p.send("\r")
        if not until(lambda: len(STATE["turns"]) > nturns, 15):
            fail("Tab + Enter sent nothing")
        elif STATE["turns"][-1] != GUESS:
            fail("Tab + Enter sent %r, not the guess" % STATE["turns"][-1])
        else:
            ok("Tab takes the guess and Enter sends it")
        p.wait_for(DIM + GUESS, 20, mark + 1)

        # Codex review on #827: the wait runs with the terminal back in its
        # line mode, where a typed key is not readable until Enter, so a
        # key typed during a slow guess did not end the wait. It must.
        STATE["slow"] = 6
        nturns = len(STATE["turns"])
        mark = len(p.out)
        p.send("slow question\r")
        if not p.wait_for("answer %d" % (nturns + 1), 20, mark):
            fail("the slow turn gave no answer: " + repr(p.out[mark:][-300:]))
        mark = len(p.out)
        t0 = time.time()
        p.send("x")
        back = p.wait_for("> ", 5, mark)
        took = time.time() - t0
        STATE["slow"] = 0
        if not back or took > 2.0:
            fail("a key typed during a slow guess should bring the prompt back at once, "
                 "took %.1f s" % took)
        else:
            ok("a key typed while the guess is slow brings the prompt back in %.1f s" % took)
        p.send("\r")
        if not until(lambda: len(STATE["turns"]) > nturns + 1, 20):
            fail("the typed key was not kept for the line")
        elif STATE["turns"][-1] != "x":
            fail("the line sent %r, not the key typed during the wait" % STATE["turns"][-1])
        else:
            ok("...and the key typed during the wait is in the line")
        p.wait_for(DIM + GUESS, 20, mark + 1)
        p.send("/quit\r")
        p.pump(0.5)
        p.close()

        print("-- pasclaw tui (line mode), at a terminal")
        p = Pty([binary, "tui", "--no-mcp"], env, ws)
        procs.append(p)
        if not p.wait_for("you", 30):
            fail("no tui prompt: " + p.out[-500:])
        else:
            p.pump(0.5)
            mark = len(p.out)
            nturns = len(STATE["turns"])
            p.send("tui question\r")
            if not p.wait_for(DIM + GUESS, 25, mark):
                fail("the tui's guess was not shown dim: " + repr(p.out[mark:][-600:]))
            else:
                ok("tui line mode: after a turn the next prompt shows the guess dim")
            p.send("\t")
            p.pump(0.3)
            p.send("\r")
            if not until(lambda: len(STATE["turns"]) > nturns + 1, 15) or STATE["turns"][-1] != GUESS:
                fail("tui: Tab + Enter did not send the guess: %r" % STATE["turns"][-3:])
            else:
                ok("tui line mode: Tab takes it and Enter sends it")
            p.send("/quit\r")
            p.pump(0.5)
        p.close()

        print("-- pasclaw agent, piped")
        asks = len(STATE["asks"])
        r = subprocess.run([binary, "agent", "--no-mcp"], input=b"piped question\n/quit\n",
                           env=env, cwd=ws, capture_output=True, timeout=60)
        if "piped question" not in STATE["turns"]:
            fail("the piped turn did not run: " + r.stdout.decode(errors="replace")[-400:])
        elif len(STATE["asks"]) != asks:
            fail("a piped run asked for a suggestion")
        else:
            ok("stdin not a terminal: the turn ran and no suggestion was asked for")

        print("-- pasclaw agent --attach, at a terminal")
        gw_log = open(os.path.join(home, "gw.log"), "w")
        gw = subprocess.Popen([binary, "gateway", "--port", str(GW_PORT), "--addr", "127.0.0.1", "--no-mcp"],
                              cwd=home, env=env, stdout=gw_log, stderr=subprocess.STDOUT)
        base = "http://127.0.0.1:%d" % GW_PORT
        if not until(lambda: get(base + "/v1/health") is not None, 30):
            fail("the gateway did not come up")
            return 1
        asks = len(STATE["asks"])
        p = Pty([binary, "agent", "--attach"], env, ws)
        procs.append(p)
        if not p.wait_for("attached to", 30) or not p.wait_for("> ", 10):
            fail("did not attach: " + p.out[-500:])
            return 1
        mark = len(p.out)
        p.send("attached question\r")
        if not p.wait_for(DIM + GUESS, 25, mark):
            fail("the gateway's guess was not shown dim: " + repr(p.out[mark:][-600:]))
        else:
            ok("attached: after a turn the gateway's guess is shown dim in the empty line")
        if len(STATE["asks"]) != asks + 1:
            fail("expected the gateway to make one suggestion request, got %d" % (len(STATE["asks"]) - asks))
        nturns = len(STATE["turns"])
        p.send("\x1b[C")   # Right
        p.pump(0.3)
        p.send("\r")
        if not until(lambda: len(STATE["turns"]) > nturns, 15) or STATE["turns"][-1] != GUESS:
            fail("Right + Enter did not send the guess: %r" % STATE["turns"][-3:])
        else:
            ok("Right takes the guess and Enter sends it through the gateway")
        if not until(lambda: get(base + "/v1/stats")["prompt_suggestions"]["accepted"] >= 1, 10):
            fail("the gateway did not count the guess taken: %r" % get(base + "/v1/stats").get("prompt_suggestions"))
        else:
            ok("the gateway counts it taken (/v1/stats prompt_suggestions.accepted)")
        p.send("/quit\r")
        p.pump(0.5)
        p.close()

        print("-- turned off")
        gw.terminate()
        gw.wait(10)
        gw = None
        cfg["prompt_suggestions"] = {"enabled": False}
        write_cfg()
        asks = len(STATE["asks"])
        p = Pty([binary, "agent", "--no-mcp"], env, ws)
        procs.append(p)
        p.wait_for("> ", 30)
        mark = len(p.out)
        nturns = len(STATE["turns"])
        p.send("quiet question\r")
        until(lambda: len(STATE["turns"]) > nturns, 15)
        p.wait_for("> ", 10, mark + 20)
        p.pump(1.0)
        if len(STATE["asks"]) != asks or GUESS in p.out[mark:]:
            fail("with prompt_suggestions off a guess was asked for or shown")
        else:
            ok("with prompt_suggestions.enabled off no guess is asked for or shown")
        p.send("/quit\r")
        p.pump(0.5)
        p.close()
    finally:
        for p in procs:
            p.close()
        if gw is not None:
            gw.terminate()
            try:
                gw.wait(10)
            except Exception:
                gw.kill()
        srv.shutdown()
        if FAILURES:
            log = os.path.join(home, "gw.log")
            if os.path.exists(log):
                with open(log, errors="replace") as f:
                    print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
        shutil.rmtree(home, ignore_errors=True)
    if FAILURES:
        print("suggest_terminal_e2e: %d failure(s)" % len(FAILURES))
        return 1
    print("suggest_terminal_e2e: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
