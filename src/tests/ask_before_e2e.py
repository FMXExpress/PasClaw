#!/usr/bin/env python3
"""Ask-before levels (permissions_ask_before) against the real gateway.

One switch for when the agent must ask a person before it acts:

  important  (default) only what the permission rules ask about
  always     every call to a tool that is not read-only
  never      nothing is asked; a deny rule still refuses

Against the real binary on free ports, with a fake OpenAI-compatible
provider whose model calls write_file with the path the user names (and
read_file for a "read <path>" prompt). Whether the file exists afterwards
is the proof the tool ran or did not. Checked:

  - important: a write with no rule runs unasked;
  - PUT /v1/config changes the level with no restart, GET shows it, and a
    word that is not a level is a 400 that saves nothing;
  - always: the write is held; the ask -- in the chat stream and in
    GET /v1/permissions -- carries the exact action (the tool and every
    argument); allowed, it runs; a read is not asked about;
  - no answer means no: an ask nobody answers within
    permissions_ask_timeout_sec resolves as "nobody", the model is told it
    was refused, and the file is not written; the same for a declined
    ask, for a client that hangs up on the question, and for a turn with
    nobody to ask at all;
  - never: a rule that says "ask" goes ahead unasked, a deny rule still
    refuses; switched back to important, the same ask rule refuses again
    when there is nobody to ask.

usage: ask_before_e2e.py <pasclaw-binary>
"""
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

LOG = None
TOOL_RESULTS = []      # every tool result the model was handed
LOCK = threading.Lock()


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-20:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    """"write <path>" -> write_file(path, content); "read <path>" ->
    read_file(path). After the tool result: a short answer."""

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
            # the first line only: the gateway appends the date to the turn
            verb, _, path = ((text or "").strip().splitlines() or [""])[0].partition(" ")
            if verb == "read":
                name, args = "read_file", {"path": path}
            else:
                name, args = "write_file", {"path": path, "content": "line one\nline two\n"}
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c1", "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)}}]}
            fin = "tool_calls"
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


