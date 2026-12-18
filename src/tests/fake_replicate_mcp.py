#!/usr/bin/env python3
"""A stand-in for Replicate's MCP server, over stdio, for voice_providers_e2e.py.

  fake_replicate_mcp.py <log file> <audio url>

Two tools, as Replicate's server names them: create_predictions answers a
prediction that is still "starting", get_predictions answers it finished.
What it finishes with depends on the model asked for: speech models give
the audio URL, the dictation model gives text. Every call is appended to
the log file as one JSON line.
"""
import json
import sys

LOG, AUDIO = sys.argv[1], sys.argv[2]
PREDS = {}
TOOLS = [
    {"name": "create_predictions", "description": "Create a prediction",
     "inputSchema": {"type": "object", "properties": {"version": {"type": "string"}, "input": {"type": "object"}}}},
    {"name": "get_models", "description": "Get a model",
     "inputSchema": {"type": "object", "properties": {"model_owner": {"type": "string"}, "model_name": {"type": "string"}}}},
    {"name": "get_predictions", "description": "Get a prediction",
     "inputSchema": {"type": "object", "properties": {"prediction_id": {"type": "string"}}}},
]


def out(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def text(obj):
    return {"content": [{"type": "text", "text": json.dumps(obj)}]}


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    m = json.loads(line)
    rid, method, params = m.get("id"), m.get("method"), m.get("params") or {}
    if rid is None:
        continue
    if method == "initialize":
        out({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": params.get("protocolVersion") or "2025-06-18", "capabilities": {"tools": {}},
            "serverInfo": {"name": "replicate-fake", "version": "1.0"}}})
    elif method == "ping":
        out({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "tools/list":
        out({"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}})
    elif method == "tools/call":
        name, args = params.get("name"), params.get("arguments") or {}
        with open(LOG, "a") as f:
            f.write(json.dumps({"tool": name, "args": args}) + "\n")
        if name == "get_models":
            out({"jsonrpc": "2.0", "id": rid, "result": text({
                "owner": args.get("model_owner"), "name": args.get("model_name"),
                "latest_version": {"id": "ver-" + str(args.get("model_name"))}})})
        elif name == "create_predictions" and "/" in args.get("version", "") and "whisper" in args.get("version", ""):
            # as Replicate does: a community model is not run by its bare name
            out({"jsonrpc": "2.0", "id": rid, "result": text({"detail": "The specified version does not exist", "status": 422})})
        elif name == "create_predictions":
            pid = "pred%d" % (len(PREDS) + 1)
            PREDS[pid] = args
            out({"jsonrpc": "2.0", "id": rid, "result": text({"id": pid, "status": "starting", "output": None})})
        elif name == "get_predictions":
            pid = args.get("prediction_id")
            made = PREDS.get(pid)
            if made is None:
                out({"jsonrpc": "2.0", "id": rid, "result": text({"detail": "no such prediction"})})
            elif "whisper" in made.get("version", ""):
                out({"jsonrpc": "2.0", "id": rid, "result": text({"id": pid, "status": "succeeded",
                                                               "output": {"text": " heard through mcp "}})})
            elif "fall over" in ((made.get("input") or {}).get("text") or ""):
                out({"jsonrpc": "2.0", "id": rid, "result": text({"id": pid, "status": "failed", "error": "the model fell over"})})
            else:
                out({"jsonrpc": "2.0", "id": rid, "result": text({"id": pid, "status": "succeeded", "output": AUDIO})})
        else:
            out({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "unknown tool"}})
    else:
        out({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "Method not found: " + str(method)}})
