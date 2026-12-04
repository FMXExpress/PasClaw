"""Drive `pasclaw tui` (the FPC line REPL) in a pty against a fake model: /bg sends the waiting
subagent to the background mid-turn, the turn carries on, and when the job is done the REPL
carries on by itself with its result. usage: tui_bg_e2e.py <pasclaw binary>"""
import http.server, json, os, pty, re, select, subprocess, sys, tempfile, threading, time
binary = os.path.abspath(sys.argv[1])  # the child chdirs to its home first
release = threading.Event(); seen = {"carry_system": ""}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        msgs = body.get("messages", []); last = msgs[-1] if msgs else {}
        text = lambda m: m.get("content") if isinstance(m.get("content"), str) else " ".join(p.get("text", "") for p in (m.get("content") or []))
        system = " ".join(text(m) for m in msgs if m.get("role") == "system")
        def reply(msg, finish):
            out = json.dumps({"id": "c", "object": "chat.completion", "model": "m", "choices": [{"index": 0, "finish_reason": finish, "message": msg}],
                              "usage": {"prompt_tokens": 3, "completion_tokens": 3}}).encode()
            self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(out))); self.end_headers(); self.wfile.write(out)
        if "focused sub-agent" in system:
            release.wait(60); return reply({"role": "assistant", "content": "the dough wants 68% water"}, "stop")
        if last.get("role") == "tool":
            return reply({"role": "assistant", "content": "Carrying on." if "to the background as job" in text(last) else "Done."}, "stop")
        q = text(last)
        if q.startswith("[Background]"):
            seen["carry_system"] = system
            return reply({"role": "assistant", "content": "Got it: 68% water" if "68% water" in system else "Nothing came back."}, "stop")
        if q.startswith("SPAWN"):
            return reply({"role": "assistant", "content": None, "tool_calls": [{"id": "p1", "type": "function",
                          "function": {"name": "spawn", "arguments": json.dumps({"agent": "general-purpose", "prompt": "How wet should pizza dough be?"})}}]}, "tool_calls")
        reply({"role": "assistant", "content": "hello"}, "stop")
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
home = tempfile.mkdtemp(prefix="pasclaw-tui-bg-")
json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": f"http://127.0.0.1:{port}/v1", "api_key": "sk-t", "model": "m"}],
           "default_provider": "fake", "default_model": "m"}, open(os.path.join(home, "config.json"), "w"))
pid, fd = pty.fork()
if pid == 0:
    os.environ.update({"PASCLAW_HOME": home, "NO_COLOR": "1", "TERM": "xterm"}); os.chdir(home)
    os.execv(binary, [binary, "tui"])
buf = ""
def read_until(pat, secs):
    global buf
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try: buf += os.read(fd, 65536).decode("utf-8", "replace")
            except OSError: break
        m = re.search(pat, buf)
        if m: return m
    raise SystemExit("FAIL: timed out waiting for %r\n---- output ----\n%s" % (pat, buf[-3000:]))
ok = lambda m: print("  ok: " + m)
try:
    read_until(r"you\s*>", 20)
    os.write(fd, b"SPAWN please\n")
    read_until(r"a subagent is working -- /bg", 20); ok("the REPL says a subagent is working and how to send it away")
    os.write(fd, b"/bg\n")
    m = read_until(r"sent to the background: (bg-[0-9a-f]+)", 10); h = m.group(1); ok("/bg sent it: " + h)
    read_until(r"Carrying on\.", 10); ok("the turn carried on without it")
    read_until(r"you\s*>\s*$", 10)
    release.set()
    read_until(r"\[Background\] general-purpose \(" + h + r"\) finished", 20); ok("when it is done the REPL carries on by itself")
    read_until(r"Got it: 68% water", 20); ok("and the model has its result")
    print("tui_bg_e2e: OK")
finally:
    release.set()
    try: os.write(fd, b"/quit\n"); time.sleep(0.5)
    except OSError: pass
    try: os.kill(pid, 9)
    except OSError: pass
    srv.shutdown()
