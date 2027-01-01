# bench/guided — stock against guided

Does the [`guided` profile](../../docs/guided-runs.md) help a cheap model
finish small coding tasks correctly? Each task is a tiny repo with a brief,
a stub and visible tests. Its **hidden** tests check edge cases that the
brief states but the visible tests leave out. A model that stops as soon as
the visible tests pass scores low on the hidden checks, which is the
failure the guide is aimed at.

The two conditions differ in one line of the run's config, `"profile":
"guided"`. The provider, model, tools, prompt and `max_iterations` are the
same in both.

## Tasks

| task | lang | level | visible | hidden (what the brief says that the visible tests skip) |
|---|---|---|---|---|
| `slugify` | Python | easy | 2: basic, spaces | 10: accents folded, separator runs, no edge dashes, symbols only → `''`, digits kept, `max_len` at a word boundary, never over `max_len` or ending in `-`, one long word hard-cut, `max_len < 1` → ValueError, non-str → TypeError |
| `duration` | Python | easy | 2: `1h30m`, `45s` | 11: days with a space, case-insensitive, fractions rounded, a bare number, a bare number only when alone, empty → ValueError, unknown unit, repeated unit, negative, junk, non-str → TypeError |
| `roman` | Python | easy | 2: 1994 each way | 5: 1 and 3999 and out of range, types (bool, float, str, None), lower case, invalid numerals (`IIII`, `VV`, `IC`, `XM`, `MMMM`, `IIV`, `VX`, …), round trip 1..3999 |
| `lru` | Python | medium | 2: put/get, evicts oldest | 7: update refreshes recency, `in` does not refresh, `get` default without inserting, `keys()` order, capacity 0, bad capacity (−1, str, float, bool), a stored `None` |
| `csvstats` | Python | medium | 1: two rows | 7: quoted commas, non-numeric cells skipped, blank lines, short rows, empty input/header only, spaces and floats with a rounded mean, float types |
| `wordwrap` | Node | medium | 2: wraps at spaces, short text | 9: long word split, long word among others, newlines and empty lines kept, space runs collapse, no edge spaces, exact fit, empty string, bad width → RangeError, bad text → TypeError |

### Hard tasks

The easy and medium tasks turned out to be a ceiling: one small file,
every edge case listed in the brief, so a small model passes them with or
without the guide. The hard tasks are small existing projects (Python,
14–15 files, 540–1,250 lines, a package, a passing test suite and a
README) with a ticket that spans 2–4 files. The brief states the feature
but not every edge case: some of the requirements are only in the
project's README or docstrings, or follow from behaviour the change must
not break. Each has a trap that a hasty change falls into while the
visible tests still pass.

"Visible" is the project's existing suite plus one new happy-path test
(which fails on the untouched repo; everything else passes there).
"naive" is a plausible hasty change: it passes every visible test, and
its hidden score is in the last column.

| task | level | the ticket | trap | visible | hidden | naive |
|---|---|---|---|---|---|---|
| `invoice` | hard | a `bulk` discount type (percent off lines with quantity ≥ `min_qty`) through load, totals, render and dump | **docs only**: the README's half-even per-line rounding, discount order and clamping, `InvoiceError` with the field path for every bad input; **two places**: `render.py`'s describer table and `to_dict` for the round trip | 17 (16 + 1) | 15: half-even rounding, per line not on the sum, threshold inclusive, order with other line discounts, clamp at zero, bad percent, bad `min_qty` (0, bool, str, float), missing/unknown fields with paths, JPY, tax after the discount, render label, percent format in the label, dump round trip, JSON round trip, CLI | 4/15 |
| `kvstore` | hard | key expiry: `set(..., ttl=)`, `expire`, `ttl`, CLI commands, surviving reopen | **stateful**: an expired key must vanish from `len`/`in`/`keys`/`delete`/`incr`, `set` must clear an old TTL while `incr` keeps it (README "Metadata"); **two places**: the entry record, the strict journal codec and the snapshot must all carry an absolute deadline; old files must still load | 11 (10 + 1) | 12: missing everywhere once expired (deadline `>=`), TTL rounds up, `set` replaces metadata, `incr` keeps the TTL, `incr` on an expired key starts fresh, bad ttl, `expire`, reopen keeps the absolute deadline, reopen after `incr`/`expire`/re-`set`, compact, old files load, CLI | 3/12 |
| `router` | hard | path parameters `{name}` / `{name:int}`, `request.params`, `url_for` with values | **shared helper**: `Router.resolve` must still return a `Route` (the existing suite and `url_for` rely on it: changing its shape breaks visible tests); **ordering/state**: literal segments beat parameters whatever the order routes were added, route middleware must see the params, the resolve cache must not leak a mutated params dict into later requests | 13 (12 + 1) | 14: literal beats param, first differing segment decides, int converter (ASCII digits only, falls through), route middleware sees params, no leak between requests, 405 with `Allow` on param routes, HEAD, trailing slash and empty segment, per-segment decoding (`%2F`), `url_for` quotes and round-trips, `url_for` errors, `resolve` still returns the `Route`, bad patterns, cache cleared on `add` | 6/14 |
| `csvpipe` | hard | a `percent` column type through schema, parse, check, export and summaries, plus a bug fix (decimal export writes `1E-7`) | **long file**: `types.py` is 600 lines of near-identical `parse_*`/`check_*`/`export_*` blocks and three registry tables; the bug is a `return str(value)` that also appears in three other exporters; **two places**: `schema.TYPE_OPTIONS`, `CHECKERS`, `stats.NUMERIC_TYPES`; **docs**: plain notation, half-even `places`, no negative zero | 17 (16 + 1) | 13: accepted forms, rejected forms (no `%`, exponent, `%%`, ...), min/max inclusive, `places` half even, plain digits kept, schema options, summaries, CSV round trip, JSON and required, decimal plain notation, float export unchanged, other exports unchanged, CLI summary | 5/13 |
| `scheduler` | hard | retries with exponential backoff in `jobq` (`max_retries`, `backoff_base`, `backoff_max`, a `retry` event), surviving save/load | **ordering**: a retried job keeps its place in line (re-adding it gives it a new `seq`), a retry must not block other due jobs, priority still rules; **docs**: `fail` then `retry` events, `Postpone` is not an attempt, `PermanentError` never retries, `JobError` for bad settings; **two places**: `Job.to_dict`/`from_dict` for the store | 12 (11 + 1) | 13: backoff doubles and caps, exhausted → exact events, no retries unchanged, keeps place in line, does not block others, priority among due jobs, `PermanentError`, `Postpone`, success on retry, cancel while waiting, bad settings, store mid-retry, old store files | 5/13 |

## Task layout

Each task directory holds `task.json` (the brief, the visible test
command and the level as `difficulty`), `repo/` (what the model gets),
`hidden/` (the acceptance tests) and `solution/` and `naive/` (a
reference and a happy-path-only version). `solution/` and `naive/` hold
only the files they change, at their paths in `repo/` (for the hard
tasks, e.g. `invoice/discounts.py`), so each is `repo/` with those files
laid over it. The naive versions pass every visible test and fail some
hidden ones, and the solutions pass all of them. The fake answerer uses
both.

For the Python tasks, the visible tests are every `test_*.py` under the
workspace except `test_h*` (that name is the hidden tests'); the hidden
files are copied to the top of a copy of the final workspace and import
the project from there.

A run passes when every visible and hidden check passes inside the time
limit. "Hidden checks" counts test methods, so a file whose module fails to
import still counts all of its checks as failed.

## One run

```sh
make all                                   # build/pasclaw
python3 bench/guided/run.py TASK stock|guided ATTEMPT [--timeout 1800] [--out DIR]
```

`run.py` does the following:

1. Copies `tasks/TASK/repo` to `<out>/TASK-COND-N/ws` (default out:
   `bench/guided/results/`, which git ignores).
2. Writes a fresh `PASCLAW_HOME` for the run.
3. Starts `pasclaw gateway` on a free port in 18780–18789.
4. Runs `pasclaw agent --attach -q -m "<brief>"` in the workspace under the
   wall-clock limit.
5. Reads `/v1/stats` for tokens and the guide's counts, then stops only the
   processes it started.
6. Runs the visible and hidden tests on a copy of the final workspace and
   writes `<out>/TASK-COND-N.json`.

### Relay mode (the default): an outside agent is the model

With no `--provider-config`, the gateway's provider is the relay and
`run.py` also starts `pasclaw relay --dir <out>/TASK-COND-N/relay` as its
worker (see [docs/providers-relay.md](../../docs/providers-relay.md), *File
worker*). Once the worker has registered, it prints:

```
RELAY_DIR /…/results/slugify-guided-1/relay
```

Whoever plays the model (an agent in another session, a person, or
`fake_answerer.py`) watches that directory:

- **`req-N.json`** is the full request: `{"id", "model", "messages":
  [...], "tools": [{"name", "description", "parameters"}], "options":
  {"system_prompt", ...}}`. `LATEST` holds N.
- **`req-N.delta.md`** is what is new since the last request, readable:
  the tool results by name, and the system prompt's size.
- The answer goes in **`resp-N.json`**, `{"content": "...", "tool_calls":
  [{"name": "<a tool the request offers>", "arguments": {...}}]}`, or in
  **`resp-N.txt`** in the marker format (`@@@content`, `@@@call <tool>`,
  `@@@arg <name>`, `@@@argj <name>`, `@@@end`). Write it to a temporary
  name and rename it into place.
- A reply without tool calls ends that step. The worker sets a rejected
  answer aside as `resp-N.*.rejected` and puts the reason in
  `resp-N.error.txt`; write a fixed `resp-N.*`.
- On the guided condition, one request has **no tools** and a system prompt
  that asks for `VERDICT: pass` or `VERDICT: fail`. That is the
  self-review, and it must be answered from the brief and the diff in it
  alone (the format is in [guided-runs.md](../../docs/guided-runs.md#self-review)).
  To keep the bench fair, the same model should answer it, in a fresh
  context.

Worked example: `req-1.json` of `roman` (cut):

```json
{"id": "req_6B37…", "model": "file-model",
 "messages": [{"role": "user", "content": "In roman.py implement to_roman(n) and from_roman(s). …"}],
 "tools": [{"name": "read_file", "description": "…", "parameters": "{\"type\":\"object\",…}"},
           {"name": "write_file", …}, {"name": "edit_file", …}, {"name": "shell_exec", …}, …],
 "options": {"system_prompt": "…"}}
