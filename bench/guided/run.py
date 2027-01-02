#!/usr/bin/env python3
"""One benchmark run: a task, a condition (stock | guided), an attempt.

    python3 bench/guided/run.py TASK CONDITION ATTEMPT [options]

  1. Copies bench/guided/tasks/TASK/repo into a fresh run directory
     (<out>/TASK-CONDITION-ATTEMPT/ws). The model sees only that: the
     brief, the stub, the visible tests. hidden/ never goes near it.
  2. Writes a PASCLAW_HOME for the run: the provider, the workspace, and
     for the guided condition "profile": "guided" with "guide": {"enabled": true}
     (the profile alone is "auto", local providers only). Nothing else differs
     between the two conditions.
  3. Starts `pasclaw gateway` on a free port in 18780-18789. In relay mode
     (the default) it also starts `pasclaw relay --dir <run>/relay` as the
     gateway's model worker and prints that directory: whoever answers as
     the model (an agent, a person, bench/guided/fake_answerer.py) reads
     req-N.json / req-N.delta.md there and writes resp-N.txt or
     resp-N.json. See bench/guided/README.md for the format.
  4. Runs the turn as `pasclaw agent --attach -q -m <brief>` under a
     wall-clock limit (--timeout, default 1800 s).
  5. Reads /v1/stats (tokens; the guide's rule firings, gate and review),
     stops the processes it started, copies the workspace, drops the
     hidden tests in, runs them and the visible ones, and writes
     <out>/TASK-CONDITION-ATTEMPT.json.

Provider mode instead of relay: --provider-config FILE, a JSON object with
"providers", "default_provider" and "default_model" (anything else in it is
merged into the run's config too), e.g. an OpenAI-compatible endpoint.

Exit status: 0 when the run produced a result (pass or fail), 2 on a
harness error.
"""
import argparse
import glob
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
TASKS = os.path.join(HERE, "tasks")
PORTS = range(18780, 18790)


def free_port(skip=()):
    for p in PORTS:
        if p in skip:
            continue
        s = socket.socket()
        try:
            s.bind(("127.0.0.1", p))
            return p
        except OSError:
            pass
        finally:
            s.close()
    raise SystemExit("run.py: no free port in 18780-18789")


def get_json(url, timeout=10):
    return json.loads(urllib.request.urlopen(url, timeout=timeout).read())


def wait_http(url, secs=20):
    end = time.time() + secs
    while time.time() < end:
        try:
            return get_json(url, 2)
        except Exception:
            time.sleep(0.25)
    return None


def stop(proc):
    if proc is None or proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(10)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(5)


def load_task(name):
    d = os.path.join(TASKS, name)
    with open(os.path.join(d, "task.json")) as f:
        meta = json.load(f)
    meta["dir"] = d
    return meta


def write_config(home, ws, args, condition, port):
    cfg = {
        "sandbox": {"workspace": ws},
        "gateway": {"port": port, "bind_addr": "127.0.0.1"},
        "max_iterations": args.max_iterations,
        # one model call per step and nothing in the background, in both
        # conditions, so the only difference is the guide
        "self_improving_skills": {"distiller": {"enabled": False}},
    }
    if args.provider_config:
        with open(args.provider_config) as f:
            cfg.update(json.load(f))
    else:
        cfg.update({
            "providers": [{"name": "relay", "kind": "relay", "api_base": "", "api_key": "",
                           "model": args.relay_model}],
            "default_provider": "relay", "default_model": args.relay_model,
            "relay_wait_timeout_ms": int(args.relay_wait * 1000),
        })
    if condition == "guided":
        cfg["profile"] = "guided"
        # the profile is "enabled": "auto" (local providers only); the bench
        # compares stock against guided on whatever provider it is given
        cfg["guide"] = {"enabled": True}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump(cfg, f, indent=2)


def run_python_tests(d, pattern):
    """Run unittest files matching pattern in d; one check per test."""
    runner = os.path.join(HERE, "pytest_json.py")
    r = subprocess.run([sys.executable, runner, d, pattern], cwd=d, capture_output=True,
                       text=True, timeout=300)
    try:
        return json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        return {"total": 0, "passed": 0, "failed": ["(the tests did not run)"],
                "error": (r.stdout + r.stderr)[-2000:]}


