#!/usr/bin/env python3
"""An MCP server added, changed, turned off or removed while the gateway
runs takes effect with no restart -- when a client says the config changed,
and never under a running turn. Nothing polls config.json.

A fake HTTP MCP server with two tool sets (/a: tool_a and slow, /b: tool_b),
a stdio one, and an OpenAI-style model that calls the tool a message names.
Checked:

  - `pasclaw mcp add` (the CLI, writing config.json while the gateway runs)
    tells the gateway, which connects the server at once: its tools are
    registered and a chat calls one;
  - an edit through PUT /v1/config (another URL) while a turn runs is
    pending: the turn finishes on the old tools, and when it ends the
    server starts again -- the old tools gone, the new ones answering; the
    same for a stdio server, started again with its new arguments;
  - turning it off with nothing running stops it at once and takes its
    tools back; turning it on connects it again;
  - `pasclaw mcp remove` stops it; `pasclaw mcp add` of the same name later
    brings it back;
  - config.json edited by hand is not taken up on its own (no polling):
    GET /v1/mcp says "pending" until POST /v1/mcp/apply (the MCP tab's
    Refresh) applies it;
  - GET /v1/mcp never says "restart".

usage: mcp_live_apply_e2e.py <pasclaw-binary>
       mcp_live_apply_e2e.py --stdio [variant]   (the stdio fake server)
"""
import http.server
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


TOOLSETS = {
    "/a": {"tool_a": "a says hi", "slow": "slow done"},
    "/b": {"tool_b": "b says hi"},
    "/slowlist": {"late_tool": "late"},   # tools/list answers after 3 s
}


