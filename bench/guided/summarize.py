#!/usr/bin/env python3
"""Summarize bench/guided results per condition.

    python3 bench/guided/summarize.py [RESULTS_DIR] [--json]

Reads every TASK-CONDITION-ATTEMPT.json in RESULTS_DIR (default
bench/guided/results) and prints, per condition: runs, pass rate, hidden
checks passed/total, tokens in/out per run, mean wall time, time-outs,
the guide's rule firings by id, gate nudges, reviews (pass/fail) and
repair turns; then a per-task line for each condition. --json prints the
same as one JSON object.
"""
import glob
import json
import os
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))


def load(d):
    rows = []
    for p in sorted(glob.glob(os.path.join(d, "*.json"))):
        try:
            with open(p) as f:
                r = json.load(f)
        except ValueError:
            continue
        if isinstance(r, dict) and "condition" in r and "task" in r:
            rows.append(r)
    return rows


def summarize(rows):
    out = {}
    by_cond = defaultdict(list)
    for r in rows:
        by_cond[r["condition"]].append(r)
    for cond, rs in sorted(by_cond.items()):
        fires = defaultdict(int)
        s = {"runs": len(rs), "passed": sum(1 for r in rs if r.get("pass")),
             "hidden_passed": sum(r.get("hidden_passed", 0) for r in rs),
             "hidden_total": sum(r.get("hidden_total", 0) for r in rs),
             "input_tokens": sum(r.get("input_tokens", 0) for r in rs),
             "output_tokens": sum(r.get("output_tokens", 0) for r in rs),
             "wall_seconds": sum(r.get("wall_seconds", 0) for r in rs),
             "timed_out": sum(1 for r in rs if r.get("timed_out")),
             "harness_errors": sum(1 for r in rs if r.get("harness_error")),
             "gate_nudges": 0, "review_runs": 0, "review_pass": 0, "review_fail": 0,
             "repair_turns": 0, "review_input_tokens": 0, "review_output_tokens": 0,
             "per_task": {}}
        for r in rs:
            for k, v in (r.get("rule_fires") or {}).items():
                fires[k] += v
            g = r.get("guide") or {}
            s["gate_nudges"] += g.get("gate_nudges", 0)
            rv = g.get("review") or {}
            s["review_runs"] += rv.get("runs", 0)
            s["review_pass"] += rv.get("pass", 0)
            s["review_fail"] += rv.get("fail", 0)
            s["repair_turns"] += rv.get("repair_turns", 0)
            s["review_input_tokens"] += rv.get("input_tokens", 0)
            s["review_output_tokens"] += rv.get("output_tokens", 0)
            t = s["per_task"].setdefault(r["task"], {"runs": 0, "passed": 0, "hidden_passed": 0,
                                                    "hidden_total": 0, "tokens": 0})
            t["runs"] += 1
            t["passed"] += 1 if r.get("pass") else 0
            t["hidden_passed"] += r.get("hidden_passed", 0)
            t["hidden_total"] += r.get("hidden_total", 0)
            t["tokens"] += r.get("input_tokens", 0) + r.get("output_tokens", 0)
        s["rule_fires"] = dict(sorted(fires.items()))
        out[cond] = s
    return out


def pct(a, b):
    return "%.0f%%" % (100.0 * a / b) if b else "-"


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    d = args[0] if args else os.path.join(HERE, "results")
    rows = load(d)
    if not rows:
        print("no results in %s" % d)
        return
    s = summarize(rows)
    if "--json" in sys.argv:
        print(json.dumps(s, indent=2))
        return
    for cond, c in s.items():
        n = c["runs"]
        print("== %s: %d run(s)" % (cond, n))
        print("  pass rate      %d/%d (%s)" % (c["passed"], n, pct(c["passed"], n)))
        print("  hidden checks  %d/%d (%s)" % (c["hidden_passed"], c["hidden_total"],
                                              pct(c["hidden_passed"], c["hidden_total"])))
        print("  tokens         in %d, out %d; per run in %d, out %d" % (
            c["input_tokens"], c["output_tokens"], c["input_tokens"] // n, c["output_tokens"] // n))
        print("  wall time      %.0f s per run; %d timed out; %d harness error(s)" % (
            c["wall_seconds"] / n, c["timed_out"], c["harness_errors"]))
        if c["rule_fires"] or c["gate_nudges"] or c["review_runs"]:
            print("  rule fires     " + (", ".join("%s=%d" % kv for kv in c["rule_fires"].items()) or "none"))
            print("  gate nudges    %d" % c["gate_nudges"])
            print("  reviews        %d (pass %d, fail %d), repair turns %d, review tokens in %d out %d" % (
                c["review_runs"], c["review_pass"], c["review_fail"], c["repair_turns"],
                c["review_input_tokens"], c["review_output_tokens"]))
        for task, t in sorted(c["per_task"].items()):
            print("    %-10s %d/%d pass, hidden %d/%d, %d tokens/run" % (
                task, t["passed"], t["runs"], t["hidden_passed"], t["hidden_total"],
                t["tokens"] // max(1, t["runs"])))


if __name__ == "__main__":
    main()
