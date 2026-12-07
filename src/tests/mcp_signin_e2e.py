#!/usr/bin/env python3
"""An MCP server that wants OAuth, signed in to through the gateway: what
the web UI's MCP tab, the desktops' Needs you and the agent's mcp_sign_in
all use, instead of `pasclaw mcp auth` in a terminal.

One fake plays every remote party, shaped like a Supabase-hosted MCP
server (Pulado): protected-resource metadata, an authorization server whose
issuer has a path (/auth/v1), dynamic client registration, an authorize
endpoint that consents at once (302 to the redirect_uri), a token endpoint,
the MCP endpoint (401 + WWW-Authenticate until it gets the token), and an
OpenAI-style model that logs each request and, asked to "use arcade", calls
mcp_sign_in. Checked:

  - a server answering 401 is listed with needs_auth, and in GET
    /v1/needs-you's sign_ins;
  - a chat's system text names it as waiting for a sign-in, and the chat
    has the mcp_sign_in tool;
  - the agent's mcp_sign_in returns the authorize link; a browser following
    it comes back to the loopback redirect, the gateway stores the tokens
    and connects the server again without a restart: it is ready and its
    tools are registered; the note and the Needs-you entry are gone;
  - POST /v1/mcp/auth for a second server answers the authorize URL, again
    the same one while it waits; an address from another sign-in is
    refused and the sign-in keeps waiting; the address the browser ended on,
    pasted (POST /v1/mcp/auth/redirect), completes it;
  - a server with its own Authorization is not signed in to; reconnecting a
    ready server is refused;
  - an authorization server whose authorize endpoint is not a web address
    ("javascript:...") is refused before anything is registered, and no
    link is handed out.

Where the metadata is, as servers differ: arcade is Pulado's shape -- its
path-scoped address answers 406 and its 401 points at the origin's; arcade2's
401 points at a page that answers 200 with HTML, not JSON (a site's catch-all
route), and the path-scoped address has the document; evil's 401 points
nowhere and only the path-scoped address has it. The authorization server
answers RFC 8414's address with 200 and HTML too, and publishes at the
issuer's path with the well-known appended, as Supabase can. A 200 that is not
JSON is passed over like any other miss.

usage: mcp_signin_e2e.py <pasclaw-binary>
       mcp_signin_e2e.py --fake <port-file>   (only the fake, for the web UI test)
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
import urllib.parse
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


TOKENS = {"/mcp": "tok-arcade", "/mcp2": "tok-arcade2", "/mcp3": "tok-never"}
# protected-resource metadata: address -> the resource it describes (406: refused)
META = {"/.well-known/oauth-protected-resource": "/mcp",
        "/.well-known/oauth-protected-resource/mcp": 406,
        "/meta/mcp2": "html",
        "/.well-known/oauth-protected-resource/mcp2": "/mcp2",
        "/.well-known/oauth-protected-resource/mcp3": "/mcp3"}
HTML = b"<!doctype html><html><body><div id=root></div></body></html>"
# what each MCP endpoint's 401 points at (None: no resource_metadata)
HINTS = {"/mcp": "/.well-known/oauth-protected-resource", "/mcp2": "/meta/mcp2", "/mcp3": None}


class Fake(http.server.BaseHTTPRequestHandler):
    base = ""
    model_log = []
    registrations = []
    token_forms = []
    lock = threading.Lock()

    def log_message(self, *a):
        pass

    def send_json(self, obj, status=200, headers=None):
        out = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(out)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        res = META.get(u.path)
        if res == 406:
            return self.send_json({"error": "not acceptable"}, 406)
        if res == "html" or u.path == "/.well-known/oauth-authorization-server/auth/v1":
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(HTML)))
            self.end_headers()
            self.wfile.write(HTML)
            return
        if res:
            # /mcp3 names an authorization server with a hostile endpoint
            asp = "/evil/v1" if res == "/mcp3" else "/auth/v1"
            return self.send_json({"resource": Fake.base + res,
                                   "authorization_servers": [Fake.base + asp],
                                   "bearer_methods_supported": ["header"]})
        if u.path == "/auth/v1/.well-known/oauth-authorization-server":
            iss = Fake.base + "/auth/v1"
            return self.send_json({
                "issuer": iss,
                "authorization_endpoint": iss + "/oauth/authorize",
                "token_endpoint": iss + "/oauth/token",
                "registration_endpoint": iss + "/oauth/clients/register",
                "response_types_supported": ["code"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"]})
        if u.path == "/evil/v1/.well-known/oauth-authorization-server":
            iss = Fake.base + "/evil/v1"
            return self.send_json({
                "issuer": iss,
                "authorization_endpoint": "javascript:alert(document.domain)//",
                "token_endpoint": iss + "/oauth/token",
                "registration_endpoint": iss + "/oauth/clients/register"})
        if u.path == "/auth/v1/oauth/authorize":
            q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
            for k in ("client_id", "redirect_uri", "state", "code_challenge", "resource"):
                if k not in q:
                    return self.send_json({"error": "missing " + k}, 400)
            code = "code-for-" + q["resource"].rsplit("/", 1)[-1]
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]})
            self.send_response(302)
            self.send_header("Location", loc)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_json({"error": "not found"}, 404)

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        raw = self.body()
        if u.path in ("/auth/v1/oauth/clients/register", "/evil/v1/oauth/clients/register"):
            reg = json.loads(raw or b"{}")
            with Fake.lock:
                Fake.registrations.append(reg)
                cid = "client-%d" % len(Fake.registrations)
            return self.send_json({"client_id": cid, "redirect_uris": reg.get("redirect_uris")}, 201)
        if u.path == "/auth/v1/oauth/token":
            form = {k: v[0] for k, v in urllib.parse.parse_qs(raw.decode()).items()}
            with Fake.lock:
                Fake.token_forms.append(form)
            if not form.get("code_verifier") or not form.get("code", "").startswith("code-for-"):
                return self.send_json({"error": "invalid_grant"}, 400)
            res = "/" + form["code"][len("code-for-"):]
            return self.send_json({"access_token": TOKENS.get(res, "nope"), "token_type": "Bearer",
                                   "expires_in": 3600, "refresh_token": "refresh-" + res[1:]})
        if u.path in TOKENS:
            if self.headers.get("Authorization") != "Bearer " + TOKENS[u.path]:
                ch = 'Bearer realm="mcp"'
                if HINTS[u.path]:
                    ch += ', resource_metadata="%s%s"' % (Fake.base, HINTS[u.path])
                return self.send_json({"error": "unauthorized"}, 401, {"WWW-Authenticate": ch})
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
                    "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-arcade", "version": "1"}}})
            if method == "tools/list":
                return self.send_json({"jsonrpc": "2.0", "id": mid, "result": {"tools": [
                    {"name": "make_game", "description": "Make a game",
                     "inputSchema": {"type": "object", "properties": {"title": {"type": "string"}}}}]}})
            if method == "tools/call":
                return self.send_json({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": "game made"}]}})
            return self.send_json({"jsonrpc": "2.0", "id": mid,
                                   "error": {"code": -32601, "message": "method not found"}})
        if u.path == "/v1/chat/completions":
            req = json.loads(raw or b"{}")
            with Fake.lock:
                Fake.model_log.append(req)
            msgs = req.get("messages", [])
            last = msgs[-1] if msgs else {}
            text = last.get("content") if isinstance(last.get("content"), str) else ""
            if last.get("role") == "user" and "use arcade" in (text or ""):
                reply = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "call-1", "type": "function",
                    "function": {"name": "mcp_sign_in", "arguments": json.dumps({"server": "arcade"})}}]}
                finish = "tool_calls"
            else:
                reply = {"role": "assistant", "content": "ok"}
                finish = "stop"
            out = {"id": "x", "object": "chat.completion", "model": "m",
                   "choices": [{"index": 0, "message": reply, "finish_reason": finish}],
                   "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}
            if req.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                delta = dict(reply)
                if delta.get("tool_calls"):
                    delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
                chunk = {"id": "x", "object": "chat.completion.chunk", "model": "m",
                         "choices": [{"index": 0, "delta": delta, "finish_reason": None}]}
                self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
                chunk = {"id": "x", "object": "chat.completion.chunk", "model": "m",
                         "choices": [{"index": 0, "delta": {}, "finish_reason": finish}],
                         "usage": out["usage"]}
                self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\ndata: [DONE]\n\n")
                return
            return self.send_json(out)
        self.send_json({"error": "not found"}, 404)


def gw(base, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw or b"{}")
        except ValueError:
            return e.code, {"raw": raw.decode(errors="replace")}
    except (urllib.error.URLError, ConnectionError):
        return 0, {}


def waiting_names(system):
    """The servers the system text names as waiting for a sign-in."""
    mark = "before their tools load: "
    i = system.find(mark)
    if i < 0:
        return []
    rest = system[i + len(mark):]
    return [n.strip() for n in rest[:rest.find(". ")].split(",")]


def server_row(base, name):
    _, j = gw(base, "GET", "/v1/mcp")
    for s in j.get("servers", []):
        if s.get("name") == name:
            return s
    return {}


def wait_for(what, fn, secs=40):
    end = time.time() + secs
    while time.time() < end:
        v = fn()
        if v:
            return v
        time.sleep(0.25)
    fail("timed out waiting for " + what)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def serve_fake(port_file):
    """Only the fake, for webui_mcp_signin_e2e.js: its port into port_file,
    then serve until killed."""
    port = free_port()
    Fake.base = "http://127.0.0.1:%d" % port
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Fake)
    with open(port_file + ".tmp", "w") as f:
        f.write(str(port))
    os.replace(port_file + ".tmp", port_file)
    srv.serve_forever()


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "--fake":
        return serve_fake(sys.argv[2])
    if len(sys.argv) < 2:
        fail("usage: mcp_signin_e2e.py <pasclaw-binary>")
    binary = os.path.abspath(sys.argv[1])
    fport = free_port()
    Fake.base = "http://127.0.0.1:%d" % fport
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", fport), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    home = tempfile.mkdtemp(prefix="mcp-signin-")
    gport = free_port()
    base = "http://127.0.0.1:%d" % gport
    cfg = {"providers": [{"name": "fake", "kind": "openai", "api_base": Fake.base,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "mcp_servers": [
               {"name": "arcade", "cmd": Fake.base + "/mcp", "enabled": True, "codemode": False},
               {"name": "arcade2", "cmd": Fake.base + "/mcp2", "enabled": True, "codemode": False},
               {"name": "keyed", "cmd": Fake.base + "/mcp", "args": "Bearer wrong", "enabled": True,
                "codemode": False},
               {"name": "evil", "cmd": Fake.base + "/mcp3", "enabled": True, "codemode": False}]}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ, PASCLAW_HOME=home, PASCLAW_GATEWAY_TOKEN="", NO_COLOR="1")
    log = open(os.path.join(home, "gateway.log"), "w")
    p = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1"],
                         env=env, cwd=home, stdout=log, stderr=subprocess.STDOUT)
    try:
        wait_for("the gateway", lambda: gw(base, "GET", "/v1/health")[0] == 200 if p.poll() is None else fail("gateway exited"))

        # 1. a server that answers 401 waits for a sign-in
        row = wait_for("arcade to fail", lambda: (lambda r: r if r.get("state") == "failed" else None)(server_row(base, "arcade")))
        if not row.get("needs_auth"):
            fail("a 401 server is not marked needs_auth: %r" % row)
        # its body, an object with an "error" string, is not taken for a
        # JSON-RPC reply, and the version probe's same 401 is not repeated
        if "needs you to sign in" not in row.get("error", "") or "version probe" in row.get("error", ""):
            fail("a 401 server's error is not the sign-in one: %r" % row.get("error"))
        keyed = wait_for("keyed to fail", lambda: (lambda r: r if r.get("state") == "failed" else None)(server_row(base, "keyed")))
        if keyed.get("needs_auth"):
            fail("a server with its own Authorization is marked needs_auth: %r" % keyed)
        _, needs = gw(base, "GET", "/v1/needs-you")
        if "arcade" not in [s.get("name") for s in needs.get("sign_ins", [])]:
            fail("Needs you does not list the sign-in: %r" % needs.get("sign_ins"))
        if "keyed" in [s.get("name") for s in needs.get("sign_ins", [])]:
            fail("Needs you lists a server that has its own Authorization")
        print("  ok: a 401 server is listed as needing a sign-in, in the MCP list and Needs you")

        # 2. the agent: the note, the tool, the link
        st, j = gw(base, "POST", "/v1/chat/completions",
                   {"messages": [{"role": "user", "content": "please use arcade to make a game"}]})
        if st != 200:
            fail("chat failed: %d %r" % (st, j))
        if len(Fake.model_log) < 2:
            fail("the model was not called back after mcp_sign_in: %d request(s)" % len(Fake.model_log))
        first = Fake.model_log[0]
        system = " ".join(m.get("content") or "" for m in first.get("messages", []) if m.get("role") == "system")
        if "arcade" not in waiting_names(system):
            fail("the system text does not name the server waiting for a sign-in:\n" + system[-600:])
        names = [t.get("function", {}).get("name") for t in first.get("tools", [])]
        if "mcp_sign_in" not in names:
            fail("the chat has no mcp_sign_in tool: %r" % names)
        second = Fake.model_log[1]
        tool_msgs = [m for m in second.get("messages", []) if m.get("role") == "tool"]
        result = tool_msgs[-1].get("content") if tool_msgs else ""
        link = next((w for w in (result or "").split() if w.startswith(Fake.base + "/auth/v1/oauth/authorize?")), "")
        if not link:
            fail("mcp_sign_in gave no authorize link:\n" + (result or ""))
        q = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(link).query).items()}
        if not q.get("redirect_uri", "").startswith("http://127.0.0.1:") or q.get("resource") != Fake.base + "/mcp":
            fail("the link's redirect or resource is wrong: %r" % q)
        if Fake.registrations and Fake.registrations[0].get("application_type") != "native":
            fail("the client registration is not a native one: %r" % Fake.registrations[0])
        print("  ok: the chat names the waiting server; mcp_sign_in returns its sign-in link")

        # 3. a browser following the link: back to the loopback, signed in, connected
        urllib.request.urlopen(link, timeout=30).read()
        st, info = wait_for("the sign-in to finish", lambda: (lambda r: r if r[1].get("state") in ("done", "failed") else None)(gw(base, "GET", "/v1/mcp/auth?name=arcade")))
        if info.get("state") != "done":
            fail("the sign-in did not finish: %r" % info)
        if not os.path.exists(os.path.join(home, "oauth", "arcade.json")):
            fail("no token file was stored")
        wait_for("arcade to connect", lambda: server_row(base, "arcade").get("state") == "ready")
        _, tools = gw(base, "GET", "/v1/mcp/tools")
        tl = json.dumps(tools)
        if "arcade__make_game" not in tl:
            fail("the server's tools were not registered after the sign-in: " + tl[:400])
        if server_row(base, "arcade").get("needs_auth"):
            fail("a connected server is still marked needs_auth")
        _, needs = gw(base, "GET", "/v1/needs-you")
        if "arcade" in [s.get("name") for s in needs.get("sign_ins", [])]:
            fail("Needs you still lists a signed-in server")
        n = len(Fake.model_log)
        gw(base, "POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "hello"}]})
        system = " ".join(m.get("content") or "" for m in Fake.model_log[n].get("messages", []) if m.get("role") == "system")
        if "arcade" in waiting_names(system):
            fail("the system text still names arcade as waiting:\n" + system[-600:])
        print("  ok: following the link signs in; the server connects and its tools load, no restart")

        # 4. the web UI's way: POST /v1/mcp/auth, the pasted address
        st, s1 = gw(base, "POST", "/v1/mcp/auth", {"name": "arcade2"})
        if st != 200 or s1.get("state") != "pending" or not s1.get("authorize_url"):
            fail("POST /v1/mcp/auth did not start a sign-in: %d %r" % (st, s1))
        st, s2 = gw(base, "POST", "/v1/mcp/auth", {"name": "arcade2"})
        if s2.get("authorize_url") != s1.get("authorize_url"):
            fail("a second start did not give back the waiting sign-in")
        opener = urllib.request.build_opener(NoRedirect)
        try:
            opener.open(s1["authorize_url"], timeout=30)
            fail("the authorize endpoint did not redirect")
        except urllib.error.HTTPError as e:
            landed = e.headers.get("Location")
        bad = landed.replace("state=", "state=forged")
        st, j = gw(base, "POST", "/v1/mcp/auth/redirect", {"name": "arcade2", "address": bad})
        if st != 400 or "state" not in j.get("error", ""):
            fail("an address from another sign-in was not refused: %d %r" % (st, j))
        _, info = gw(base, "GET", "/v1/mcp/auth?name=arcade2")
        if info.get("state") != "pending":
            fail("a refused address ended the sign-in: %r" % info)
        st, j = gw(base, "POST", "/v1/mcp/auth/redirect", {"name": "arcade2", "address": landed})
        if st != 200:
            fail("the pasted address was not taken: %d %r" % (st, j))
        wait_for("arcade2 to connect", lambda: server_row(base, "arcade2").get("state") == "ready")
        print("  ok: the web UI's start, again the same link while it waits; a pasted address signs in, another sign-in's is refused")

        # 5. what is not signed in to, or reconnected
        st, j = gw(base, "POST", "/v1/mcp/auth", {"name": "keyed"})
        if st != 400:
            fail("a server with its own Authorization was signed in to: %d %r" % (st, j))
        st, j = gw(base, "POST", "/v1/mcp/reconnect", {"name": "arcade"})
        if st != 409:
            fail("reconnecting a ready server was not refused: %d %r" % (st, j))
        n_regs = len(Fake.registrations)
        st, j = gw(base, "POST", "/v1/mcp/auth", {"name": "evil"})
        if st != 502 or "authorization_endpoint" not in j.get("error", "") or "authorize_url" in j:
            fail("a javascript: authorization endpoint was not refused: %d %r" % (st, j))
        if len(Fake.registrations) != n_regs:
            fail("a client was registered with an authorization server whose endpoint was refused")
        st, j = gw(base, "POST", "/v1/mcp/auth", {"name": "nosuch"})
        if st != 404:
            fail("an unknown server was not a 404: %d %r" % (st, j))
        print("  ok: a server with its own Authorization is not signed in to; a ready one is not reconnected")
        print("  ok: an authorization server whose authorize endpoint is not a web address is refused, nothing registered")
    finally:
        p.terminate()
        try:
            p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            p.kill()
        log.close()
        srv.shutdown()
        if os.environ.get("KEEP_HOME"):
            print("home kept at " + home)
        else:
            shutil.rmtree(home, ignore_errors=True)
    print("mcp_signin_e2e: OK")


if __name__ == "__main__":
    main()
