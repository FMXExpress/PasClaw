#!/usr/bin/env python3
"""execute_code's `tool` without the pasclaw executable, against the real gateway.

Reported from Windows with the Docker shell backend: a script in the Linux
container called a code-mode MCP tool and got "C:/.../PasClaw.exe: No such
file or directory", because the `tool` helper ran the host's executable.
A script that runs where the executable cannot now gets its own client for
the tool RPC. There is no Docker daemon and no Windows here, so this is the
nearest honest thing: the real gateway on free ports with the route forced
to the client (PASCLAW_TOOL_ROUTE=client), a minimal environment, no
pasclaw on PATH, and PASCLAW_BIN naming a Windows path that does not exist.
A stand-in MCP server (stdio, code mode) supplies the tools and a stand-in
OpenAI-compatible provider is the model: it calls execute_code with the
script the prompt carries. No real model, no container.

Checked, through the whole chain (model -> execute_code -> the script's
client -> tool RPC -> the loop's gates -> MCP server):

  - bash: a call, text outside ASCII, arguments from stdin and from @file,
    the catalog, a call that fails (exit 1 and its message), and the same
    call over each transport in turn (bash's /dev/tcp, python3, curl);
  - python, node, php, pascal: a call and a failing tool (each where its
    interpreter is installed);
  - a wrong token is refused; a port nobody listens on gives the one-line
    "cannot reach" error, not a path error;
  - the gates are the host's: a tool under a deny rule is refused and never
    runs; a tool under an ask rule is asked about (the ask names the tool),
    runs when allowed, and is refused when nobody answers.

usage: tool_client_e2e.py <pasclaw-binary>
"""
import base64
import hashlib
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
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
STANDIN = os.path.join(HERE, "tool_client_mcp.py")
LOG = None
TOOL_RESULTS = []
LOCK = threading.Lock()
UNI = "h\u00e9llo \u2713 \u65e5\u672c"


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
    """The prompt's first line is "RUN <lang> <base64 script>": the model
    calls execute_code with it, then says "done"."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages") or [{}]
        last = msgs[-1]
        if last.get("role") == "tool":
            with LOCK:
                TOOL_RESULTS.append(str(last.get("content")))
            msg, fin = {"role": "assistant", "content": "done"}, "stop"
        else:
            text = last.get("content")
            if isinstance(text, list):
                text = " ".join(p.get("text", "") for p in text if isinstance(p, dict))
            parts = ((text or "").strip().splitlines() or [""])[0].split(" ")
            if len(parts) == 3 and parts[0] == "RUN":
                args = {"lang": parts[1], "code": base64.b64decode(parts[2]).decode("utf-8")}
                msg = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "c1", "type": "function",
                    "function": {"name": "execute_code", "arguments": json.dumps(args)}}]}
                fin = "tool_calls"
            else:
                msg, fin = {"role": "assistant", "content": "nothing to run"}, "stop"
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
    binary = os.path.abspath(sys.argv[1])
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-tool-client-e2e-"))
    ws = os.path.join(home, "ws")
    os.makedirs(ws)
    marks = os.path.join(home, "marks.txt")
    pport, gport = free_port(), free_port()
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    cfg = {"providers": [{"name": "fake", "kind": "openai",
                          "api_base": "http://127.0.0.1:%d/v1" % pport,
                          "api_key": "sk-test", "model": "m"}],
           "default_provider": "fake", "default_model": "m",
           "sandbox": {"workspace": ws},
           "permissions_ask_timeout_sec": 2,
           "permissions": [{"tool": "stand__locked", "effect": "deny"},
                           {"tool": "stand__danger", "effect": "ask"}],
           "gateway": {"port": gport, "bind_addr": "127.0.0.1"},
           "mcp_servers": [{"name": "stand", "cmd": sys.executable,
                            "args": '"%s" --marks "%s"' % (STANDIN, marks),
                            "enabled": True, "codemode": True}]}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f)
    LOG = os.path.join(home, "gateway.log")
    base = "http://127.0.0.1:%d" % gport
    # As a container sees it: no pasclaw to run, and a PASCLAW_BIN that is
    # the Windows host's. Nothing of this session's environment besides.
    path = os.pathsep.join(p for p in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep)
                           if not os.path.exists(os.path.join(p, "pasclaw")))
    env = {"PATH": path, "HOME": home, "PASCLAW_HOME": home, "NO_COLOR": "1",
           "PASCLAW_TOOL_ROUTE": "client", "PASCLAW_BIN": "C:/nowhere/PasClaw.exe"}
    log = open(LOG, "a")
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1"],
                          env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=log,
                          stderr=subprocess.STDOUT)

    def chat(lang, code, answer=None):
        """One streamed turn that runs `code`. Returns (tool result, asks)."""
        prompt = "RUN %s %s" % (lang, base64.b64encode(code.encode("utf-8")).decode())
        with LOCK:
            n = len(TOOL_RESULTS)
        conn = http.client.HTTPConnection("127.0.0.1", gport, timeout=120)
        conn.request("POST", "/v1/chat/completions",
                     json.dumps({"model": "m", "stream": True,
                                 "messages": [{"role": "user", "content": prompt}]}),
                     {"Content-Type": "application/json", "X-PasClaw-Asks": "inline"})
        resp = conn.getresponse()
        asks = []
        while True:
            line = resp.readline()
            if not line:
                break
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith(": pasclaw-ask-resolved "):
                r = json.loads(line[len(": pasclaw-ask-resolved "):])
                for a in asks:
                    if a["id"] == r["id"]:
                        a["resolved"] = r["answer"]
            elif line.startswith(": pasclaw-ask "):
                a = json.loads(line[len(": pasclaw-ask "):])
                asks.append(a)
                if answer is not None:
                    req = urllib.request.Request(base + "/v1/permissions/" + a["id"], method="POST",
                                                 data=json.dumps({"answer": answer}).encode(),
                                                 headers={"Content-Type": "application/json"})
                    urllib.request.urlopen(req, timeout=30).read()
            elif line == "data: [DONE]":
                break
        conn.close()
        with LOCK:
            if len(TOOL_RESULTS) <= n:
                fail("the model was handed no tool result for a %s script" % lang)
            return TOOL_RESULTS[-1], asks

    def want(out, needle, what):
        if needle not in out:
            fail("%s: expected %r in: %s" % (what, needle, out[:900]))

    def lacks(out, needle, what):
        if needle in out:
            fail("%s: did not expect %r in: %s" % (what, needle, out[:900]))

    def marked():
        if not os.path.exists(marks):
            return []
        with open(marks) as f:
            return f.read().split()

    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")
        # the stand-in MCP server connects in the background
        out = ""
        for _ in range(60):
            out, _ = chat("bash", "tool --catalog stand\n")
            if "stand__echo" in out:
                break
            time.sleep(0.5)
        else:
            fail("the stand-in server's tools never reached the catalog: " + out[:600])
        want(out, "stand__danger", "bash: the catalog lists the server's tools")
        print("  ok: bash: `tool --catalog` through the client lists the code-mode server's tools")

        # ---- the report's situation ----
        out, _ = chat("bash", 'echo "bin=$PASCLAW_BIN"\ncommand -v pasclaw || echo no-pasclaw\n'
                              "tool stand__echo '{\"text\":\"plain\"}'\n")
        want(out, "bin=\n", "the script is given no executable to run")
        want(out, "no-pasclaw", "no pasclaw on the script's PATH")
        want(out, "echo:plain", "bash: the call goes through all the same")
        lacks(out, "No such file", "bash: no path error")
        print("  ok: bash: a code-mode tool call works with no pasclaw to run and a Windows PASCLAW_BIN")

        digest = hashlib.md5(("echo:" + UNI + "\n").encode("utf-8")).hexdigest()
        out, _ = chat("bash",
                      "tool stand__echo '{\"text\":\"%s\"}' | md5sum\n" % UNI +
                      "printf '%s' '{\"text\":\"from stdin\"}' | tool stand__echo --args-stdin\n"
                      "printf '%s' '{\"text\":\"from a file\"}' > args.json\n"
                      "tool stand__echo @args.json\n"
                      "tool stand__nothere '{}'\necho \"rc=$?\"\n")
        want(out, digest, "bash: text outside ASCII there and back, byte for byte")
        want(out, "echo:from stdin", "bash: arguments on standard input")
        want(out, "echo:from a file", "bash: arguments from @file")
        want(out, "unknown tool: stand__nothere", "bash: a failing call's message")
        want(out, "rc=1", "bash: a failing call is exit 1")
        print("  ok: bash: non-ASCII, --args-stdin, @file, a failing tool (exit 1 and its message)")

        for tr, need in (("devtcp", None), ("python3", "python3"), ("curl", "curl")):
            if need and not shutil.which(need):
                print("  skip: bash over %s (not installed)" % tr)
                continue
            out, _ = chat("bash", "export PASCLAW_TOOL_TRANSPORTS=%s\n" % tr +
                          "tool stand__echo '{\"text\":\"via %s\"}'\n" % tr +
                          "tool stand__echo '{\"text\":\"%s\"}' | md5sum\n" % UNI +
                          "tool stand__nothere; echo \"rc=$?\"\n")
            want(out, "echo:via " + tr, "bash over %s: the call" % tr)
            want(out, digest, "bash over %s: non-ASCII" % tr)
            want(out, "rc=1", "bash over %s: a failing tool" % tr)
            print("  ok: bash over %s" % tr)

        # ---- the other languages ----
        scripts = {
            "python": ("python3",
                       'print(tool("stand__echo", {"text": "%s"}))\n' % "py" +
                       'import hashlib\n'
                       'print(hashlib.md5((tool("stand__echo", {"text": "%s"}) + "\\n").encode()).hexdigest())\n' % UNI +
                       'try:\n    tool("stand__nothere")\nexcept RuntimeError as e:\n    print("ERR", e)\n'),
            "node": ("node",
                     'console.log(tool("stand__echo", {text: "node"}));\n'
                     'console.log(require("crypto").createHash("md5").update('
                     'tool("stand__echo", {text: "%s"}) + "\\n").digest("hex"));\n' % UNI +
                     'try { tool("stand__nothere"); } catch (e) { console.log("ERR", e.message); }\n'),
            "php": ("php",
                    'echo tool("stand__echo", ["text" => "php"]), "\\n";\n'
                    'echo md5(tool("stand__echo", ["text" => "%s"]) . "\\n"), "\\n";\n' % UNI +
                    'try { tool("stand__nothere"); } catch (RuntimeException $e) { echo "ERR ", $e->getMessage(), "\\n"; }\n'),
            "pascal": ("instantfpc",
                       "program t;\nuses SysUtils, md5;\nbegin\n"
                       "  WriteLn(tool('stand__echo', '{\"text\":\"pascal\"}'));\n"
                       "  WriteLn(MD5Print(MD5String(tool('stand__echo', '{\"text\":\"%s\"}') + #10)));\n" % UNI +
                       "  try tool('stand__nothere'); except on E: Exception do WriteLn('ERR ', E.Message); end;\n"
                       "end.\n"),
        }
        names = {"python": "py"}
        for lang, (interp, code) in scripts.items():
            if not shutil.which(interp):
                print("  skip: %s (no %s)" % (lang, interp))
                continue
            out, _ = chat(lang, code)
            want(out, "echo:" + names.get(lang, lang), "%s: the call" % lang)
            want(out, digest, "%s: non-ASCII there and back" % lang)
            want(out, "ERR tool stand__nothere: unknown tool: stand__nothere", "%s: a failing tool" % lang)
            lacks(out, "No such file", "%s: no path error" % lang)
            print("  ok: %s: a call, non-ASCII, a failing tool" % lang)

        # ---- a wrong token; nobody listening ----
        out, _ = chat("bash",
                      "sed 's/\"token\":\"/\"token\":\"00/' \"$PASCLAW_TOOL_RPC_INFO\" > bad.json\n"
                      "PASCLAW_TOOL_RPC_INFO=$PWD/bad.json tool stand__echo '{\"text\":\"sneaky\"}'\n"
                      "echo \"rc=$?\"\n")
        want(out, "invalid token", "a wrong token is refused")
        lacks(out, "echo:sneaky", "a wrong token: the tool did not run")
        want(out, "rc=1", "a wrong token: exit 1")
        out, _ = chat("bash",
                      "printf '%s' '{\"port\":1,\"token\":\"abc\",\"pid\":1}' > dead.json\n"
                      "PASCLAW_TOOL_RPC_INFO=$PWD/dead.json tool stand__echo '{\"text\":\"x\"}'\n"
                      "echo \"rc=$?\"\n")
        want(out, "tool: cannot reach PasClaw's tool RPC at 127.0.0.1:1", "nobody listening: said in one line")
        want(out, "rc=2", "nobody listening: exit 2")
        lacks(out, "No such file", "nobody listening: not a path error")
        print("  ok: a wrong token is refused; an unreachable RPC is one clear line and exit 2")

        # ---- the gates are the host's ----
        # (a gate's refusal is handed to the script as the call's text, as it
        # is to `pasclaw __tool`: the model reads it in the script's output)
        out, asks = chat("bash", "tool stand__locked '{}'\n")
        if "locked" in marked() or "locked ran" in out:
            fail("a tool under a deny rule ran through the client: " + out[:600])
        if asks:
            fail("a deny rule should not ask: %r" % asks)
        want(out, 'refused: tool "stand__locked" is denied by the permissions rules', "a denied tool: the script is told")
        print("  ok: a tool under a deny rule is refused through the client and never runs")

        out, asks = chat("bash", "tool stand__danger '{\"text\":\"1\"}'\necho \"rc=$?\"\n", answer="allow")
        if len(asks) != 1 or asks[0].get("tool") != "stand__danger":
            fail("an ask rule: want one ask naming stand__danger, got %r" % asks)
        if asks[0].get("resolved") != "allow" or "danger" not in marked():
            fail("an ask rule, allowed: the tool should run (asks=%r marks=%r out=%s)" % (asks, marked(), out[:400]))
        want(out, "danger ran", "an ask rule, allowed: the result reaches the script")
        want(out, "rc=0", "an ask rule, allowed: exit 0")
        os.remove(marks)
        out, asks = chat("bash", "tool stand__danger '{\"text\":\"2\"}'\necho \"rc=$?\"\n", answer=None)
        if len(asks) != 1 or asks[0].get("resolved") != "nobody":
            fail("an ask rule, unanswered: want one ask resolved as nobody, got %r" % asks)
        if "danger" in marked():
            fail("an ask nobody answered still ran the tool")
        want(out, "refused", "an ask rule, unanswered: the script is told")
        lacks(out, "danger ran", "an ask rule, unanswered: no result")
        if shutil.which("python3"):
            out, asks = chat("python", 'print("GOT", tool("stand__danger"))\n', answer="deny")
            if len(asks) != 1 or "danger" in marked():
                fail("python, an ask declined: asks=%r marks=%r" % (asks, marked()))
            want(out, "GOT refused", "python: a declined ask is a refusal")
            lacks(out, "danger ran", "python: a declined ask: no result")
        print("  ok: a tool under an ask rule is asked about by name; allowed it runs, unanswered or declined it does not")
    finally:
        if gw.poll() is None:
            gw.send_signal(signal.SIGINT)
            try:
                gw.wait(10)
            except subprocess.TimeoutExpired:
                gw.kill()
                gw.wait(5)
        log.close()
        httpd.shutdown()
    shutil.rmtree(home, ignore_errors=True)
    print("tool client e2e: all checks passed")


if __name__ == "__main__":
    main()
