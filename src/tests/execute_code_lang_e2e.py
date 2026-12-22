#!/usr/bin/env python3
"""execute_code.default_lang against the real gateway.

The real binary on free ports, with a fake OpenAI-compatible provider whose
model answers a prompt by calling execute_code with the script the prompt
names -- and never a "lang", so what runs is the configured default. The
provider keeps the execute_code description from every request, which is
what the model is told. Checked:

  - default_lang python: GET /v1/execute-code/langs says so; the tool's
    description says Python is the default; Python sent with no lang runs
    (output and exit code come back), and `tool("read_file", {...})` from
    the Python script calls back into the gateway's own tools;
  - PUT /v1/config to bash, no restart: the next turn's description says
    bash, and the same Python is refused with the way to run it
    ("lang":"python"); a word that is not a language is a 400;
  - PUT to auto (Automatic), with python3 here: Automatic is Python --
    langs says auto python with why, the description and the system
    prompt's *This machine* line say Automatic is Python and that bash is
    still there with `lang`, Python with no lang runs, and a plain bash
    loop with no lang still runs as bash (with a note); doctor says it;
  - PUT to php, then pascal: a PHP script and a Pascal program with no lang
    run as the new default and call read_file back through `tool`;
  - GET /v1/doctor carries the code check.

Skips (passes) when there is no python3 on PATH.

usage: execute_code_lang_e2e.py <pasclaw-binary>
"""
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
SEEN = {"desc": [], "results": [], "system": []}
LOCK = threading.Lock()

