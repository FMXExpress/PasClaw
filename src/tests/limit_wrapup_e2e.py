#!/usr/bin/env python3
"""A turn that runs out of tool steps ends with the model's own summary.

At the step limit the gateway used to end the turn on a tool result: the
last round's tools ran, the model never read them or said where it had got
to, and the reply was only the gateway's notice. Now the model gets one
more call, tools switched off, to write what it finished, what is left and
the next step; the notice shrinks to one line after it.

Against the real binary (`serve --max-iter 3`) with a fake
OpenAI-compatible provider this script runs. The fake asks for read_file on
every call that lets it, and answers with a summary when the request says
tool_choice "none". Checked:

  - non-streaming: four provider calls for a three-step turn; the fourth
    has tool_choice none, still declares the tools, ends with the
    instruction as a user message, and answers every tool call in its
    history; the reply is the summary, then the one-line notice;
    finish_reason is "length";
  - streaming: the summary and the notice arrive as content;
  - the saved session's last reply is the summary, and a
    "continue" turn sends the provider that reply back in a valid history;
  - a model that calls a tool anyway on the fourth call: not run, and the
    reply is the long notice, as before;
  - /v1/stats counts every provider call, the wrap-up calls included;
  - max_iterations_wrapup: false -- three calls, the long notice.

usage: limit_wrapup_e2e.py <pasclaw-binary>
"""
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

SUMMARY = "Finished: read notes.txt. Unfinished: the report. Next: write report.md."
INSTRUCTION_HEAD = "[step limit reached]"
SHORT_NOTICE = "[stopped at the 3-step limit"
LONG_NOTICE = "[stopped: hit the tool-call limit of 3 iteration(s)"
MAX_ITER = 3
LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        c = " ".join(str(p.get("text", "")) for p in c if isinstance(p, dict))
    return c or ""


