#!/usr/bin/env python3
"""execute_code's Automatic language and the script question, against the
real gateway.

The real binary on free ports, started with the local backend and
sandbox.restrict_to_workspace on, and a fake OpenAI-compatible provider
whose model answers a prompt by calling the tool the prompt names. The
provider keeps the execute_code description and the system prompt from
every request, which is what the model is told. Checked:

  - GET /v1/execute-code/langs: Automatic is the shell (not Python, though
    python3 is here), auto_reason local_restricted, gated_langs python,
    node, php, pascal; the description, the schema and the This machine
    line say the same; doctor too;
  - a bash script with no lang runs and nobody is asked;
  - a Python script (lang python): the chat is asked, with the reason;
    allowed, it runs; declined, it does not; a turn nobody can be asked on
    (no ask channel) is refused with the reason and the remedy;
  - shell_exec starting python3, and a bash script that does: asked the
    same way; `grep python notes.txt` is not;
  - PUT sandbox.restrict_to_workspace false is saved and reported as
    waiting for a restart: what is in force does not change, and the langs
    route keeps saying so; after the restart Automatic is Python, nothing
    is gated and the Python script runs unasked.

Skips (passes) when there is no python3 on PATH.

usage: interpreter_gate_e2e.py <pasclaw-binary>
"""
import http.client
import http.server
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

LOG = None
SEEN = {"desc": [], "schema": [], "results": [], "system": []}
LOCK = threading.Lock()

