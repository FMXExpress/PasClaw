#!/usr/bin/env python3
"""bench/guided end to end with the fake answerer: plumbing, not results.

    python3 bench/guided/selftest.py <pasclaw-binary>

For one task (slugify) it runs run.py in relay mode twice -- stock and
guided -- with fake_answerer.py answering the relay requests, then checks:

  - run.py printed the relay directory and the answerer found req-N.json
    there; the result JSON has every field;
  - stock: the naive code was scored -- visible tests pass, some hidden
    checks fail, no guide stats;
  - guided: the self-review (answered "fail") ran once, one repair turn
    followed, the hidden checks all pass, the guide's stats are in the
    result (review tokens included);
  - summarize.py prints both conditions.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def run(binary, out, cond):
    p = subprocess.Popen([sys.executable, os.path.join(HERE, "run.py"), "slugify", cond, "1",
                          "--pasclaw", binary, "--out", out, "--timeout", "180",
                          "--relay-wait", "60", "--label", "selftest", "--keep"],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    lines, answerer = [], []
    for line in p.stdout:
        lines.append(line)
        if line.startswith("RELAY_DIR "):
            rd = line.split(" ", 1)[1].strip()
            a = subprocess.Popen([sys.executable, os.path.join(HERE, "fake_answerer.py"), rd,
                                  "slugify", "--review", "fail", "--idle", "15"],
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            answerer.append(a)
    p.wait(300)
    text = "".join(lines)
    for a in answerer:
        open(os.path.join(rd, "STOP"), "w").close()
        a.wait(30)
    if not answerer:
        fail("run.py never printed RELAY_DIR:\n" + text)
    if p.returncode != 0:
        fail("run.py %s exited %d:\n%s" % (cond, p.returncode, text))
    res = os.path.join(out, "slugify-%s-1.json" % cond)
    if not os.path.exists(res):
        fail("no result JSON for %s:\n%s" % (cond, text))
    with open(res) as f:
        return json.load(f), text


def main():
    binary = os.path.realpath(sys.argv[1])
    out = tempfile.mkdtemp(prefix="bench-guided-selftest-")
    try:
        r, text = run(binary, out, "stock")
        for k in ("pass", "hidden_passed", "hidden_total", "visible_passed", "input_tokens",
                  "output_tokens", "rule_fires", "wall_seconds", "relay_requests"):
            if k not in r:
                fail("result lacks %s: %r" % (k, r))
        if r["visible_passed"] != r["visible_total"] or r["visible_total"] < 1:
            fail("stock: the naive code should pass the visible tests: %r" % r)
        if r["pass"] or not (0 < r["hidden_passed"] < r["hidden_total"]):
            fail("stock: the naive code should fail some hidden checks: %r" % r)
        if r["guide"].get("turns"):
            fail("stock ran the guide: %r" % r["guide"])
        if r["input_tokens"] <= 0 or r["relay_requests"] < 3:
            fail("stock: no tokens or too few relay requests: %r" % r)
        print("  ok: stock: naive code scored, hidden %d/%d, %d relay requests" % (
            r["hidden_passed"], r["hidden_total"], r["relay_requests"]))

        r, text = run(binary, out, "guided")
        g = r["guide"]
        rv = g.get("review") or {}
        if g.get("turns") != 1 or rv.get("runs") != 1 or rv.get("fail") != 1 \
                or rv.get("repair_turns") != 1:
            fail("guided: expected one review (fail) and one repair: %r" % g)
        if rv.get("input_tokens", 0) <= 0:
            fail("guided: the review's tokens are not counted: %r" % rv)
        if not r["pass"] or r["hidden_passed"] != r["hidden_total"]:
            fail("guided: the repair should pass the hidden checks: %r" % r)
        print("  ok: guided: review fail -> one repair -> hidden %d/%d; fires %s" % (
            r["hidden_passed"], r["hidden_total"], json.dumps(r["rule_fires"])))

        s = subprocess.run([sys.executable, os.path.join(HERE, "summarize.py"), out],
                           capture_output=True, text=True)
        if s.returncode != 0 or "== guided" not in s.stdout or "== stock" not in s.stdout \
                or "repair turns 1" not in s.stdout:
            fail("summarize.py:\n" + s.stdout + s.stderr)
        print("  ok: summarize.py")
        print(s.stdout.rstrip())
        print("PASS")
    finally:
        shutil.rmtree(out, ignore_errors=True)


if __name__ == "__main__":
    main()
