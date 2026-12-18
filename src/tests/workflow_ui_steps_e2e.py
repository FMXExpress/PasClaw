#!/usr/bin/env python3
"""UI steps in workflows, end to end: the real gateway and a fake desktop.

The fake desktop is what the native desktop does on the wire (as in
screen_tools_e2e.py): it reads /v1/desktop/events?ui=1 and answers each
screen_request with POST /v1/desktop/screen/<id>. It holds a small screen
of its own -- a dialog with a text box -- so typing changes what ui_tree
says next, and a "Saved" label shows only a few looks after a click.

Checked, all through POST /v1/workflows/<id>/run (no model):

  - a workflow with wait_for / expect / ui_type / ui_click steps saves
    (the two engine steps are not looked up as registered tools);
  - replay: the same workflow run twice with different inputs types each
    run's text into the box each run names, and the outputs differ;
  - what a template leaves as text reaches the desktop typed: "index" a
    number, "submit" / "double" true or false -- whether the input came as
    text or as a JSON number / boolean;
  - wait_for polls ui_tree until the control shows (several looks), and
    times out as a failed step whose error names the control;
  - expect fails the run with the author's message, and the steps after
    it do not run; it looks once;
  - without the desktop's "Agent clicks and typing" switch, a run from
    here has nobody to ask: the typing step is refused, nothing is typed;
  - the exports: the workflow file's requires list names ui_tree (not
    wait_for / expect); the Python script stops at the wait_for step
    saying it has no desktop, and checks an expect on a value itself.

usage: workflow_ui_steps_e2e.py <pasclaw-binary>
"""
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

LOG = None


def fail(msg):
    print("FAIL: " + msg)
    if LOG and os.path.exists(LOG):
        with open(LOG, errors="replace") as f:
            print("---- gateway log (tail) ----\n" + "".join(f.readlines()[-25:]))
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def quote(s):
    return '"' + s.replace('"', '\\"') + '"'