SCRIPTS = {
    "sum": "import json\nimport os\nprint(json.dumps({'sum': 2 + 3}))\nraise SystemExit(4)\n",
    "callback": ("import json\nimport sys\n"
                 "text = tool('read_file', {'path': 'note.txt'})\n"
                 "print('CALLBACK', 'hello from the workspace' in text)\n"),
    "shell": "for i in 1 2; do echo SH-$i; done\n",
    "php": ("<?php\ndeclare(strict_types=1);\n"
            "$t = tool('read_file', ['path' => 'note.txt']);\n"
            "echo 'PHP ', str_contains($t, 'hello from the workspace') ? 'yes' : 'no', \"\\n\";\n"),
    "pascal": ("program readnote;\n"
               "var t: string;\n"
               "begin\n"
               "  t := tool('read_file', '{\"path\": \"note.txt\"}');\n"
               "  WriteLn('PAS ', Pos('hello from the workspace', t) > 0);\n"
               "end.\n"),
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
            msg = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c1", "type": "function",
                "function": {"name": "execute_code",
                             "arguments": json.dumps({"code": SCRIPTS.get(key, "print(1)\n")})}}]}
            fin = "tool_calls"
        out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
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
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-ec-lang-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    with open(os.path.join(ws, "note.txt"), "w") as f:
        f.write("hello from the workspace\n")
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    cfg = {"providers": [{"name": "fake", "kind": "openai",
                          "api_base": "http://127.0.0.1:%d/v1" % pport,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "sandbox": {"workspace": ws},
           "execute_code": {"default_lang": "python"},
           "gateway": {"port": gport, "bind_addr": "127.0.0.1"}}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "gateway.log")
    base = "http://127.0.0.1:%d" % gport
    log = open(LOG, "a")
    proc = subprocess.Popen(
        [binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
        env=dict(os.environ, PASCLAW_HOME=home), cwd=home,
        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)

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

    def turn(key):
        st, j = api("POST", "/v1/chat/completions",
                    {"model": "m", "messages": [{"role": "user", "content": key}]})
        if st != 200:
            fail("chat %r answered %d %r" % (key, st, j))
        with LOCK:
            return SEEN["desc"][-1] if SEEN["desc"] else "", SEEN["results"][-1] if SEEN["results"] else ""

    def set_lang(lang):
        st, c = api("GET", "/v1/config?source=file")
        if st != 200:
            fail("GET /v1/config answered %d" % st)
        c.setdefault("execute_code", {})["default_lang"] = lang
        return api("PUT", "/v1/config", c)

    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

        st, j = api("GET", "/v1/execute-code/langs")
        if st != 200 or j.get("default") != "python" or j.get("effective") != "python":
            fail("langs: want default and effective python, got %d %r" % (st, j))
        py = [l for l in j.get("langs", []) if l.get("id") == "python"]
        if not py or not py[0].get("available") or not py[0].get("interpreter"):
            fail("langs: python should be available with its interpreter: %r" % j)
        print("  ok: GET /v1/execute-code/langs: default python, found as %s" % py[0]["interpreter"])

        desc, res = turn("sum")
        if "Python 3 script" not in desc or "runs as python" not in desc:
            fail("default python: the description should say so, got %r" % desc[:300])
        if "exit=4" not in res or '{"sum": 5}' not in res:
            fail("default python: Python with no lang should run, got %r" % res[:400])
        print("  ok: default python: the description says so; Python with no lang runs (exit=4, output)")

        desc, res = turn("callback")
        if "exit=0" not in res or "CALLBACK True" not in res:
            fail("python tool(): should call read_file back through the gateway, got %r" % res[:400])
        print("  ok: tool('read_file', {...}) from Python calls the gateway's own tools")

        st, j = set_lang("cobol")
        if st != 400 or "default_lang" not in json.dumps(j):
            fail("a word that is not a language answered %d %r, want a 400" % (st, j))
        st, j = set_lang("bash")
        if st != 200 or not j.get("saved"):
            fail("PUT bash answered %d %r" % (st, j))
        st, j = api("GET", "/v1/execute-code/langs")
        if j.get("default") != "bash":
            fail("after PUT: langs still %r" % j)
        desc, res = turn("sum")
        if "SHELL script" not in desc or "runs as bash" not in desc:
            fail("after PUT bash (no restart): the next description should say bash, got %r" % desc[:300])
        if "this script is Python" not in res or '"lang":"python"' not in res:
            fail("default bash: Python with no lang should be refused with the way to run it, got %r" % res[:400])
        print("  ok: PUT /v1/config to bash applies live: description says bash, Python is pointed at lang python")

        # Automatic, with python3 here: Python.
        st, j = set_lang("auto")
        if st != 200:
            fail("PUT auto answered %d %r" % (st, j))
        st, j = api("GET", "/v1/execute-code/langs")
        if j.get("default") != "auto" or j.get("auto") != "python" or j.get("effective") != "python":
            fail("auto with python3 here: langs should say auto is python, got %r" % j)
        if "was found" not in j.get("auto_detail", ""):
            fail("langs: auto_detail should say why, got %r" % j)
        # this gateway runs commands here with no workspace restriction
        if j.get("auto_reason") != "local_python" or j.get("gated_langs") != [] or j.get("restricted") is not False:
            fail("langs: want auto_reason local_python and nothing gated, got %r" % j)
        print("  ok: GET /v1/execute-code/langs: Automatic is %s" % j["auto_detail"])
        desc, res = turn("sum")
        if "Python 3 script" not in desc or "Automatic: Python was found" not in desc:
            fail("auto: the description should say Automatic is Python here, got %r" % desc[:400])
        if 'a shell script still runs with `lang`:"bash"' not in desc:
            fail("auto: the description should say bash is still there, got %r" % desc[:500])
        if "exit=4" not in res or '{"sum": 5}' not in res:
            fail("auto: Python with no lang should run, got %r" % res[:400])
        with LOCK:
            system = SEEN["system"][-1] if SEEN["system"] else ""
        if "execute_code runs Python here when no `lang` is given (Automatic" not in system:
            fail("auto: the system prompt's This machine line should say Automatic is Python")
        if 'set `lang` to "bash"' not in system:
            fail("auto: the This machine line should say bash is there with lang")
        print("  ok: auto: description and This machine say Automatic is Python; Python with no lang runs")
        desc, res = turn("shell")
        if "exit=0" not in res or "SH-2" not in res or "ran as bash" not in res:
            fail("auto: a bash loop with no lang should still run as bash, got %r" % res[:400])
        print("  ok: auto: a plain bash script with no lang still runs as bash, and says so")
        st, j = api("GET", "/v1/doctor")
        checks = {c.get("name"): c for c in j.get("checks", [])}
        if "default auto: python (" not in checks.get("code", {}).get("reason", ""):
            fail("doctor: want the code check saying auto is python, got %r" % checks.get("code"))
        print("  ok: GET /v1/doctor: %s" % checks["code"]["reason"])

        for lang, key, want in (("php", "php", "PHP yes"), ("pascal", "pascal", "PAS TRUE")):
            st, j = api("GET", "/v1/execute-code/langs")
            row = [l for l in j.get("langs", []) if l.get("id") == lang]
            if not row or not row[0].get("available"):
                print("  skip: %s is not installed here" % lang)
                continue
            st, j = set_lang(lang)
            if st != 200:
                fail("PUT %s answered %d %r" % (lang, st, j))
            desc, res = turn(key)
            if "runs as " + lang not in desc:
                fail("default %s: the description should say so, got %r" % (lang, desc[:300]))
            if "exit=0" not in res or want not in res:
                fail("default %s: the script should run and call read_file back, got %r" % (lang, res[:500]))
            print("  ok: default %s (live): a %s script with no lang runs and calls tool('read_file')" % (lang, lang))
        set_lang("bash")

        st, j = api("GET", "/v1/doctor")
        checks = {c.get("name"): c for c in j.get("checks", [])}
        if "code" not in checks or "default bash" not in checks["code"].get("reason", ""):
            fail("doctor: want a code check saying default bash, got %r" % checks.get("code"))
        print("  ok: GET /v1/doctor: %s" % checks["code"]["reason"])
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        log.close()
        httpd.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("execute_code default_lang e2e: all checks passed")


if __name__ == "__main__":
    main()