```

An answer, `resp-1.json`:

```json
{"content": "Writing roman.py.",
 "tool_calls": [{"name": "write_file",
                 "arguments": {"path": "roman.py", "content": "def to_roman(n):\n    …"}}]}
```

The same answer as `resp-1.txt`:

```
@@@content
Writing roman.py.
@@@call write_file
@@@arg path
roman.py
@@@arg content
def to_roman(n):
    …
@@@end
```

`req-2.json` then carries the `write_file` result as a `tool` message. A
later request might run the tests:

```json
{"tool_calls": [{"name": "shell_exec", "arguments": {"command": "python3 -m unittest -v"}}]}
```

On the guided condition, the review request's one user message looks like
`## Brief … ## Diff ```diff …````, and the answer is plain text:

```json
{"content": "VERDICT: fail\n- roman.py: from_roman('IIII') returns 4; the brief says ValueError"}
```

The gateway waits up to `--relay-wait` seconds (default 900) for each
answer, and the whole turn gets `--timeout` seconds (default 1800).

### Provider mode

```sh
python3 bench/guided/run.py lru guided 1 --provider-config my-provider.json
```

`my-provider.json` is merged into the run's config, for example:

```json
{"providers": [{"name": "p", "kind": "openai", "api_base": "https://…/v1",
                "api_key": "…", "model": "some-model"}],
 "default_provider": "p", "default_model": "some-model"}
```

