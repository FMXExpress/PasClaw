#!/usr/bin/env python3
"""Long model calls, the cached prefix, and what an attached turn shows,
against the real binary and a stand-in Anthropic Messages API.

`pasclaw agent` (no gateway):
  - every model call is streamed (stream: true), so bytes flow while a long
    answer is written instead of the call sitting silent past the
    transport's wait;
  - a stream that breaks off mid-answer (status -1 at the transport) is
    asked again and the turn goes on; a 400 is not asked again;
  - each request goes out as HTTP/1.1;
  - the turn ends with its [tokens ... iters=N] line.

`pasclaw gateway` and `pasclaw agent --attach` (three turns on one
session, two tool rounds each):
  - the system prompt and the tools are byte-identical on every request,
    across the rounds of a turn and across turns;
  - each request's history, without its last text block (the call note),
    is the previous request's history plus what came after it: nothing in
    front of a cache mark ever changes (a new turn leaves out the earlier
    turn's thinking blocks, as the thinking hand-back always has);
  - cache_control sits on the system prompt, the last tool, the last
    stable block of the last message and the previous request's mark --
    never on the call note, which carries the turn's clock, the working
    directory's listing and, from the second round, the progress ledger;
  - the attached terminal shows a thinking line per round and ends the
    turn with the [tokens ... iters=N] line.

usage: provider_long_calls_e2e.py <pasclaw binary>
"""
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

LOCK = threading.Lock()
SEEN = []          # (path, http version, body)
BROKE = set()      # sessions whose first stream was cut off


def fail(msg):
    print("FAIL: " + msg)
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


def rounds_this_turn(msgs):
    n = 0
    for m in reversed(msgs):
        c = m.get("content")
        if isinstance(c, list) and any(b.get("type") == "tool_result" for b in c):
            n += 1
        elif m.get("role") == "user":
            break
    return n