class FakeDesktop:
    """A dialog "Invoice" with two text boxes and a Save button. Save shows
    a "Saved" label SAVED_AFTER looks later."""

    SAVED_AFTER = 3

    def __init__(self, port):
        self.port = port
        self.client = None
        self.requests = []
        self.boxes = {"Amount": "", "Note": ""}
        self.looks_since_save = None      # None: Save was never clicked
        self.resp = None
        self.ready = threading.Event()
        self.lock = threading.Lock()
        threading.Thread(target=self.run, daemon=True).start()
        if not self.ready.wait(10):
            fail("the fake desktop never got its hello")

    def reset(self):
        with self.lock:
            self.requests = []
            self.boxes = {"Amount": "", "Note": ""}
            self.looks_since_save = None

    def did(self, verb):
        with self.lock:
            return [r for r in self.requests if r.get("do") == verb]

    def tree(self):
        lines = ['window "Invoice" at 100,100 340x200 active',
                 '  titlebutton "Close" at 420,104 20x18',
                 '  button "Save" at 266,260 80x26']
        y = 140
        for name, value in self.boxes.items():
            lines.append('  edit %s at 114,%d 316x22 value=%s' % (quote(name), y, quote(value)))
            y += 30
        if self.looks_since_save is not None:
            self.looks_since_save += 1
            if self.looks_since_save >= self.SAVED_AFTER:
                lines.append('  text "Saved" at 114,230 316x20')
        lines.append('window "Projects" at 50,50 380x460')
        return "\n".join(lines)

    def answer(self, ev):
        args = ev.get("args") or {}
        do = ev.get("do")
        with self.lock:
            self.requests.append(ev)
            if do == "tree":
                return {"ok": True, "text": self.tree()}
            name = args.get("name", "")
            if do == "find":
                return {"ok": True, "text": 'control %s in "Invoice"' % quote(name)}
            if do == "type":
                box = next((b for b in self.boxes if b.lower() == name.lower()), None)
                if box is None:
                    return {"ok": False, "error": "Nothing on the screen is named %s." % quote(name)}
                self.boxes[box] = args.get("text", "")
                return {"ok": True, "text": "Typed into edit %s." % quote(box)}
            if do == "click":
                if name.lower() == "save":
                    self.looks_since_save = 0
                return {"ok": True, "text": "Clicked %s." % quote(name)}
        return {"ok": False, "error": "unknown verb"}

    def post(self, path, body):
        req = urllib.request.Request("http://127.0.0.1:%d%s" % (self.port, path),
                                     data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json"})
        try:
            return urllib.request.urlopen(req, timeout=10).status
        except urllib.error.HTTPError as e:
            return e.code

    def run(self):
        try:
            self.resp = urllib.request.urlopen("http://127.0.0.1:%d/v1/desktop/events?ui=1" % self.port, timeout=300)
            while True:
                line = self.resp.readline()
                if not line:
                    return
                line = line.decode().strip()
                if not line.startswith("data:"):
                    continue
                ev = json.loads(line[5:].strip())
                if ev.get("type") == "hello":
                    self.client = ev.get("client")
                    self.ready.set()
                elif ev.get("type") == "screen_request" and ev.get("client") == self.client:
                    ans = self.answer(ev)
                    threading.Thread(target=self.post, daemon=True,
                                     args=("/v1/desktop/screen/" + ev["id"], ans)).start()
        except Exception:
            return

    def close(self):
        try:
            self.resp.close()
        except Exception:
            pass


FILL = {
    "name": "fill", "description": "Type into the invoice dialog, save, and check it took.",
    "inputs": [{"name": "field", "type": "string", "required": True},
               {"name": "text", "type": "string", "required": True},
               {"name": "which", "type": "integer"},
               {"name": "enter", "type": "boolean"}],
    "nodes": [
        {"id": "ready", "tool": "wait_for",
         "args": {"name": "{{inputs.field}}", "role": "edit", "window": "Invoice", "interval_ms": 20, "timeout_ms": 2000}},
        {"id": "type", "tool": "ui_type",
         "args": {"name": "{{inputs.field}}", "window": "Invoice", "index": "{{inputs.which}}",
                  "text": "{{inputs.text}}", "submit": "{{inputs.enter}}"}},
        {"id": "holds", "tool": "expect",
         "args": {"name": "{{inputs.field}}", "role": "edit", "window": "Invoice", "equals": "{{inputs.text}}",
                  "message": "The box does not hold what was typed"}},
        {"id": "save", "tool": "ui_click", "args": {"name": "Save", "window": "Invoice", "double": "{{inputs.enter}}"}},
        {"id": "saved", "tool": "wait_for",
         "args": {"name": "Saved", "role": "text", "window": "Invoice", "interval_ms": 20, "timeout_ms": 2000}},
        {"id": "same", "tool": "expect", "args": {"actual": "{{nodes.holds.value}}", "equals": "{{inputs.text}}"}},
    ],
    "edges": [{"from": "ready", "to": "type"}, {"from": "type", "to": "holds"}, {"from": "holds", "to": "save"},
              {"from": "save", "to": "saved"}, {"from": "saved", "to": "same"}],
    "outputs": [{"name": "typed", "value": "{{nodes.holds.value}}", "type": "string"}],
}


def main():
    global LOG
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print(__doc__)
        sys.exit(2)
    binary = os.path.abspath(sys.argv[1])
    home = tempfile.mkdtemp(prefix="pasclaw-wf-ui-e2e-")
    ws = os.path.join(home, "workspace")
    os.makedirs(ws)
    gport = free_port()
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"providers": [{"name": "fake", "kind": "openai", "api_base": "http://127.0.0.1:9",
                                  "api_key": "sk-test", "model": "m"}],
                   "default_provider": "fake", "default_model": "m",
                   "workflows_enabled": True, "subagents_enabled": False}, f)
    env = dict(os.environ, PASCLAW_HOME=home, NO_COLOR="1")
    env.pop("PASCLAW_PROFILE", None)
    base = "http://127.0.0.1:%d" % gport
    LOG = os.path.join(home, "gateway.log")
    log = open(LOG, "w")
    gw = subprocess.Popen([binary, "gateway", "--port", str(gport), "--addr", "127.0.0.1", "--no-mcp"],
                          env=env, cwd=ws, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    desk = None

    def api(method, path, body=None, raw=False):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(base + path, method=method, data=data)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            r = urllib.request.urlopen(req, timeout=60)
            text = r.read().decode("utf-8", "replace")
            return r.status, (text if raw else (json.loads(text) if text.strip() else {}))
        except urllib.error.HTTPError as e:
            text = e.read().decode("utf-8", "replace")
            try:
                return e.code, json.loads(text)
            except ValueError:
                return e.code, text

    def node(j, nid):
        return next((n for n in j.get("nodes", []) if n.get("node") == nid), None)

    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(base + "/v1/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.25)
        else:
            fail("gateway never answered /v1/health")

        desk = FakeDesktop(gport)

        # 1. It saves: wait_for / expect are the engine's own steps.
        st, j = api("POST", "/v1/workflows", FILL)
        if st != 200 or not j.get("saved"):
            fail("saving a workflow with wait_for / expect steps: %d %r" % (st, j))
        st, j = api("POST", "/v1/workflows", {"name": "bad", "nodes": [{"id": "w", "tool": "wait_for", "args": {"window": "X"}}]})
        if st == 200 or 'wait_for needs' not in json.dumps(j):
            fail("a wait_for that names no control should be refused at save: %d %r" % (st, j))
        ok("a workflow with wait_for / expect steps saves; one that names no control is refused")

        # 2. Nobody to ask: without the switch, the typing step is refused.
        st, j = api("POST", "/v1/workflows/fill/run", {"field": "Amount", "text": "1", "which": 1, "enter": False})
        t = node(j, "type") or {}
        if st != 200 or j.get("ok") or t.get("ok") or desk.did("type") or desk.did("click"):
            fail("without the switch the typing step should be refused and nothing typed: %d %r" % (st, j))
        if not (node(j, "ready") or {}).get("ok"):
            fail("the wait_for before it reads the screen and should pass: %r" % j)
        ok("with clicks and typing not allowed, the ui_type step fails the run (%s)" % t.get("error", "")[:70])

        if desk.post("/v1/desktop/screen-auto", {"client": desk.client, "on": True}) != 200:
            fail("screen-auto on was refused")

        # 3. Replay: two runs, different inputs. First as JSON numbers / booleans.
        desk.reset()
        st, j1 = api("POST", "/v1/workflows/fill/run", {"field": "Amount", "text": "12.50", "which": 1, "enter": True})
        if st != 200 or not j1.get("ok"):
            fail("first run: %d %r" % (st, j1))
        typed = desk.did("type")
        if len(typed) != 1:
            fail("first run: one type request expected: %r" % typed)
        a = typed[0]["args"]
        if a.get("name") != "Amount" or a.get("text") != "12.50":
            fail("first run: the box and text come from the inputs: %r" % a)
        if a.get("index") != 1 or isinstance(a.get("index"), bool) or a.get("submit") is not True:
            fail("first run: index must reach the desktop a number and submit a boolean: %r" % a)
        c = desk.did("click")
        if len(c) != 1 or c[0]["args"].get("double") is not True:
            fail("first run: double must reach the desktop a boolean: %r" % c)
        if desk.boxes != {"Amount": "12.50", "Note": ""}:
            fail("first run: the screen after: %r" % desk.boxes)
        if j1.get("outputs", {}).get("typed") != "12.50":
            fail("first run: outputs: %r" % j1.get("outputs"))
        looks = len(desk.did("tree"))
        # ready 1 + holds 1 + saved SAVED_AFTER
        if looks != 2 + FakeDesktop.SAVED_AFTER:
            fail("first run: %d looks at the screen, expected %d" % (looks, 2 + FakeDesktop.SAVED_AFTER))
        if (node(j1, "saved") or {}).get("text") != 'text "Saved" at 114,230 316x20':
            fail("first run: wait_for's output should be the control's line: %r" % node(j1, "saved"))
        ok("run 1 (inputs as numbers / booleans): typed 12.50 into Amount, index 1, submit true; "
           "wait_for saw Saved on look %d" % FakeDesktop.SAVED_AFTER)

        # The same workflow again, other inputs, given as text.
        desk.reset()
        text2 = 'paid "in full" {{not a template}}'
        st, j2 = api("POST", "/v1/workflows/fill/run", {"field": "note", "text": text2, "which": "2", "enter": "false"})
        if st != 200 or not j2.get("ok"):
            fail("second run: %d %r" % (st, j2))
        typed = desk.did("type")
        a = typed[0]["args"] if len(typed) == 1 else {}
        if a.get("name") != "note" or a.get("text") != text2:
            fail("second run: the box and text come from the second inputs: %r" % typed)
        if a.get("index") != 2 or a.get("submit") is not False:
            fail("second run: \"2\" and \"false\" must reach the desktop as 2 and false: %r" % a)
        if desk.did("click")[0]["args"].get("double") is not False:
            fail("second run: double: %r" % desk.did("click"))
        if desk.boxes != {"Amount": "", "Note": text2}:
            fail("second run: the screen after: %r" % desk.boxes)
        if j2.get("outputs", {}).get("typed") != text2:
            fail("second run: outputs: %r" % j2.get("outputs"))
        ok("run 2 (inputs as text): typed the second text into Note, index 2, submit false; outputs differ")

        # 4. wait_for times out, naming what it waited for.
        desk.reset()
        st, j = api("POST", "/v1/workflows/fill/run", {"field": "Total", "text": "x", "which": 1, "enter": True})
        want = 'node "ready" (wait_for) failed: timed out after 2000 ms waiting for edit "Total" in window "Invoice" to appear'
        if st != 200 or j.get("ok") or want not in j.get("error", ""):
            fail("a control that never shows should time out by name: %d %r" % (st, j))
        if desk.did("type") or len(j.get("nodes", [])) != 1:
            fail("nothing after a timed-out wait_for runs: %r" % j)
        if len(desk.did("tree")) != 101:
            fail("2000 ms at 20 ms is 101 looks (one at the start, one after each 20 ms), got %d" % len(desk.did("tree")))
        ok("wait_for times out as a failed step: " + j["error"])

        # 5. expect fails the run with the author's message.
        spec = {"name": "check", "inputs": [{"name": "want", "type": "string"}],
                "nodes": [{"id": "e", "tool": "expect",
                           "args": {"name": "Amount", "role": "edit", "equals": "{{inputs.want}}",
                                    "message": "Amount is wrong"}},
                          {"id": "after", "tool": "ui_click", "args": {"name": "Save", "x": "{{nodes.e}}"}}]}
        st, j = api("POST", "/v1/workflows", spec)
        if st != 200:
            fail("saving check: %d %r" % (st, j))
        desk.reset()
        desk.boxes["Amount"] = "41"
        st, j = api("POST", "/v1/workflows/check/run", {"want": 42})
        want = 'node "e" (expect) failed: Amount is wrong: expected edit "Amount" with value "42", but its value is "41"'
        if st != 200 or j.get("ok") or want not in j.get("error", ""):
            fail("expect should fail the run with its message: %d %r" % (st, j))
        if desk.did("click") or len(desk.did("tree")) != 1:
            fail("a failed expect looks once and stops the run: %r" % desk.requests)
        st, j = api("POST", "/v1/workflows/check/run", {"want": "41"})
        if st != 200 or not j.get("ok") or len(desk.did("click")) != 1:
            fail("expect should pass when it holds, and the next step run: %d %r" % (st, j))
        ok("expect fails the run with its message (" + want[25:] + "), and passes when it holds")

        # 6. The exports.
        st, j = api("GET", "/v1/workflows/fill/export?lang=workflow")
        tools = (j.get("requires") or {}).get("tools") if isinstance(j, dict) else None
        if st != 200 or sorted(tools or []) != ["ui_click", "ui_tree", "ui_type"]:
            fail("the workflow file should require ui_tree / ui_click / ui_type, not the step names: %d %r" % (st, tools))
        st, script = api("GET", "/v1/workflows/fill/export?lang=python", raw=True)
        if st != 200 or "def ui_step" not in script:
            fail("the Python export: %d" % st)
        path = os.path.join(home, "wf_fill.py")
        with open(path, "w") as f:
            f.write(script)
        r = subprocess.run([sys.executable, "-I", path, "--input", "field=Amount", "--input", "text=1",
                            "--input", "which=1", "--input", "enter=true", "--no-files"],
                           capture_output=True, text=True, cwd=home, timeout=60)
        if r.returncode == 0 or "wait_for" not in r.stderr or "PasClaw desktop" not in r.stderr:
            fail("the exported script should stop at wait_for saying it has no desktop: rc=%d %r" % (r.returncode, r.stderr[-400:]))
        # an expect on a value needs no desktop: the script checks it itself
        spec = {"name": "seven", "inputs": [{"name": "n", "type": "integer", "required": True}],
                "nodes": [{"id": "e", "tool": "expect", "args": {"actual": "{{inputs.n}}", "equals": "7", "message": "Not seven"}}]}
        st, j = api("POST", "/v1/workflows", spec)
        st2, script = api("GET", "/v1/workflows/seven/export?lang=python", raw=True)
        if st != 200 or st2 != 200:
            fail("saving / exporting seven: %d %d %r" % (st, st2, j))
        with open(path, "w") as f:
            f.write(script)
        good = subprocess.run([sys.executable, "-I", path, "--input", "n=7", "--no-files"],
                              capture_output=True, text=True, cwd=home, timeout=60)
        bad = subprocess.run([sys.executable, "-I", path, "--input", "n=8", "--no-files"],
                             capture_output=True, text=True, cwd=home, timeout=60)
        if good.returncode != 0 or bad.returncode == 0 or 'Not seven: expected "8" to equal "7"' not in bad.stderr:
            fail("the exported script's expect on a value: rc=%d / rc=%d %r" % (good.returncode, bad.returncode, bad.stderr[-300:]))
        st, j = api("POST", "/v1/workflows/seven/run", {"n": 8})
        if j.get("ok") or 'Not seven: expected "8" to equal "7"' not in j.get("error", ""):
            fail("the same expect in PasClaw: %r" % j)
        st, script = api("GET", "/v1/workflows/fill/export?lang=pascal", raw=True)
        if st != 200 or "wait_for" not in script:
            fail("the Pascal export should carry the spec: %d" % st)
        ok("exports: the workflow file requires ui_tree; the Python script refuses at wait_for and checks an "
           "expect on a value as PasClaw does; the Pascal one carries the spec (not built here)")
        print("workflow_ui_steps_e2e: all passed")
    finally:
        if desk:
            desk.close()
        gw.terminate()
        try:
            gw.wait(timeout=10)
        except Exception:
            gw.kill()
        log.close()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
