#!/usr/bin/env python3
"""A workflow made into an app, end to end, against the real binary.

A temporary PASCLAW_HOME, a fake OpenAI-compatible provider (it answers
"LLM<prompt>" and records each prompt and Authorization header) and a
gateway with a token. Two saved workflows, "summ" (one llm step:
"Summarize {{inputs.topic}}", the output `summary`) and "other".

  - POST /v1/workflows/summ/app {"kind":"html"} makes the project
    "summarize-it" with a servable app; again, "summarize-it-2" (a taken name
    is never reused); the desktop event stream says "projects" and "project"
    for it; an unknown workflow is 404, an unknown kind or a body that is not
    JSON 400, and none of them makes a project; no app file holds a secret;
  - the app action `workflow` runs summ and answers its outputs; a body that
    names "other" still runs summ (the provider never sees other's prompt);
    {"describe":true} lists summ's inputs; a blank required input is 400; a
    project whose app names no workflow has no such action (404);
  - editing summ (PUT) changes the app with no re-export: describe shows the
    new input, a run sends the new prompt;
  - `pasclaw workflow app summ --kind python --project "Py Summ"` makes
    "py-summ": app.json declares the provider's host:port and the NAME
    FAKE_API_KEY, main.py and workflow.py compile; with the key in app/.env
    the gateway runs it (POST /v1/apps/py-summ/run, after the 409 that shows
    the command): its page has the form, POST /run runs the workflow over
    HTTP -- the provider sees the prompt and the key from .env -- and a
    request from another origin, or not JSON, is refused;
  - `pasclaw workflow run summ --inputs-file` reads the inputs from a file;
  - an fpc app (when fpc is here): the gateway builds it against this source
    tree and runs it with its inputs.json; the outputs are in its log; a
    blank required input stops it with the input's name.

usage: workflow_app_e2e.py <pasclaw-binary>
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

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SECRETS = ["sk-APP-E2E-SECRET-KEY", "GW-APP-E2E-TOKEN"]
TOKEN = SECRETS[1]
PROMPTS = []
AUTHS = []
LOG = []


def fail(msg):
    print("FAIL: " + msg)
    for p in LOG:
        if os.path.exists(p):
            with open(p, errors="replace") as f:
                print("---- %s (tail) ----\n%s" % (p, "".join(f.readlines()[-30:])))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        last = (body.get("messages") or [{}])[-1].get("content") or ""
        if isinstance(last, list):
            last = "".join(p.get("text", "") for p in last if isinstance(p, dict))
        last = last.split("\n\n[current date/time")[0]
        PROMPTS.append(last)
        AUTHS.append(self.headers.get("Authorization", ""))
        msg = {"role": "assistant", "content": "LLM<" + last + ">"}
        out = json.dumps({"id": "c", "object": "chat.completion", "model": body.get("model", "m"),
                          "choices": [{"index": 0, "finish_reason": "stop", "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def http_call(method, url, body=None, headers=None, timeout=120):
    data = None
    if body is not None:
        data = body if isinstance(body, bytes) else (body.encode() if isinstance(body, str) else json.dumps(body).encode())
    req = urllib.request.Request(url, method=method, data=data)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        r = urllib.request.urlopen(req, timeout=timeout)
        return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


class Gateway:
    def __init__(self, binary, home, port):
        self.binary, self.home, self.port = binary, home, port
        self.base = "http://127.0.0.1:%d" % port
        self.env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
        for k in ("FAKE_API_KEY", "LLM_API_KEY", "OPENAI_API_KEY", "LLM_BASE_URL", "LLM_MODEL", "PASCLAW_SRC"):
            self.env.pop(k, None)
        self.log = os.path.join(home, "gateway.log")
        LOG.append(self.log)
        self.proc = subprocess.Popen([binary, "gateway"], env=self.env, cwd=home,
                                     stdout=open(self.log, "w"), stderr=subprocess.STDOUT)
        t0 = time.time()
        while time.time() - t0 < 30:
            try:
                if self.api("GET", "/v1/workflows")[0] == 200:
                    return
            except OSError:
                pass
            time.sleep(0.2)
        fail("the gateway did not come up")

    def raw(self, method, path, body=None, ctype="application/json", timeout=120):
        h = {"Authorization": "Bearer " + TOKEN}
        if body is not None:
            h["Content-Type"] = ctype
        return http_call(method, self.base + path, body, h, timeout)

    def api(self, method, path, body=None, timeout=120):
        st, raw = self.raw(method, path, body, timeout=timeout)
        try:
            return st, (json.loads(raw) if raw.strip() else {})
        except ValueError:
            return st, raw

    def cli(self, *args):
        r = subprocess.run([self.binary, "workflow"] + list(args), env=self.env, cwd=self.home,
                           capture_output=True, text=True, timeout=120)
        return r

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()


class Events(threading.Thread):
    """The desktop event stream, read as a passive watcher."""

    def __init__(self, gw):
        super().__init__(daemon=True)
        self.gw, self.seen = gw, []

    def run(self):
        req = urllib.request.Request(self.gw.base + "/v1/desktop/events?passive=1")
        req.add_header("Authorization", "Bearer " + TOKEN)
        try:
            with urllib.request.urlopen(req, timeout=600) as r:
                for line in r:
                    line = line.decode("utf-8", "replace").strip()
                    if line.startswith("data: "):
                        try:
                            self.seen.append(json.loads(line[6:]))
                        except ValueError:
                            pass
        except Exception:  # noqa: BLE001 -- the stream ends with the gateway
            pass


def until(fn, what, secs=15):
    t0 = time.time()
    while time.time() - t0 < secs:
        try:
            v = fn()
            if v:
                return v
        except Exception:  # noqa: BLE001
            pass
        time.sleep(0.1)
    fail("timed out waiting for " + what)


def app_dir(home, project):
    return os.path.join(home, "workspace", "projects", project, "app")


def no_secrets(home, project):
    d = app_dir(home, project)
    for root, _, files in os.walk(d):
        for n in files:
            with open(os.path.join(root, n), errors="replace") as f:
                text = f.read()
            for s in SECRETS:
                if s in text:
                    fail("%s/%s holds the secret %r" % (project, n, s))


WF_SUMM = {"id": "summ", "name": "Summarize It", "description": "Summarize a topic",
           "inputs": [{"name": "topic", "type": "string", "required": True}],
           "outputs": [{"name": "summary", "value": "{{nodes.ask}}"}],
           "nodes": [{"id": "ask", "tool": "llm", "args": {"prompt": "Summarize {{inputs.topic}}"}}],
           "edges": []}
WF_OTHER = {"id": "other", "name": "Other",
            "inputs": [{"name": "topic", "type": "string", "required": True}],
            "outputs": [{"name": "summary", "value": "{{nodes.ask}}"}],
            "nodes": [{"id": "ask", "tool": "llm", "args": {"prompt": "OTHER {{inputs.topic}}"}}],
            "edges": []}


def main():
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("usage: workflow_app_e2e.py <pasclaw-binary>")
        return 2
    binary = os.path.abspath(sys.argv[1])
    pport, gport = free_port(), free_port()
    phttpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=phttpd.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp(prefix="pasclaw-workflow-app-e2e-")
    os.makedirs(os.path.join(home, "workspace"))
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:%d" % pport,
                                  "api_key": SECRETS[0], "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "gateway": {"port": gport, "bind_addr": "127.0.0.1", "token": TOKEN},
                   "workflows_enabled": True}, f)
    gw = Gateway(binary, home, gport)
    try:
        run_checks(gw, home, pport)
    finally:
        gw.stop()
        phttpd.shutdown()
    shutil.rmtree(home, ignore_errors=True)
    print("workflow_app_e2e: all checks passed")
    return 0


def run_checks(gw, home, pport):
    for wf in (WF_SUMM, WF_OTHER):
        st, j = gw.api("POST", "/v1/workflows", wf)
        if st != 200:
            fail("save %s: %d %r" % (wf["id"], st, j))
    ev = Events(gw)
    ev.start()
    time.sleep(0.5)

    # ---- the route
    st, j = gw.api("POST", "/v1/workflows/summ/app", {"kind": "html"})
    if st != 200 or j.get("project") != "summarize-it" or j.get("kind") != "html" \
            or not (j.get("app") or {}).get("servable") or j.get("open") != "/desktop?open=summarize-it":
        fail("make the html app: %d %r" % (st, j))
    ok("POST /v1/workflows/summ/app makes the html app \"summarize-it\", servable, with its desktop link")
    until(lambda: any(e.get("type") == "project" and e.get("project") == "summarize-it" for e in ev.seen) and
          any(e.get("type") == "projects" for e in ev.seen), "the project events", 5)
    ok("open desktops are told: a \"projects\" and a \"project\" event for it")
    st, j = gw.api("POST", "/v1/workflows/summ/app", {})
    if st != 200 or j.get("project") != "summarize-it-2" or j.get("kind") != "html":
        fail("again: %d %r" % (st, j))
    ok("again: \"summarize-it-2\", html by default -- a taken name is never reused")
    n0 = len(gw.api("GET", "/v1/projects")[1].get("projects", []))
    st, j = gw.api("POST", "/v1/workflows/nope/app", {"kind": "html"})
    if st != 404:
        fail("an unknown workflow: %d %r" % (st, j))
    st, j = gw.api("POST", "/v1/workflows/summ/app", {"kind": "cobol"})
    if st != 400 or "unknown app kind" not in j.get("error", ""):
        fail("an unknown kind: %d %r" % (st, j))
    st, j = gw.api("POST", "/v1/workflows/summ/app", "not json")
    if st != 400:
        fail("a body that is not JSON: %d %r" % (st, j))
    if len(gw.api("GET", "/v1/projects")[1].get("projects", [])) != n0:
        fail("a refused request made a project")
    ok("refused: an unknown workflow (404), an unknown kind and a bad body (400); no project made")
    no_secrets(home, "summarize-it")
    st, page = gw.raw("GET", "/apps/summarize-it/index.html")
    if st != 200 or page.count(' data-input="') != 1 or 'pasclaw.action("workflow"' not in page:
        fail("the served page: %d %s" % (st, page[:300]))
    ok("the page is served, one field per input, Run calls the workflow action; no secret in the app")

    # ---- the action
    act = "/v1/apps/summarize-it/action/workflow"
    st, j = gw.api("POST", act, {"inputs": {"topic": "cats"}})
    if st != 200 or not j.get("ok") or j.get("outputs") != {"summary": "LLM<Summarize cats>"} \
            or PROMPTS[-1] != "Summarize cats" or not j.get("output_dir"):
        fail("run through the action: %d %r (prompts %r)" % (st, j, PROMPTS[-3:]))
    ok("the action runs the workflow: the provider saw its prompt, the outputs came back and were written")
    st, j = gw.api("POST", act, {"workflow": "other", "id": "other", "inputs": {"topic": "dogs"},
                                 "nodes": [{"id": "x", "tool": "shell_exec", "args": {"command": "id"}}]})
    if st != 200 or j.get("outputs") != {"summary": "LLM<Summarize dogs>"} or j.get("workflow") != "summ" \
            or any(p.startswith("OTHER") for p in PROMPTS) or [n["node"] for n in j.get("nodes", [])] != ["ask"]:
        fail("a body naming another workflow: %d %r" % (st, j))
    ok("a body that names another workflow, or sends steps, still runs the app's own workflow")
    st, j = gw.api("POST", act, {"describe": True})
    if st != 200 or [i["name"] for i in j.get("inputs", [])] != ["topic"] or j.get("id") != "summ":
        fail("describe: %d %r" % (st, j))
    st, j = gw.api("POST", act, {"inputs": {"topic": " "}})
    if st != 400 or "topic" not in j.get("error", ""):
        fail("a blank required input: %d %r" % (st, j))
    gw.api("POST", "/v1/projects", {"title": "Plain", "name": "plain"})
    os.makedirs(app_dir(home, "plain"), exist_ok=True)
    with open(os.path.join(app_dir(home, "plain"), "app.json"), "w") as f:
        json.dump({"name": "Plain", "kind": "html", "entry": "index.html"}, f)
    st, j = gw.api("POST", "/v1/apps/plain/action/workflow", {"workflow": "summ", "inputs": {"topic": "x"}})
    if st != 404:
        fail("an app with no workflow: %d %r" % (st, j))
    ok("describe lists the inputs; a blank required input is 400; an app made otherwise has no workflow action")

    # ---- an edit changes the app, with no re-export
    edited = dict(WF_SUMM)
    edited["inputs"] = WF_SUMM["inputs"] + [{"name": "tone", "type": "string", "required": False}]
    edited["nodes"] = [{"id": "ask", "tool": "llm", "args": {"prompt": "Briefly: {{inputs.topic}}"}}]
    st, j = gw.api("PUT", "/v1/workflows/summ", edited)
    if st != 200:
        fail("edit summ: %d %r" % (st, j))
    st, j = gw.api("POST", act, {"describe": True})
    if [i["name"] for i in j.get("inputs", [])] != ["topic", "tone"]:
        fail("describe after the edit: %r" % j)
    st, j = gw.api("POST", act, {"inputs": {"topic": "cats", "tone": ""}})
    if j.get("outputs") != {"summary": "LLM<Briefly: cats>"}:
        fail("a run after the edit: %d %r" % (st, j))
    ok("editing the workflow changes the app: the new input is described, the new prompt is sent")

    # ---- --inputs-file on `pasclaw workflow run`
    inf = os.path.join(home, "in.json")
    with open(inf, "w") as f:
        json.dump({"topic": "from a file", "tone": ""}, f)
    r = gw.cli("run", "summ", "--inputs-file", inf, "--json", "--no-files")
    if r.returncode != 0 or json.loads(r.stdout.strip().splitlines()[-1]) != {"summary": "LLM<Briefly: from a file>"}:
        fail("workflow run --inputs-file: rc=%d %s %s" % (r.returncode, r.stdout, r.stderr))
    with open(inf, "w") as f:
        json.dump({"topic": ""}, f)
    r = gw.cli("run", "summ", "--inputs-file", inf, "--json", "--no-files")
    if r.returncode != 2 or 'missing required input "topic"' not in r.stderr:
        fail("a blank required input in the file: rc=%d %s" % (r.returncode, r.stderr))
    ok("pasclaw workflow run --inputs-file reads the inputs; a blank required one is named")

    # ---- the python app, made by the CLI, run by the gateway
    r = gw.cli("app", "summ", "--kind", "python", "--project", "Py Summ")
    if r.returncode != 0 or 'python app "py-summ"' not in r.stdout or "/desktop?open=py-summ" not in r.stdout:
        fail("pasclaw workflow app --kind python: rc=%d %s %s" % (r.returncode, r.stdout, r.stderr))
    d = app_dir(home, "py-summ")
    with open(os.path.join(d, "app.json")) as f:
        man = json.load(f)
    perm = man.get("permissions", {})
    if man.get("kind") != "python" or man.get("run") != "python3 main.py --port {port}" \
            or perm.get("network") != ["127.0.0.1:%d" % pport] or perm.get("env") != ["FAKE_API_KEY"] \
            or man.get("workflow") != "summ":
        fail("the python app's app.json: %r" % man)
    no_secrets(home, "py-summ")
    r = subprocess.run([sys.executable, "-m", "py_compile", os.path.join(d, "main.py"), os.path.join(d, "workflow.py")],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail("the python app does not compile: " + r.stderr)
    ok("the CLI makes \"py-summ\": app.json runs main.py on {port}, declares the provider's host and FAKE_API_KEY;"
       " it compiles; no secret in it")
    with open(os.path.join(d, ".env"), "w") as f:
        f.write("FAKE_API_KEY=k-from-dotenv\n")
    st, j = gw.api("POST", "/v1/apps/py-summ/run", {})
    if st != 409 or j.get("command") != "python3 main.py --port <port>":
        fail("run without consent: %d %r" % (st, j))
    st, j = gw.api("POST", "/v1/apps/py-summ/run", {"confirm": True})
    if st != 200 or j.get("state") != "running" or not j.get("port"):
        fail("run the python app: %d %r" % (st, j))
    base = "http://127.0.0.1:%d" % j["port"]
    try:
        page = until(lambda: http_call("GET", base + "/", timeout=5)[1], "main.py to serve", 20)
        if page.count(' data-input="') != 2 or 'var BACKEND = "http";' not in page:
            fail("main.py's page: " + page[:300])
        st, desc = http_call("GET", base + "/describe")
        if st != 200 or json.loads(desc).get("id") != "summ":
            fail("describe: %d %s" % (st, desc))
        n = len(PROMPTS)
        st, body = http_call("POST", base + "/run", {"inputs": {"topic": "owls"}},
                             {"Content-Type": "application/json"})
        res = json.loads(body)
        if st != 200 or not res.get("ok") or res.get("outputs") != {"summary": "LLM<Briefly: owls>"} \
                or PROMPTS[n:] != ["Briefly: owls"] or AUTHS[-1] != "Bearer k-from-dotenv":
            fail("run through main.py: %d %r (prompts %r, auth %r)" % (st, res, PROMPTS[n:], AUTHS[-1:]))
        ok("the gateway runs main.py on a claimed port: the form, and a run over HTTP with the key from .env")
        st, body = http_call("POST", base + "/run", {"inputs": {"topic": "x"}},
                             {"Content-Type": "application/json", "Origin": "http://evil.example"})
        st2, _ = http_call("POST", base + "/run", '{"inputs":{"topic":"x"}}', {"Content-Type": "text/plain"})
        st3, _ = http_call("POST", base + "/run", {"inputs": {}}, {"Content-Type": "application/json"})
        if st != 403 or st2 != 415 or st3 != 400:
            fail("main.py's refusals: another origin %d, text/plain %d, no inputs %d" % (st, st2, st3))
        ok("main.py refuses another origin (403), a body that is not JSON (415), a missing input (400)")
    finally:
        gw.api("POST", "/v1/apps/py-summ/stop")

    # ---- the fpc app, built against this tree and run by the gateway
    if not shutil.which("fpc"):
        print("  skip: the fpc app (no fpc)")
        return
    st, j = gw.api("POST", "/v1/workflows/summ/app", {"kind": "fpc", "project": "Pascal Summ"})
    if st != 200 or j.get("project") != "pascal-summ" or j.get("kind") != "fpc":
        fail("make the fpc app: %d %r" % (st, j))
    d = app_dir(home, "pascal-summ")
    with open(os.path.join(d, "build.sh")) as f:
        if 'SRC="${PASCLAW_SRC:-%s}"' % ROOT not in f.read():
            fail("build.sh does not default to this source tree (%s)" % ROOT)
    with open(os.path.join(d, "inputs.json")) as f:
        if json.load(f) != {"topic": "", "tone": ""}:
            fail("inputs.json is not every input, empty")
    with open(os.path.join(d, "inputs.json"), "w") as f:
        json.dump({"topic": "bees", "tone": ""}, f)
    no_secrets(home, "pascal-summ")
    t0 = time.time()
    st, j = gw.api("POST", "/v1/apps/pascal-summ/run", {"confirm": True}, timeout=900)
    if st != 200:
        fail("build and run the fpc app: %d %r\n%s" % (st, j, gw.api("GET", "/v1/apps/pascal-summ/runlog")[1]))
    log = until(lambda: (lambda l: l if "LLM<Briefly: bees>" in l else None)(
        gw.api("GET", "/v1/apps/pascal-summ/runlog")[1].get("log", "")), "the program's output", 120)
    ok("the fpc app builds against this tree (%.0f s) and runs with its inputs.json: %s" %
       (time.time() - t0, [l for l in log.splitlines() if "LLM<" in l][0].strip()))
    exe = os.path.join(d, "wf_summ")
    with open(os.path.join(d, "inputs.json"), "w") as f:
        json.dump({"topic": "", "tone": ""}, f)
    r = subprocess.run([exe, "--inputs-file", "inputs.json", "--no-files"], cwd=d, env=gw.env,
                       capture_output=True, text=True, timeout=60)
    if r.returncode != 2 or 'missing required input "topic"' not in r.stderr:
        fail("a blank required input: rc=%d %s" % (r.returncode, r.stderr))
    ok("a blank required input in inputs.json stops the program, naming it")


if __name__ == "__main__":
    sys.exit(main())
