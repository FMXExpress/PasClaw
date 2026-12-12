#!/usr/bin/env python3
"""App frames on a gateway WITH a token and one port (no --apps-port).

A frame cannot send the bearer, so the web UI's App pane said "This
gateway needs its token, which an app frame cannot send" and showed no app
-- on a hosted gateway behind one proxied port there is no second port to
give. The app's keyed URL, /apps/<p>/~<key>/..., which only the operator's
UI is handed (GET /v1/apps/<p>, behind the token), is now served without
the bearer, with CSP `sandbox`, so the page is an opaque origin even opened
in a tab of its own.

Checked, against the real gateway:
  - the key is still handed out only with the token;
  - with it, the app's page, a module it imports (Origin: null) and the
    virtual pasclaw.js load with no bearer, each answer carrying
    `Content-Security-Policy: sandbox allow-scripts allow-forms
    allow-pointer-lock` beside the app's own policy;
  - the module's answer has Access-Control-Allow-Origin: null;
  - without the key nothing loads: the plain /apps/<p>/, a wrong key, one
    project's key on another project, a POST to the keyed path, a dot-dot
    out of it, and the API itself all still answer 401 or 404;
  - with the bearer the plain path still loads, and is not sandboxed by
    this rule.

usage: app_frame_token_e2e.py <pasclaw-binary>
"""
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

TOKEN = "e2e-token-0123456789abcdef"
SANDBOX = "sandbox allow-scripts allow-forms allow-pointer-lock"
LOG = ""


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        print("---- gateway log (tail) ----")
        print("".join(open(LOG, errors="replace").readlines()[-30:]))
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return 0
    binary = os.path.abspath(sys.argv[1])
    port = free_port()
    home = tempfile.mkdtemp(prefix="pasclaw-app-token-")
    LOG = os.path.join(home, "gateway.log")
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:9/v1",
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "gateway": {"port": port, "bind_addr": "127.0.0.1", "token": TOKEN}}, f)
    env = {k: v for k, v in os.environ.items() if k != "PASCLAW_GATEWAY_TOKEN"}
    env["PASCLAW_HOME"] = home
    gw = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1", "--no-mcp"],
                          cwd=home, env=env, stdout=open(LOG, "w"), stderr=subprocess.STDOUT)
    try:
        def req(method, path, bearer=False, headers=None):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
            h = dict(headers or {})
            if bearer:
                h["Authorization"] = "Bearer " + TOKEN
            c.request(method, path, headers=h)
            r = c.getresponse()
            body = r.read().decode("utf-8", "replace")
            hdrs = {k.lower(): v for k, v in r.getheaders()}
            csps = [v for k, v in r.getheaders() if k.lower() == "content-security-policy"]
            c.close()
            return r.status, body, hdrs, csps

        for _ in range(100):
            try:
                if req("GET", "/v1/health")[0] == 200:
                    break
            except OSError:
                pass
            time.sleep(0.1)
        else:
            fail("the gateway did not come up")

        def make(title, slug, html):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
            c.request("POST", "/v1/projects", body=json.dumps({"title": title, "name": slug}),
                      headers={"Authorization": "Bearer " + TOKEN, "content-type": "application/json"})
            r = c.getresponse()
            got = json.loads(r.read().decode())
            c.close()
            if r.status != 200 or got.get("name") != slug:
                fail("could not make project %s: %s %s" % (slug, r.status, got))
            app = os.path.join(home, "workspace", "projects", slug, "app")
            os.makedirs(app, exist_ok=True)
            with open(os.path.join(app, "app.json"), "w") as f:
                json.dump({"name": title, "kind": "html", "entry": "index.html"}, f)
            with open(os.path.join(app, "index.html"), "w") as f:
                f.write(html)
            with open(os.path.join(app, "game.js"), "w") as f:
                f.write("export const ready = true;\n")

        make("Grant Calendar", "grant-cal",
             '<!doctype html><script type="module" src="game.js"></script><p>calendar</p>')
        make("Other App", "other-app", "<p>other</p>")

        st, body, _, _ = req("GET", "/v1/apps/grant-cal")
        if st != 401:
            fail("the app manifest (and its key) should want the token, got %d" % st)
        st, body, _, _ = req("GET", "/v1/apps/grant-cal", bearer=True)
        url = json.loads(body).get("url", "") if st == 200 else ""
        if not url.startswith("/apps/grant-cal/~") or not url.endswith("/"):
            fail("GET /v1/apps/grant-cal with the token should give the keyed url: %d %s" % (st, body[:200]))
        key = url.split("/")[3]
        st, body, _, _ = req("GET", "/v1/apps/other-app", bearer=True)
        other_key = json.loads(body)["url"].split("/")[3]
        ok("the frame key is handed out only with the token")

        st, body, hdrs, csps = req("GET", url)
        if st != 200 or "calendar" not in body:
            fail("the keyed page should load without the bearer, got %d %s" % (st, body[:200]))
        if SANDBOX not in csps:
            fail("the keyed page should carry CSP sandbox, got %s" % csps)
        if not any("default-src" in c or "script-src" in c for c in csps if c != SANDBOX):
            fail("and keep the app's own policy too, got %s" % csps)
        ok("the keyed page loads without the bearer, sandboxed: %s" % csps)

        st, body, hdrs, csps = req("GET", url + "game.js", headers={"Origin": "null"})
        if st != 200 or "ready" not in body or hdrs.get("access-control-allow-origin") != "null" \
                or SANDBOX not in csps:
            fail("the module import should load with ACAO null and sandbox: %d %s %s" % (st, hdrs, csps))
        ok("a module it imports (Origin: null) loads, Access-Control-Allow-Origin: null")

        st, body, hdrs, csps = req("GET", url + "pasclaw.js")
        if st != 200 or SANDBOX not in csps:
            fail("the virtual pasclaw.js should load sandboxed: %d %s" % (st, csps))
        ok("the virtual pasclaw.js loads too")

        refusals = [
            ("GET", "/apps/grant-cal/", {}, "the plain path"),
            ("GET", "/apps/grant-cal/~" + "0" * 32 + "/", {}, "a wrong key"),
            ("GET", "/apps/grant-cal/" + other_key + "/", {}, "another project's key"),
            ("GET", "/apps/other-app/" + key + "/", {}, "this key on another project"),
            ("POST", url, {}, "a POST to the keyed path"),
            ("GET", url + "..%2f..%2f..%2fv1%2fconfig", {}, "an encoded dot-dot out of it"),
            ("GET", "/v1/config", {}, "the API"),
            ("GET", "/v1/sessions", {"Origin": "null"}, "the API from an opaque origin"),
        ]
        for method, path, h, what in refusals:
            st, body, _, _ = req(method, path, headers=h)
            if st == 200:
                fail("%s should not load without the bearer: %s %s -> 200 %s" % (what, method, path, body[:120]))
        ok("without the key nothing loads: " + ", ".join(w for _, _, _, w in refusals))

        st, body, hdrs, csps = req("GET", "/apps/grant-cal/", bearer=True)
        if st != 200 or "calendar" not in body or SANDBOX in csps:
            fail("with the bearer the plain path loads, not sandboxed by this rule: %d %s" % (st, csps))
        ok("with the bearer the plain path loads as before")
    finally:
        gw.terminate()
        try:
            gw.wait(10)
        except subprocess.TimeoutExpired:
            gw.kill()
        shutil.rmtree(home, ignore_errors=True)
    print("app frame token e2e: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