PY = "open('ran_py.txt', 'w').write('1')\nprint('PY-RAN')\n"
CALLS = {
    "bash-nolang": ("execute_code", {"code": "for i in 1 2; do echo SH-$i; done\necho 1 > ran_sh.txt\n"}),
    "py": ("execute_code", {"lang": "python", "code": PY}),
    "shell-py": ("shell_exec", {"command": "python3 -c \"open('ran_py.txt','w').write('1')\""}),
    # behind a wrapper whose option takes a word, and in a here-document a
    # shell behind a wrapper reads
    "wrap-py": ("shell_exec", {"command":
                "env -u PYTHONPATH python3 -c \"open('ran_py.txt','w').write('1')\""}),
    "heredoc-py": ("execute_code", {"lang": "bash",
                   "code": "env bash <<'EOF'\npython3 -c \"open('ran_py.txt','w').write('1')\"\nEOF\n"}),
    "wrap-grep": ("shell_exec", {"command": "env -u PYTHONPATH grep -c python notes.txt"}),
    "bash-py": ("execute_code", {"lang": "bash",
                                 "code": "echo start\npython3 -c \"open('ran_py.txt','w').write('1')\"\n"}),
    "grep": ("shell_exec", {"command": "grep -c python notes.txt"}),
    "py-nolang": ("execute_code", {"code": "import os\nimport sys\n" + PY}),
}


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        for t in body.get("tools") or []:
            fn = t.get("function") or {}
            if fn.get("name") == "execute_code":
                with LOCK:
                    SEEN["desc"].append(fn.get("description", ""))
                    SEEN["schema"].append(json.dumps(fn.get("parameters", {})))
        msgs = body.get("messages") or [{}]
        for m in msgs:
            if m.get("role") == "system":
                c = m.get("content")
                if isinstance(c, list):
                    c = " ".join(p.get("text", "") for p in c if isinstance(p, dict))
                with LOCK:
                    SEEN["system"].append(str(c))
        last = msgs[-1]
        if last.get("role") == "tool":
            with LOCK:
                SEEN["results"].append(str(last.get("content")))
            msg, fin = {"role": "assistant", "content": "done"}, "stop"
        else:
            text = last.get("content")
            if isinstance(text, list):
                text = " ".join(p.get("text", "") for p in text if isinstance(p, dict))
            key = ((text or "").strip().splitlines() or [""])[0].strip()
            name, args = CALLS.get(key, CALLS["bash-nolang"])
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c1", "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)}}]}
            fin = "tool_calls"
        if body.get("stream"):
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            frames = [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": fin}]},
                      {"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}]
            out = "".join("data: %s\n\n" % json.dumps(f) for f in frames) + "data: [DONE]\n\n"
            self.reply(out.encode(), "text/event-stream")
        else:
            self.reply(json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                                   "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                                   "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode(),
                       "application/json")

    def reply(self, out, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


def main():
    global LOG
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    if not shutil.which("python3"):
        print("  skip: no python3 on PATH")
        return
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-interp-gate-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "notes.txt"), "w") as f:
        f.write("python is mentioned here\n")
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    cfg0 = {"providers": [{"name": "fake", "kind": "openai",
                           "api_base": "http://127.0.0.1:%d/v1" % pport,
                           "api_key": "sk-test", "model": "m"}],
            "default_provider": "fake", "default_model": "m",
            "sandbox": {"workspace": ws, "restrict_to_workspace": True},
            "permissions_ask_timeout_sec": 6,
            "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}
    LOG = os.path.join(home, "gateway.log")
    base = "http://127.0.0.1:%d" % gport
    state = {"proc": None, "log": None}

    def start(cfg=None):
        if cfg is not None:
            with open(os.path.join(home, "config.json"), "w") as f:
                json.dump(cfg, f)
        state["log"] = open(LOG, "a")
        state["proc"] = subprocess.Popen(
            [binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
            env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
            stdin=subprocess.DEVNULL, stdout=state["log"], stderr=subprocess.STDOUT)
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("gateway never answered /v1/health")

    def stop():
        proc = state["proc"]
        if proc and proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        if state["log"]:
            state["log"].close()
        for _ in range(40):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=0.5).read()
                time.sleep(0.25)
            except Exception:
                return

    def api(method, path, body=None):
        req = urllib.request.Request(base + path, method=method,
                                     data=None if body is None else json.dumps(body).encode())
        req.add_header("Content-Type", "application/json")
        try:
            r = urllib.request.urlopen(req, timeout=60)
            return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            text = e.read().decode("utf-8", "replace")
            try:
                return e.code, json.loads(text)
            except ValueError:
                return e.code, {"raw": text}

    def took(name):
        p = os.path.join(ws, name)
        if os.path.exists(p):
            os.remove(p)
            return True
        return False

    def chat(prompt, answer=None, inline=True):
        """One streamed turn; each ask is answered with `answer`. Returns
        (asks, the tool result the model was given)."""
        headers = {"Content-Type": "application/json"}
        if inline:
            headers["X-PasClaw-Asks"] = "inline"
        conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=90)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"model": "m", "stream": True,
                                 "messages": [{"role": "user", "content": prompt}]}), headers)
        resp = conn.getresponse()
        asks = []
        while True:
            line = resp.readline()
            if not line:
                break
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith(": pasclaw-ask "):
                a = json.loads(line[len(": pasclaw-ask "):])
                asks.append(a)
                if answer is not None:
                    st, j = api("POST", "/v1/permissions/" + a["id"], {"answer": answer})
                    if st != 200:
                        fail("answering ask %s: %d %r" % (a["id"], st, j))
            elif line == "data: [DONE]":
                break
        conn.close()
        with LOCK:
            return asks, (SEEN["results"][-1] if SEEN["results"] else "")

    def told():
        with LOCK:
            return (SEEN["desc"][-1] if SEEN["desc"] else "",
                    SEEN["schema"][-1] if SEEN["schema"] else "",
                    SEEN["system"][-1] if SEEN["system"] else "")

    try:
        start(cfg0)

        # ---- restricted, local: Automatic is the shell ----
        st, j = api("GET", "/v1/execute-code/langs")
        if st != 200 or j.get("auto") != "bash" or j.get("effective") != "bash":
            fail("restricted: Automatic should be bash, got %d %r" % (st, j))
        if j.get("auto_reason") != "local_restricted" or j.get("restricted") is not True:
            fail("restricted: want auto_reason local_restricted, got %r" % j)
        if j.get("gated_langs") != ["python", "node", "php", "pascal"]:
            fail("restricted: gated_langs, got %r" % j.get("gated_langs"))
        if "restrict_to_workspace is on" not in j.get("auto_detail", ""):
            fail("restricted: auto_detail should say why, got %r" % j.get("auto_detail"))
        py = [l for l in j.get("langs", []) if l.get("id") == "python"]
        if not py or not py[0].get("available"):
            fail("restricted: python is still listed as installed: %r" % j)
        print("  ok: GET /v1/execute-code/langs: Automatic is %s; gated: %s"
              % (j["auto_detail"], ", ".join(j["gated_langs"])))

        asks, res = chat("bash-nolang")
        if asks or "SH-2" not in res or "exit=0" not in res or not took("ran_sh.txt"):
            fail("restricted: a bash script with no lang should run unasked (asks=%r, result=%r)"
                 % (asks, res[:300]))
        desc, schema, system = told()
        if "SHELL script" not in desc or "With no `lang` it runs as bash" not in desc:
            fail("restricted: the description should be the shell's, got %r" % desc[:300])
        if "restrict_to_workspace is on here: a python, node, php or pascal script" not in desc:
            fail("restricted: the description should say the other languages ask, got %r" % desc[-400:])
        if "python, node, php and pascal ask the operator first" not in schema:
            fail("restricted: the schema should say so, got %r" % schema[:500])
        if "execute_code runs bash here when no `lang` is given; a python, node, php or pascal script" not in system:
            fail("restricted: the This machine line should say bash, and who asks")
        if "runs Python here" in system:
            fail("restricted: the This machine line still says Python")
        print("  ok: a bash script with no lang runs unasked; description, schema and This machine agree")

        st, j = api("GET", "/v1/doctor")
        checks = {c.get("name"): c for c in j.get("checks", [])}
        if "default auto: bash (restrict_to_workspace is on" not in checks.get("code", {}).get("reason", ""):
            fail("doctor: want the code check saying auto is bash and why, got %r" % checks.get("code"))
        print("  ok: GET /v1/doctor: %s" % checks["code"]["reason"][:110])

        # ---- the question ----
        asks, res = chat("py", "allow")
        if len(asks) != 1 or asks[0].get("tool") != "execute_code":
            fail("python script: the chat should be asked once, got %r" % asks)
        why = json.dumps(asks[0])
        if "a python script is not read by the shell safety rules or held to the workspace. Allow this script?" not in why:
            fail("python script: the ask should carry the reason, got %r" % why[:600])
        if "PY-RAN" not in res or not took("ran_py.txt"):
            fail("python script, allowed: should run, got %r" % res[:400])
        print("  ok: lang python: the chat is asked with the reason; allowed, the script runs")

        asks, res = chat("py", "deny")
        if len(asks) != 1 or took("ran_py.txt") or "declined" not in res:
            fail("python script, declined: should not run (asks=%r, result=%r)" % (asks, res[:400]))
        if "shell_backend" not in res or "restrict_to_workspace off" not in res:
            fail("python script, declined: the model should be told the remedy, got %r" % res[:600])
        print("  ok: declined: the script does not run, and the model is told why and what else to do")

        asks, res = chat("py", None, inline=False)
        if took("ran_py.txt") or "nobody answered" not in res or "restrict_to_workspace is on" not in res:
            fail("python script, nobody to ask: should be refused with the reason, got %r" % res[:600])
        print("  ok: a turn nobody can be asked on: refused, with the reason")

        asks, res = chat("shell-py", "allow")
        if len(asks) != 1 or asks[0].get("tool") != "shell_exec" or "this starts python3" not in json.dumps(asks[0]):
            fail("shell_exec starting python3: should ask, got %r" % asks)
        if not took("ran_py.txt"):
            fail("shell_exec starting python3, allowed: should run, got %r" % res[:400])
        asks, res = chat("shell-py", "deny")
        if len(asks) != 1 or took("ran_py.txt"):
            fail("shell_exec starting python3, declined: should not run (asks=%r)" % asks)
        asks, res = chat("bash-py", "deny")
        if len(asks) != 1 or took("ran_py.txt") or "this starts python3" not in res:
            fail("a bash script starting python3, declined: should not run (asks=%r, %r)" % (asks, res[:300]))
        asks, res = chat("grep", "deny")
        if asks or "1" not in res:
            fail("grep python notes.txt: should run unasked (asks=%r, result=%r)" % (asks, res[:300]))
        print("  ok: shell_exec and a bash script that start python3 ask; grep python does not")

        for key, tool in (("wrap-py", "shell_exec"), ("heredoc-py", "execute_code")):
            asks, res = chat(key, None, inline=False)
            if took("ran_py.txt") or "nobody answered" not in res or "this starts python3" not in res:
                fail("%s, nobody to ask: should be refused with the reason, got %r" % (key, res[:600]))
            asks, res = chat(key, "deny")
            if len(asks) != 1 or asks[0].get("tool") != tool or took("ran_py.txt"):
                fail("%s, declined: should ask once and not run (asks=%r, %r)" % (key, asks, res[:300]))
            asks, res = chat(key, "allow")
            if len(asks) != 1 or "this starts python3" not in json.dumps(asks[0]) or not took("ran_py.txt"):
                fail("%s, allowed: should ask once and run (asks=%r, %r)" % (key, asks, res[:300]))
        asks, res = chat("wrap-grep", "deny")
        if asks or "1" not in res:
            fail("env -u PYTHONPATH grep python: should run unasked (asks=%r, result=%r)" % (asks, res[:300]))
        print("  ok: env -u PYTHONPATH python3 and env bash <<EOF ... python3: refused with nobody, asked with an operator; env -u X grep python is not")

        asks, res = chat("py-nolang", "deny")
        if asks or 'this script is Python' not in res or '"lang":"python"' not in res:
            fail("Python with no lang: should be pointed at lang python, unasked (asks=%r, %r)" % (asks, res[:400]))
        print("  ok: Python with no lang under the shell default: the hint to pass lang, as before")

        # ---- the setting is saved for the next start; what is in force stays ----
        st, c = api("GET", "/v1/config?source=file")
        if st != 200:
            fail("GET /v1/config answered %d" % st)
        c.setdefault("sandbox", {})["restrict_to_workspace"] = False
        st, j = api("PUT", "/v1/config", c)
        if st != 200 or not j.get("saved"):
            fail("PUT restrict_to_workspace false answered %d %r" % (st, j))
        if "sandbox.restrict_to_workspace" not in json.dumps(j.get("restart", j)):
            fail("the save should say the restriction waits for a restart, got %r" % j)
        st, j = api("GET", "/v1/execute-code/langs")
        if j.get("auto_reason") != "local_restricted" or j.get("auto") != "bash":
            fail("before the restart the route says what is in force, got %r" % j)
        asks, res = chat("py", "deny")
        if len(asks) != 1 or took("ran_py.txt"):
            fail("before the restart the script still asks (asks=%r)" % asks)
        print("  ok: PUT restrict_to_workspace false waits for a restart; until then the route and the question hold")

        stop()
        start()
        st, j = api("GET", "/v1/execute-code/langs")
        if j.get("auto") != "python" or j.get("auto_reason") != "local_python":
            fail("unrestricted: Automatic should be python, got %r" % j)
        if j.get("gated_langs") != [] or j.get("restricted") is not False:
            fail("unrestricted: nothing gated, got %r" % j)
        asks, res = chat("py", "deny")
        if asks or "PY-RAN" not in res or not took("ran_py.txt"):
            fail("unrestricted: the Python script should run unasked (asks=%r, %r)" % (asks, res[:300]))
        asks, res = chat("py-nolang", "deny")
        if asks or "PY-RAN" not in res or not took("ran_py.txt"):
            fail("unrestricted: Python with no lang runs as Python (asks=%r, %r)" % (asks, res[:300]))
        asks, res = chat("shell-py", "deny")
        if asks or not took("ran_py.txt"):
            fail("unrestricted: shell_exec starting python3 runs unasked (asks=%r)" % asks)
        desc, schema, system = told()
        if "Python 3 script" not in desc or "restrict_to_workspace is on here" in desc:
            fail("unrestricted: the description should be Python's, with nothing about asking, got %r" % desc[:300])
        if "ask the operator first" in schema:
            fail("unrestricted: the schema should say nothing about asking")
        if "execute_code runs Python here when no `lang` is given (Automatic" not in system:
            fail("unrestricted: the This machine line should say Automatic is Python")
        print("  ok: after the restart, unrestricted: Automatic is Python, nothing asks, every surface says so")
    finally:
        stop()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("interpreter gate e2e: all checks passed")


if __name__ == "__main__":
    main()