class Model(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with LOCK:
            SEEN.append((self.path, self.request_version, body))
        model = body.get("model", "")
        if "refused" in model:
            out = json.dumps({"type": "error", "error": {"type": "invalid_request_error",
                                                         "message": "bad request"}}).encode()
            return self.send(400, out, "application/json")
        msgs = body.get("messages", [])
        first_text = ""
        for m in msgs:
            if m["role"] == "user" and isinstance(m["content"], list):
                first_text = m["content"][0].get("text", "")
                break
        n = rounds_this_turn(msgs)
        sig = "sig-%d" % len(SEEN)
        if n < 2:
            blocks = [{"type": "thinking", "thinking": "planning step %d" % n, "signature": sig},
                      {"type": "tool_use", "id": "toolu_%d" % len(SEEN), "name": "write_file",
                       "input": {"path": "f%d.txt" % len(SEEN), "content": "x" * 40}}]
            stop = "tool_use"
        else:
            blocks = [{"type": "thinking", "thinking": "wrapping up", "signature": sig},
                      {"type": "text", "text": "DONE-%d" % len(SEEN)}]
            stop = "end_turn"
        usage = {"input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 50,
                 "cache_creation_input_tokens": 10}
        if not body.get("stream"):
            out = json.dumps({"id": "m", "type": "message", "role": "assistant", "model": model,
                              "content": blocks, "stop_reason": stop, "usage": usage}).encode()
            return self.send(200, out, "application/json")
        ev = [{"type": "message_start", "message": {"id": "m", "model": model, "usage": usage}}]
        for i, b in enumerate(blocks):
            if b["type"] == "thinking":
                ev.append({"type": "content_block_start", "index": i,
                           "content_block": {"type": "thinking", "thinking": "", "signature": ""}})
                ev.append({"type": "content_block_delta", "index": i,
                           "delta": {"type": "thinking_delta", "thinking": b["thinking"]}})
                ev.append({"type": "content_block_delta", "index": i,
                           "delta": {"type": "signature_delta", "signature": b["signature"]}})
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
        out = sse(ev)
        if "break once" in first_text and first_text not in BROKE:
            # the answer starts, then the connection drops half way through
            BROKE.add(first_text)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out[:len(out) // 3])
            self.wfile.flush()
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        self.send(200, out, "text/event-stream")

    def send(self, code, out, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def cache_paths(o, p=""):
    out = []
    if isinstance(o, dict):
        if "cache_control" in o:
            out.append(p)
        for k, v in o.items():
            out += cache_paths(v, p + "/" + k)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            out += cache_paths(v, p + "/%d" % i)
    return out


def without_marks(msgs):
    msgs = json.loads(json.dumps(msgs))
    for m in msgs:
        for b in m["content"]:
            b.pop("cache_control", None)
    return msgs


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-long-calls-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    mport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", mport), Model)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [
            {"name": "anth", "kind": "anthropic", "api_base": "http://127.0.0.1:%d" % mport,
             "api_key": "test-key", "model": "claude-opus-5-5"}],
            "default_provider": "anth", "default_model": "claude-opus-5-5", "thinking": "medium",
            "provider_retry_backoff_ms": 50,
            "sandbox": {"workspace": ws}, "permissions_ask_before": "never",
            "auto_router": {"enabled": False}, "prompt_cache": {"warm": False},
            "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}, f)
    env = {k: v for k, v in os.environ.items() if k != "PASCLAW_PROFILE"}
    env.update(PASCLAW_HOME=home, NO_COLOR="1")
    proc = None

    def agent(*args):
        extra = [] if "--attach" in args else ["--no-mcp"]
        p = subprocess.run([binary, "agent"] + extra + list(args), env=env, cwd=home,
                           capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
        return p.returncode, p.stdout + p.stderr

    def take():
        with LOCK:
            out = [r for r in SEEN if r[0].endswith("/messages")]
            del SEEN[:]
        return out

    try:
        # ---------------- local: streamed, a broken stream is asked again ----------------
        take()
        code, out = agent("-m", "break once, then write two files")
        reqs = take()
        if code != 0 or "DONE-" not in out:
            fail("the local turn should finish after the broken stream: %d %s" % (code, out[-1500:]))
        if not all(r[2].get("stream") is True for r in reqs):
            fail("every call of `pasclaw agent` is streamed: %r" % [r[2].get("stream") for r in reqs])
        if len(reqs) != 4:
            fail("the broken call is asked once more, then the turn's three calls: %d requests" % len(reqs))
        if reqs[0][2]["messages"] != reqs[1][2]["messages"]:
            fail("the retry asks the same thing again")
        if not all(r[1] == "HTTP/1.1" for r in reqs):
            fail("each request goes as HTTP/1.1: %r" % [r[1] for r in reqs])
        if not re.search(r"\[tokens in=\d+ out=\d+.*iters=3\]", out):
            fail("the local turn ends with its token line: %s" % out[-600:])
        ok("pasclaw agent: every call streamed over HTTP/1.1; a stream cut off half way is asked "
           "again and the turn finishes (4 requests, iters=3)")

        code, out = agent("--model", "claude-opus-5-5-refused", "-m", "hello")
        reqs = take()
        if len(reqs) != 1:
            fail("a 400 is not asked again: %d requests" % len(reqs))
        ok("a 400 is answered as it is, not retried")

        # ---------------- gateway + attach: three turns ----------------
        log = open(os.path.join(home, "gateway.log"), "w")
        proc = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                                env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen("http://127.0.0.1:%d/v1/health" % gport, timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("the gateway never answered /v1/health")
        take()
        outs = []
        for t in ("one", "two", "three"):
            code, out = agent("--attach", "--session", "cache-s1", "-m", "turn " + t)
            if code != 0 or "DONE-" not in out:
                fail("attached turn %s should finish: %d %s" % (t, code, out[-1500:]))
            outs.append(out)
        reqs = [r[2] for r in take()]
        if len(reqs) != 9:
            fail("three turns of three calls each: %d requests" % len(reqs))

        for i in range(1, len(reqs)):
            if reqs[i]["system"] != reqs[0]["system"]:
                fail("the system prompt is the same on every request: request %d differs" % (i + 1))
            if reqs[i]["tools"] != reqs[0]["tools"]:
                fail("the tools are the same on every request: request %d differs" % (i + 1))
        ok("system prompt and tools byte-identical on all 9 requests, across rounds and turns")

        for i in range(1, len(reqs)):
            prev = without_marks(reqs[i - 1]["messages"])
            cur = without_marks(reqs[i]["messages"])
            if i % 3 == 0:
                # A new turn hands back only its own rounds' thinking blocks
                # (the API ignores an earlier turn's); everything else of the
                # earlier turns is as it was sent.
                for m in prev:
                    m["content"] = [b for b in m["content"] if b.get("type") != "thinking"]
            prev[-1]["content"] = prev[-1]["content"][:-1]   # its call note
            if len(cur) <= len(prev):
                fail("request %d's history grows" % (i + 1))
            head, last = cur[:len(prev) - 1], cur[len(prev) - 1]
            if head != prev[:-1] or last["content"][:len(prev[-1]["content"])] != prev[-1]["content"]:
                fail("request %d's history starts with request %d's, note aside" % (i + 1, i))
        ok("each request's history is the previous one's plus what came after: no cached block changes")

        for i, r in enumerate(reqs):
            paths = cache_paths(r)
            msgs = r["messages"]
            last = len(msgs) - 1
            note = msgs[-1]["content"][-1]
            want = {"/system/0", "/tools/%d" % (len(r["tools"]) - 1),
                    "/messages/%d/content/%d" % (last, len(msgs[-1]["content"]) - 2)}
            if not want <= set(paths):
                fail("request %d marks system, last tool and the last stable block: %r" % (i + 1, paths))
            if "cache_control" in note or note.get("type") != "text":
                fail("request %d: the call note is a text block with no mark: %r" % (i + 1, note))
            if len(paths) > 4:
                fail("at most four marks: %r" % paths)
            if last >= 2 and len(paths) != 4:
                fail("request %d also marks the previous request's last block: %r" % (i + 1, paths))
            if "[current date/time: " not in note["text"] or "top-level entries" not in note["text"]:
                fail("request %d: the note carries the clock and the listing: %r" % (i + 1, note["text"][:300]))
            in_round = i % 3
            if in_round > 0 and "[progress ledger" not in note["text"]:
                fail("request %d: the ledger rides in the note from round 2: %r" % (i + 1, note["text"]))
            if "[progress ledger" in json.dumps(r["system"]):
                fail("the ledger is not in the system prompt")
            earlier = json.dumps(msgs[:-1]) + json.dumps(msgs[-1]["content"][:-1])
            if "[current date/time: " in earlier:
                fail("request %d: the clock is in no stored message" % (i + 1))
        ok("cache_control on system, last tool, last stable block and the previous mark; the note "
           "(clock, listing, ledger) after them, unmarked")

        for t, out in zip(("one", "two", "three"), outs):
            if out.count("(thinking...)") != 3:
                fail("attached turn %s shows a thinking line per round: %s" % (t, out[-1500:]))
            if not re.search(r"\[tokens in=\d+ out=\d+ cache_r=\d+ cache_w=\d+, iters=3\]", out):
                fail("attached turn %s ends with the token line: %s" % (t, out[-800:]))
        ok("pasclaw agent --attach: a thinking line per round and the [tokens ... iters=3] line")
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except Exception:
                proc.kill()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("provider_long_calls_e2e: OK")


main()
