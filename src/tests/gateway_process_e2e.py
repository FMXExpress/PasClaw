#!/usr/bin/env python3
"""The gateway and the processes its turns start (Linux: reads /proc).

A real build run drove PasClaw through `pasclaw gateway` and found:

  - a `php -S` it started through shell_exec held the gateway's listening
    socket (fd 3), so a restarted gateway could not listen on its port;
  - SIGTERM did not stop the gateway (one Ctrl-C was not enough either,
    while a turn was running);
  - the agent could not stop the server it had started (kill / pkill are
    refused) and shell_background servers outlived everything.

Against the real binary with a fake OpenAI-compatible provider this script
runs, which answers each turn by calling the tool the turn's text names
and then echoes the tool's result back as the reply. Checked:

  - a command a turn runs (shell_exec, and shell_background) has no socket
    and no descriptor of the gateway's but its stdio: the listening
    socket in particular is not among them;
  - shell_processes lists the agent's processes -- a shell_background
    server and one started with `(cmd &)`, which left the shell's tree --
    and stops one by `match`; `pkill` is refused and the refusal names
    shell_processes;
  - SIGTERM stops the gateway: exit code 0, run file gone, the agent's
    processes stopped, and a new gateway listens on the same port at once;
  - SIGTERM with a turn still waiting on its model: the gateway still
    exits, after the stop grace (PASCLAW_STOP_GRACE_SEC);
  - SIGHUP stops it the same way, unless it was started with SIGHUP
    ignored (nohup), when it keeps running and SIGTERM stops it;
  - started with SIGTERM blocked (inherited from its parent), SIGTERM
    still stops it.

usage: gateway_process_e2e.py <pasclaw-binary>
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
import urllib.request

LOG = None
HOLD_SECS = 60


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-30:]))
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


# What each turn's text makes the fake model do.
PLANS = {
    "FDS": ("shell_exec", {"command": "ls -l /proc/self/fd"}),
    "BGFDS": ("shell_background", {"command": "ls -l /proc/self/fd > bgfds.txt"}),
    "BG": ("shell_background", {"command": "exec sleep 1234", "timeout_sec": 600}),
    "ESCAPE": ("shell_exec", {"command": "(sleep 1235 > /dev/null 2>&1 &) ; echo started"}),
    "LIST": ("shell_processes", {"action": "list"}),
    "PKILL": ("shell_exec", {"command": "pkill -f 'sleep 1235'"}),
    "STOPMATCH": ("shell_processes", {"action": "stop", "match": "sleep 1235"}),
    "PARENT": ("shell_background", {"command": "sh -c 'sleep 1237 & wait'", "timeout_sec": 600}),
    "STOPPARENT": ("shell_processes", {"action": "stop", "match": "sleep 1237 & wait"}),
}


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        user = ""
        for m in msgs:
            if m.get("role") == "user":
                c = m.get("content")
                user = c if isinstance(c, str) else json.dumps(c)
        if last.get("role") == "tool":
            c = last.get("content")
            msg = {"role": "assistant",
                   "content": "RESULT:" + (c if isinstance(c, str) else json.dumps(c))}
            fin = "stop"
        elif "HOLD" in user:
            time.sleep(HOLD_SECS)
            msg, fin = {"role": "assistant", "content": "late"}, "stop"
        else:
            plan = next((PLANS[k] for k in sorted(PLANS, key=len, reverse=True) if k in user), None)
            if plan is None:
                msg, fin = {"role": "assistant", "content": "nothing to do"}, "stop"
            else:
                msg = {"role": "assistant", "content": None, "tool_calls": [{
                    "id": "call1", "type": "function",
                    "function": {"name": plan[0], "arguments": json.dumps(plan[1])}}]}
                fin = "tool_calls"
        out = json.dumps({"id": "c", "object": "chat.completion", "model": "m",
                          "choices": [{"index": 0, "finish_reason": fin, "message": msg}],
                          "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except OSError:
            pass

    def log_message(self, *a):
        pass


def procs_with(text):
    """Pids whose command line contains text."""
    found = []
    for d in os.listdir("/proc"):
        if not d.isdigit():
            continue
        try:
            with open("/proc/%s/cmdline" % d, "rb") as f:
                cmd = f.read().replace(b"\0", b" ").decode("utf-8", "replace")
            with open("/proc/%s/stat" % d) as f:
                if f.read().rsplit(")", 1)[1].split()[0] == "Z":
                    continue
        except OSError:
            continue
        if text in cmd:
            found.append(int(d))
    return found


def listen_inode(port):
    want = ":%04X" % port
    with open("/proc/net/tcp") as f:
        for line in f.readlines()[1:]:
            parts = line.split()
            if parts[1].endswith(want) and parts[3] == "0A":
                return parts[9]
    return None


class Gateway:
    def __init__(self, binary, home, port, pport, env_extra=None, preexec=None):
        global LOG
        self.home, self.port = home, port
        self.base = "http://127.0.0.1:%d" % port
        ws = os.path.join(home, "ws")
        os.makedirs(ws, exist_ok=True)
        self.ws = ws
        cfg = {
            "providers": [{"name": "fake", "kind": "openai",
                           "api_base": "http://127.0.0.1:%d/v1" % pport,
                           "api_key": "sk-test", "model": "m"}],
            "default_provider": "fake", "default_model": "m",
            "sandbox": {"workspace": ws},
            "gateway": {"port": port, "bind_addr": "127.0.0.1"},
        }
        with open(os.path.join(home, "config.json"), "w") as f:
            json.dump(cfg, f)
        env = dict(os.environ, PASCLAW_HOME=home)
        env.update(env_extra or {})
        LOG = os.path.join(home, "gateway-%d.log" % time.time_ns())
        self.log = open(LOG, "w")
        self.proc = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"],
                                     env=env, cwd=home, stdin=subprocess.DEVNULL,
                                     stdout=self.log, stderr=subprocess.STDOUT,
                                     preexec_fn=preexec)
        for _ in range(120):
            if self.proc.poll() is not None:
                fail("the gateway exited at start (code %s)" % self.proc.returncode)
            try:
                urllib.request.urlopen(self.base + "/v1/health", timeout=1).read()
                return
            except Exception:
                time.sleep(0.25)
        fail("gateway never answered /v1/health")

    def turn(self, text, timeout=120):
        r = urllib.request.Request(self.base + "/v1/chat/completions",
                                   data=json.dumps({"messages": [{"role": "user", "content": text}]}).encode(),
                                   headers={"Content-Type": "application/json"})
        out = json.loads(urllib.request.urlopen(r, timeout=timeout).read())
        return out["choices"][0]["message"].get("content") or ""

    def wait_exit(self, secs):
        try:
            self.proc.wait(secs)
            return True
        except subprocess.TimeoutExpired:
            return False

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(10)
        self.log.close()


def fd_lines(text):
    """{fd number: what it is} from `ls -l /proc/self/fd` output."""
    fds = {}
    for line in text.splitlines():
        if "->" not in line:
            continue
        left, right = line.split("->", 1)
        num = left.split()[-1]
        if num.isdigit():
            fds[int(num)] = right.strip()
    return fds


def check_fds(fds, inode, what):
    if not fds:
        fail("%s: no descriptor listing came back" % what)
    if inode and any(("socket:[%s]" % inode) in v for v in fds.values()):
        fail("%s: the gateway's listening socket is open in the command: %s" % (what, fds))
    sockets = {k: v for k, v in fds.items() if v.startswith("socket:")}
    if sockets:
        fail("%s: a socket of the gateway's is open in the command: %s" % (what, sockets))
    extra = {k: v for k, v in fds.items() if k > 3}
    if extra:
        fail("%s: descriptors beyond stdio (and ls's own) are open in the command: %s" % (what, extra))


def main():
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        print("  skip: needs the pasclaw binary")
        return
    if not os.path.exists("/proc/self/fd") or not sys.platform.startswith("linux"):
        print("  skip: needs Linux /proc")
        return
    binary = os.path.abspath(sys.argv[1])
    pport = free_port()
    psrv = http.server.ThreadingHTTPServer(("127.0.0.1", pport), Provider)
    threading.Thread(target=psrv.serve_forever, daemon=True).start()
    home = os.path.realpath(tempfile.mkdtemp(prefix="pasclaw-gw-process-e2e-"))
    port = free_port()
    gw = None
    try:
        gw = Gateway(binary, home, port, pport)
        inode = listen_inode(port)
        if not inode:
            fail("premise: no listening socket found for port %d" % port)
        gw_fds = os.listdir("/proc/%d/fd" % gw.proc.pid)
        if not any(os.readlink("/proc/%d/fd/%s" % (gw.proc.pid, n)) == "socket:[%s]" % inode
                   for n in gw_fds if os.path.exists("/proc/%d/fd/%s" % (gw.proc.pid, n))):
            fail("premise: the gateway does not hold its listening socket %s" % inode)

        # ---- descriptors a command inherits ----
        out = gw.turn("FDS")
        check_fds(fd_lines(out), inode, "shell_exec")
        ok("a shell_exec command holds no descriptor of the gateway's (listening socket %s)" % inode)
        gw.turn("BGFDS")
        path = os.path.join(gw.ws, "bgfds.txt")
        for _ in range(100):
            if os.path.exists(path) and os.path.getsize(path) > 0:
                break
            time.sleep(0.1)
        with open(path) as f:
            check_fds(fd_lines(f.read()), inode, "shell_background")
        ok("nor does a shell_background command")

        # ---- the agent's own processes ----
        gw.turn("BG")
        out = gw.turn("ESCAPE")
        if "started" not in out:
            fail("the (cmd &) command did not run: %s" % out[:300])
        for _ in range(50):
            if procs_with("sleep 1234") and procs_with("sleep 1235"):
                break
            time.sleep(0.1)
        bg, esc = procs_with("sleep 1234"), procs_with("sleep 1235")
        if not bg or not esc:
            fail("premise: the two sleeps are not running: %s %s" % (bg, esc))
        out = gw.turn("LIST")
        for pid in bg + esc:
            if "pid=%d " % pid not in out:
                fail("shell_processes list does not show pid %d:\n%s" % (pid, out))
        ok("shell_processes lists a shell_background server and a (cmd &) one: %s" % (bg + esc))
        out = gw.turn("PKILL")
        if "shell_processes" not in out or not procs_with("sleep 1235"):
            fail("pkill was not refused with a pointer to shell_processes: %s" % out[:400])
        ok("pkill is refused and the refusal names shell_processes")
        out = gw.turn("STOPMATCH")
        time.sleep(0.3)
        if procs_with("sleep 1235") or "Stopped 1" not in out:
            fail("shell_processes stop by match did not stop the (cmd &) sleep: %s" % out[:400])
        if not procs_with("sleep 1234"):
            fail("stop by match stopped a process it did not match")
        ok("shell_processes stops one by match, and only that one")
        # review #817: a parent stopped takes its children with it
        gw.turn("PARENT")
        for _ in range(50):
            if procs_with("sleep 1237") and procs_with("sleep 1237 & wait"):
                break
            time.sleep(0.1)
        if not procs_with("sleep 1237 & wait"):
            fail("premise: sh -c 'sleep 1237 & wait' is not running")
        out = gw.turn("STOPPARENT")
        time.sleep(0.3)
        if procs_with("sleep 1237"):
            fail("stopping sh -c 'sleep 1237 & wait' left its sleep running: %s\n%s"
                 % (procs_with("sleep 1237"), out[:400]))
        ok("stopping a parent (sh -c 'sleep & wait') stops its child too")
        out = gw.turn("ESCAPE")  # left running for the shutdown

        # ---- SIGTERM ----
        gw.proc.send_signal(signal.SIGTERM)
        t0 = time.time()
        if not gw.wait_exit(15):
            fail("SIGTERM did not stop an idle gateway within 15 s")
        if gw.proc.returncode != 0:
            fail("after SIGTERM the gateway exited with %s" % gw.proc.returncode)
        if os.path.exists(os.path.join(home, "run", "gateway.json")):
            fail("the run file was left behind")
        time.sleep(0.3)
        left = procs_with("sleep 1234") + procs_with("sleep 1235")
        if left:
            fail("the agent's processes outlived the gateway: %s" % left)
        ok("SIGTERM: exit 0 in %.1f s, run file removed, the agent's processes stopped" % (time.time() - t0))
        gw.log.close()

        gw = Gateway(binary, home, port, pport)
        ok("a new gateway listens on the same port at once")

        # ---- SIGTERM while a turn waits on its model ----
        gw.kill()
        gw = Gateway(binary, home, port, pport, {"PASCLAW_STOP_GRACE_SEC": "3"})
        threading.Thread(target=lambda: _quiet(gw.turn, "HOLD"), daemon=True).start()
        time.sleep(1.5)
        gw.proc.send_signal(signal.SIGTERM)
        t0 = time.time()
        if not gw.wait_exit(HOLD_SECS / 2):
            fail("SIGTERM with a turn running did not stop the gateway")
        took = time.time() - t0
        if took > 15:
            fail("SIGTERM with a turn running took %.1f s" % took)
        with open(LOG, errors="replace") as f:
            if "still stopping" not in f.read():
                fail("the log does not say the stop was cut short")
        ok("SIGTERM with a turn still waiting on its model: exit in %.1f s (grace 3 s)" % took)
        gw.log.close()

        # ---- SIGHUP ----
        gw = Gateway(binary, home, port, pport)
        gw.proc.send_signal(signal.SIGHUP)
        if not gw.wait_exit(15) or gw.proc.returncode != 0:
            fail("SIGHUP did not stop the gateway cleanly (%s)" % gw.proc.returncode)
        gw.log.close()
        ok("SIGHUP stops the gateway like SIGTERM")

        gw = Gateway(binary, home, port, pport,
                     preexec=lambda: signal.signal(signal.SIGHUP, signal.SIG_IGN))
        gw.proc.send_signal(signal.SIGHUP)
        if gw.wait_exit(2):
            fail("SIGHUP stopped a gateway started with it ignored (nohup)")
        gw.proc.send_signal(signal.SIGTERM)
        if not gw.wait_exit(15) or gw.proc.returncode != 0:
            fail("SIGTERM did not stop the nohup gateway")
        gw.log.close()
        ok("started under nohup, SIGHUP is ignored and SIGTERM stops it")

        # ---- an inherited blocked SIGTERM ----
        gw = Gateway(binary, home, port, pport,
                     preexec=lambda: signal.pthread_sigmask(signal.SIG_BLOCK,
                                                            {signal.SIGTERM, signal.SIGINT}))
        with open("/proc/%d/status" % gw.proc.pid) as f:
            blk = [l for l in f if l.startswith("SigBlk:")][0].split()[1]
        gw.proc.send_signal(signal.SIGTERM)
        if not gw.wait_exit(15) or gw.proc.returncode != 0:
            fail("started with SIGTERM blocked, SIGTERM did not stop it (SigBlk %s)" % blk)
        gw.log.close()
        ok("started with SIGTERM blocked by its parent, SIGTERM still stops it (SigBlk now %s)" % blk)
        gw = None
    finally:
        if gw is not None:
            gw.kill()
        for p in procs_with("sleep 1234") + procs_with("sleep 1235") + procs_with("sleep 1237"):
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
        psrv.shutdown()
        shutil.rmtree(home, ignore_errors=True)
    print("gateway process e2e: all checks passed")


def _quiet(fn, *a):
    try:
        fn(*a)
    except Exception:
        pass


if __name__ == "__main__":
    main()