### The result

`<out>/TASK-COND-N.json` holds: `pass`; `hidden_passed`, `hidden_total`
and `hidden_failed` (the test ids); `visible_passed` and `visible_total`;
`timed_out` and `agent_exit`; `wall_seconds`; `input_tokens`,
`output_tokens`, `cache_read_tokens` and `tool_calls`; `rule_fires`
(`{rule id: count}`); `guide` (the gateway's guide totals for the run:
`gate_nudges`, `gate_turns_fired`, `review.runs/pass/fail/repair_turns/input_tokens/output_tokens`);
`relay_requests`; and `run_dir`. The review's tokens are already inside
`input_tokens` and `output_tokens`.

## A sweep and the summary

```sh
for t in slugify duration roman lru csvstats wordwrap invoice kvstore router csvpipe scheduler; do
  for c in stock guided; do
    for n in 1 2 3; do python3 bench/guided/run.py $t $c $n; done
  done
done
python3 bench/guided/summarize.py            # or: summarize.py DIR --json
```

`summarize.py` prints, per condition: the pass rate, hidden checks
passed/total, tokens in and out (total and per run), wall time, time-outs,
rule firings by id, gate nudges, reviews (pass/fail), repair turns and the
review's tokens, then one line per task.

## The harness check

`make test-bench-guided-harness` runs `selftest.py`, which needs no model.
It runs `slugify` in relay mode for both conditions, with
`fake_answerer.py` answering from `naive/`: it writes the naive code,
runs the visible tests and says done, answers the review `fail`, and
writes `solution/` on the repair turn. The test checks the plumbing:

- stock scores the naive code (visible 2/2, hidden 5/10);
- guided runs one review, gets `fail` and does one repair (hidden 10/10);
- the stats come through and `summarize.py` prints both conditions.

These are not results: the canned answers decide them.
