#!/usr/bin/env python3
"""`pasclaw relay --dir`: an outside agent is the model, through files.

Runs the real binary twice: a scratch gateway whose provider is the relay,
and `pasclaw relay --dir DIR` as its worker (no provider, no API key). This
script plays the outside agent: it reads DIR/req-N.delta.md and writes the
answers the way the docs tell an agent to (under a .tmp name, then a
rename):

  req-5  (numbered after the req-4.json already in DIR) answered in the
         marker format with a read_file call on a file in the workspace,
         so PasClaw (not the agent) runs the tool;
  req-6  must carry that tool's real output; first answered with a call
         to a tool the request does not offer, which the worker must refuse
         with resp-6.error.txt and set aside, then with a fixed resp-6.json;
  the chat turn must end with the fixed reply's text.

Also checked: the delta for req-6 shows only what is new (the tool result,
not the user's prompt again) and names the tool.

usage: relay_file_worker_e2e.py <pasclaw-binary>
"""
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

MARK = "tortoise-7f3c"
PROMPT = "What does note.txt say? Quote it."
FINAL = "The note says: " + MARK

LOGS = []


def fail(msg):
    print("FAIL: " + msg)
    for path in LOGS:
        if os.path.exists(path):
            with open(path, errors="replace") as f:
                print("---- %s (tail) ----\n%s" % (os.path.basename(path),
                                                 "".join(f.readlines()[-25:])))
    sys.exit(1)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def put(path, text):
    """What the docs ask of a writer: a temporary name, then a rename."""
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def wait_for(path, what, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            time.sleep(0.1)
            return
        time.sleep(0.1)
    fail("timed out waiting for " + what + " (" + os.path.basename(path) + ")")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-fw-e2e-")
    procs = []
    try:
        ws = os.path.join(home, "ws")
        os.makedirs(ws)
        with open(os.path.join(ws, "note.txt"), "w") as f:
            f.write("Remember the " + MARK + ".\n")
        files = os.path.join(home, "relay")
        os.makedirs(files)
        # A request from an earlier run: numbering continues after it.
        with open(os.path.join(files, "req-4.json"), "w") as f:
            f.write("{}")
        wait_for(os.path.join(files, "req-4.json"), "the seed file", 1)

        port = free_port()
        base = "http://127.0.0.1:%d" % port
        cfg = {
            "providers": [{"name": "relay", "kind": "relay", "api_base": "", "api_key": "",
                           "model": "file-model"}],
            "default_provider": "relay", "default_model": "file-model",
            "relay_wait_timeout_ms": 120000,
            "sandbox": {"workspace": ws},
            "gateway": {"port": port, "bind_addr": "127.0.0.1"},
        }
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(cfg, f)
        env = dict(os.environ, PASCLAW_HOME=home)
        for k in ("PASCLAW_GATEWAY_TOKEN", "PASCLAW_RELAY_TOKEN", "PASCLAW_GATEWAY_URL"):
            env.pop(k, None)
        glog = os.path.join(home, "gateway.log")
        LOGS.append(glog)
        gw = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"],
                              env=env, cwd=home, stdin=subprocess.DEVNULL,
                              stdout=open(glog, "w"), stderr=subprocess.STDOUT)
        procs.append(gw)
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")
        tok = json.loads(urllib.request.urlopen(base + "/v1/relay/worker-token").read())
        relay_token = tok.get("token") or tok.get("worker_token") or list(tok.values())[0]

        wlog = os.path.join(home, "worker.log")
        LOGS.append(wlog)
        wenv = dict(env, PASCLAW_RELAY_TOKEN=relay_token)
        worker = subprocess.Popen([binary, "relay", "--dir", files, "--gateway-url", base,
                                   "--model", "file-model", "--worker-id", "files"],
                                  env=wenv, cwd=home, stdin=subprocess.DEVNULL,
                                  stdout=open(wlog, "w"), stderr=subprocess.STDOUT)
        procs.append(worker)
        for _ in range(80):
            st = json.loads(urllib.request.urlopen(base + "/v1/relay/status").read())
            if "files" in json.dumps(st):
                break
            time.sleep(0.25)
        else:
            fail("the file worker never showed in /v1/relay/status")

        result = {}

        def chat():
            body = json.dumps({"model": "file-model",
                               "messages": [{"role": "user", "content": PROMPT}]}).encode()
            r = urllib.request.Request(base + "/v1/chat/completions", data=body, method="POST")
            r.add_header("Content-Type", "application/json")
            try:
                result["reply"] = json.loads(urllib.request.urlopen(r, timeout=180).read())
            except Exception as e:
                result["error"] = str(e)

        t = threading.Thread(target=chat, daemon=True)
        t.start()

        # ---- req-5: the first request, numbered after the seed ----
        p = lambda name: os.path.join(files, name)
        wait_for(p("req-5.delta.md"), "req-5")
        if read(p("LATEST")).strip() != "5":
            fail("LATEST should say 5, says " + read(p("LATEST")))
        req1 = json.loads(read(p("req-5.json")))
        names = [x.get("name") for x in req1.get("tools", [])]
        if "read_file" not in names:
            fail("read_file not offered: %s" % names)
        d1 = read(p("req-5.delta.md"))
        for want in ("# req-5", PROMPT, "read_file", "first request", "resp-5.json or resp-5.txt"):
            if want not in d1:
                fail("req-5.delta.md lacks %r:\n%s" % (want, d1[:2000]))
        put(p("resp-5.txt"), "@@@content\nReading the note.\n@@@call read_file\n"
                             "@@@arg path\nnote.txt\n")

        # ---- req-6: carries PasClaw's tool result ----
        wait_for(p("req-6.delta.md"), "req-6 (after the read_file call)")
        req2 = json.loads(read(p("req-6.json")))
        msgs = req2["messages"]
        asst = [m for m in msgs if m.get("role") == "assistant" and m.get("tool_calls")]
        if not asst or asst[-1]["tool_calls"][0]["function"]["name"] != "read_file":
            fail("req-6 has no assistant read_file call: %s" % json.dumps(msgs)[-800:])
        args = json.loads(asst[-1]["tool_calls"][0]["function"]["arguments"])
        if args != {"path": "note.txt"}:
            fail("the call's arguments came through as %r" % args)
        tool = [m for m in msgs if m.get("role") == "tool"]
        if not tool or MARK not in tool[-1].get("content", ""):
            fail("req-6's tool result lacks the file's text: %s" % json.dumps(tool)[:800])
        d2 = read(p("req-6.delta.md"))
        if PROMPT in d2 or "first request" in d2:
            fail("req-6.delta.md repeats the old messages:\n" + d2[:2000])
        if MARK not in d2 or "### tool read_file" not in d2:
            fail("req-6.delta.md lacks the named tool result:\n" + d2[:2000])

        # A bad answer first: a tool this request does not offer.
        put(p("resp-6.txt"), "@@@call delete_everything\n@@@arg path\n/\n")
        wait_for(p("resp-6.error.txt"), "the refusal of a bad answer")
        err = read(p("resp-6.error.txt"))
        if "delete_everything" not in err or "read_file" not in err:
            fail("resp-6.error.txt does not say what is wrong: " + err)
        wait_for(p("resp-6.txt.rejected"), "the bad answer set aside", 5)
        if os.path.exists(p("resp-6.txt")):
            fail("the bad answer is still under its name")
        time.sleep(0.6)
        if "reply" in result or "error" in result:
            fail("the turn ended on a bad answer: %s" % result)

        # The fix.
        put(p("resp-6.json"), json.dumps({"content": FINAL}))
        t.join(60)
        if t.is_alive():
            fail("the chat turn never finished after the fixed answer")
        if "error" in result:
            fail("chat failed: " + result["error"])
        content = result["reply"]["choices"][0]["message"].get("content") or ""
        if FINAL not in content:
            fail("the reply is %r, wanted %r" % (content, FINAL))
        time.sleep(0.3)
        if os.path.exists(p("resp-6.error.txt")):
            fail("resp-6.error.txt was left after the fixed answer was accepted")
        if os.path.exists(p("req-7.json")):
            fail("an extra request was made after the final answer")
        print("relay_file_worker_e2e: OK (tool round, refusal and fix, final reply)")
    finally:
        for proc in reversed(procs):
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
                try:
                    proc.wait(10)
                except subprocess.TimeoutExpired:
                    proc.kill()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