class Fake(http.server.BaseHTTPRequestHandler):
    base = ""
    model_log = []
    lock = threading.Lock()

    def log_message(self, *a):
        pass

    def send_json(self, obj, status=200):
        out = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        if self.path in TOOLSETS:
            tools = TOOLSETS[self.path]
            msg = json.loads(raw or b"{}")
            mid, method = msg.get("id"), msg.get("method")
            if mid is None:
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if method == "initialize":
                return self.send_json({"jsonrpc": "2.0", "id": mid, "result": {
                    "protocolVersion": msg.get("params", {}).get("protocolVersion", "2025-06-18"),
                    "capabilities": {"tools": {}}, "serverInfo": {"name": "fake" + self.path, "version": "1"}}})
            if method == "tools/list":
                if self.path == "/slowlist":
                    time.sleep(3)
                return self.send_json({"jsonrpc": "2.0", "id": mid, "result": {"tools": [
                    {"name": t, "description": "A test tool", "inputSchema": {"type": "object", "properties": {}}}
                    for t in tools]}})
            if method == "tools/call":
                name = msg.get("params", {}).get("name")
                if name == "slow":
                    time.sleep(3)
                if name not in tools:
                    return self.send_json({"jsonrpc": "2.0", "id": mid,
                                           "error": {"code": -32602, "message": "no tool " + str(name)}})
                return self.send_json({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": tools[name]}]}})
            return self.send_json({"jsonrpc": "2.0", "id": mid,
                                   "error": {"code": -32601, "message": "method not found"}})
        if self.path == "/v1/chat/completions":
            req = json.loads(raw or b"{}")
            with Fake.lock:
                Fake.model_log.append(req)
            msgs = req.get("messages", [])
            last = msgs[-1] if msgs else {}
            text = last.get("content") if isinstance(last.get("content"), str) else ""
            if last.get("role") == "user" and (text or "").startswith("call "):
                reply = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "call-1", "type": "function",
                    "function": {"name": text.split()[1], "arguments": "{}"}}]}
                finish = "tool_calls"
            else:
                reply = {"role": "assistant", "content": "ok"}
                finish = "stop"
            return self.send_json({"id": "x", "object": "chat.completion", "model": "m",
                                   "choices": [{"index": 0, "message": reply, "finish_reason": finish}],
                                   "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})
        self.send_json({"error": "not found"}, 404)


def serve_stdio(variant):
    """A stdio MCP server: newline-delimited JSON-RPC. slow_s answers after
    3 s; its process has to live until then."""
    tools = {"slow_s": "stdio slow done", "tool_s": "stdio says hi " + variant}
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        mid, method = msg.get("id"), msg.get("method")
        if mid is None:
            continue
        if method == "initialize":
            res = {"result": {"protocolVersion": msg.get("params", {}).get("protocolVersion", "2025-06-18"),
                              "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-stdio", "version": "1"}}}
        elif method == "tools/list":
            res = {"result": {"tools": [{"name": t, "description": "A stdio tool",
                                         "inputSchema": {"type": "object", "properties": {}}} for t in tools]}}
        elif method == "tools/call":
            name = msg.get("params", {}).get("name")
            if name == "slow_s":
                time.sleep(3)
            res = {"result": {"content": [{"type": "text", "text": tools.get(name, "?")}]}}
        else:
            res = {"error": {"code": -32601, "message": "method not found"}}
        sys.stdout.write(json.dumps(dict(res, jsonrpc="2.0", id=mid)) + "\n")
        sys.stdout.flush()


def gw(base, method, path, body=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw or b"{}")
        except ValueError:
            return e.code, {"raw": raw.decode(errors="replace")}
    except (urllib.error.URLError, ConnectionError):
        return 0, {}


def wait_for(what, fn, secs=30):
    end = time.time() + secs
    while time.time() < end:
        v = fn()
        if v:
            return v
        time.sleep(0.25)
    fail("timed out waiting for " + what)


def tool_names(base):
    _, j = gw(base, "GET", "/v1/mcp/tools")
    return json.dumps(j)


def rows(base):
    _, j = gw(base, "GET", "/v1/mcp")
    return j.get("servers", [])


def chat_result(base, tool):
    """Ask the model to call `tool`; the tool result the model got back."""
    n = len(Fake.model_log)
    st, j = gw(base, "POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "call " + tool}]})
    if st != 200:
        return "HTTP %d %r" % (st, j)
    for req in Fake.model_log[n:]:
        for m in req.get("messages", []):
            if m.get("role") == "tool":
                return m.get("content") or ""
    return ""


def stdio_case(base, cli, saved, put):
    cli("add", "live2", sys.executable, os.path.abspath(__file__) + " --stdio one")
    wait_for("live2's tools", lambda: "live2__slow_s" in tool_names(base))
    slow = {}
    t = threading.Thread(target=lambda: slow.setdefault("r", chat_result(base, "live2__slow_s")))
    t.start()
    time.sleep(1.0)
    c = saved()
    for e in c["mcp_servers"]:
        if e["name"] == "live2":
            e["args"] = os.path.abspath(__file__) + " --stdio two"
    m = put(c)
    if not m.get("pending"):
        fail("the stdio server's edit under a running turn was not left pending: %r" % m)
    t.join(30)
    if "stdio slow done" not in slow.get("r", ""):
        fail("a call on the stdio server did not finish: %r" % slow.get("r"))
    wait_for("live2 to answer with its new arguments", lambda: "stdio says hi two" in chat_result(base, "live2__tool_s"))
    cli("remove", "live2")
    wait_for("live2 to stop", lambda: "live2__" not in tool_names(base))
    print("  ok: a stdio server edited under a running turn: the call finished, then the new process answers")


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--stdio":
        return serve_stdio(sys.argv[2] if len(sys.argv) > 2 else "")
    if len(sys.argv) != 2:
        fail("usage: mcp_live_apply_e2e.py <pasclaw-binary>")
    binary = os.path.abspath(sys.argv[1])
    port = free_port()
    Fake.base = "http://127.0.0.1:%d" % port
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    home = tempfile.mkdtemp(prefix="mcp-live-")
    gport = free_port()
    base = "http://127.0.0.1:%d" % gport
    cfg = {"providers": [{"name": "fake", "kind": "openai", "api_base": Fake.base,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "mcp_codemode_default": False, "mcp_progressive_disclosure": False,
           "mcp_servers": []}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="", NO_COLOR="1")
    log = open(os.path.join(home, "gateway.log"), "w")
    p = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1"],
                         env=env, cwd=home, stdout=log, stderr=subprocess.STDOUT)

    def cli(*args):
        r = subprocess.run([binary, "mcp"] + list(args), env=env, cwd=home,
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            fail("pasclaw mcp %s: exit %d: %s %s" % (" ".join(args), r.returncode, r.stdout, r.stderr))
        return r.stdout + r.stderr

    def saved():
        with open(os.path.join(home, "config.json")) as f:
            return json.load(f)

    def put(c):
        st, j = gw(base, "PUT", "/v1/config", c)
        if st != 200:
            fail("PUT /v1/config: %d %r" % (st, j))
        return j.get("mcp", {})

    try:
        wait_for("the gateway", lambda: gw(base, "GET", "/v1/health")[0] == 200 if p.poll() is None else fail("gateway exited"))
        _, j = gw(base, "GET", "/v1/mcp")
        if not j.get("live_apply"):
            fail("the gateway does not apply MCP changes live: %r" % j)

        # 1. the CLI adds a server while the gateway runs, and tells it
        out = cli("add", "live1", Fake.base + "/a")
        if "the running gateway applied it" not in out:
            fail("`pasclaw mcp add` did not tell the running gateway: " + out)
        wait_for("live1's tools after `pasclaw mcp add`", lambda: "live1__tool_a" in tool_names(base))
        res = chat_result(base, "live1__tool_a")
        if "a says hi" not in res:
            fail("a chat could not call the added server's tool: %r" % res)
        if any(r.get("apply") for r in rows(base)):
            fail("GET /v1/mcp asks for a restart: %r" % rows(base))
        print("  ok: `pasclaw mcp add` while the gateway runs: connected, its tools registered, a chat calls one")

        # 2. an edit while a turn runs: pending until the turn ends
        slow = {}
        t = threading.Thread(target=lambda: slow.setdefault("r", chat_result(base, "live1__slow")))
        t.start()
        time.sleep(1.0)
        c = saved()
        c["mcp_servers"][0]["cmd"] = Fake.base + "/b"
        m = put(c)
        if not m.get("pending") or m.get("connected") or m.get("restart"):
            fail("an edit saved under a running turn was not left pending: %r" % m)
        if "live1__tool_a" not in tool_names(base):
            fail("an edit was applied under a running turn: " + tool_names(base)[:300])
        if [r.get("apply") for r in rows(base) if r.get("name") == "live1"] != ["pending"]:
            fail("GET /v1/mcp does not say the edit is pending: %r" % rows(base))
        t.join(30)
        if "slow done" not in slow.get("r", ""):
            fail("the running call did not finish: %r" % slow.get("r"))
        wait_for("live1's new tools once the turn ended", lambda: "live1__tool_b" in tool_names(base))
        if "live1__tool_a" in tool_names(base) or "live1__slow" in tool_names(base):
            fail("the old URL's tools are still registered: " + tool_names(base)[:400])
        res = chat_result(base, "live1__tool_b")
        if "b says hi" not in res:
            fail("the edited server's tool did not answer: %r" % res)
        print("  ok: an edit (another URL) under a running turn waits for it, then starts the server again: old tools gone, new ones answer")

        # 2b. the same with a stdio server: its old process lives until the call ends
        # (SKIP_STDIO: a Windows build under Wine cannot start this Linux python)
        if os.environ.get("SKIP_STDIO"):
            print("  skip: the stdio server case (SKIP_STDIO)")
        else:
            stdio_case(base, cli, saved, put)


        # 3. off, then on (nothing running: at once)
        c = saved()
        c["mcp_servers"][0]["enabled"] = False
        m = put(c)
        if m.get("pending"):
            fail("a save with no turn running was left pending: %r" % m)
        if "live1" not in m.get("stopped", []) or m.get("restart"):
            fail("turning it off was not applied live: %r" % m)
        if "live1__" in tool_names(base):
            fail("a server turned off kept its tools: " + tool_names(base)[:400])
        row = [r for r in rows(base) if r.get("name") == "live1"]
        if not row or row[0].get("state") or row[0].get("apply"):
            fail("GET /v1/mcp for a server turned off: %r" % row)
        c["mcp_servers"][0]["enabled"] = True
        m = put(c)
        if "live1" not in m.get("connected", []):
            fail("turning it on was not applied live: %r" % m)
        wait_for("live1's tools after turning it on", lambda: "live1__tool_b" in tool_names(base))
        print("  ok: turned off, it stops and its tools go; turned on, it connects again")

        # 4. the CLI removes it, then adds it back
        cli("remove", "live1")
        wait_for("live1 to stop after `pasclaw mcp remove`", lambda: "live1__" not in tool_names(base))
        if any(r.get("name") == "live1" for r in rows(base)):
            fail("a removed server is still listed: %r" % rows(base))
        cli("add", "live1", Fake.base + "/a")
        wait_for("live1 back after another `pasclaw mcp add`", lambda: "live1__tool_a" in tool_names(base))
        res = chat_result(base, "live1__tool_a")
        if "a says hi" not in res:
            fail("the server added back did not answer: %r" % res)
        print("  ok: `pasclaw mcp remove` stops it; added again, it comes back")

        # 5. a hand edit: nothing polls; POST /v1/mcp/apply takes it up
        c = saved()
        c["mcp_servers"].append({"name": "live3", "cmd": Fake.base + "/b", "args": "", "enabled": True,
                                 "codemode": False})
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(c, f, indent=2)
        time.sleep(4)
        if "live3__" in tool_names(base):
            fail("a hand edit was taken up with no client asking (polling?)")
        if [r.get("apply") for r in rows(base) if r.get("name") == "live3"] != ["pending"]:
            fail("GET /v1/mcp does not mark the hand-edited server pending: %r" % rows(base))
        st, j = gw(base, "POST", "/v1/mcp/apply", {})
        if st != 200 or not j.get("applied") or "live3" not in j.get("connected", []):
            fail("POST /v1/mcp/apply did not apply the hand edit: %d %r" % (st, j))
        wait_for("live3's tools after POST /v1/mcp/apply", lambda: "live3__tool_b" in tool_names(base))
        print("  ok: a hand edit waits (nothing polls) until POST /v1/mcp/apply -- the MCP tab's Refresh")

        # 6. servers "pair" and "pair__sub": stopping or restarting "pair" leaves
        # "pair__sub"'s tools, which also start with "pair__"
        c = saved()
        c["mcp_servers"] += [
            {"name": "pair", "cmd": Fake.base + "/a", "args": "", "enabled": True, "codemode": False},
            {"name": "pair__sub", "cmd": Fake.base + "/b", "args": "", "enabled": True, "codemode": False}]
        put(c)
        wait_for("pair's and pair__sub's tools",
                 lambda: "pair__tool_a" in tool_names(base) and "pair__sub__tool_b" in tool_names(base))
        c = saved()
        [s for s in c["mcp_servers"] if s["name"] == "pair"][0]["cmd"] = Fake.base + "/b"
        m = put(c)
        if "pair" not in m.get("connected", []):
            fail("editing pair did not start it again: %r" % m)
        wait_for("pair's new tools", lambda: "pair__tool_b" in tool_names(base))
        if "pair__sub__tool_b" not in tool_names(base):
            fail("starting pair again took pair__sub's tools: " + tool_names(base)[:500])
        c = saved()
        [s for s in c["mcp_servers"] if s["name"] == "pair"][0]["enabled"] = False
        m = put(c)
        if "pair" not in m.get("stopped", []):
            fail("turning pair off was not applied: %r" % m)
        names = tool_names(base)
        if "pair__tool_b" in names:
            fail("pair turned off kept its tools: " + names[:500])
        if "pair__sub__tool_b" not in names:
            fail("stopping pair took pair__sub's tools: " + names[:500])
        res = chat_result(base, "pair__sub__tool_b")
        if "b says hi" not in res:
            fail("pair__sub's tool stopped answering: %r" % res)
        print("  ok: stopping or restarting \"pair\" leaves \"pair__sub\"'s tools")

        # 7. a list that comes in late for earlier settings does not replace the
        # new settings' tool cache (the next start registers from it)
        c = saved()
        c["mcp_servers"].append({"name": "cachey", "cmd": Fake.base + "/slowlist", "args": "",
                                 "enabled": True, "codemode": False})
        put(c)
        time.sleep(0.8)   # connected, its tools/list under way
        c = saved()
        [s for s in c["mcp_servers"] if s["name"] == "cachey"][0]["cmd"] = Fake.base + "/b"
        put(c)
        wait_for("cachey's tools from its new URL", lambda: "cachey__tool_b" in tool_names(base))
        time.sleep(4)     # the old list has come in by now
        if "cachey__late_tool" in tool_names(base):
            fail("the late list for the old URL registered its tools: " + tool_names(base)[:500])
        with open(os.path.join(home, "mcp-cache", "cachey.json")) as f:
            cache = f.read()
        if "late_tool" in cache or "tool_b" not in cache:
            fail("the late list for the old URL replaced the tool cache: " + cache[:300])
        print("  ok: a late tools/list for earlier settings leaves the new settings' cache")
    finally:
        p.terminate()
        try:
            p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            p.kill()
        log.close()
        if os.environ.get("KEEP"):
            print("  kept " + home)
        else:
            shutil.rmtree(home, ignore_errors=True)
        srv.shutdown()
    print("mcp_live_apply_e2e: OK")


if __name__ == "__main__":
    main()
