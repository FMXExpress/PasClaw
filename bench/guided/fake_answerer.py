#!/usr/bin/env python3
"""A canned answerer for the relay directory -- plumbing checks, no model.

    python3 bench/guided/fake_answerer.py RELAY_DIR TASK [--review pass|fail]
                                          [--idle SECS]

It plays a model that does the obvious thing: write the task's naive
implementation (bench/guided/tasks/TASK/naive/), run the visible tests,
say done. Asked for a review (a request with no tools whose system prompt
holds the VERDICT format) it answers --review (default fail, with one
issue). Given a repair turn or a gate nudge it writes the reference
solution (tasks/TASK/solution/) and runs the tests again. So on the
guided condition the review's fail leads to a repair that passes the
hidden tests, and on stock the naive code is what is scored.

It answers each req-N.json that has no resp-N.* yet, writing to a .tmp
name and renaming into place, and exits after --idle seconds with nothing
to answer (default 20) or when RELAY_DIR/STOP appears. A real answerer --
an agent or a person -- does the same with its own replies.
"""
import argparse
import glob
import json
import os
import re
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        c = "".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


def files_of(task, which):
    """{workspace-relative path: content} for every file under
    tasks/TASK/WHICH, subdirectories included (the hard tasks change
    files such as invoice/discounts.py)."""
    out = {}
    d = os.path.join(HERE, "tasks", task, which)
    for root, dirs, files in os.walk(d):
        dirs[:] = sorted(x for x in dirs if x != "__pycache__")
        for name in sorted(files):
            p = os.path.join(root, name)
            with open(p) as f:
                out[os.path.relpath(p, d).replace(os.sep, "/")] = f.read()
    return dict(sorted(out.items()))


def answer(req, task, meta, review):
    tools = req.get("tools") or []
    system = (req.get("options") or {}).get("system_prompt", "")
    msgs = req.get("messages") or []
    system += " ".join(text_of(m) for m in msgs if m.get("role") == "system")
    if not tools and "VERDICT" in system:
        if review == "pass":
            return {"content": "VERDICT: pass"}
        return {"content": "VERDICT: fail\n- the brief's edge cases (invalid input, limits) "
                           "are not handled; only the happy path is"}
    if not tools:
        return {"content": "ok"}
    names = {t.get("name") for t in tools}
    shell = "shell_exec" if "shell_exec" in names else None
    last = msgs[-1] if msgs else {}
    lt = text_of(last)
    # the last thing this "model" did, from the history
    prev = [m for m in msgs if m.get("role") == "assistant" and m.get("tool_calls")]
    prev_name = prev[-1]["tool_calls"][0]["function"]["name"] if prev else ""
    pending = getattr(answer, "pending", [])
    if last.get("role") == "user":
        # a guide message (a gate nudge, a repair turn) gets the solution;
        # the brief itself starts the naive attempt, whatever words it uses
        is_brief = meta["brief"][:60] in lt
        if "[guide]" in lt or (not is_brief and ("review" in lt.lower() or "no test" in lt)):
            answer.pending = list(files_of(task, "solution").items())
        else:
            answer.pending = list(files_of(task, "naive").items())
        pending = answer.pending
    if pending:
        name, content = pending.pop(0)
        return {"content": "Writing %s." % name,
                "tool_calls": [{"name": "write_file", "arguments": {"path": name, "content": content}}]}
    if prev_name == "write_file" and shell:
        return {"content": "Running the visible tests.",
                "tool_calls": [{"name": shell, "arguments": {"command": " ".join(meta["visible_cmd"])}}]}
    return {"content": "Done: the implementation is written and the visible tests pass."}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("relay_dir")
    ap.add_argument("task")
    ap.add_argument("--review", choices=["pass", "fail"], default="fail")
    ap.add_argument("--idle", type=float, default=20)
    args = ap.parse_args()
    with open(os.path.join(HERE, "tasks", args.task, "task.json")) as f:
        meta = json.load(f)
    answer.pending = []
    last_work = time.time()
    done = set()
    while time.time() - last_work < args.idle:
        if os.path.exists(os.path.join(args.relay_dir, "STOP")):
            break
        reqs = []
        for p in glob.glob(os.path.join(args.relay_dir, "req-*.json")):
            m = re.match(r"req-(\d+)\.json$", os.path.basename(p))
            if m:
                reqs.append((int(m.group(1)), p))
        for n, p in sorted(reqs):
            if n in done or glob.glob(os.path.join(args.relay_dir, "resp-%d.*" % n)):
                done.add(n)
                continue
            try:
                with open(p) as f:
                    req = json.load(f)
            except ValueError:
                continue   # still being written
            resp = answer(req, args.task, meta, args.review)
            tmp = os.path.join(args.relay_dir, ".resp-%d.json.tmp" % n)
            with open(tmp, "w") as f:
                json.dump(resp, f)
            os.rename(tmp, os.path.join(args.relay_dir, "resp-%d.json" % n))
            print("answered req-%d: %s" % (n, (resp.get("tool_calls") or [{"name": "(text)"}])[0]["name"]),
                  flush=True)
            done.add(n)
            last_work = time.time()
        time.sleep(0.2)


if __name__ == "__main__":
    main()
