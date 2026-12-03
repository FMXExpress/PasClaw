#!/usr/bin/env python3
"""main.py -- a PasClaw workflow as an app (pasclaw workflow app <id> --kind python).

Serves index.html -- a form for the workflow's inputs -- on 127.0.0.1:<port>,
runs the workflow in this process with workflow.py (the workflow's Python
export: its steps and the engine's runtime) and answers the outputs, which
the page shows.

    python3 main.py --port 8700        then open http://127.0.0.1:8700/

  GET  /          the page
  GET  /describe  the workflow's name, description and inputs
  POST /run       {"inputs": {"name": "value", ...}} -> {"ok", "outputs", "nodes", "error"}

Standard library only (an MCP step also needs the mcp package, as workflow.py
says). No key is in these files: each step reads its key from the
environment, by the names app.json declares in permissions.env.

Template: src/pkg/workflow/workflow_app_main.py in PasClaw, embedded by
scripts/gen-workflow-export-inc.py.
"""
import argparse
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import workflow  # noqa: E402 -- the export, next to this file

PAGE = os.path.join(HERE, "index.html")
MAX_BODY = 1024 * 1024
# One run at a time: the export's runtime keeps its MCP sessions in a
# module-wide pool, opened for a run and closed at its end.
RUN_LOCK = threading.Lock()


def _close_pool():
    pool = workflow._POOL.pop() if workflow._POOL else None
    if pool is not None:
        pool.close()
        try:
            pool.loop.call_soon_threadsafe(pool.loop.stop)
        except Exception:  # noqa: BLE001 -- already stopped
            pass


def describe():
    spec = workflow.WORKFLOW
    return {"id": spec["id"], "name": spec["name"], "description": spec["description"],
            "inputs": spec["inputs"], "outputs": [o["name"] for o in spec["outputs"]]}


def run(inputs):
    """Run the workflow once: (HTTP status, answer)."""
    spec = workflow.WORKFLOW
    clean = {}
    for k, v in (inputs or {}).items():
        if isinstance(v, str):
            clean[k] = v
        elif isinstance(v, (bool, int, float)):
            clean[k] = json.dumps(v)
    missing = [i["name"] for i in spec["inputs"]
               if i["required"] and not workflow.pas_trim(clean.get(i["name"], ""))]
    if missing:
        return 400, {"ok": False, "error": "missing required input(s): " + ", ".join(missing)}
    with RUN_LOCK:
        try:
            ok, results, err = workflow.run_repeated(spec, clean)
        except Exception as e:  # noqa: BLE001 -- answered, not a dead server
            ok, results, err = False, [], "%s: %s" % (type(e).__name__, e)
        finally:
            _close_pool()
    answer = {"ok": ok, "workflow": spec["id"],
              "nodes": [{"node": r["node"], "tool": r["tool"], "ok": r["ok"], "error": r["error"]}
                        for r in results]}
    if not ok:
        answer["error"] = err
        return 200, answer
    if spec["outputs"]:
        out, errs = workflow.resolve_outputs(spec, clean, results)
        if errs:
            answer["output_errors"] = "; ".join(errs)
    else:
        out = {"output": next((r["text"] for r in reversed(results) if r["text"]), "")}
    answer["outputs"] = out
    return 200, answer


class Handler(BaseHTTPRequestHandler):
    server_version = "PasClawWorkflowApp/1"

    def answer(self, status, body, ctype="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(data)

    def local_request(self):
        """Asked for by this machine's own name, from this page: a page on
        another site may not drive the workflow (DNS rebinding, a cross-site
        POST)."""
        port = self.server.server_address[1]
        names = ("127.0.0.1:%d" % port, "localhost:%d" % port, "[::1]:%d" % port)
        if self.headers.get("Host", "") not in names:
            return False
        origin = self.headers.get("Origin")
        return origin is None or origin in ["http://" + n for n in names]

    def do_GET(self):
        if not self.local_request():
            return self.answer(403, {"error": "not a local request"})
        path = self.path.split("?", 1)[0]
        if path in ("/", "/index.html"):
            with open(PAGE, "rb") as f:
                return self.answer(200, f.read(), "text/html; charset=utf-8")
        if path == "/describe":
            return self.answer(200, describe())
        return self.answer(404, {"error": "not found"})

    def do_POST(self):
        if not self.local_request():
            return self.answer(403, {"error": "not a local request"})
        if self.path.split("?", 1)[0] != "/run":
            return self.answer(404, {"error": "not found"})
        # JSON only: a form post from another page cannot be one without a
        # preflight this server never answers.
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
            return self.answer(415, {"error": "send the inputs as application/json"})
        n = int(self.headers.get("Content-Length") or 0)
        if n > MAX_BODY:
            return self.answer(413, {"error": "the request is too large"})
        try:
            req = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
        except ValueError:
            return self.answer(400, {"error": "the body is not JSON"})
        if not isinstance(req, dict) or not isinstance(req.get("inputs", {}), dict):
            return self.answer(400, {"error": 'send {"inputs": {"name": "value", ...}}'})
        status, body = run(req.get("inputs") or {})
        return self.answer(status, body)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="%s -- a PasClaw workflow as an app" % workflow.WORKFLOW["name"])
    ap.add_argument("--port", type=int, default=int(os.environ.get("PORT") or 8700),
                    help="the port to serve on (default: $PORT, else 8700)")
    ap.add_argument("--host", default=None,
                    help="the address to bind (default 127.0.0.1; 0.0.0.0 in a container, "
                         "whose published port PasClaw binds to the host's loopback)")
    a = ap.parse_args(argv)
    host = a.host or ("0.0.0.0" if os.path.exists("/.dockerenv") else "127.0.0.1")
    srv = ThreadingHTTPServer((host, a.port), Handler)
    srv.daemon_threads = True
    print("%s: serving on http://127.0.0.1:%d/" % (workflow.WORKFLOW["name"], a.port), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
