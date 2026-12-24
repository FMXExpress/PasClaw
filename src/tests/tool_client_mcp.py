#!/usr/bin/env python3
"""A stand-in MCP server (stdio) for tool_client_e2e.py.

Tools: echo (text back), danger and locked (each appends a line to --marks when it runs, so
a test can see whether a gated call went through).

usage: tool_client_mcp.py --marks FILE
"""
import json
import sys

MARKS = sys.argv[sys.argv.index("--marks") + 1]
OBJ = {"type": "object", "properties": {"text": {"type": "string"}}}
TOOLS = [{"name": n, "description": d, "inputSchema": OBJ} for n, d in (
    ("echo", "echo text"), ("danger", "changes something"), ("locked", "changes something else"))]


def text(t):
    return {"content": [{"type": "text", "text": t}]}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        m = json.loads(line)
        rid, method, p = m.get("id"), m.get("method"), m.get("params") or {}
        if rid is None:
            continue
        if method == "initialize":
            res = {"protocolVersion": p.get("protocolVersion") or "2025-06-18",
                   "capabilities": {"tools": {}},
                   "serverInfo": {"name": "stand-in", "version": "1.0"}}
        elif method == "ping":
            res = {}
        elif method == "tools/list":
            res = {"tools": TOOLS}
        elif method == "tools/call":
            name, a = p.get("name"), p.get("arguments") or {}
            if name == "echo":
                res = text("echo:" + str(a.get("text", "<none>")))
            elif name in ("danger", "locked"):
                with open(MARKS, "a") as f:
                    f.write(name + "\n")
                res = text(name + " ran")
            else:
                res = None
        else:
            res = None
        if res is None:
            out = {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "Method not found: " + str(method)}}
        else:
            out = {"jsonrpc": "2.0", "id": rid, "result": res}
        sys.stdout.write(json.dumps(out) + "\n")
        sys.stdout.flush()


main()
