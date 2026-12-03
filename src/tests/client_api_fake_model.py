#!/usr/bin/env python3
"""A fake OpenAI-compatible model for client_api_tests' chat gateway.

    python3 -I client_api_fake_model.py <port> <log>

Every request's messages are appended to <log> as one JSON line, so the
test can read what the gateway actually sent upstream: the stored turns a
session_context turn was given, the prompt the "system" field was composed
into, and a steer folded in mid-turn.

What it answers, from the newest user message:
  - "list the files", with no tool result after it: a list_dir call (which
    the gateway's "ask" rule holds until someone answers it);
  - "tile the windows": a desktop tool call (tile, then place app:notes);
  - "build a stopwatch": a desktop tool call to build_app;
  - "accents": a reply with accents, a dash and a euro sign;
  - anything else: "answer to <that message>".
"""
import http.server
import json
import sys

PORT = int(sys.argv[1])
LOG = sys.argv[2]


def text(m):
    c = m.get("content")
    if isinstance(c, list):
        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


class Model(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        try:
            body = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            body = {}
        msgs = body.get("messages") or []
        with open(LOG, "a") as f:
            f.write(json.dumps(msgs) + "\n")
        last, after = "", []
        for i, m in enumerate(msgs):
            if m.get("role") == "user":
                last, after = text(m), msgs[i + 1:]
        tool_done = any(m.get("role") == "tool" for m in after)
        if "list the files" in last and not tool_done:
            msg = {"role": "assistant", "content": None,
                   "tool_calls": [{"id": "call_1", "type": "function",
                                   "function": {"name": "list_dir",
                                                "arguments": json.dumps({"path": "."})}}]}
            fin = "tool_calls"
        elif "tile the windows" in last and not tool_done:
            acts = {"actions": [{"do": "tile"},
                                {"do": "place", "key": "app:notes", "at": "right", "size": "half"}]}
            msg = {"role": "assistant", "content": None,
                   "tool_calls": [{"id": "call_2", "type": "function",
                                   "function": {"name": "desktop", "arguments": json.dumps(acts)}}]}
            fin = "tool_calls"
        elif "build a stopwatch" in last and not tool_done:
            acts = {"actions": [{"do": "build_app", "title": "Stopwatch",
                                 "brief": "a stopwatch with lap times"}]}
            msg = {"role": "assistant", "content": None,
                   "tool_calls": [{"id": "call_3", "type": "function",
                                   "function": {"name": "desktop", "arguments": json.dumps(acts)}}]}
            fin = "tool_calls"
        elif "rewrite the notes app" in last and not tool_done:
            # a write into an app's folder: the gateway announces app-updated
            args = {"path": "projects/notes/app/index.html",
                    "content": "<!doctype html><p>notes, rebuilt</p>"}
            msg = {"role": "assistant", "content": None,
                   "tool_calls": [{"id": "call_4", "type": "function",
                                   "function": {"name": "write_file", "arguments": json.dumps(args)}}]}
            fin = "tool_calls"
        elif "accents" in last:
            # non-ASCII, for a client that must decode the stream as UTF-8
            msg, fin = {"role": "assistant", "content": "caf\u00e9 \u2014 na\u00efve, 5 \u20ac"}, "stop"
        else:
            msg, fin = {"role": "assistant", "content": "answer to " + last}, "stop"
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


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Model).serve_forever()