class Provider(http.server.BaseHTTPRequestHandler):
    """Asks for read_file whenever it may. With tool_choice "none" it writes
    the summary -- unless the `stubborn` flag file exists, and then it asks
    for the tool all the same. Records every request body."""
    stubborn = None
    seen = []
    lock = threading.Lock()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with Provider.lock:
            Provider.seen.append(body)
            n = len(Provider.seen)
        if body.get("tool_choice") == "none" and not os.path.exists(Provider.stubborn):
            msg, fin = {"role": "assistant", "content": SUMMARY}, "stop"
        else:
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call%d" % n, "type": "function",
                "function": {"name": "read_file",
                             "arguments": json.dumps({"path": "notes.txt"})}}]}
            fin = "tool_calls"
        usage = {"prompt_tokens": 7, "completion_tokens": 3}
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            frames = [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": usage}]
            out = "".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n"
            self.reply(out.encode(), "text/event-stream")
        else:
            self.reply(json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                                   "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                                   "usage": usage}).encode(), "application/json")

    def reply(self, out, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


class Gateway:
    def __init__(self, binary, pport, extra_cfg=None):
        global LOG
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-limit-wrapup-e2e-"))
        ws = os.path.join(self.home, "ws")
        os.makedirs(ws)
        with open(os.path.join(ws, "notes.txt"), "w") as f:
            f.write("the notes\n")
        Provider.stubborn = os.path.join(self.home, "stubborn")
        self.port = free_port()
        self.base = "http://127.0.0.1:%d" % self.port
        cfg = {
            "providers": [{"name": "fake", "kind": "openai",
                           "api_base": "http://127.0.0.1:%d/v1" % pport,
                           "api_key": "sk-test", "model": "m"}],
            "default_provider": "fake", "default_model": "m",
            "sandbox": {"workspace": ws},
            "gateway": {"port": self.port, "bind_addr": "127.0.0.1"},
        }
        cfg.update(extra_cfg or {})
        with open(os.path.join(self.home, "config.json"), "w") as f:
            json.dump(cfg, f)
        LOG = os.path.join(self.home, "gateway.log")
        self.log = open(LOG, "w")
        self.proc = subprocess.Popen(
            [binary, "serve", "--port", str(self.port), "--addr", "127.0.0.1",
             "--no-mcp", "--max-iter", str(MAX_ITER)],
            env=dict(os.environ, PASCLAW_HOME=self.home), cwd=self.home,
            stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        self.stop()
        fail("gateway never answered /v1/health")

    def stubborn(self, on):
        if on:
            open(Provider.stubborn, "w").close()
        elif os.path.exists(Provider.stubborn):
            os.remove(Provider.stubborn)

    def post(self, body, session=None):
        r = urllib.request.Request(self.base + "/v1/chat/completions",
                                   data=json.dumps(body).encode(), method="POST")
        r.add_header("Content-Type", "application/json")
        if session:
            r.add_header("X-PasClaw-Session", session)
        try:
            resp = urllib.request.urlopen(r, timeout=120)
            return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace")

    def session(self, sid):
        return json.loads(urllib.request.urlopen(
            self.base + "/v1/sessions/" + sid, timeout=10).read())

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(5)
        self.log.close()
        shutil.rmtree(self.home, ignore_errors=True)


def history_problem(msgs):
    """'' when every assistant tool call is answered by a tool message
    before the next message that is not one; else what is wrong."""
    for i, m in enumerate(msgs):
        if m.get("role") != "assistant":
            continue
        for tc in m.get("tool_calls") or []:
            k, found = i + 1, False
            while k < len(msgs) and msgs[k].get("role") == "tool":
                if msgs[k].get("tool_call_id") == tc.get("id"):
                    found = True
                k += 1
            if not found:
                return "tool call %s has no result" % tc.get("id")
    return ""


def turn_calls(start):
    with Provider.lock:
        return list(Provider.seen[start:])


def mark():
    with Provider.lock:
        return len(Provider.seen)


def stream_content(raw):
    content, finish = "", None
    for line in raw.splitlines():
        if line.startswith("data:") and line[5:].strip() != "[DONE]":
            try:
                ev = json.loads(line[5:].strip())
            except ValueError:
                continue
            for ch in ev.get("choices", []):
                content += (ch.get("delta") or {}).get("content") or ""
                finish = ch.get("finish_reason") or finish
    return content, finish


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()

    gw = Gateway(binary, pport)
    try:
        # ---- non-streaming: one more call, tools off, and its text is the answer ----
        n = mark()
        status, text = gw.post({"messages": [{"role": "user", "content": "write the report"}]},
                               session="wrap-plain")
        if status != 200:
            fail("non-streaming turn answered HTTP %d: %s" % (status, text[:300]))
        calls = turn_calls(n)
        if len(calls) != MAX_ITER + 1:
            fail("want %d provider calls (the steps and one wrap-up), got %d"
                 % (MAX_ITER + 1, len(calls)))
        for i, c in enumerate(calls[:-1]):
            if c.get("tool_choice") == "none":
                fail("step %d was sent tool_choice none" % (i + 1))
        last = calls[-1]
        if last.get("tool_choice") != "none":
            fail("the wrap-up call's tool_choice is %r, want none" % last.get("tool_choice"))
        if not last.get("tools"):
            fail("the wrap-up call dropped the tool list its history refers to")
        lm = last["messages"][-1]
        if lm.get("role") != "user" or not text_of(lm).startswith(INSTRUCTION_HEAD):
            fail("the wrap-up call does not end with the instruction: %s" % lm)
        for word in ("completed", "unfinished", "next step", "Do not call any tools"):
            if word not in text_of(lm):
                fail("the instruction does not say %r: %s" % (word, text_of(lm)))
        bad = history_problem(last["messages"])
        if bad:
            fail("the wrap-up call's history is not valid: " + bad)
        tool_msgs = [m for m in last["messages"] if m.get("role") == "tool"]
        # the first is the file; the later ones are the loop's "unchanged
        # since the earlier read" stubs, and still real results
        if len(tool_msgs) != MAX_ITER or "the notes" not in text_of(tool_msgs[0]) \
                or any("not run" in text_of(m) for m in tool_msgs):
            fail("the wrap-up call should carry the %d real tool results: %s"
                 % (MAX_ITER, [text_of(m)[:60] for m in tool_msgs]))
        out = json.loads(text)
        content = out["choices"][0]["message"]["content"]
        if SUMMARY not in content:
            fail("the reply is not the model's summary: %r" % content)
        if SHORT_NOTICE not in content or content.index(SHORT_NOTICE) < content.index(SUMMARY):
            fail("the one-line notice should follow the summary: %r" % content)
        if LONG_NOTICE in content or "It was mid-way through" in content:
            fail("the long notice is still there: %r" % content)
        if 'reply "continue"' not in content or "--max-iter" not in content:
            fail("the notice should say how to go on: %r" % content)
        if out["choices"][0].get("finish_reason") != "length":
            fail("finish_reason is %r, want length -- the turn is unfinished"
                 % out["choices"][0].get("finish_reason"))
        print("  ok: non-streaming -- one tools-off call, a valid history, the summary then "
              "a one-line notice, finish_reason length")

        # ---- streaming: the summary and the notice arrive as content ----
        n = mark()
        status, raw = gw.post({"stream": True,
                               "messages": [{"role": "user", "content": "write the report"}]},
                              session="wrap-stream")
        if status != 200:
            fail("streaming turn answered HTTP %d: %s" % (status, raw[:300]))
        calls = turn_calls(n)
        if len(calls) != MAX_ITER + 1 or calls[-1].get("tool_choice") != "none":
            fail("streaming: want %d calls ending in a tools-off one, got %d (%r)"
                 % (MAX_ITER + 1, len(calls), calls[-1].get("tool_choice") if calls else None))
        content, finish = stream_content(raw)
        if content.count(SUMMARY) != 1:
            fail("streaming: the summary should arrive once: %r" % content)
        if SHORT_NOTICE not in content or content.index(SHORT_NOTICE) < content.index(SUMMARY):
            fail("streaming: the one-line notice should follow the summary: %r" % content)
        if finish != "length":
            fail("streaming: finish_reason is %r, want length" % finish)
        if "data: [DONE]" not in raw:
            fail("streaming: the stream did not end with [DONE]")
        print("  ok: streaming -- the summary once, then the notice, finish_reason length")

        # ---- the saved reply, and a "continue" turn built on it ----
        sid = "wrap-ctx"
        status, text = gw.post({"session_context": True,
                                "messages": [{"role": "user", "content": "write the report"}]},
                               session=sid)
        if status != 200:
            fail("session turn answered HTTP %d: %s" % (status, text[:300]))
        saved = gw.session(sid).get("messages", [])
        replies = [text_of(m) for m in saved if m.get("role") == "assistant" and text_of(m)]
        # the notice is the gateway's word to the client; the session keeps
        # what the model said
        if not replies or SUMMARY not in replies[-1]:
            fail("the saved reply is not the summary: %s" % replies[-1:])
        n = mark()
        status, text = gw.post({"session_context": True,
                                "messages": [{"role": "user", "content": "continue"}]},
                               session=sid)
        if status != 200:
            fail("the continue turn answered HTTP %d: %s" % (status, text[:300]))
        calls = turn_calls(n)
        if not calls:
            fail("the continue turn never reached the provider")
        first = calls[0]["messages"]
        bad = history_problem(first)
        if bad:
            fail("the continue turn's history is not valid: " + bad)
        if not any(m.get("role") == "assistant" and SUMMARY in text_of(m) for m in first):
            fail("the continue turn does not carry the summary: %s"
                 % [(m.get("role"), text_of(m)[:50]) for m in first])
        if any(INSTRUCTION_HEAD in text_of(m) for m in first):
            fail("the wrap-up instruction was saved into the conversation")
        if not text_of(first[-1]).startswith("continue"):
            fail("the continue turn should end with the user's message: %s" % first[-1])
        print("  ok: the summary is saved as the reply, and a \"continue\" turn sends it "
              "back in a valid history, without the instruction")

        # ---- a model that calls a tool anyway: not run, the old reply ----
        gw.stubborn(True)
        n = mark()
        status, text = gw.post({"messages": [{"role": "user", "content": "write the report"}]},
                               session="wrap-stubborn")
        gw.stubborn(False)
        if status != 200:
            fail("stubborn turn answered HTTP %d: %s" % (status, text[:300]))
        calls = turn_calls(n)
        if len(calls) != MAX_ITER + 1:
            fail("stubborn: want %d calls -- one wrap-up try and no second -- got %d"
                 % (MAX_ITER + 1, len(calls)))
        content = json.loads(text)["choices"][0]["message"]["content"]
        if LONG_NOTICE not in content or SHORT_NOTICE in content:
            fail("stubborn: a failed wrap-up should leave the long notice: %r" % content)
        if "It was mid-way through: read_file." not in content:
            fail("stubborn: the notice should still name what it was doing: %r" % content)
        print("  ok: a model that calls a tool on the wrap-up call is not run; the reply is "
              "the long notice, as before")

        # ---- usage: every provider call is in /v1/stats, the wrap-ups too ----
        time.sleep(5.5)   # /v1/stats keeps its answer for five seconds
        stats = json.loads(urllib.request.urlopen(gw.base + "/v1/stats", timeout=10).read())
        made = mark()
        if stats.get("input_tokens") != 7 * made or stats.get("output_tokens") != 3 * made:
            fail("/v1/stats shows in=%s out=%s; the provider answered %d calls at 7 in / 3 out"
                 % (stats.get("input_tokens"), stats.get("output_tokens"), made))
        print("  ok: /v1/stats counts all %d provider calls, the wrap-up calls included" % made)
    finally:
        gw.stop()

    # ---- max_iterations_wrapup: false -- the old behaviour, call for call ----
    gw = Gateway(binary, pport, {"max_iterations_wrapup": False})
    try:
        n = mark()
        status, text = gw.post({"messages": [{"role": "user", "content": "write the report"}]},
                               session="wrap-off")
        if status != 200:
            fail("wrap-up off: HTTP %d: %s" % (status, text[:300]))
        calls = turn_calls(n)
        if len(calls) != MAX_ITER:
            fail("wrap-up off: want %d provider calls, got %d" % (MAX_ITER, len(calls)))
        if any(c.get("tool_choice") == "none" for c in calls):
            fail("wrap-up off: a call was sent with tools off")
        out = json.loads(text)
        content = out["choices"][0]["message"]["content"]
        if LONG_NOTICE not in content or SUMMARY in content or SHORT_NOTICE in content:
            fail("wrap-up off: the reply should be the long notice alone: %r" % content)
        if out["choices"][0].get("finish_reason") != "length":
            fail("wrap-up off: finish_reason is %r" % out["choices"][0].get("finish_reason"))
        print("  ok: max_iterations_wrapup false -- %d calls, the long notice" % MAX_ITER)
    finally:
        gw.stop()
        httpd.shutdown()
    print("limit wrap-up e2e: all checks passed")


if __name__ == "__main__":
    main()
