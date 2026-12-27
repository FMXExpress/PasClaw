#!/usr/bin/env python3
"""A stdio MCP server whose tools answer with every kind of content block,
for the gateway's /mcp and /v1/mcp/rpc (mcp_rpc_blocks_e2e.py) and the web
UI's MCP tab Try (webui_mcp_try_e2e.js):

  blocks  text, text that is JSON, an image, an audio clip, an embedded
          text resource, an embedded blob resource, a resource link, and
          structuredContent
  broken  isError, with text
  big     a text block, then an image of 5 MB (past the route's cap), then
          a resource link
  rpcfail a JSON-RPC error, not a result

Speaks the initialize handshake, one JSON message a line. ANSWERS is what
each tool returns, so a test can compare the route's result to it exactly
(`--print <tool> [<args JSON>]` writes one as JSON)."""
import base64
import json
import sys

# a 1x1 PNG
PNG = base64.b64encode(bytes.fromhex(
    "89504e470d0a1a0a0000000d4948445200000001000000010806000000"
    "1f15c4890000000d49444154789c6360f8cfc00000030101009c18d2b0"
    "0000000049454e44ae426082")).decode()

TOOLS = [
    {"name": "blocks", "description": "answers with every kind of block",
     "inputSchema": {"type": "object", "properties": {"query": {"type": "string"}}}},
    {"name": "broken", "description": "answers with an error", "inputSchema": {"type": "object"}},
    {"name": "big", "description": "answers with an image too big to pass on", "inputSchema": {"type": "object"}},
    {"name": "rpcfail", "description": "answers with a JSON-RPC error", "inputSchema": {"type": "object"}},
]


def answer(name, args):
    if name == "blocks":
        return {"content": [
            {"type": "text", "text": "Found 2 for " + str(args.get("query"))},
            {"type": "text", "text": json.dumps({"args": args})},
            {"type": "image", "data": PNG, "mimeType": "image/png"},
            {"type": "audio", "data": "UklGRiQAAABXQVZF", "mimeType": "audio/wav"},
            {"type": "resource", "resource": {"uri": "file:///notes.txt", "mimeType": "text/plain",
                                              "text": "the notes"}},
            {"type": "resource", "resource": {"uri": "file:///data.bin", "mimeType": "application/octet-stream",
                                              "blob": "AAECAwQF"}},
            {"type": "resource_link", "uri": "https://example.com/item/1", "name": "item 1",
             "description": "the first item", "mimeType": "text/html"},
        ], "structuredContent": {"count": 2, "items": [{"id": 1, "title": "first"}, {"id": 2, "title": "second"}]}}
    if name == "broken":
        return {"isError": True, "content": [{"type": "text", "text": "the backend is down"}]}
    if name == "big":
        return {"content": [
            {"type": "text", "text": "a big picture follows"},
            {"type": "image", "data": "A" * (5 * 1024 * 1024), "mimeType": "image/png"},
            {"type": "resource_link", "uri": "https://example.com/big.png", "name": "big.png"},
        ]}
    return None


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "--print":
        print(json.dumps(answer(sys.argv[2], json.loads(sys.argv[3]) if len(sys.argv) > 3 else {})))
        return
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
        err = None
        if method == "initialize":
            res = {"protocolVersion": p.get("protocolVersion") or "2025-06-18",
                   "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-rpc-blocks", "version": "1"}}
        elif method == "tools/list":
            res = {"tools": TOOLS}
        elif method == "tools/call" and p.get("name") == "rpcfail":
            err = {"code": -32000, "message": "the upstream refused"}
        elif method == "tools/call":
            res = answer(p.get("name"), p.get("arguments") or {})
            if res is None:
                err = {"code": -32602, "message": "Unknown tool: " + str(p.get("name"))}
        elif method == "ping":
            res = {}
        else:
            err = {"code": -32601, "message": "Method not found: " + str(method)}
        out = {"jsonrpc": "2.0", "id": rid}
        if err:
            out["error"] = err
        else:
            out["result"] = res
        sys.stdout.write(json.dumps(out) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
