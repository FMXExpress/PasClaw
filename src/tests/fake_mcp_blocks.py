#!/usr/bin/env python3
"""A stdio MCP server for Studio's MCP tab: one tool with a nested input
schema whose answer has a block of every kind Studio draws (text, text
that is JSON, an image, an embedded resource, a resource link), and one
that answers isError. Speaks the initialize handshake, one JSON message a
line. Used by studio_mcp_e2e.py."""
import base64
import json
import sys

# a 1x1 PNG
PNG = base64.b64encode(bytes.fromhex(
    "89504e470d0a1a0a0000000d4948445200000001000000010806000000"
    "1f15c4890000000d49444154789c6360f8cfc00000030101009c18d2b0"
    "0000000049454e44ae426082")).decode()

SCHEMA = {
    "type": "object",
    "$defs": {"level": {"type": "string", "enum": ["low", "high"]}},
    "properties": {
        "query": {"type": "string", "description": "what to look for"},
        "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 10},
        "level": {"$ref": "#/$defs/level"},
        "filters": {"type": "object", "properties": {
            "kind": {"type": "string", "enum": ["issue", "pr"]},
            "labels": {"type": "array", "items": {"type": "string"}}},
            "required": ["kind"]},
        "people": {"type": "array", "items": {"type": "object", "properties": {
            "login": {"type": "string"}, "admin": {"type": "boolean"}},
            "required": ["login"]}},
        "target": {"oneOf": [{"type": "string", "title": "By URL"},
                             {"type": "object", "properties": {"path": {"type": "string"}}}]},
    },
    "required": ["query"],
}

TOOLS = [
    {"name": "blocks", "description": "answers with every kind of block", "inputSchema": SCHEMA},
    {"name": "broken", "description": "answers with an error", "inputSchema": {"type": "object"}},
]


def answer(name, args):
    if name == "blocks":
        return {"content": [
            {"type": "text", "text": "Found 2 for " + str(args.get("query"))},
            {"type": "text", "text": json.dumps({"args": args})},
            {"type": "image", "data": PNG, "mimeType": "image/png"},
            {"type": "resource", "resource": {"uri": "file:///notes.txt", "mimeType": "text/plain",
                                              "text": "the notes"}},
            {"type": "resource_link", "uri": "https://example.com/item/1", "name": "item 1",
             "description": "the first item"},
        ]}
    return {"isError": True, "content": [{"type": "text", "text": "the backend is down"}]}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        rid = msg.get("id")
        method = msg.get("method")
        if rid is None:
            continue
        p = msg.get("params") or {}
        if method == "initialize":
            res = {"protocolVersion": p.get("protocolVersion") or "2025-06-18",
                   "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-blocks", "version": "1"}}
        elif method == "tools/list":
            res = {"tools": TOOLS}
        elif method == "tools/call":
            res = answer(p.get("name"), p.get("arguments") or {})
        elif method == "ping":
            res = {}
        else:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid, "error": {
                "code": -32601, "message": "Method not found: " + str(method)}}) + "\n")
            sys.stdout.flush()
            continue
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid, "result": res}) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
