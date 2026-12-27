#!/usr/bin/env python3
"""Studio's MCP tab against a real gateway and a stand-in stdio MCP server
(fake_mcp_blocks.py), through the tab's own FMX-free code
(studio_mcp_view, built from studio/PasclawMcpForm.pas):

  - the Tool page's form, from the schema GET /v1/mcp/tools gives: the
    fields it finds, a missing required field refused before Invoke, and
    filled-in nested arguments written out as JSON;
  - those arguments sent as Studio sends them (POST /v1/mcp/rpc,
    tools/call): the server gets them, and the gateway answers with the
    server's text blocks;
  - the stand-in server's own answer, with a block of every kind, drawn a
    block a card: text, JSON text, a picture (its bytes read back), an
    embedded resource and a web link (openable); its isError answer
    marked as an error;
  - a gateway that does not expose the tool: the JSON-RPC error shown as
    one, not as an empty result;
  - Refresh's POST /v1/mcp/apply answers 200 on a gateway that applies
    config.json live.

usage: studio_mcp_e2e.py <pasclaw-binary> <studio_mcp_view-binary>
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
FAKE = os.path.join(HERE, "fake_mcp_blocks.py")


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def http(port, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), data=data, method=method,
                                 headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        r = urllib.request.urlopen(req, timeout=15)
        return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def start_gateway(binary, home, port, extra):
    cfg = {"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:9/v1",
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "mcp_progressive_disclosure": False, "mcp_codemode_default": False,
           "gateway": {"port": port, "bind_addr": "127.0.0.1"},
           "mcp_servers": [{"name": "blk", "cmd": sys.executable, "args": '"%s"' % FAKE,
                            "enabled": True, "codemode": False}]}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    log = open(os.path.join(home, "gateway.log"), "w")
    gw = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"] + extra,
                          env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    for _ in range(120):
        try:
            st, text = http(port, "GET", "/v1/mcp")
            if st == 200 and json.loads(text)["servers"][0].get("state") == "ready":
                return gw
        except Exception:
            pass
        time.sleep(0.25)
    gw.terminate()
    fail("the stand-in MCP server never became ready:\n" + open(os.path.join(home, "gateway.log")).read()[-2000:])


def stop(gw):
    gw.terminate()
    try:
        gw.wait(timeout=20)
    except Exception:
        gw.kill()


def view(viewer, home, *args):
    r = subprocess.run([viewer] + list(args), capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        fail("studio_mcp_view %r: exit %d\n%s%s" % (args, r.returncode, r.stdout, r.stderr))
    return r.stdout.splitlines()


def put(home, name, text):
    p = os.path.join(home, name)
    with open(p, "w") as f:
        f.write(text)
    return p


def call(port, name, args):
    return http(port, "POST", "/v1/mcp/rpc", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                             "params": {"name": name, "arguments": args}})


def main():
    binary, viewer = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    home = tempfile.mkdtemp(prefix="pasclaw-studio-mcp-e2e-")
    gw = None
    try:
        port = free_port()
        gw = start_gateway(binary, home, port, ["--mcp-allow-write"])

        # 1. The form from the tools list.
        st, text = http(port, "GET", "/v1/mcp/tools")
        tools = {t["name"]: t for t in json.loads(text)["tools"]}
        if "blk__blocks" not in tools:
            fail("no blk__blocks in /v1/mcp/tools: %r" % list(tools))
        schema = put(home, "schema.json", json.dumps(tools["blk__blocks"]))
        out = view(viewer, home, "form", schema, put(home, "a0.json", "{}"))
        if out[0] != "fields=9":
            fail("form fields: %r" % out)
        if "problem=query: Required." not in out:
            fail("an empty query is not refused: %r" % out)
        print("  ok: the form finds the nested fields and refuses a missing required one")
        args = {"query": "bugs", "limit": 5, "level": "high", "filters": {"kind": "pr", "labels": ["a", "b"]},
                "people": [{"login": "ada", "admin": True}], "target": "https://example.com/x"}
        out = view(viewer, home, "form", schema, put(home, "a1.json", json.dumps(args)))
        problems = [l for l in out if l.startswith("problem=")]
        if problems:
            fail("filled form has problems: %r" % out)
        sent = json.loads(out[-1][len("json="):])
        if sent != args:
            fail("form JSON %r != %r" % (sent, args))
        print("  ok: nested arguments go through the form unchanged")

        # 2. Invoke as Studio does. The gateway hands an MCP server's answer
        #    on whole (#812): text, JSON, picture, resource and link, each
        #    drawn as its own card.
        st, text = call(port, "blk__blocks", sent)
        out = view(viewer, home, "result", put(home, "r1.json", text), str(st))
        kinds = [l.split("|")[0] for l in out[1:]]
        if out[0] != "headline=The tool answered in 5 parts error=0" or \
                kinds != ["block=text", "block=json", "block=image", "block=resource", "block=link"] \
                or "Found 2 for bugs" not in out[1]:
            fail("invoke through the gateway: %r\n%s" % (out, text[:1500]))
        if '\\"query\\": \\"bugs\\"' not in text:
            fail("the server did not get the form's arguments: %s" % text[:800])
        print("  ok: Invoke through /v1/mcp/rpc reaches the server with the form's arguments")

        #    The server's own answer, every block kind, as the Result page
        #    draws it: straight from the stand-in server over stdio.
        p = subprocess.run([sys.executable, FAKE], input=json.dumps(
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call",
             "params": {"name": "blocks", "arguments": sent}}) + "\n",
            capture_output=True, text=True, timeout=30)
        out = view(viewer, home, "result", put(home, "r1b.json", p.stdout), "200")
        if out[0] != "headline=The tool answered in 5 parts error=0":
            fail("headline: %r\n%s" % (out, p.stdout[:1500]))
        kinds = [l.split("|")[0] for l in out[1:]]
        if kinds != ["block=text", "block=json", "block=image", "block=resource", "block=link"]:
            fail("blocks: %r" % out)
        img = out[3].split("|")
        if img[2] != "image/png" or img[5] != "70":
            fail("image block: %r" % out[3])
        res = out[4].split("|")
        if res[3] != "file:///notes.txt" or res[4] != "the notes" or res[6] != "0":
            fail("resource block: %r" % out[4])
        link = out[5].split("|")
        if link[3] != "https://example.com/item/1" or link[6] != "1":
            fail("link block: %r" % out[5])
        print("  ok: text, JSON, picture, resource and link each drawn as their own card")

        #    isError, from the server itself and through the gateway, which
        #    keeps the flag (#812).
        p = subprocess.run([sys.executable, FAKE], input=json.dumps(
            {"jsonrpc": "2.0", "id": 8, "method": "tools/call",
             "params": {"name": "broken", "arguments": {}}}) + "\n",
            capture_output=True, text=True, timeout=30)
        text = p.stdout
        out = view(viewer, home, "result", put(home, "r2.json", text), "200")
        if out[0] != "headline=The tool reported an error error=1" or not out[1].startswith("block=error|") \
                or "the backend is down" not in out[1]:
            fail("isError answer: %r\n%s" % (out, text[:800]))
        print("  ok: a tool's isError answer is marked as an error")
        st, text = call(port, "blk__broken", {})
        out = view(viewer, home, "result", put(home, "r2b.json", text), str(st))
        if out[0] != "headline=The tool reported an error error=1" or "the backend is down" not in "".join(out):
            fail("isError through the gateway: %r\n%s" % (out, text[:800]))
        print("  ok: an isError answer through /v1/mcp/rpc is marked as an error too")

        # 3. Refresh's apply.
        st, text = http(port, "POST", "/v1/mcp/apply", {})
        if st != 200:
            fail("POST /v1/mcp/apply: HTTP %d %s" % (st, text[:300]))
        print("  ok: POST /v1/mcp/apply answers 200 (Refresh: config.json taken up)")
        stop(gw)
        gw = None

        # 4. A gateway that does not expose the tool: an error, shown as one.
        port = free_port()
        gw = start_gateway(binary, home, port, [])
        st, text = call(port, "blk__blocks", {"query": "x"})
        out = view(viewer, home, "result", put(home, "r3.json", text), str(st))
        if not out[0].startswith("headline=Error -32601") or not out[0].endswith("error=1") \
                or "tool not exposed" not in "\n".join(out):
            fail("not-exposed answer: %r\n%s" % (out, text[:800]))
        print("  ok: a refused call shows the gateway's JSON-RPC error")
    finally:
        if gw is not None:
            stop(gw)
        shutil.rmtree(home, ignore_errors=True)
    print("studio_mcp_e2e: OK")


if __name__ == "__main__":
    main()
