#!/usr/bin/env python3
"""The gateway's /v1/mcp/rpc (and /mcp) passes another MCP server's
tools/call result on as that server gave it.

Against the real binary and a stdio stand-in MCP server
(fake_mcp_rpc_blocks.py), one gateway started with --mcp-allow-write:

  - tools/call of a tool whose answer holds text, JSON text, an image, an
    audio clip, an embedded text resource, an embedded blob resource, a
    resource link and structuredContent: the route's result is exactly the
    server's (every block, in order, unchanged), for /v1/mcp/rpc and /mcp,
    and a 2026-07-28 caller gets the same plus resultType;
  - an isError answer comes back with isError and its text, not as a plain
    answer;
  - an image of 5 MB is left out, the block replaced by a text block that
    says what and why (with _meta["pasclaw/omitted"]); the blocks around
    it pass on, and the response stays small;
  - the server's JSON-RPC error comes back as a tool error (isError, its
    message), as before;
  - a built-in read-only tool still answers through the registry;

and one started without it:

  - tools/list leaves the MCP server's tools out, and tools/call of one is
    the JSON-RPC error -32601 "tool not exposed: <name> (it is not
    read-only ...)", naming --mcp-allow-write, with error.data.reason
    "not_read_only"; an unknown name says "unknown".

usage: mcp_rpc_blocks_e2e.py <pasclaw-binary>
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
FAKE = os.path.join(HERE, "fake_mcp_rpc_blocks.py")


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def post(base, path, body, timeout=60):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, raw
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def get(base, path):
    try:
        with urllib.request.urlopen(base + path, timeout=10) as r:
            return r.status, json.loads(r.read() or b"{}")
    except (urllib.error.URLError, ConnectionError, ValueError):
        return 0, {}


def rpc(base, method, params=None, path="/v1/mcp/rpc", rid=1):
    st, raw = post(base, path, {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}})
    if st != 200:
        fail("%s %s: HTTP %d %r" % (path, method, st, raw[:300]))
    return json.loads(raw), len(raw)


def expected(tool, args=None):
    out = subprocess.run([sys.executable, "-I", FAKE, "--print", tool, json.dumps(args or {})],
                         capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def start(binary, tag, extra):
    home = tempfile.mkdtemp(prefix="mcp-rpc-blocks-" + tag + "-")
    port = free_port()
    cfg = {"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:9/v1",
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "mcp_codemode_default": False, "mcp_progressive_disclosure": False,
           "mcp_servers": [{"name": "blk", "cmd": sys.executable, "args": '-I "%s"' % FAKE,
                            "enabled": True, "codemode": False}]}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="", NO_COLOR="1")
    log = open(os.path.join(home, "gateway.log"), "w")
    p = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"] + extra,
                         env=env, cwd=home, stdout=log, stderr=subprocess.STDOUT)
    base = "http://127.0.0.1:%d" % port
    end = time.time() + 40
    while time.time() < end:
        if p.poll() is not None:
            fail("the %s gateway exited: %s" % (tag, open(os.path.join(home, "gateway.log")).read()[-2000:]))
        st, j = get(base, "/v1/mcp")
        if st == 200 and any(s.get("name") == "blk" and s.get("state") == "ready" for s in j.get("servers", [])):
            return p, home, base
        time.sleep(0.25)
    fail("the %s gateway's MCP server did not get ready: %s" % (tag, open(os.path.join(home, "gateway.log")).read()[-2000:]))


def main():
    if len(sys.argv) != 2:
        fail("usage: mcp_rpc_blocks_e2e.py <pasclaw-binary>")
    binary = os.path.abspath(sys.argv[1])
    procs = []
    try:
        p, home, base = start(binary, "write", ["--mcp-allow-write"])
        procs.append((p, home))

        j, _ = rpc(base, "tools/list")
        names = [t["name"] for t in j["result"]["tools"]]
        if "blk__blocks" not in names:
            fail("tools/list with --mcp-allow-write lacks blk__blocks: %r" % names)

        args = {"query": "cats"}
        want = expected("blocks", args)
        for path in ("/v1/mcp/rpc", "/mcp"):
            j, _ = rpc(base, "tools/call", {"name": "blk__blocks", "arguments": args}, path=path, rid=7)
            if j.get("id") != 7 or "error" in j:
                fail("%s tools/call blk__blocks: %r" % (path, j))
            if j["result"] != want:
                fail("%s: the result is not the server's.\n got: %s\nwant: %s" % (
                    path, json.dumps(j["result"])[:1500], json.dumps(want)[:1500]))
        kinds = [b["type"] for b in want["content"]]
        print("  ok: tools/call passes the server's result on whole: %s + structuredContent, on /v1/mcp/rpc and /mcp"
              % ", ".join(kinds))

        j, _ = rpc(base, "tools/call", {"name": "blk__blocks", "arguments": args,
                                        "_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}})
        res = dict(j["result"])
        if res.pop("resultType", None) != "complete" or res != want:
            fail("a 2026-07-28 call: %s" % json.dumps(j["result"])[:600])
        print("  ok: a 2026-07-28 caller gets the same result, with resultType")

        j, _ = rpc(base, "tools/call", {"name": "blk__broken", "arguments": {}})
        if j["result"] != expected("broken"):
            fail("isError: %r" % j)
        print("  ok: an isError answer keeps isError and its text: %r" % j["result"]["content"][0]["text"])

        j, size = rpc(base, "tools/call", {"name": "blk__big", "arguments": {}})
        blocks = j["result"]["content"]
        if size > 64 * 1024:
            fail("the 5 MB image was passed on: the response is %d bytes" % size)
        if [b["type"] for b in blocks] != ["text", "text", "resource_link"]:
            fail("the big result's blocks: %r" % [b.get("type") for b in blocks])
        note = blocks[1]
        if not note["text"].startswith("[image (image/png, 3.8 MB) left out: larger than the 3.0 MB"):
            fail("the note for the left-out image: %r" % note["text"])
        om = (note.get("_meta") or {}).get("pasclaw/omitted") or {}
        if om.get("type") != "image" or om.get("mimeType") != "image/png" or om.get("bytes") != 5 * 1024 * 1024 * 3 // 4:
            fail("_meta pasclaw/omitted: %r" % note.get("_meta"))
        if blocks[0]["text"] != "a big picture follows" or blocks[2]["uri"] != "https://example.com/big.png":
            fail("the blocks around the left-out image: %r" % blocks)
        print("  ok: a 5 MB image is left out with a note (%d-byte response): %r" % (size, note["text"]))

        j, _ = rpc(base, "tools/call", {"name": "blk__rpcfail", "arguments": {}})
        r = j.get("result") or {}
        if "error" in j or not r.get("isError") or "[error]" not in r["content"][0]["text"]:
            fail("the server's JSON-RPC error: %r" % j)
        print("  ok: the server's JSON-RPC error is a tool error, as before: %r" % r["content"][0]["text"])

        # a built-in read-only tool still answers through the registry
        j, _ = rpc(base, "tools/list")
        builtin = [n for n in (t["name"] for t in j["result"]["tools"]) if n == "memory_search"]
        if builtin:
            j, _ = rpc(base, "tools/call", {"name": "memory_search", "arguments": {"query": "x"}})
            if "result" not in j or j["result"]["content"][0]["type"] != "text":
                fail("memory_search through /v1/mcp/rpc: %r" % j)
            print("  ok: a built-in tool answers as before")

        p, home, base = start(binary, "readonly", [])
        procs.append((p, home))
        j, _ = rpc(base, "tools/list")
        names = [t["name"] for t in j["result"]["tools"]]
        if any(n.startswith("blk__") for n in names):
            fail("tools/list without --mcp-allow-write lists the MCP server's tools: %r" % names)
        j, _ = rpc(base, "tools/call", {"name": "blk__blocks", "arguments": {}})
        e = j.get("error") or {}
        if e.get("code") != -32601 or not e.get("message", "").startswith("tool not exposed: blk__blocks (it is not read-only") \
                or "--mcp-allow-write" not in e.get("message", "") \
                or (e.get("data") or {}).get("reason") != "not_read_only" or (e.get("data") or {}).get("tool") != "blk__blocks":
            fail("the refusal: %r" % j)
        print("  ok: without --mcp-allow-write: %r, reason %s" % (e["message"], e["data"]["reason"]))
        j, _ = rpc(base, "tools/call", {"name": "nope__nothing", "arguments": {}})
        if (j.get("error") or {}).get("data", {}).get("reason") != "unknown":
            fail("an unknown tool's refusal: %r" % j)
        print("  ok: an unknown tool's refusal says so")
        print("mcp_rpc_blocks_e2e: OK")
    finally:
        for p, home in procs:
            p.terminate()
            try:
                p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill()
            shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
