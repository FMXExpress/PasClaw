#!/usr/bin/env python3
"""The thinking level, end to end: config.json's "thinking" reaches the
provider's request, what the model thinks between tool calls reaches the
chat stream and the saved conversation, and never becomes the reply.

A real gateway, and one stand-in for the model that speaks both the
Messages API (an Anthropic provider entry) and Chat Completions (an
OpenAI one). Each turn calls a tool once: a round that thinks and calls
write_file, then a round that thinks and answers. Checked:

  default (no "thinking" key)
    - the provider's request carries nothing about thinking: no `thinking`,
      no `output_config`, no anthropic-beta header (streamed, as every call is);
    - thinking the response still carries is passed on after each round as
      `: pasclaw-thinking` frames, and kept with the session.
  PUT /v1/config thinking=high
    - the save answers applied_now ["thinking"] and asks for no restart;
    - the next request is streamed and asks for thinking with a budget
      under max_tokens, and the interleaved-thinking beta header;
    - the tool round hands back the round's thinking blocks unmodified --
      the signature, and a redacted block -- ahead of the tool_use;
    - every round's thinking arrives as frames tagged with its round, the
      round's first marked; none of it is in the content deltas;
    - GET /v1/sessions/<id> gives each round's thinking on its message,
      and no reasoning_carry; a long round is cut at the cap, marked.
  a request's own "thinking"
    - "off" over the configured level: thinking {type: disabled}.
  a model that refuses the beta header
    - the turn still answers: asked again without the header, thinking
      kept; later requests to that model leave the header out.
  an adaptive-thinking model
    - thinking {type: adaptive, display: summarized}, output_config.effort,
      and on the tool round the blocks with block_binding drop_block and
      its beta header.
  the OpenAI-compatible provider (after a live provider swap)
    - reasoning_effort "high" for a model known to take it; the stream's
      reasoning_content arrives as thinking frames and is kept;
    - a model that refuses reasoning_effort: asked again without it, and
      not sent it again; a model not known to take it is never sent it.
  a stream that thinks and then fails (overloaded), answered by the retry
    - the retry's thinking arrives as the round's first piece again, so a
      client replaces what the failed stream showed; the session keeps the
      retry's thinking, not the failed stream's;
    - when the retry thought nothing, an empty first piece takes the
      round's thinking back, and none is saved.

Needs no network.
usage: thinking_e2e.py <pasclaw-binary>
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

LOG = [None]
SEEN = []          # every request the stand-in got: (path, headers, body)
LOCK = threading.Lock()

T1 = "Round one: I should write the file first."
T2 = "Round two: the file is written, so I can answer."
SIG1, SIG2, RED = "SIG-ROUND-ONE==", "SIG-ROUND-TWO==", "REDACTED-BLOB=="
ANSWER = "The file is written."
BIG = "long thought " * 2000      # 26000 chars: over the cap
STALE = "Stale: this stream is about to break off."
FLAKED = set()     # the models whose first stream already failed


def fail(msg):
    print("FAIL: " + msg)
    if LOG[0] and os.path.exists(LOG[0]):
        print("---- gateway log (tail) ----\n" + "".join(open(LOG[0], errors="replace").readlines()[-25:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def sse(events):
    return "".join("event: %s\ndata: %s\n\n" % (e["type"], json.dumps(e)) for e in events).encode()


class Model(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        hdrs = {k.lower(): v for k, v in self.headers.items()}
        with LOCK:
            SEEN.append((self.path, hdrs, body))
        if self.path.endswith("/messages"):
            self.anthropic(body, hdrs)
        else:
            self.openai(body)

    # ---- Messages API ----
    def anthropic(self, body, hdrs):
        model = body.get("model", "")
        if "nobeta" in model and "anthropic-beta" in hdrs:
            return self.reply(400, json.dumps({"type": "error", "error": {
                "type": "invalid_request_error",
                "message": "Unexpected value(s) `%s` for the `anthropic-beta` header."
                           % hdrs["anthropic-beta"]}}).encode(), "application/json")
        second = any(isinstance(m.get("content"), list) and
                     any(b.get("type") == "tool_result" for b in m["content"])
                     for m in body.get("messages", []))
        if "flaky" in model and body.get("stream") and model not in FLAKED:
            # thinks out loud, then the stream fails: the loop retries
            FLAKED.add(model)
            return self.reply(200, sse([
                {"type": "message_start", "message": {"id": "msg_f", "model": model,
                                                      "usage": {"input_tokens": 1, "output_tokens": 1}}},
                {"type": "content_block_start", "index": 0,
                 "content_block": {"type": "thinking", "thinking": "", "signature": ""}},
                {"type": "content_block_delta", "index": 0,
                 "delta": {"type": "thinking_delta", "thinking": STALE}},
                {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}]),
                "text/event-stream")
        think = (T2 if second else T1)
        if "big" in model and not second:
            think = BIG
        sig = SIG2 if second else SIG1
        blocks = [{"type": "thinking", "thinking": think, "signature": sig}]
        if "nothink" in model:
            blocks = []
        if not second:
            blocks.append({"type": "redacted_thinking", "data": RED})
            blocks.append({"type": "tool_use", "id": "toolu_1", "name": "write_file",
                           "input": {"path": "out.txt", "content": "x"}})
            stop = "tool_use"
        else:
            blocks.append({"type": "text", "text": ANSWER})
            stop = "end_turn"
        usage = {"input_tokens": 10, "output_tokens": 20}
        if not body.get("stream"):
            return self.reply(200, json.dumps({"id": "msg_1", "type": "message", "role": "assistant",
                                               "model": model, "content": blocks, "stop_reason": stop,
                                               "usage": usage}).encode(), "application/json")
        ev = [{"type": "message_start", "message": {"id": "msg_1", "model": model, "usage": usage}}]
        for i, b in enumerate(blocks):
            if b["type"] == "thinking":
                ev.append({"type": "content_block_start", "index": i,
                           "content_block": {"type": "thinking", "thinking": "", "signature": ""}})
                half = len(b["thinking"]) // 2
                for piece in (b["thinking"][:half], b["thinking"][half:]):
                    ev.append({"type": "content_block_delta", "index": i,
                               "delta": {"type": "thinking_delta", "thinking": piece}})
                ev.append({"type": "content_block_delta", "index": i,
                           "delta": {"type": "signature_delta", "signature": b["signature"]}})
            elif b["type"] == "redacted_thinking":
                ev.append({"type": "content_block_start", "index": i, "content_block": b})
            elif b["type"] == "tool_use":
                ev.append({"type": "content_block_start", "index": i,
                           "content_block": {"type": "tool_use", "id": b["id"], "name": b["name"], "input": {}}})
                ev.append({"type": "content_block_delta", "index": i,
                           "delta": {"type": "input_json_delta", "partial_json": json.dumps(b["input"])}})
            else:
                ev.append({"type": "content_block_start", "index": i,
                           "content_block": {"type": "text", "text": ""}})
                ev.append({"type": "content_block_delta", "index": i,
                           "delta": {"type": "text_delta", "text": b["text"]}})
            ev.append({"type": "content_block_stop", "index": i})
        ev.append({"type": "message_delta", "delta": {"stop_reason": stop}, "usage": {"output_tokens": 20}})
        ev.append({"type": "message_stop"})
        self.reply(200, sse(ev), "text/event-stream")

    # ---- Chat Completions ----
    def openai(self, body):
        model = body.get("model", "")
        if "nope" in model and "reasoning_effort" in body:
            return self.reply(400, json.dumps({"error": {
                "message": "Unknown parameter: 'reasoning_effort'.", "type": "invalid_request_error",
                "param": "reasoning_effort", "code": "unknown_parameter"}}).encode(), "application/json")
        second = any(m.get("role") == "tool" for m in body.get("messages", []))
        think = T2 if second else T1
        if second:
            msg, fin = {"role": "assistant", "content": ANSWER}, "stop"
        else:
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c1", "type": "function",
                "function": {"name": "write_file",
                             "arguments": json.dumps({"path": "out.txt", "content": "x"})}}]}
            fin = "tool_calls"
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            half = len(think) // 2
            frames = [{"choices": [{"index": 0, "delta": {"role": "assistant", "reasoning_content": think[:half]}}]},
                      {"choices": [{"index": 0, "delta": {"reasoning_content": think[half:]}}]},
                      {"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}]
            out = "".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n"
            return self.reply(200, out.encode(), "text/event-stream")
        msg = dict(msg, reasoning_content=think)
        self.reply(200, json.dumps({"id": "c", "object": "chat.completion", "model": model,
                                    "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                                    "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode(),
                   "application/json")

    def reply(self, code, out, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-thinking-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    mport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", mport), Model)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    cfg_path = os.path.join(home, "config.json")
    with open(cfg_path, "w") as f:
        json.dump({"providers": [
            {"name": "anth", "kind": "anthropic", "api_base": "http://127.0.0.1:%d" % mport,
             "api_key": "sk-ant-test", "model": "claude-sonnet-4-5"},
            {"name": "oai", "kind": "openai", "api_base": "http://127.0.0.1:%d" % mport,
             "api_key": "sk-test", "model": "gpt-5-mini"}],
            "default_provider": "anth", "default_model": "claude-sonnet-4-5",
            "sandbox": {"workspace": ws}, "permissions_ask_before": "never",
            "auto_router": {"enabled": False}, "prompt_cache": {"warm": False},
            "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
    env = {k: v for k, v in os.environ.items() if k != "PASCLAW_PROFILE"}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    LOG[0] = os.path.join(home, "gateway.log")
    log = open(LOG[0], "w")
    proc = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                            env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    base = "http://127.0.0.1:%d" % gport

    def js(method, path, body=None):
        req = urllib.request.Request(base + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return r.status, json.loads(r.read().decode() or "{}")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode() or "{}")

    def turn(sid, model=None, thinking=None):
        """One streamed chat turn. Returns (thinking frames, content, error,
        the stand-in's requests for it)."""
        with LOCK:
            start = len(SEEN)
        body = {"stream": True, "messages": [{"role": "user", "content": "write the file"}]}
        if model:
            body["model"] = model
        if thinking is not None:
            body["thinking"] = thinking
        req = urllib.request.Request(base + "/v1/chat/completions", method="POST",
                                     data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json", "X-PasClaw-Session": sid})
        try:
            raw = urllib.request.urlopen(req, timeout=90).read().decode("utf-8", "replace")
        except Exception as e:
            fail("the chat stream for %s broke off: %r" % (sid, e))
        frames, content, err = [], "", ""
        for line in raw.split("\n"):
            if line.startswith(": pasclaw-thinking "):
                frames.append(json.loads(line[len(": pasclaw-thinking "):]))
            elif line.startswith("data:") and line[5:].strip() != "[DONE]":
                j = json.loads(line[5:])
                if j.get("error"):
                    err = j["error"].get("message", "error")
                elif j.get("choices"):
                    content += (j["choices"][0].get("delta") or {}).get("content") or ""
        with LOCK:
            reqs = [r for r in SEEN[start:] if r[0].endswith("/messages") or r[0].endswith("/completions")]
        return frames, content, err, reqs

    def joined(frames, rnd):
        return "".join(f["text"] for f in frames if f.get("round") == rnd)

    def shown(frames, rnd):
        """What a client shows for the round: a first piece starts it over."""
        out = ""
        for f in frames:
            if f.get("round") == rnd:
                out = f["text"] if f.get("first") else out + f["text"]
        return out

    def session(sid):
        code, j = js("GET", "/v1/sessions/" + sid)
        if code != 200:
            fail("GET /v1/sessions/%s: %d %r" % (sid, code, j))
        return j

    def put_config(change):
        c = json.load(open(cfg_path))
        c.update(change)
        code, j = js("PUT", "/v1/config", c)
        if code != 200 or not j.get("saved"):
            fail("PUT /v1/config: %d %r" % (code, j))
        return j

    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway never answered /v1/health")

        # ---------------- default: nothing about thinking is sent ----------------
        frames, content, err, reqs = turn("think-default")
        if err or ANSWER not in content:
            fail("the default turn should answer: %r %r" % (err, content[-200:]))
        if len(reqs) != 2:
            fail("the default turn should make two provider requests, made %d" % len(reqs))
        for _, hdrs, body in reqs:
            for key in ("thinking", "output_config"):
                if key in body:
                    fail("with the default level the request must not carry %r: %r" % (key, body.get(key)))
            if body.get("stream") is not True:
                fail("every call is streamed, the default level's too, so bytes flow while a long "
                     "answer is written: %r" % body.get("stream"))
            if "anthropic-beta" in hdrs:
                fail("with the default level there is no anthropic-beta header: %r" % hdrs["anthropic-beta"])
        tool_round = reqs[1][2]["messages"][-2]
        if any(b.get("type") in ("thinking", "redacted_thinking") for b in tool_round["content"]):
            fail("with the default level no thinking block goes back: %r" % tool_round["content"])
        if joined(frames, 1) != T1 or joined(frames, 2) != T2:
            fail("the thinking a default response carries is still shown, per round: %r" % frames)
        if T1 in content or T2 in content:
            fail("thinking must never be in the reply's content: %r" % content)
        ok("default: no thinking, output_config, beta header or streaming in the request; "
           "what the response thought is shown per round")

        # ---------------- thinking=high, live ----------------
        j = put_config({"thinking": "high"})
        if j.get("applied_now") != ["thinking"] or j.get("after_restart") != []:
            fail("thinking is applied now: %r" % j)
        if "restart" in j.get("note", "") or "thinking" not in j.get("note", ""):
            fail("the note names thinking and asks for no restart: %r" % j.get("note"))
        ok("PUT /v1/config thinking=high: applied_now, no restart in the note")

        frames, content, err, reqs = turn("think-high")
        if err or ANSWER not in content:
            fail("the thinking turn should answer: %r %r" % (err, content[-200:]))
        if len(reqs) != 2:
            fail("the thinking turn should make two provider requests, made %d" % len(reqs))
        for _, hdrs, body in reqs:
            th = body.get("thinking") or {}
            if th.get("type") != "enabled" or not isinstance(th.get("budget_tokens"), int):
                fail("thinking=high on this model is a budget: %r" % th)
            if not body.get("max_tokens", 0) > th["budget_tokens"]:
                fail("max_tokens (%r) must stay above the budget (%r)" % (body.get("max_tokens"), th["budget_tokens"]))
            if body.get("stream") is not True:
                fail("a thinking round is streamed so it shows as it is written")
            if "temperature" in body:
                fail("no temperature beside thinking")
            if hdrs.get("anthropic-beta") != "interleaved-thinking-2025-05-14":
                fail("thinking between tool calls needs the beta header on this model: %r" % hdrs.get("anthropic-beta"))
        back = reqs[1][2]["messages"][-2]
        if back.get("role") != "assistant":
            fail("the tool round's assistant turn is second to last: %r" % back)
        want = [{"type": "thinking", "thinking": T1, "signature": SIG1},
                {"type": "redacted_thinking", "data": RED}]
        if back["content"][:2] != want:
            fail("the round's thinking blocks go back unmodified, first:\n  got  %r\n  want %r"
                 % (back["content"][:2], want))
        if back["content"][2].get("type") != "tool_use":
            fail("then the tool_use: %r" % back["content"][2])
        ok("thinking=high: budget under max_tokens, streamed, interleaved beta header; "
           "the tool round hands the thinking and redacted blocks back with the signature")

        if joined(frames, 1) != T1 or joined(frames, 2) != T2:
            fail("each round's thinking arrives tagged with its round: %r" % frames)
        firsts = [f for f in frames if f.get("first")]
        if [f["round"] for f in firsts] != [1, 2] or len(frames) < 4:
            fail("thinking streams in pieces, each round's first marked: %r" % frames)
        if T1 in content or T2 in content or "Round one" in content:
            fail("thinking must never be in the reply's content: %r" % content)
        ok("the stream carries every round's thinking in pieces, tagged and marked; none in the content")

        s = session("think-high")
        msgs = s.get("messages", [])
        called = [m for m in msgs if m.get("tool_calls")]
        final = [m for m in msgs if m.get("role") == "assistant" and not m.get("tool_calls")]
        if not called or called[-1].get("thinking") != T1:
            fail("the saved tool round keeps what it thought: %r" % (called[-1] if called else None))
        if not final or final[-1].get("thinking") != T2 or final[-1].get("content") != ANSWER:
            fail("the saved answer keeps what it thought, apart from its content: %r" % (final[-1] if final else None))
        if "reasoning_carry" in json.dumps(s) or SIG1 in json.dumps(s):
            fail("the provider's reasoning blob is not part of what a reader gets")
        ok("the session gives each round's thinking on its message, the answer's apart from its content")

        frames, content, err, reqs = turn("think-big", model="claude-sonnet-4-5-big")
        if err:
            fail("the long-thinking turn failed: %r" % err)
        saved = [m for m in session("think-big")["messages"] if m.get("tool_calls")][-1].get("thinking", "")
        if len(joined(frames, 1)) != len(BIG):
            fail("the stream carries the whole thinking: %d of %d" % (len(joined(frames, 1)), len(BIG)))
        if not (12000 <= len(saved) < 12500) or not saved.endswith("[thinking truncated]"):
            fail("the saved thinking is cut at the cap and marked: %d chars, ends %r" % (len(saved), saved[-30:]))
        ok("a long round's thinking is saved cut at the cap, with the truncation mark")

        # ---------------- a request's own level ----------------
        frames, content, err, reqs = turn("think-off", thinking="off")
        if err or (reqs[0][2].get("thinking") or {}).get("type") != "disabled":
            fail("a request's thinking:off wins over the configured level: %r %r" % (err, reqs[0][2].get("thinking")))
        if "anthropic-beta" in reqs[0][1]:
            fail("thinking off needs no beta header")
        ok('a request\'s own "thinking": "off" turns it off for that turn')

        # ---------------- a model that refuses the beta header ----------------
        frames, content, err, reqs = turn("think-nobeta", model="claude-opus-4-1-nobeta")
        if err or ANSWER not in content:
            fail("a refused beta header must not break the turn: %r %r" % (err, content[-200:]))
        if "anthropic-beta" not in reqs[0][1] or "anthropic-beta" in reqs[1][1]:
            fail("first with the header, then again without: %r" % [("anthropic-beta" in r[1]) for r in reqs])
        if (reqs[1][2].get("thinking") or {}).get("type") != "enabled":
            fail("the retry keeps thinking, only the header goes: %r" % reqs[1][2].get("thinking"))
        if any("anthropic-beta" in r[1] for r in reqs[2:]):
            fail("the rest of the turn leaves the header out")
        frames, content, err, reqs = turn("think-nobeta-2", model="claude-opus-4-1-nobeta")
        if err or any("anthropic-beta" in r[1] for r in reqs) or len(reqs) != 2:
            fail("the next turn to that model starts without the header: %r"
                 % [("anthropic-beta" in r[1]) for r in reqs])
        ok("a model that refuses the beta header: asked again without it, thinking kept, remembered")

        # ---------------- an adaptive-thinking model ----------------
        frames, content, err, reqs = turn("think-adaptive", model="claude-opus-4-8")
        if err or ANSWER not in content:
            fail("the adaptive turn should answer: %r" % err)
        th = reqs[0][2].get("thinking") or {}
        if th != {"type": "adaptive", "display": "summarized"}:
            fail("an adaptive model gets adaptive thinking with a summary to show: %r" % th)
        if reqs[0][2].get("output_config") != {"effort": "high"}:
            fail("the level is the effort: %r" % reqs[0][2].get("output_config"))
        if "anthropic-beta" in reqs[0][1]:
            fail("no beta header until blocks go back: %r" % reqs[0][1].get("anthropic-beta"))
        th2 = reqs[1][2].get("thinking") or {}
        if th2.get("block_binding") != {"prefix_mismatch_behavior": "drop_block"}:
            fail("blocks go back with drop_block: %r" % th2)
        if reqs[1][1].get("anthropic-beta") != "thinking-binding-controls-2026-08-01":
            fail("and its beta header: %r" % reqs[1][1].get("anthropic-beta"))
        if reqs[1][2]["messages"][-2]["content"][0] != {"type": "thinking", "thinking": T1, "signature": SIG1}:
            fail("the adaptive tool round hands the block back: %r" % reqs[1][2]["messages"][-2]["content"][0])
        ok("an adaptive model: adaptive + summarized + effort; the tool round's blocks with drop_block and its header")

        # ---------------- a stream that thinks, then fails ----------------
        frames, content, err, reqs = turn("think-flaky", model="claude-sonnet-4-5-flaky")
        if err or ANSWER not in content:
            fail("the retry should answer the turn: %r %r" % (err, content[-200:]))
        if not reqs[0][2].get("stream") or not reqs[1][2].get("stream"):
            fail("premise: a failed stream, then the retry, streamed too: %r" % [r[2].get("stream") for r in reqs])
        if STALE not in joined(frames, 1):
            fail("premise: the failed stream's thinking was shown: %r" % frames)
        r1 = [f for f in frames if f.get("round") == 1]
        if {"round": 1, "first": True, "text": ""} not in r1 or r1[-1].get("first") is not True or r1[-1]["text"] != T1:
            fail("the stream's thinking is taken back (an empty first piece), then the retry's "
                 "comes as the round's first piece: %r" % r1)
        if shown(frames, 1) != T1:
            fail("a client replacing on first shows the retry's thinking for the round: %r" % shown(frames, 1))
        s = session("think-flaky")
        saved = [m for m in s["messages"] if m.get("tool_calls")][-1].get("thinking")
        if saved != T1 or "Stale" in json.dumps(s):
            fail("the session keeps the answering retry's thinking, not the failed stream's: %r" % saved)
        ok("a stream that thought and failed: the retry's thinking replaces it live and is what is saved")

        frames, content, err, reqs = turn("think-flaky-none", model="claude-sonnet-4-5-flaky-nothink")
        if err or ANSWER not in content:
            fail("the retry without thinking should answer the turn: %r %r" % (err, content[-200:]))
        r1 = [f for f in frames if f.get("round") == 1]
        if not r1 or STALE not in joined(frames, 1) or r1[-1] != {"round": 1, "first": True, "text": ""}:
            fail("an empty first piece takes the round's thinking back: %r" % r1)
        s = session("think-flaky-none")
        if "thinking" in [m for m in s["messages"] if m.get("tool_calls")][-1] or "Stale" in json.dumps(s):
            fail("nothing is saved as the thinking of a retry that thought nothing: %r" % s["messages"])
        ok("a retry that thought nothing: the round's thinking is taken back, and none is saved")

        # ---------------- the OpenAI-compatible provider ----------------
        j = put_config({"default_provider": "oai", "default_model": "gpt-5-mini"})
        if j.get("applied") is not True:
            fail("the provider swap should go through: %r" % j)
        frames, content, err, reqs = turn("think-oai")
        if err or ANSWER not in content:
            fail("the OpenAI turn should answer: %r %r" % (err, content[-200:]))
        if [r[2].get("reasoning_effort") for r in reqs] != ["high", "high"]:
            fail('thinking=high is reasoning_effort "high" here: %r' % [r[2].get("reasoning_effort") for r in reqs])
        if joined(frames, 1) != T1 or joined(frames, 2) != T2 or T1 in content:
            fail("reasoning_content streams as thinking, per round, not as content: %r" % frames)
        msgs = session("think-oai")["messages"]
        if [m for m in msgs if m.get("tool_calls")][-1].get("thinking") != T1:
            fail("and is kept with the round")
        ok('OpenAI-compatible: reasoning_effort "high"; reasoning_content shown per round and kept')

        frames, content, err, reqs = turn("think-nope", model="gpt-5-nope")
        if err or ANSWER not in content:
            fail("a refused reasoning_effort must not break the turn: %r %r" % (err, content[-200:]))
        sent = ["reasoning_effort" in r[2] for r in reqs]
        if sent != [True, False, False]:
            fail("first with reasoning_effort, then again without, then never: %r" % sent)
        frames, content, err, reqs = turn("think-nope-2", model="gpt-5-nope")
        if err or any("reasoning_effort" in r[2] for r in reqs):
            fail("the next turn to that model leaves it out from the start")
        ok("a model that refuses reasoning_effort: asked again without it, and not sent it again")

        frames, content, err, reqs = turn("think-llama", model="llama-3.3-70b")
        if err or any("reasoning_effort" in r[2] for r in reqs):
            fail("a model not known to take reasoning_effort is never sent it: %r" % err)
        ok("a model not known to take reasoning_effort is not sent it")
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
        log.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("thinking e2e: all checks passed")


if __name__ == "__main__":
    main()
