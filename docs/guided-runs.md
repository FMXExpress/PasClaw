# Guided runs

A cheap model often writes most of a change well and then stops too early.
The visible tests pass, it says "done", and the edge cases the brief asked
for (empty input, bounds, errors, types) are never checked. The `guide`
block in `config.json` adds a thin runtime layer to the tool loop, aimed at
that habit:

- **Rules:** built-in detectors that watch tool calls and results and add
  a short, concrete note when one matches. A rule that never matches costs
  nothing: no tokens, no extra calls, no text in the prompt.
- **A finish gate:** when the model says it is done after changing files
  without a passing check since its last edit, it is sent back once.
- **A self-review:** after a turn that changed files, a new conversation
  with the same provider and model sees only the brief and the diff, and
  answers `VERDICT: pass` or `VERDICT: fail`. A fail goes back to the main
  conversation as one repair turn.

It is off by default. The built-in profile `guided` turns all of it on:
`pasclaw --profile guided agent -m "..."`, or `"profile": "guided"` in
`config.json`. `bench/guided/` measures whether it helps (see
[The benchmark](#the-benchmark)).

## Configuration

```json
"guide": {
  "enabled": true,
  "rules": [
    {"id": "edit-mismatch",    "on": "tool_result", "when": "edit_mismatch",    "do": "tell",   "max_fires": 3},
    {"id": "shell-file-patch", "on": "tool_call",   "when": "shell_file_patch", "do": "refuse", "max_fires": 1,
     "message": "Use edit_file for source files in this repo."}
  ],
  "finish_gate": "evidence",
  "finish_gate_nudges": 1,
  "self_review": {"enabled": true, "max_repairs": 1}
}
```

| key | default | meaning |
|---|---|---|
| `enabled` | `false` | Turns the whole layer on. When it is false, nothing below runs. `"auto"` turns it on only for turns on a local provider (`ollama`, `lmstudio`, `vllm`; not `relay`, whose workers can be any model). |
| `models` | `[]` | Model names the guide runs on, as globs with the case ignored (`["qwen*", "llama3*"]`). With `"auto"` too, either one picking the turn is enough. With neither, every turn is guided. |
| `rules` | `[]` | The rules (see below). When given, the list replaces any earlier one, such as the profile's. |
| `finish_gate` | `"off"` | `off`, `evidence` or `requirements`. |
| `finish_gate_nudges` | `1` | How many times the gate may send the model back in one turn (1–2). |
| `self_review` | off | `{"enabled": bool, "max_repairs": 0..3}` (default 1), or a plain `true`/`false`. |

A rule is `{id, on, when, do, max_fires, message?}`:

- **`on`** is the moment the rule looks at: `tool_call` (before a tool
  runs), `tool_result` (after it returns) or `finish` (when the model
  answers with no tool calls). Default `tool_result`.
- **`when`** names a built-in detector. There are no user regexes and no
  code.
- **`do`** is one of three actions:
  - `tell` adds the detector's note to what the model sees next.
  - `refuse` is only for `tool_call`: the call does not run, and the
    model gets the note as the tool's result.
  - `review` adds the note and also asks for the self-review at the end
    of the turn, even when `self_review` is off.
- **`max_fires`** is how often the rule may fire in one turn (1–20,
  default 2).
- **`message`** (optional, up to 1000 chars) is added after the
  detector's own note.

The config is validated. Every warning starts with `config: guide:` and
goes to the log at start-up:

- Unknown keys are warned about and ignored.
- A rule with a missing or unknown detector, `on` or `do` is dropped, with
  the valid names listed.
- So is a detector on a moment it cannot see (below).
- `refuse` outside `tool_call` becomes `tell`.
- An empty `id` becomes the detector's name, and a duplicate one is
  renamed `id-2`.
- Numbers out of range are clamped.
- Settings with `"enabled": false` are pointed out.

### Which models get it

On a strong model the guide mostly costs tokens: on the Haiku bench every
review passed and almost no rule fired, and guided turns used about a
quarter more input. On a small local model it is what keeps the turn going
(see the three rules for small models below). So the `guided` profile is
`"enabled": "auto"`, and `models` names others by hand. A turn the guide
skips logs `guide: off for this turn (...)` with the reason, at info level
(`pasclaw agent` prints the same line where it prints the guide's stats).

Each guided turn is logged to `<workspace>/guide/turns.jsonl` (the
provider, the model and what the guide did). [`pasclaw maintain`](./maintenance.md)
reads the last 30 days back per model in a **Guided runs** section. A model
with 10 or more guided turns where the guide never did anything (no rule
fired, the gate never sent it back, no review failed) is called out, with
what the reviews cost and how to leave it unguided. Maintenance drops lines
older than the window.

## Rules

Each detector is a small, pure function of the tool call, its result and
what the turn has done so far. A note reaches the model on the tool result
it is about, starting with `[guide] `. Stats count each firing under the
rule's id.

| detector | on | fires when | the note says |
|---|---|---|---|
| `truncated_write` | `tool_call`, `tool_result` | A `write_file` (or `fs_write`) has content that ends inside an open bracket, string or block comment. The check knows Python, the C family and JS/TS, Pascal and shell; prose files are not checked. It also fires on a placeholder such as `// ... rest unchanged`, or a tool that reports a truncated write. `append_file` is a part by design and is skipped. | Which file looks cut off and why (for example "1 bracket still open"). Read it back, finish it, write long files in parts. |
| `edit_mismatch` | `tool_result` | `edit_file` fails with `old_text not found`. | The file's lines closest to the `old_text` that was sent, numbered, ±2 lines. Copy `old_text` from them exactly, or read that part of the file. |
| `shell_file_patch` | `tool_call`, `tool_result` | A shell command writes a source file: `sed -i`, `perl -i`, `tee`, or `>`/`>>` into a source extension. The command is tokenized with quotes, so `echo "a > b.py"` does not count, and logs such as `> out.txt` or `2>err.py` are not the file patch. | Use `edit_file`/`write_file`, so the change is exact and shows in the diff. With `refuse`, the command does not run. |
| `tests_regressed` | `tool_result`, `finish` | A test command that passed earlier in the turn fails now. It is compared through a normalized key, so `cd x && pytest -q 2>&1 \| tail` matches `pytest`. At `finish`, it fires when the turn ends on such a failure. | It passed before, and names the files changed since. Fix the cause and do not weaken the test. |
| `green_unread_diff` | `tool_result`, `finish` | Tests pass after an edit, but the model has not read the changed files since it changed them. | Passing tests only cover what they test. Read the changed code once and check it against every requirement and edge case in the brief. |
| `repeat_call` | `tool_result` | The same call with the same arguments for the 3rd time (then the 6th...) with no file changed in between, whatever it returned. A failing repeat is `repeat_failure`'s. Tests rerun after each edit do not count. | It will keep giving the same answer: use what it returned and take the next step, usually writing the file. |
| `no_changes` | `finish` | The turn ends with no file changed, and the brief asks for a change: it names a source file, or uses a verb such as implement, fix, write, add or create. A question does not count. | Names the files from the brief: write the code now with `write_file` or `edit_file`, and do not ask for what the brief already says. |
| `tool_search_miss` | `tool_result` | `tool_search` found nothing. | The file and shell tools are already loaded: call `read_file`, `list_dir`, `write_file`, `edit_file` and `shell_exec` directly. |
| `repeat_failure` | `tool_result` | The same failing shell command (by the normalized key) or the same failing tool call comes back for the 3rd time, then the 6th, and so on. | It failed N times. Running it again will not change the result: read the error, change the approach, or say what is blocking you. |

`repeat_call`, `no_changes` and `tool_search_miss` are for small local
models. On Ollama, a 1.5B Qwen given the `slugify` task called
`tool_search("plain ASCII letter")` 60 times until the step limit, because
each empty result counted as a success, not a failure. In the guided run it
stopped after one search and asked the user for the code. It never wrote
`slug.py` in either run.

A "test command" is recognized per shell segment: `pytest`, `python -m
unittest`, `npm test`, `node --test`, `go test`, `cargo test`, `make test`,
a `test_*.py` script and the like. A "build command" is `make`, `fpc`,
`tsc`, `cargo build`, `python -m py_compile` and the like. `cat
tests/test_a.py` and `grep test` are neither.

The rules use the real shell result (`exit=N` on its first line) and the
error text of the file tools. They make no model calls and keep no state
beyond the current turn.

## The finish gate

The gate acts when the model answers without tool calls in a turn that
changed files. A change counts only when the edit landed: an edit in plan
mode, an error or a cancelled call is no change.

- **`evidence`**: a test or build command must have run after the last
  edit and exited 0. If none has, the model gets one user message naming
  the changed files: run the tests (or the build), fix what fails, or say
  plainly that nothing can check it. The turn then goes on. After
  `finish_gate_nudges` nudges (1 by default, at most 2), the turn may end
  anyway. The gate never loops.
- **`requirements`**: the evidence check, and also, once per turn, a
  request to list every requirement in the brief next to the check that
  covers it, with "not covered" where nothing does.

Stats record whether the gate fired, how many nudges it sent, and the
outcome at the end of the turn:

- `evidence`: a passing check after the last edit;
- `unmet`: the cap was spent without one;
- `no_changes`: no file was changed.

## Self-review

When `self_review.enabled` is true (or a `review` rule fired) and the turn
changed files, then after the gate the loop makes **one standalone provider
call**:

- **Who:** the same provider and the same model as the turn.
- **What it sees:** a new message list with a fixed system prompt and one
  user message, holding the brief and the diff:

  ````
  ## Brief

  <the turn's task: the last user message>

  ## Diff

  ```diff
  --- a/calc.py
  +++ b/calc.py
  @@ ...
  ```
  ````

  The reviewer sees no tools, no history, no tool results and no files. The
  diff comes from the guide itself: it keeps each file's content from
  before its first write in the turn, for the file tools and for shell
  patches it saw. It holds up to 24,000 chars.
- **The answer format:**

  ```
  VERDICT: pass
  ```

  or

  ```
  VERDICT: fail
  - <file>: <what is wrong> (the brief asks: <requirement>)
  ```

  The parser accepts markdown around the verdict line (`**VERDICT:**
  FAIL`) and a preamble before it.
- **On `fail`:** the issues go back to the **main** conversation as one
  user message. The message starts with `[guide] A fresh review of your
  diff against the brief found problems:` and asks the model to check
  which issues are real, fix them and run the checks again. The turn goes
  on, and the model may use tools.
- **After the repair:** the review runs again only while the repairs stay
  under `max_repairs` (default 1, so one review and at most one repair).
- **Pass, unknown or error:** on `pass`, an answer with no verdict line, or
  a failed call, the turn ends as it is.

The review's tokens count in the turn's usage, and therefore in cost and in
`/v1/stats`. They are also shown on their own: `review_input_tokens` and
`review_output_tokens`.

## Stats

- **Per turn:** the gateway's `/v1/chat` and non-streaming
  `/v1/chat/completions` replies carry a `guide` object:

  ```json
  {"active": true, "rule_fires": {"edit-mismatch": 1}, "gate_fired": true,
   "gate_nudges": 1, "gate_outcome": "evidence", "requirements_asked": false,
   "review_runs": 1, "review_verdict": "fail", "repair_turns": 1,
   "review_input_tokens": 321, "review_output_tokens": 45, "files_changed": 1}
  ```

  `pasclaw agent -m` prints the same after the turn as a `guide: {...}`
  line (on stderr with `-q`), and its usage line shows `|guided`.
- **Process totals:** `/v1/stats` has the totals under `guide`: `turns`,
  `rule_fires` by id, `gate_nudges`, `gate_turns_fired`, `gate_evidence`,
  `gate_unmet` and `gate_no_changes`, and `review` (`runs`, `pass`,
  `fail`, `other`, `repair_turns`, `input_tokens` and `output_tokens`).
  `/v1/stats/reset` clears them.

## The `guided` profile

`pasclaw profile show guided` prints it:

- `"enabled": "auto"`: local providers only (`"enabled": true` in
  `config.json` turns it on for every model);
- every detector as a rule (`truncated-write`, `edit-mismatch`,
  `tests-regressed`, `green-unread-diff`, `repeat-failure`, `repeat-call`,
  `no-changes` and `tool-search-miss` tell; `shell-file-patch` refuses on
  `tool_call`);
- `finish_gate: evidence` with one nudge;
- the self-review with one repair.

It changes nothing else, so stock against guided compares just this layer.
`config.json` still wins over it, for example
`{"guide": {"self_review": {"enabled": false}}}`.

## The benchmark

`bench/guided/` has six small tasks (Python and Node, easy and medium).
Each is a repo with a brief, a stub and visible tests, plus hidden
acceptance tests for the edge cases the brief states but the visible tests
skip.

```sh
python3 bench/guided/run.py slugify guided 1      # prints RELAY_DIR <dir>
python3 bench/guided/summarize.py
```

`run.py`:

1. copies the task into a fresh directory;
2. starts a gateway on a port in 18780–18789, and in relay mode a `pasclaw
   relay --dir` worker, so an outside agent can answer as the model;
3. runs `pasclaw agent --attach -q -m <brief>` under a wall-clock limit;
4. scores the hidden tests and writes a JSON result with pass/fail, hidden
   checks, tokens, the rule firings, the gate and the review.

`--provider-config FILE` uses a normal provider instead of the relay. The
request and answer formats, a worked example and the task list are in
[bench/guided/README.md](../bench/guided/README.md).
`make test-bench-guided-harness` checks the harness end to end with a
canned answerer. Those are plumbing checks, not results.

## Where it hooks in

The guide lives in `PasClaw.Config.Guide` (the config, validation and
stats JSON) and `PasClaw.Agent.Guide` (the detectors, gate, review and
per-turn state). `RunToolLoop` calls it at four points:

1. before a tool runs (`tool_call` rules, `refuse`);
2. after each result (`tool_result` rules, whose note is appended to the
   tool message);
3. when the model answers without tool calls (`finish` rules and the gate;
   the nudge goes in as a user message and the loop goes on);
4. then the review, and its repair turn.

It reaches `pasclaw agent`, the TUI, the gateway's chat paths (the web UI,
`--attach` and the API) and code that runs turns through `TAgent`. The
chat channels (Telegram, Discord and the rest) build their own loop
configs and do not take part yet.