def main():
    global LOG
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-ask-before-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    base_cfg = {"providers": [{"name": "fake", "kind": "openai",
                               "api_base": "http://127.0.0.1:%d/v1" % pport,
                               "api_key": "sk-test", "model": "m"}],
                "default_provider": "fake", "default_model": "m",
                "sandbox": {"workspace": ws},
                # short, so "nobody answered" is a two-second wait
                "permissions_ask_timeout_sec": 2,
                "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}
    LOG = os.path.join(home, "gateway.log")
    base = "http://127.0.0.1:%d" % gport
    state = {"proc": None, "log": None}

    def start(cfg):
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(cfg, f)
        state["log"] = open(LOG, "a")
        state["proc"] = subprocess.Popen(
            [binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
            env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
            stdin=subprocess.DEVNULL, stdout=state["log"], stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("gateway never answered /v1/health")

    def stop():
        proc = state["proc"]
        if proc and proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        if state["log"]:
            state["log"].close()
        # the port is free again before the next start
        for _ in range(40):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=0.5).read()
                time.sleep(0.25)
            except Exception:
                return

    def api(method, path, body=None):
        req = urllib.request.Request(base + path, method=method,
                                     data=None if body is None else json.dumps(body).encode())
        req.add_header("Content-Type", "application/json")
        try:
            r = urllib.request.urlopen(req, timeout=30)
            return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            text = e.read().decode("utf-8", "replace")
            try:
                return e.code, json.loads(text)
            except ValueError:
                return e.code, {"raw": text}

    def set_level(level):
        st, cfg = api("GET", "/v1/config")
        if st != 200:
            fail("GET /v1/config answered %d" % st)
        cfg["permissions_ask_before"] = level
        return api("PUT", "/v1/config", cfg)

    def written(name):
        return os.path.exists(os.path.join(ws, name))

    def chat(prompt, answer=None, inline=True, hang_up=False):
        """One streamed turn. Each `: pasclaw-ask` is answered with `answer`
        (None: left unanswered). hang_up: close the connection as soon as
        the question arrives. Returns the asks seen."""
        headers = {"Content-Type": "application/json"}
        if inline:
            headers["X-PasClaw-Asks"] = "inline"
        conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=60)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"model": "m", "stream": True,
                                 "messages": [{"role": "user", "content": prompt}]}), headers)
        resp = conn.getresponse()
        asks = []
        while True:
            line = resp.readline()
            if not line:
                break
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith(": pasclaw-ask-resolved "):
                r = json.loads(line[len(": pasclaw-ask-resolved "):])
                for a in asks:
                    if a["id"] == r["id"]:
                        a["resolved"] = r["answer"]
            elif line.startswith(": pasclaw-ask "):
                a = json.loads(line[len(": pasclaw-ask "):])
                st, j = api("GET", "/v1/permissions")
                a["listed"] = [p for p in j.get("pending", []) if p.get("id") == a["id"]]
                asks.append(a)
                if hang_up:
                    break
                if answer is not None:
                    st, j = api("POST", "/v1/permissions/" + a["id"], {"answer": answer})
                    if st != 200:
                        fail("answering ask %s: %d %r" % (a["id"], st, j))
            elif line == "data: [DONE]":
                break
        conn.close()
        return asks

    def ask_chunk_followed(prompt):
        """The HTTP chunk that carries `: pasclaw-ask` is followed by
        another chunk before anyone answers. A client on WinHTTP (Studio
        on Windows, seen under Wine) hands over a chunk only once the next
        chunk's size line has come; with the stream quiet until the
        answer, the question would never reach it. Reads the raw chunked
        body; returns (seen_ask, followed)."""
        import socket
        body = json.dumps({"model": "m", "stream": True,
                           "messages": [{"role": "user", "content": prompt}]}).encode()
        s = socket.create_connection(("127.0.0.1", gport), timeout=30)
        s.sendall(b"POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                  b"Content-Type: application/json\r\nX-PasClaw-Asks: inline\r\n"
                  b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body)
        f = s.makefile("rb")
        while f.readline() not in (b"\r\n", b""):
            pass
        seen, followed, ask_id = False, False, ""
        while True:
            size_line = f.readline()
            if not size_line:
                break
            n = int(size_line.strip() or b"0", 16)
            if seen:
                # within the second, and not the question's own end (a
                # timeout's "nobody"), which a WinHTTP client would wait for
                followed = n > 0 and b"pasclaw-ask-resolved" not in f.read(n)
                break
            if n == 0:
                break
            data = f.read(n)
            f.readline()
            if b": pasclaw-ask {" in data:
                seen = True
                ask_id = json.loads(data.decode().split(": pasclaw-ask ", 1)[1].split("\n", 1)[0])["id"]
                s.settimeout(1.0)
        if ask_id:
            api("POST", "/v1/permissions/" + ask_id, {"answer": "deny"})
        s.close()
        return seen, followed

    def last_tool_result():
        with LOCK:
            return TOOL_RESULTS[-1] if TOOL_RESULTS else ""

    try:
        start(base_cfg)

        # ---- important (the default) ----
        asks = chat("write a.txt")
        if asks or not written("a.txt"):
            fail("important: a write with no rule should run unasked (asks=%r, written=%r)"
                 % (asks, written("a.txt")))
        print("  ok: important (default): a write with no rule runs and nobody is asked")

        # ---- the level is changed live, through PUT /v1/config ----
        st, j = set_level("sometimes")
        if st != 400 or "permissions_ask_before" not in json.dumps(j):
            fail("a word that is not a level answered %d %r, want a 400 naming the field" % (st, j))
        if "permissions_ask_before" in api("GET", "/v1/config")[1]:
            fail("the refused save still wrote permissions_ask_before")
        st, j = set_level("always")
        if st != 200 or not j.get("saved"):
            fail("PUT /v1/config with always answered %d %r" % (st, j))
        if api("GET", "/v1/config")[1].get("permissions_ask_before") != "always":
            fail("GET /v1/config does not show the saved level")
        print("  ok: PUT /v1/config saves the level; a word that is not a level is a 400")

        # ---- always: held, shown exactly, runs once allowed ----
        asks = chat("write b.txt", answer="allow")
        if len(asks) != 1:
            fail("always: want one ask for the write with no restart, got %r" % asks)
        a = asks[0]
        want = "write_file\n  path: b.txt\n  content: line one\n    line two\n    "
        if a.get("tool") != "write_file" or a.get("action") != want:
            fail("always: the ask should carry the exact action %r, got tool=%r action=%r"
                 % (want, a.get("tool"), a.get("action")))
        if json.loads(a.get("args") or "{}") != {"path": "b.txt", "content": "line one\nline two\n"}:
            fail("always: the ask's args are not the call's arguments: %r" % a.get("args"))
        if "always" not in (a.get("reason") or ""):
            fail("always: the ask should say why it asks, got %r" % a.get("reason"))
        if len(a["listed"]) != 1 or a["listed"][0].get("action") != want:
            fail("always: GET /v1/permissions should list the ask with the same action, got %r" % a["listed"])
        if a.get("resolved") != "allow" or not written("b.txt"):
            fail("always: allowed, the write should run (resolved=%r, written=%r)"
                 % (a.get("resolved"), written("b.txt")))
        print("  ok: always (live): the write is held, the ask shows the tool and every argument, allowed it runs")

        asks = chat("read b.txt")
        if asks:
            fail("always: a read-only tool was asked about: %r" % asks)
        if "line one" not in last_tool_result():
            fail("always: the read should have run, the model got %r" % last_tool_result()[:200])
        print("  ok: always: a read-only tool is not asked about")

        # ---- no answer means no ----
        t0 = time.time()
        asks = chat("write c.txt", answer=None)
        if len(asks) != 1 or asks[0].get("resolved") != "nobody":
            fail("unanswered: want one ask resolved as nobody, got %r" % asks)
        if written("c.txt"):
            fail("unanswered: the ask timed out and the file was written anyway")
        if "refused" not in last_tool_result() or "nobody answered" not in last_tool_result():
            fail("unanswered: the model should be told it was refused, got %r" % last_tool_result()[:300])
        if time.time() - t0 < 1.5:
            fail("unanswered: resolved before permissions_ask_timeout_sec passed")
        print("  ok: an ask nobody answers times out as a refusal; the tool never runs")

        asks = chat("write d.txt", answer="deny")
        if len(asks) != 1 or asks[0].get("resolved") != "deny" or written("d.txt"):
            fail("declined: want a refusal and no file, got %r written=%r" % (asks, written("d.txt")))
        print("  ok: a declined ask is a refusal")

        try:
            seen, followed = ask_chunk_followed("write d2.txt")
        except OSError as e:
            seen, followed = True, False
        if not seen or not followed:
            fail("the chunk with the question must be followed by another before the answer "
                 "(seen=%r followed=%r): a WinHTTP client would not see the question" % (seen, followed))
        print("  ok: the question's chunk is followed at once, so a client that reads a chunk behind still sees it")

        asks = chat("write e.txt", hang_up=True)
        if len(asks) != 1:
            fail("hang-up: want one ask before hanging up, got %r" % asks)
        time.sleep(4)   # past the timeout: whatever would happen has happened
        if written("e.txt"):
            fail("hang-up: the chat was closed on the question and the file was written anyway")
        if api("GET", "/v1/permissions")[1].get("pending"):
            fail("hang-up: the abandoned ask is still pending")
        print("  ok: a chat closed on the question is a refusal")

        asks = chat("write f.txt", inline=False)
        if asks or written("f.txt"):
            fail("nobody to ask: want a refusal and no file, got %r written=%r" % (asks, written("f.txt")))
        if "refused" not in last_tool_result():
            fail("nobody to ask: the model should be told, got %r" % last_tool_result()[:300])
        print("  ok: always with nobody to ask refuses")

        # ---- never: optional asks are skipped, a deny is not ----
        stop()
        cfg = dict(base_cfg, permissions_ask_before="never",
                   permissions=[{"tool": "write_file", "effect": "ask"},
                                {"tool": "write_file", "resource": "secret*", "effect": "deny"}])
        start(cfg)
        asks = chat("write g.txt")
        if asks or not written("g.txt"):
            fail("never: an ask rule should go ahead unasked (asks=%r, written=%r)" % (asks, written("g.txt")))
        asks = chat("write secret.txt")
        if asks or written("secret.txt") or "is denied by" not in last_tool_result():
            fail("never: a deny rule must still refuse (asks=%r, written=%r, model got %r)"
                 % (asks, written("secret.txt"), last_tool_result()[:200]))
        print("  ok: never: an ask rule goes ahead unasked; a deny rule still refuses")

        st, j = set_level("important")
        if st != 200:
            fail("PUT /v1/config with important answered %d %r" % (st, j))
        # an explicit "important" stays on disk: it is what overrides a profile's level
        if api("GET", "/v1/config")[1].get("permissions_ask_before") != "important":
            fail("an explicit important should be kept in config.json")
        asks = chat("write h.txt", inline=False)
        if written("h.txt") or "refused" not in last_tool_result():
            fail("back to important: the ask rule should refuse with nobody to ask (written=%r, model got %r)"
                 % (written("h.txt"), last_tool_result()[:200]))
        asks = chat("write i.txt", answer="allow")
        if len(asks) != 1 or not written("i.txt"):
            fail("back to important: the ask rule should ask, and run once allowed (asks=%r)" % asks)
        print("  ok: switched back to important (live), the same ask rule asks again")
    finally:
        stop()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("ask-before e2e: all checks passed")


if __name__ == "__main__":
    main()