def run_node_tests(d, files):
    r = subprocess.run(["node", "--test", "--test-reporter=tap"] + files, cwd=d,
                       capture_output=True, text=True, timeout=300)
    out = r.stdout
    passed = int((re.search(r"^# pass (\d+)", out, re.M) or [0, 0])[1])
    failed_n = int((re.search(r"^# fail (\d+)", out, re.M) or [0, 0])[1])
    names = re.findall(r"^not ok \d+ - (.+)$", out, re.M)
    res = {"total": passed + failed_n, "passed": passed, "failed": names}
    if passed + failed_n == 0:
        res["error"] = (out + r.stderr)[-2000:]
    return res


def check(meta, ws, scratch):
    """Visible and hidden tests against a copy of the final workspace."""
    shutil.rmtree(scratch, ignore_errors=True)
    shutil.copytree(ws, scratch, ignore=shutil.ignore_patterns(
        "__pycache__", ".pasclaw", "node_modules"))
    hidden = sorted(glob.glob(os.path.join(meta["dir"], "hidden", "*")))
    for f in hidden:
        shutil.copy(f, scratch)
    # A module that does not import turns its whole file into one error in
    # the runner's count; score against the checks the files define.
    expected = 0
    for f in hidden:
        with open(f) as fh:
            src = fh.read()
        expected += len(re.findall(r"^\s*def test_", src, re.M)) + \
            len(re.findall(r"^test\(", src, re.M))
    if meta["lang"] == "node":
        vis_files = sorted(glob.glob(os.path.join(scratch, "test", "*.test.js")))
        visible = run_node_tests(scratch, vis_files)
        hid = run_node_tests(scratch, [os.path.join(scratch, os.path.basename(f)) for f in hidden])
    else:
        visible = run_python_tests(scratch, "test_[!h]*.py")
        hid = run_python_tests(scratch, "test_hidden*.py")
    if hid["total"] < expected:
        hid["total"] = expected
        hid["passed"] = min(hid["passed"], expected)
    return visible, hid


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("task")
    ap.add_argument("condition", choices=["stock", "guided"])
    ap.add_argument("attempt", type=int)
    ap.add_argument("--pasclaw", default=os.path.join(HERE, "..", "..", "build", "pasclaw"),
                    help="the pasclaw binary (default: build/pasclaw)")
    ap.add_argument("--out", default=os.path.join(HERE, "results"),
                    help="where run directories and result JSON go (default: bench/guided/results)")
    ap.add_argument("--timeout", type=float, default=1800, help="wall-clock limit for the turn, seconds")
    ap.add_argument("--max-iterations", type=int, default=60)
    ap.add_argument("--provider-config", help="JSON with providers/default_provider/default_model; "
                                              "without it the run uses the relay file worker")
    ap.add_argument("--relay-model", default="file-model",
                    help="the model name the relay worker registers (relay mode)")
    ap.add_argument("--relay-wait", type=float, default=900,
                    help="seconds the gateway waits for one relay answer (relay mode)")
    ap.add_argument("--label", default="", help="free text stored in the result (e.g. which model answered)")
    ap.add_argument("--keep", action="store_true", help="keep the run directory (default: keep only ws/ and relay/)")
    args = ap.parse_args()

    meta = load_task(args.task)
    binary = os.path.realpath(args.pasclaw)
    if not os.access(binary, os.X_OK):
        raise SystemExit("run.py: no pasclaw binary at %s (make all, or --pasclaw)" % binary)
    name = "%s-%s-%d" % (args.task, args.condition, args.attempt)
    os.makedirs(args.out, exist_ok=True)
    rundir = os.path.realpath(os.path.join(args.out, name))
    if os.path.exists(rundir):
        shutil.rmtree(rundir)
    home = os.path.join(rundir, "home")
    ws = os.path.join(rundir, "ws")
    relay_dir = os.path.join(rundir, "relay")
    os.makedirs(home)
    shutil.copytree(os.path.join(meta["dir"], "repo"), ws)
    port = free_port()
    write_config(home, ws, args, args.condition, port)

    env = dict(os.environ, PASCLAW_HOME=home)
    for k in ("PASCLAW_GATEWAY_TOKEN", "PASCLAW_RELAY_TOKEN", "PASCLAW_GATEWAY_URL", "PASCLAW_PROFILE"):
        env.pop(k, None)
    base = "http://127.0.0.1:%d" % port
    result = {"task": args.task, "condition": args.condition, "attempt": args.attempt,
              "difficulty": meta.get("difficulty"), "lang": meta.get("lang"),
              "mode": "provider" if args.provider_config else "relay", "label": args.label}
    gw = worker = None
    t0 = time.time()
    agent_rc, timed_out, stats = None, False, {}
    try:
        gw = subprocess.Popen([binary, "gateway", "--port", str(port), "--addr", "127.0.0.1"],
                              env=env, cwd=home, stdin=subprocess.DEVNULL,
                              stdout=open(os.path.join(rundir, "gateway.log"), "w"),
                              stderr=subprocess.STDOUT, start_new_session=True)
        if wait_http(base + "/v1/health") is None:
            raise RuntimeError("the gateway never answered on %s (see %s/gateway.log)" % (base, rundir))
        if not args.provider_config:
            os.makedirs(relay_dir)
            tok = get_json(base + "/v1/relay/worker-token")
            token = tok.get("token") or tok.get("worker_token") or ""
            worker = subprocess.Popen([binary, "relay", "--dir", relay_dir, "--gateway-url", base,
                                       "--model", args.relay_model, "--worker-id", "bench"],
                                      env=dict(env, PASCLAW_RELAY_TOKEN=token), cwd=home,
                                      stdin=subprocess.DEVNULL,
                                      stdout=open(os.path.join(rundir, "relay.log"), "w"),
                                      stderr=subprocess.STDOUT, start_new_session=True)
            for _ in range(80):
                if "bench" in json.dumps(get_json(base + "/v1/relay/status")):
                    break
                time.sleep(0.25)
            else:
                raise RuntimeError("the relay worker never registered (see %s/relay.log)" % rundir)
            print("RELAY_DIR %s" % relay_dir, flush=True)
            print("answer each req-N.json there with resp-N.txt or resp-N.json "
                  "(bench/guided/README.md)", flush=True)
        brief = meta["brief"]
        with open(os.path.join(rundir, "agent.out"), "w") as out, \
                open(os.path.join(rundir, "agent.err"), "w") as err:
            agent = subprocess.Popen([binary, "agent", "--attach", "-q", "-m", brief],
                                     env=env, cwd=ws, stdin=subprocess.DEVNULL,
                                     stdout=out, stderr=err, start_new_session=True)
            try:
                agent_rc = agent.wait(args.timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                os.killpg(agent.pid, signal.SIGTERM)
                try:
                    agent.wait(10)
                except subprocess.TimeoutExpired:
                    os.killpg(agent.pid, signal.SIGKILL)
        time.sleep(1.5)   # the stats cache is short-lived; let the turn's save land
        try:
            stats = get_json(base + "/v1/stats")
        except Exception as e:
            stats = {"error": str(e)}
    except Exception as e:
        result["harness_error"] = str(e)
    finally:
        stop(worker)
        stop(gw)
    wall = time.time() - t0

    visible, hidden = check(meta, ws, os.path.join(rundir, "check"))
    g = stats.get("guide") or {}
    result.update({
        "pass": bool(hidden["total"]) and hidden["passed"] == hidden["total"]
                and visible["passed"] == visible["total"] and not timed_out,
        "hidden_passed": hidden["passed"], "hidden_total": hidden["total"],
        "hidden_failed": hidden["failed"],
        "visible_passed": visible["passed"], "visible_total": visible["total"],
        "timed_out": timed_out, "agent_exit": agent_rc, "wall_seconds": round(wall, 1),
        "input_tokens": stats.get("input_tokens", 0), "output_tokens": stats.get("output_tokens", 0),
        "cache_read_tokens": stats.get("cache_read_tokens", 0),
        "tool_calls": stats.get("tool_calls", 0),
        "rule_fires": g.get("rule_fires", {}),
        "guide": g,
        "run_dir": rundir,
    })
    if hidden.get("error"):
        result["hidden_error"] = hidden["error"]
    if os.path.isdir(relay_dir):
        result["relay_requests"] = len(glob.glob(os.path.join(relay_dir, "req-*.json")))
    with open(os.path.join(args.out, name + ".json"), "w") as f:
        json.dump(result, f, indent=2)
        f.write("\n")
    if not args.keep:
        shutil.rmtree(os.path.join(rundir, "check"), ignore_errors=True)
        shutil.rmtree(home, ignore_errors=True)
    print("RESULT %s" % os.path.join(args.out, name + ".json"))
    print("%s %s #%d: %s, hidden %d/%d, visible %d/%d, tokens in %d out %d, %.0fs%s" % (
        args.task, args.condition, args.attempt, "PASS" if result["pass"] else "FAIL",
        hidden["passed"], hidden["total"], visible["passed"], visible["total"],
        result["input_tokens"], result["output_tokens"], wall,
        " (timed out)" if timed_out else ""))
    sys.exit(2 if "harness_error" in result else 0)


if __name__ == "__main__":
    main()
