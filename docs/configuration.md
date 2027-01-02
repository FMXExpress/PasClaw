# Configuration

PasClaw stores configuration as a single JSON file at `$PASCLAW_HOME/config.json`. Every field has a sensible default; nothing here is required for a basic setup.

## Profiles

A **profile** is a small JSON patch that gets merged into `TConfig` *before* your `config.json` is applied. Eight built-ins ship; operators can drop more at `$PASCLAW_HOME/profiles/<name>.json`.

| Profile | What it flips |
|---|---|
| `stock` | Explicit no-op profile mirroring `TConfig.Create` defaults. `pasclaw profile show stock` documents the fresh-install state. Applying it is identical to no profile at all. |
| `baseline` | Everything off. Control profile for A/B testing — *"how does pasclaw behave with no features enabled?"* |
| `low-token` | Condenser on, output cap 8 KB, MEMORY task-aware slicing, prompt cache, progressive skill disclosure, auto-router. |
| `security` | Workspace restriction + shell deny + private-network block, promptware scan, no `web_fetch`, no vault, agent-authored skills stage for approval. |
| `max-build` | `_inherits: ["low-token"]` plus `web_fetch`, vault, vector search, checkpoints, stats, 16 KB cap, 1 h prompt cache, all four self-improving skill switches. |
| `all-on` | `_inherits: ["max-build"]`. Every boolean knob flipped on. Surface-area testing only. |
| `relay-build` | `_inherits: ["low-token"]` plus checkpoints, stats, one model (auto-router off, `thinking` off), no `web_fetch` or vault, no agent-authored skills or distiller, `max_iterations` 200, `relay_wait_timeout_ms` one hour. For long builds through the [relay provider](./providers-relay.md), where an outside agent or a person answers as the model. |
| `guided` | The [guide](./guided-runs.md) and nothing else: every built-in detector as a rule (`shell_file_patch` refuses on `tool_call`, the rest tell), `finish_gate: evidence` with one nudge, the self-review with one repair. For cheap models that stop before checking their own edge cases; `bench/guided/` compares it with stock. |

### Onboarding

`pasclaw onboard` asks **"Pick a starter profile"** at the top of its loop-shaping section. Picking one of `stock` / `baseline` / `low-token` / `security` / `max-build` / `all-on` persists the choice as `"profile": "<name>"` in `config.json` AND skips the per-feature prompts below it (the profile encapsulates those choices). Picking option 7 (skip) or hitting Enter through leaves the per-feature flow exactly as before, with no `profile` field written.

The web UI's setup (it opens on a fresh start; `/onboard` or Settings › Run setup any time) has the same pick: **stock** first and marked Recommended, the other profiles with what each sets, or **Customize each setting**. See [Gateway → Setup](gateway.md#setup).

No profile is `stock`: PasClaw's defaults are the bench-grounded ones (PR #314), so a fresh install runs the recommended configuration without picking anything.

### Selection precedence (highest wins)

1. `pasclaw <cmd> --profile <name>` — per-invocation.
2. `PASCLAW_PROFILE=<name>` env var — process scope.
3. `"profile": "<name>"` field in `config.json` — persistent default (write via `pasclaw profile use <name>`).
4. None — `TConfig.Create` defaults flow straight through.

### Layering

`TConfig.Create` defaults → profile (with `_inherits` chain) → operator `config.json`. Each layer is applied via `FromJSON`, which is merge-style: every field defaults to the current `TConfig` value, so unset fields preserve the lower layer and set fields override. **Your explicit `config.json` always wins**, so you can pick `max-build` and still pin one field your own way. PasClaw writes a setting to `config.json` only when it differs from the default (`sandbox` and `auto_router` field by field too), so a file it saved holds only your own choices and leaves the rest to the profile.

### Inheritance

A profile may declare `"_inherits": ["other"]` (or several). Ancestors apply first, in order, then the current profile. Cycles are rejected, depth is capped at 4.

### CLI

```sh
pasclaw profile list                 # show built-ins + your $PASCLAW_HOME/profiles/
pasclaw profile show low-token       # print the resolved body
pasclaw profile show max-build       # show two layers: low-token, then max-build
pasclaw profile use security         # write "profile": "security" into config.json
pasclaw profile diff baseline max-build      # show which fields differ
pasclaw profile bench --task "implement fizzbuzz in pascal" \
                       --profiles baseline,low-token,max-build \
                       --runs 3 \
                       --export bench.json   # ↓ also dump per-run + aggregates for charting

pasclaw agent --profile baseline -m "do X"   # per-run override
PASCLAW_PROFILE=max-build pasclaw agent ...  # process-scope override
```

### `profile diff` and `profile bench`

`diff` applies each profile (with `_inherits` resolved) against a fresh `TConfig` and prints a table of fields that differ. Rows where the two profiles agree are suppressed. The comparable field set is a hand-curated list of loop-shaping / sandbox / skill / cache flags — anything a profile could meaningfully set.

`bench` spawns `pasclaw agent --profile <p> --quiet --session <id> -m "<task>"` for each (profile, run) pair, then reads the session JSON back to harvest stats. The summary table shows per-profile means of wall time, input/output tokens, turns, and tool-call count, plus a failure count. Token / turn / tool-call columns require `stats_collection_enabled` in the active profile to be non-zero — wall time and exit codes work regardless.

`bench` is a comparison harness, not a benchmark in the academic sense: no statistical-significance testing, no controlled variance. Useful for "show me concrete numbers across these three profiles on this task" eyeballing. The `--judge` Ralph-loop pattern (PR #223) plugs in here as a follow-up; for now the printed responses are the quality signal.

`--export <path>` writes the full per-run breakdown as JSON for downstream charting:

```json
{
  "task": "...",
  "runs_requested": 3,
  "started_at": "2026-06-16T06:14:19Z",
  "runs": [
    {"profile": "baseline", "run_idx": 1, "session_id": "bench-baseline-1-...",
     "exit_code": 0, "wall_ms": 11234,
     "input_tokens": 1240, "output_tokens": 380,
     "cache_read_tokens": 0, "cache_created_tokens": 0,
     "turns": 4, "tool_calls": 7},
    ...
  ],
  "aggregates": [
    {"profile": "baseline", "runs": 3, "failures": 0,
     "sum_wall_ms": 33500, "mean_wall_ms": 11166,
     "sum_input_tokens": 3720, "mean_input_tokens": 1240,
     ...},
    ...
  ]
}
```

Both raw sums and pre-computed means are emitted so a chart-builder doesn't have to redo the divisions; the means match the on-screen table exactly.

### Custom profiles

Drop any JSON file at `$PASCLAW_HOME/profiles/<name>.json`. A user file with the same name as a built-in **shadows** it (same convention the skills loader uses). Useful for forking a built-in:

```json
{
  "_description": "low-token but with a smaller cap",
  "_inherits": ["low-token"],
  "tool_output_cap": 4096
}
```

## File location

| Override | Effect |
|---|---|
| `$PASCLAW_HOME` | Sets the PasClaw home directory. Default: `~/.pasclaw/`. |
| `$PASCLAW_CONFIG` | Sets the config-file path explicitly. Default: `$PASCLAW_HOME/config.json`. |

## Helpers

```sh
pasclaw onboard       # interactive setup; idempotent — re-run any time
pasclaw config        # print the current JSON
pasclaw config path   # print the resolved path
pasclaw config reset  # write a default config
```

The web UI's **Settings** tab (`pasclaw gateway`, `pasclaw serve`) edits the same file as a form, with each setting's key shown beside it; see [Gateway → Embedded web UI](./gateway.md#embedded-web-ui).

## `${VAR_NAME}` environment-variable substitution

`config.json` string values can reference environment variables with the openclaw `${VAR_NAME}` syntax. At `LoadConfig` time PasClaw resolves every marker in the raw JSON body before parsing, so the rest of the codebase sees the substituted value.

```json
{
  "providers": [
    { "name": "anthropic",
      "kind": "anthropic",
      "api_key": "${ANTHROPIC_API_KEY}",
      "model":   "claude-opus-4-7" }
  ],
  "gateway": {
    "token": "${PASCLAW_GATEWAY_TOKEN}"
  },
  "channels": [
    { "name":   "ops",
      "kind":   "discord",
      "target": "${OPS_DISCORD_WEBHOOK}" }
  ]
}
```

### Pattern

`${[A-Z_][A-Z0-9_]*}` — matches openclaw exactly:

- Uppercase only. Lowercase names don't match: `${api_key}` is left in place verbatim.
- First character must be `A-Z` or `_`. Digit-first names don't match: `${1FOO}` is left in place.
- Subsequent characters allow digits: `${FOO_42}` matches if `FOO_42` is set.
- No dashes: `${WITH-DASH}` is left in place.

### Behaviour on unset env

When the named env var is unset (or set to empty), the literal `${VAR_NAME}` is left in the config string. This is deliberate — `pasclaw config show` then prints the unresolved marker so an operator can see exactly which variable didn't resolve. No error, no abort, no silent substitution to empty.

### JSON safety

Substituted values are JSON-escaped on the fly: `"`, `\`, and control bytes get the standard `\"` / `\\` / `\u00xx` treatment. An `ANTHROPIC_API_KEY=foo"bar` env value yields valid `{"api_key":"foo\"bar"}` JSON, not a broken parse.

### Round-trip with `SaveConfig`

Substitution is **not preserved** through `SaveConfig`. Any config-mutating CLI command (`pasclaw auth login`, `pasclaw model set`, `pasclaw skills install`, ...) round-trips through `TConfig.FromJSON` → memory → `TConfig.ToJSON`, and by that point the marker has already resolved to its literal value. The next `SaveConfig` writes the resolved value, not the marker.

If you want a secret to live **only** in the environment and never get persisted, prefer the dedicated env-var path:

- `PASCLAW_GATEWAY_TOKEN` (or `OPENCLAW_GATEWAY_TOKEN`) for the gateway bearer — see [Gateway § Authentication](./gateway.md#authentication).
- Other dedicated env-only paths are documented per-feature.

### No literal `${UPPER}` value

There is no escape sequence for a literal `${UPPER}` string in a config value. Workarounds:

- Use the dedicated env-var path mentioned above (doesn't go through substitution at all).
- Downcase one letter so the pattern doesn't match: `${UPPER}` → `${Upper}`.
- Wrap with extra chars: `${{UPPER}}` resolves the outer `{UPPER}` (not a match — no opening `$`), so the literal stays. Note this only works because `${UPPER}` requires the leading `$` directly before `{`.

## Defaults

```json
{
  "default_provider": "anthropic",
  "default_model":    "claude-opus-4-7",
  "gateway":          { "log_level": "info", "bind_addr": "127.0.0.1", "port": 8088 },
  "providers":        [],
  "fallbacks":        [],
  "mcp_servers":      [],
  "crons":            [],
  "skills":           [],
  "subagents":        []
}
```

## Top-level fields

| Field | Default | Effect |
|---|---|---|
| `default_provider` | `"anthropic"` | Name of the entry in `providers[]` used when nothing overrides. |
| `default_model` | `"claude-opus-4-7"` | Default model id passed to the provider. |
| `onboarding` | *(none)* | `{"done_at", "by"}`: setup finished, when and by which client (`cli`, `web`, `desktop`, `studio`, `fmx-desktop`). Written by `pasclaw onboard` and each client's setup; while it is there no client opens setup on its own. Remove it to have the next one offer setup again. |
| `fallbacks` | `[]` | Names of provider entries to walk on `429`/`5xx`/network error from the primary. Edit the array in `config.json` directly. |
| `thinking` | `"default"` | How hard the model of an agent turn is asked to think: `default`, `off`, `low`, `medium` or `high`. `default` sends nothing, so the provider decides, exactly as before the key existed. The others are mapped to each provider's own parameters, and the higher levels make the model reason before and between its tool calls, at the cost of tokens and time. Applies to chat turns, `pasclaw agent`, the TUI, ACP, channels and subagents; not to background work (compaction, pruning, the advisor, skill and memory distilling, the auto-router). Live: a save through `PUT /v1/config` applies to the next turn. One request can carry its own `"thinking"`. See [Providers → Thinking](./providers.md#thinking). |
| `provider_retry_attempts` | `2` | Same-provider retries on `408`/`429`/`5xx`, and on a call the transport lost half way (a stall, a reset, a stream cut off before its end), before the fallback walk. `0` turns them off. See [Providers → Retries](./providers.md#retries). |
| `provider_timeout_seconds` | `600` | How long a model call that is not streamed (Gemini, or a provider without streaming) waits for its whole answer, and how long a stream waits with no bytes at all. At least `30`; `0` means the default. Streamed calls (Anthropic, OpenAI-compatible) are not cut off while bytes flow. |
| `provider_retry_backoff_ms` | `750` | Wait before the first retry, doubling each time; a longer wait the provider asks for (`Retry-After`, Gemini's `RetryInfo`) wins. |
| `max_iterations` | `0` | The step limit of one turn: how many model calls it may make. `0` uses each surface's default: 25 on the gateway, 8 for `pasclaw agent`, 50 for `pasclaw acp`, 6 in the TUI. `1`–`1000` replaces those. A command-line flag wins (`--max-iter` on `pasclaw serve` / `pasclaw gateway`, `--max-iterations` on `pasclaw agent` / `pasclaw acp`). Channels keep their own limit of 6, `pasclaw build` keeps `--max-iters`, and a subagent keeps its `subagents[].max_iterations`. On the gateway a change saved through Settings (**Steps per turn**) or `PUT /v1/config` applies to the next turn with no restart, unless the gateway was started with `--max-iter`. `PUT /v1/config` refuses a value that is not a whole number from 0 to 1000. |
| `max_iterations_wrapup` | `true` | When a turn reaches its step limit while the model still wants tools, the model gets one more call, with tools switched off, to write what it finished, what is left and the exact next step. That summary is the reply, followed by one line saying the turn stopped at the limit. `false` ends the turn on the last tool result with the long notice instead. Applies to every surface: gateway, `pasclaw agent`, TUI, channels and subagents. See [Architecture → Step limit](./architecture.md#step-limit). |
| `repeat_read_skip` | `true` | A `read_file` of lines the turn already showed, from a file that has not changed since, returns a one-line note (which call showed them, how many calls ago) instead of the text again. Lines count as shown when an earlier `read_file` result, the content of the model's own `write_file`, or the snippet an `edit_file` result shows is still in the history unchanged, so compaction or pruning ends it, and any change to the file ends it whoever made it. `"force":true` on the call gets the text anyway. `false` always returns the text. See [Tools → Repeat reads](./tools.md#repeat-reads-and-the-read-streak-note). |
| `read_streak_nudge` | `10` | In a turn that can write (build mode, a writing tool present), after this many read-only calls in a row (`read_file`, `grep_files`, `list_dir`, `code_outline`, a `shell_exec` that only reads such as `sed -n`, `grep`, `ls`), one note is added to that call's result: start writing if you know enough. Once per turn; a write, an edit or a command that runs something starts the count again. `0` turns it off. |
| `provider_retry_max_wait_ms` | `60000` | The longest wait a provider may ask for that is still waited out. A longer one (a daily quota's hours) gets no retry. |
| `gateway.log_level` | `"info"` | Logger level. `--quiet`/`-q` clamps to `error` for the whole process. |
| `gateway.bind_addr` | `"127.0.0.1"` | HTTP gateway bind. |
| `gateway.port` | `8088` | HTTP gateway port. |
| `gateway.token` | `""` | Inbound bearer token for `/v1/*` routes. Empty = no token (the default): requests to localhost are answered, and what only a browser on another site sends is refused. When non-empty, every non-exempt route requires `Authorization: Bearer <token>` (or `?token=<token>` query param). `$PASCLAW_GATEWAY_TOKEN` env var overrides. A `${VAR}` marker whose variable is unset is no token. See [Gateway](./gateway.md#authentication). |
| `gateway.max_image_bytes` | `20971520` | The largest picture, once decoded, that `/v1/chat/completions` and `/v1/responses` take (at most 64 MB; anything out of range is the default). See [Gateway → Pictures](./gateway.md#pictures-on-the-openai-routes). |
| `gateway.max_images` | `16` | Pictures per request on those routes (at most 100). |
| `gateway.mcp_ask_agent` | `true` | Offer the `ask_agent` tool on `/mcp`: an MCP host asks the agent and gets its answer after a full turn, the same turn `/v1/chat/completions` runs, behind the same `gateway.token`. `--no-mcp-ask-agent` / `--mcp-ask-agent` override it per run. See [MCP → ask_agent](./mcp.md#ask_agent-asking-pasclaws-agent). |
| `gateway.allowed_hosts` | `[]` | With no token, the domain names besides `localhost` the gateway answers to, and whose pages may call it: a reverse proxy's name, a LAN name. IP addresses need no entry, and a page under an IP address is accepted only from the same address and port. Unused when a token is set. |
| `prompt_cache.enabled` | `true` | Anthropic+OpenAI prompt caching. See [Providers](./providers.md). |
| `prompt_cache.ttl` | `"5m"` | Extended-TTL hint (Anthropic). Set `"1h"` for the long bucket. |
| `prompt_cache.warm` | `false` | Keep-alive for short TTLs: after four idle minutes the gateway sends one minimal request (same system block and tools, `max_tokens` 1) every four minutes until thirty minutes after the last real turn, so the cached prefix survives a pause. Each ping is a billed request; the count is in `/v1/stats` as `prompt_cache_warm_pings`. Gateway and serve only. |
| `prompt_suggestions.enabled` | `true` | When a turn ends, clients may ask [`/v1/suggest`](./gateway.md#v1suggest--the-next-prompt-guess) for a guess at the next message and show it grey in the empty composer (the web UI does; Tab takes it). Live. |
| `prompt_suggestions.context` | `"auto"` | What the guess sees: `recent` (the last reply and recent user messages, short), `session` (the chat's own request, which the prompt cache makes cheap) or `auto` (`session` right after a turn that read from the cache, under 5 minutes ago, under `max_session_tokens`, and never on the relay; else `recent`). Live. |
| `prompt_suggestions.history` | `10` | How many of the user's earlier messages `recent` includes (0..50). Live. |
| `prompt_suggestions.max_session_tokens` | `50000` | `auto` sends the whole chat only under this many tokens (estimated). Live. |
| `instructions` | `[]` | Extra project-rules sources appended after AGENTS.md: files and globs relative to the workspace (`"docs/style.md"`, `"rules/*.md"`) and `http(s)` URLs (fetched through the SSRF guard, cached 24 h under `<home>/cache/instructions`; the download stops at 128 KB however large the response, and one the server cuts short is not cached — the previous copy, if there is one, is served instead). Each body is capped like AGENTS.md (64 KB). Missing files are skipped. |
| `vector_search_enabled` | `true` | Hybrid FTS5+vector backend for `memory_search`. |
| `web_fetch_enabled` | `true` | Registers the `web_fetch` tool. On by default since PR #289 — onboarding asks (default Y). |
| `workflows_enabled` | `true` | The `/v1/workflows` routes and the web UI's Workflow tab. The agent's workflow tools are inert until a workflow is saved. See [Workflows](./workflows.md). |
| `workflows_auto_approve` | `false` | Save what the agent writes with `workflow_save` without asking. Off: in a chat you are asked there (the web UI's card, the TUI footer, the CLI prompt, the editor over ACP) and **Save** makes it the tool `wf_<id>` at once; with nobody to ask it waits under `workflows/.pending/` for the web UI's approvals list or `pasclaw workflow approve`. See [Workflows → Approval](./workflows.md#approval). |
| `vault_tools_enabled` | `true` | Registers `vault_search` / `vault_get`. On by default since PR #289 — onboarding asks (default Y). |
| `promptware_enabled` | `true` | Indirect-input prompt-injection scan. Onboarding asks (default Y). |
| `condense_reversible` | `false` | Stash original tool bytes under a `tool_output_get` handle when a condenser shrinks them. **Off by default since PR #289** — fresh deploys see raw tool output verbatim. Onboarding asks (default N). |
| `tool_output_cap` | `0` | Truncate tool outputs over this many bytes; model dereferences via `tool_output_get`. |
| `auto_router.enabled` | `false` | Cheap-tier routing for easy turns. See [Providers](./providers.md). |
| `fast_model` | *(resolved)* | Model for work that doesn't need the good one — currently search/data/report answer pages, on the **primary** provider. Empty resolves one: the auto-router's easy tier when that router is on (`easy_provider` **and** `easy_model` together, since the model is an override on that provider), else a known small model for the provider in use (Gemini → Flash Lite, Anthropic → Haiku, OpenAI → mini), else the main model unchanged. **Deep research never uses it** — that one plans, reads several sources and synthesises, which is what the main model is for. |
| `stats_collection_enabled` | `false` | Persist per-turn counters into each session JSON's `meta.stats` block. |
| `orient_task_aware` | `false` | Lexical task-vs-section scoring for `MEMORY.md` injection. Off on every profile; enable per-run with `pasclaw agent --orient` (`--no-orient` forces it back off) or persistently here. |
| `shell_backend` | `"local"` | `"local"` or `"docker"`. See [Security](./security.md). |
| `shell_backend_docker.image` | `"python:3.12-slim-bookworm"` | The image commands and `execute_code` scripts run in with the Docker backend (also `network`, `user`, `privileged`). Left out of a saved config while it is the default. Until 2026-12-24 the default was `debian:bookworm-slim`, and a config that names it keeps it. See [Security → Docker shell backend](./security.md#docker-shell-backend). |
| `plan_model` | *(main model)* | Model for work that is thinking rather than doing: `pasclaw plan` / `--mode plan`, and the context pruner. The counterpart to `fast_model` at the other end of the range. |
| `background_model` | *(fast_model, else main model)* | Model for work that is not the user's turn: fact distillation, history compaction, the heartbeat, the goals judge, and `pasclaw maintain --review`. Summarise-and-extract work a small model does as well as the flagship; the setups that run cheaply for months put most calls on a tier like this. A model name on the default provider, and applied only when the work runs there: a `--provider` override, or a request that picked another provider, keeps its own model. See [`pasclaw route report`](./commands.md#route). |
| `memory_core_budget_bytes` | `16384` | Per-file byte cap on the always-loaded memory tier (`SOUL.md`, `USER.md`, `MEMORY.md`, today's and yesterday's note). A file over the cap is cut at a line boundary with an "elided" note. `0` = no cap. See [Memory](./memory.md#tiers). |
| `maintenance.auto` | `true` | `pasclaw gateway` runs the [maintenance pass](./maintenance.md#when-it-runs) once a night on its own. `false` leaves it to `pasclaw maintain` and `@maintain` cron entries. |
| `maintenance.at` | `"03:00"` | Local time (`HH:MM`) of the nightly pass. A gateway that was off then runs it at its first chance after, never twice a day. |
| `maintenance.keep_superseded_days` | `30` | `pasclaw maintain` deletes superseded facts older than this. `0` keeps them forever. Expired facts are always deleted. |
| `maintenance.unused_skill_days` | `30` | A callable skill no session invoked in this window is listed as unused (never removed). |
| `maintenance.chat_images_days` | `1` | Each [maintenance pass](./maintenance.md#what-one-pass-does) removes a saved chat picture (`<PasClaw home>/chat-images/`) that no saved conversation names once it is this many days old. A picture any conversation names (live file, `.log.jsonl`, `.orig.json`, subagent) is never removed, however old. If a session file cannot be read or parsed, none is removed that run. Minimum `1`. |
| `maintenance.review` | `false` | Ask `background_model` for a short critique of the day in each maintenance pass. One provider call. |
| `maintenance.backup` | `false` | Run `pasclaw backup` at the end of each maintenance pass. |
| `sessions.cleanup_days` | `0` (off) | Each [maintenance pass](./maintenance.md) removes chats nobody has used in this many days, with their saved subagents, and logs each one. Never a pinned chat, a project's chat, a chat with a turn running, or one whose subagent is running, still waiting in the background, or ran in that window. Each chat is judged twice: from the session list, then again from its file just before it goes, while this process's lock on its turns is held, so a reply saved, a pin or a project set, or a subagent started after the list was read keeps it (`--dry-run` makes the same second check). Another process on the same workspace (a TUI, `pasclaw agent`, a second gateway) does not take that lock: a save it makes in the instant between that second read and the delete can still be lost, and if it still has the chat open its next save writes the chat again, without the subagents and the transcript log that went. `0` keeps every chat (saved subagents then live as long as their chat). Web UI and Studio: Settings → Scheduling → Old chats. |
| `backup.dir` | `$PASCLAW_HOME/backups` | Where `pasclaw backup` writes. Point it at a mount to get off-machine copies. |
| `backup.keep_daily` / `keep_weekly` / `keep_monthly` | `7` / `4` / `6` | Rotation: the newest archive of each of the last N days / ISO weeks / months that have one is kept. See [Backup](./backup.md). |
| `builtin_progressive_disclosure` | `true` | Withhold PasClaw's own long-tail tools (`db_*`, `workflow_*`, `spawn*`, `session_*`, `desktop`) behind `tool_search`, listed by name in the prompt. Tool schemas are most of every request; this keeps 18 of 36 visible. `desktop` is revealed as soon as a desktop connects. See [MCP → Built-in long tail](./mcp.md#built-in-long-tail). |
| `mcp_codemode_default` | `true` | Whether an MCP server's tools default to Code Mode: reachable from `execute_code` scripts via `tool <server>__<name>`, never sent as tool schemas. See [MCP](./mcp.md#code-mode). |
| `mcp_servers[].codemode` | *(mcp_codemode_default)* | Per-server override. `false` exposes that server's tools the classic way (deferred behind `tool_search`). Written to `config.json` only when it differs from `mcp_codemode_default`, so a server added by `pasclaw mcp add` / `mcp install` / onboarding keeps following that default. |
| `advisor.model` | `""` | The model the agent may consult for a second opinion through the `advisor` tool. Empty = no advisor and no tool. `--advisor` / `--no-advisor` override it for a run, `/advisor` for the rest of a session. See [Advisor](./advisor.md). |
| `advisor.provider` | `""` | The `providers[]` entry the advisor runs on (its key, base URL and prompt caching). Empty = `default_provider`. |
| `advisor.max_calls_per_turn` | `3` | Consultations allowed per user turn; the next is refused with a message saying so. Each subagent turn has its own. Written to `config.json` only when changed. |
| `advisor.max_context_chars` | `60000` | Transcript sent per call, in characters (about 15,000 tokens); the most recent part is kept, with a note saying what was cut. Written to `config.json` only when changed. |
| `mcp_oauth_client_metadata_url` | *(none)* | HTTPS URL of a Client ID Metadata Document you host for PasClaw (an https URL with a path, whose `redirect_uris` list `http://127.0.0.1/cb`: PasClaw listens on a free loopback port, and RFC 8252 has authorization servers accept any port on a loopback redirect). When an MCP server's authorization server advertises `client_id_metadata_document_supported`, `pasclaw mcp auth` uses this URL as its `client_id` instead of registering a client. Unset, PasClaw falls back to dynamic client registration, as before. See [MCP → Authorization](./mcp.md#authorization-oauth). |
| `background_jobs_max` | `6` | Cap on concurrently running background jobs per coordinator: `spawn_background` subagents and `shell_background` commands together. |
| `permissions` | `[]` | Ordered allow/deny/ask rules evaluated at every tool dispatch: `[{"tool":"shell_exec","effect":"ask"},{"tool":"shell_exec","resource":"git status*","effect":"allow"}]`. Last match wins; no match = the existing gates alone. A second list in `<home>/policies.json` is evaluated first and cannot be changed through the gateway. See [Security → Permissions](./security.md#permissions-ordered-rules). |
| `permissions_ask_timeout_sec` | `300` | How long an `ask` waits for a human (TUI key, CLI line, the web UI chat's card or `POST /v1/permissions/<id>`) before it counts as unanswered: refused, and an agent-saved workflow staged for later. |
| `permissions_ask_before` | `"important"` | When the agent must ask a person before it acts. `important`: what the `permissions` rules and the built-in consent questions ask about. `always`: every call to a tool that is not read-only, an `allow` rule included. `never`: nothing is asked (unattended use); a `deny`, the sandbox and a `policies.json` ask still hold. An ask nobody answers is a refusal at every level. Applied to the next tool call when saved through `PUT /v1/config` or Settings; written to `config.json` only when it is not `important`. See [Security → Ask-before level](./security.md#ask-before-level). |
| `worktree.enabled` | `true` | Register `worktree_create` / `worktree_list` / `worktree_remove` and accept `worktree: "<branch>"` on `spawn` / `spawn_background`. `false` takes all of it away — the tools, the argument and its schema property. See [Tools → Git worktrees](./tools.md#git-worktrees). |
| `worktree.directory` | `""` | Where new worktrees go. Empty: beside the repository in `<repo>-worktrees/<branch>`. |
| `cli.attach` | `"off"` | Whether `pasclaw agent` / `pasclaw tui` become a client of a running gateway instead of running their own loop. `auto`: when `$PASCLAW_HOME/run/gateway.json` names a live gateway, else local. `on`: always, and an error when none is running. `--attach` forces it for one run. See [Commands → `--attach`](./commands.md#--attach-the-terminal-as-a-gateway-client). |
| `execute_code.default_lang` | `"auto"` | The language an `execute_code` script with no `lang` runs as: `auto` (Python when a working Python is found -- python3, python or `py -3` on this host, python3 in a non-local shell backend -- else PowerShell on Windows, bash elsewhere and under a non-local shell backend; a plainly-bash or PowerShell script with no `lang` still runs as that shell; **with the local backend and `sandbox.restrict_to_workspace` on, always the shell**, and python, node, php and pascal scripts then ask the operator first, whether chosen here or by `lang`: see [what the shell rules read](./security.md#what-the-shell-rules-read)), `python`, `bash`, `powershell`, `node`, `php` or `pascal` (instantfpc; it needs fpc). An explicit `lang` wins. A default whose interpreter is not installed falls back to `auto`, says so on the first result and WARNs in `pasclaw doctor`. Applies live through `PUT /v1/config` (the next turn's tool description says it); any other word is a 400 there, and loads as `auto` from a hand-edited file. Settings › Tools & sandbox in the web UI, Settings › Tools & safety › Code in Studio. See [execute_code's language](./tools.md#the-language-lang-execute_codedefault_lang). |
| `shell_timeout_sec` | `600` | Wall-clock bound on every `shell_exec` / `execute_code` / shell-skill command, local or Docker. On expiry the command **and everything it started** are killed (the whole process tree, not just the `/bin/sh` wrapper) and the tool reports `exit=124` with a "timed out" note. It bounds those three tool paths only — an app build or a benchmark run shelling out through the same primitive is not capped by it. `shell_exec`'s `timeout_sec` argument overrides it per call. `0` = no bound (the pre-0.1.6 behaviour, where a hung command hung the turn). |
| `verification.scenarios` | `""` | Directory of held-out checks (`*.sh`, `*.py`, or executables; sorted by name, hidden and `README*` skipped) that PasClaw runs with the workspace as cwd **after the model's final answer**. Exit 0 = satisfied. Each runs under `shell_timeout_sec`; one that hangs is killed and fails with exit 124. Failures are fed back as one more user turn and the loop runs again; the checks' output goes through the promptware scan and is labelled as the check's. A directory that is missing, empty, or holds nothing but `README*` and hidden files is a **failure** ("no scenarios to run"), not a pass, and is not fed back. Relative paths live under `$PASCLAW_HOME`. Keep it outside the workspace so the agent cannot read or edit it. `pasclaw agent --scenarios <dir>` overrides. See [`bench/ragbench/VERIFY.md`](../bench/ragbench/VERIFY.md). |
| `decisions.channel` | `""` | A configured channel (by `name`, from `channels`) a new decision for the operator is posted to, so an agent team's question reaches a phone. See [teams](./teams.md#needs-you-one-queue-for-your-calls). |
| `decisions.answer_from` | `[]` | Sender identities (`"telegram:12345"`, `"slack:U123"`) whose `D12 <answer>` reply in a chat with a PasClaw bot answers a decision. Empty = no chat may answer; `allow_senders` is not used for this, since an empty one admits anyone. |
| `teams.claim_lease_minutes` | `120` | How long an agent's claim on an active task lasts without the agent touching the task. The team tick hands back (to `todo`, or to the pool if it was claimed from there) a task whose lease ran out while its holder runs no turn, and tells the lead. See [teams](./teams.md). |
| `verification.max_rounds` | `2` | Verification rounds per turn. The last round's result is returned either way: `/v1/chat` adds a `verification` object (`ok`, `rounds`, `passed`, `failed`, `summary`); `/v1/chat/completions` and `/v1/responses` add it to a non-streaming reply and, when the checks failed, end the answer text with a NOT-verified notice; the CLI prints the summary line in green or red. |
| `backup.include_secrets` | `true` | Put the real `config.json` in the archive so a restore brings every connected API back. The archive is then a credential. `false` (or `pasclaw backup --redact`) writes `config.redacted.json` with every secret masked instead. |
| `prune.enabled` | `false` | LLM-guided context pruning — delete what no longer matters, keeping survivors verbatim. See [Sessions](./sessions.md#pruning). Costs a strong-model call, hence opt-in. |
| `prune.threshold_tokens` | `60000` | Prune only above this estimate. |
| `prune.protect_tail_tokens` | `20000` | Newest history never offered to the pruner. |
| `prune.min_candidate_tokens` | `400` | Smaller runs are not worth a decision. |
| `prune.preview_chars` | `400` | Head and tail characters shown per candidate. |
| `prune.min_iterations` | `8` | Loop iterations between passes — the "not every turn" gate. |
| `compaction.enabled` | `true` | Conversation-history compaction. See [Sessions](./sessions.md#compaction). |
| `compaction.threshold_tokens` | `0` | Trigger compaction when history + system prompt estimate above this. `0`: from the model's context window — the window less a fifth (at least 16K, at most half), so 200K → 160K, 128K → 102.4K, 1M → 800K, 32K → 16K — or `80000` when no window is known. See [Sessions](./sessions.md#compaction). |
| `compaction.retain_budget_tokens` | `20000` | Recent history kept verbatim, by token budget; at most half the threshold. |
| `compaction.recent_turns` | `8` | Floor: never keep fewer than this many recent messages. |
| `compaction.summary_budget` | `800` | Token budget the summariser is told to stay under. |
| `context_window` | `0` | The model's context window in tokens. Compaction's threshold follows it (unless `compaction.threshold_tokens` is set), and the context breakdown (`/v1/context`, the web UI's Context panel) draws against it. `0` = not stated: the window the provider's model list gives (Gemini, OpenRouter, Groq, Mistral, vLLM and Anthropic lists say it; the list is cached when onboarding, the model picker or `pasclaw model refresh` fetches it, and the gateway fetches it again, once, when the cached one predates windows or the model), else what an overflow refusal stated, else none. |
| `allow_senders` | `[]` | Identity allowlist for inbound channel messages. See [Channels](./channels.md). |
| `decision_models` | none | Decision model backends (`google`, `systemone`), which decision point uses which (`points`), and `require_bench` (default `true`: a backend is used at a point only after a recorded bench showed it beats what the point does without it). Not the operator `decisions` block above. See [Decision models](./decision-models.md). |

## Sandbox

See [Security and sandbox](./security.md) for the full key set. With the local backend these are guard rails, not a sandbox: `restrict_to_workspace` holds the file tools and shell commands to the workspace, makes `execute_code` write shell by default, and has scripts in Python, node, PHP or Pascal (and shell commands that start an interpreter) ask first, because the shell rules do not read them; `shell_backend: docker` is the boundary ([what the shell rules read](./security.md#what-the-shell-rules-read)). Quick example:

```json
"sandbox": {
  "restrict_to_workspace":        true,
  "allow_read_outside_workspace": false,
  "workspace":                    "/home/me/my-project",
  "allow_read_paths":             ["^/usr/(include|share)/.*"],
  "allow_write_paths":            ["^/tmp/agent/.*"],
  "custom_shell_deny":            ["scp ", "rsync "],
  "shell_deny_enabled":           true,
  "block_private_networks":       true
}
```

## OpenTelemetry diagnostics

```json
"diagnostics": {
  "otel": {
    "enabled":     false,
    "endpoint":    "http://localhost:4318",
    "protocol":    "http/json",
    "serviceName": "pasclaw",
    "sampleRate":  1.0,
    "headers":     { "Authorization": "Bearer ..." },
    "traces":      true,
    "metrics":     false,
    "logs":        false
  }
}
```

Off by default. `OTEL_EXPORTER_OTLP_ENDPOINT` env var flips `enabled` to `true` on its own (standard OTel SDK contract). See [Observability](./observability.md) for the span shape.

## Heartbeat (proactive periodic wake-up)

```json
"heartbeat": { "enabled": true, "interval_mins": 30, "channel": "ops" }
```

`pasclaw heartbeat` reads `$PASCLAW_HOME/workspace/heartbeat.md` every `interval_mins` minutes, runs the agent loop on the body, and optionally posts the reply to a named channel.

## Computer use (the real screen)

```json
"computer_use": { "enabled": false, "control": false, "quiet_ms": 3000, "takeover_px": 16, "max_image_edge": 1568, "keep_images": 2, "attach_images": true }
```

Off by default. `enabled` alone is read-only (`screen_capture`, `screen_windows`, `screen_read`, `screen_wait`); `control` adds the tools that move the pointer, click, type and press keys, one at a time or several in one `screen_do`. `takeover_px` is how far you must move the pointer for the agent to pause; `keep_images` how many screenshots stay in the conversation. Each action still asks you first, and a short list of things is refused whatever is set here. Read [Computer use](./computer-use.md), the risks especially, before turning it on.

## Subagents

```json
"subagents": [
  { "name": "researcher",
    "description": "Web search + summary specialist",
    "system_prompt": "You search the web and produce a 3-bullet summary...",
    "tools": ["web_search", "web_fetch"],
    "max_iterations": 4 },
  { "name": "coder",
    "description": "Code editor",
    "system_prompt": "You edit code precisely using hashline patches...",
    "tools": ["fs_read", "fs_write", "fs_grep", "fs_edit_hashline"] }
]
```

Each entry registers a `spawn(agent="<name>", prompt="...")` tool the parent agent can call. Optional `model` overrides the parent's default for that subagent.

| Key | Default | Effect |
|---|---|---|
| `mode` | *(none)* | `build`, `plan`, `improve` or `space`: the [mode](./commands.md#agent-modes-build--plan--improve--space) this agent always runs in. A spawn call may ask for a stricter one, never a looser one. Without it the call's `mode` decides (default `build`). |
| `report` | `true` | Append the closing report instruction (Done / Verified / Not done / Files) to the agent's system prompt. `false` for an agent whose prompt has its own ending. |
| `persona` | *(none)* | `"<team>/<member>"`, a member of a [team template](./teams.md#personas-for-subagents): this agent starts as that member (its role text leads the system prompt, its model tier applies) unless the call names another `persona`. See [Tools → `persona`](./tools.md#persona-start-as-a-team-member). |

See [Tools → Subagent tools](./tools.md#subagent-tools) for the brief, the report, `mode`, `context`, follow-ups, `persona` and how subagent conversations are saved.

## Environment variables

### Core

| Variable | Purpose |
|----------|---------|
| `PASCLAW_HOME` | PasClaw home directory. |
| `PASCLAW_CONFIG` | Config-file path. |
| `PASCLAW_VERSION` | Compile-time FPC version override used by the Makefile. |
| `PASCLAW_GATEWAY_TOKEN` | Inbound bearer token for the HTTP gateway. Overrides `gateway.token` in config.json when set. Empty = no token (localhost only, browsers from other sites refused). Env value never persists into `config.json` (any later `SaveConfig` writes only the in-config value). |
| `OPENCLAW_GATEWAY_TOKEN` | Alias of `PASCLAW_GATEWAY_TOKEN` for openclaw-compat (operator porting an existing openclaw `.env` doesn't have to rename). `PASCLAW_` wins when both are set. |
| `NO_COLOR` | Disables ANSI color output. Equivalent to `--no-color`. |

### Web search

| Variable | Provider |
|---|---|
| `PASCLAW_BRAVE_API_KEY` | Brave Search. |
| `PASCLAW_TAVILY_API_KEY` | Tavily. |
| `PASCLAW_SEARXNG_API_KEY` | SearXNG (only for protected instances). |
| `PASCLAW_PERPLEXITY_API_KEY` | Perplexity Sonar. |
| `PASCLAW_GEMINI_API_KEY` / `PASCLAW_GOOGLE_API_KEY` | Gemini `google_search` grounding. |

Env values win over `web_search.api_key` so secrets stay out of `config.json`.

### Reading aloud (`tts`)

```json
"tts": { "engine": "", "voice": "Wise_Woman", "replicate_api_key": "${REPLICATE_API_TOKEN}" }
```

| Key | Meaning |
|---|---|
| `engine` | Empty: automatic, the Darian voice built into PasClaw (local, any operating system, nothing sent anywhere; on a build without it: a Wyoming server, a downloaded voice, Windows voices, then Gemini, OpenAI, a Replicate key). Every other engine speaks only when chosen: `replicate`, `gemini`, `openai`, `sherpa`, `wyoming`, `windows`, `darian`, `beeps`, or `off`. |
| `windows_voice` | For the `windows` engine: an installed voice's name. Empty uses the first one Windows lists. |
| `voice` | A MiniMax voice id. Empty uses `Wise_Woman`. |
| `replicate_api_key` | The Replicate API key. Empty falls back to `REPLICATE_API_TOKEN` in the gateway's environment. Masked in `GET /v1/config`. |
| `replicate_base_url` | Only for a proxy. Empty uses `REPLICATE_API_BASE`, else `https://api.replicate.com`. |

### Dictation (`stt`)

```json
"stt": { "engine": "", "model": "base.en", "language": "" }
```

| Key | Meaning |
|---|---|
| `engine` | Empty: automatic (Whisper on this machine when its model is downloaded, else Replicate with a key, else off). `whisper`, `replicate`, or `off`. |
| `model` | The local Whisper model: `tiny.en`, `base.en`, `small.en`, `tiny`, `base`, `small`. Empty uses `base.en`, or whichever one is downloaded. |
| `language` | For a multilingual model: `en`, `de`, `es`, ... Empty is English. |

Replicate's speech to text uses `tts.replicate_api_key` (or `REPLICATE_API_TOKEN`). See [Gateway → Dictation](gateway.md#dictation).

The speak buttons in the web UI, the desktops and Studio all use this through `POST /v1/tts`. See [Gateway → Reading aloud](gateway.md#reading-aloud).

### Channels

| Variable | Purpose |
|---|---|
| `PASCLAW_TELEGRAM_TOKEN` | Telegram bot token (long-poll). |
| `PASCLAW_LINE_TOKEN` / `PASCLAW_LINE_SECRET` | LINE Messaging API; secret verifies `X-Line-Signature`. |
| `PASCLAW_WHATSAPP_TOKEN` / `PASCLAW_WHATSAPP_PHONE_ID` | WhatsApp Cloud API. |
| `PASCLAW_WHATSAPP_VERIFY_TOKEN` / `PASCLAW_WHATSAPP_APP_SECRET` | Webhook subscribe + `X-Hub-Signature-256` validation. |
| `PASCLAW_MATRIX_HOMESERVER` / `PASCLAW_MATRIX_TOKEN` | Matrix homeserver URL + access token. |
| `PASCLAW_IRC_SERVER` / `PASCLAW_IRC_PORT` / `PASCLAW_IRC_NICK` / `PASCLAW_IRC_CHANNEL` / `PASCLAW_IRC_PASSWORD` | IRC bot. |

### TLS

| Variable | Purpose |
|---|---|
| `PASCLAW_TLS` | Linux (FPC builds): the TLS backends to try and their order, comma-separated: `openssl3` (the system's OpenSSL 3/4, through TaurusTLS), `openssl10` (an OpenSSL 1.0.2 pair, through Indy's handler), `curl` (the system's libcurl). Default `openssl3,openssl10,curl`. Chosen once, at the first HTTPS request; `pasclaw doctor` shows the result. |
| `PASCLAW_OPENSSL_DIR` | Where the OpenSSL 1.0.2 libraries are (default: the binary's own directory). The `openssl10` backend on Linux; Indy's only one on Windows and macOS. |
| `PASCLAW_CA_FILE` / `SSL_CERT_FILE` | A PEM file of CA certificates to trust instead of the system store (openssl3 and curl on Linux; FreePascalOS). `PASCLAW_CA_FILE` wins when both are set. |
| `PASCLAW_TLS_INSECURE` | `1` turns certificate and host-name checks off (openssl3 and curl on Linux; FreePascalOS). Diagnosis only. |
| `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` | Proxy for outbound requests (lowercase forms too). Loopback never goes through it; `NO_PROXY` takes `*`, hosts and domain suffixes. |

See [Security › TLS](./security.md#tls) for what each backend checks.

### OpenTelemetry (standard SDK contract)

| Variable | Purpose |
|---|---|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Collector URL. Setting this alone enables OTel. |
| `OTEL_EXPORTER_OTLP_HEADERS` | `"k1=v1,k2=v2"` — auth headers for hosted backends. |

## See also

- [Sessions](./sessions.md) for `workspace/sessions/<id>.json` shape.
- [Providers](./providers.md) for `providers[]` entries.
- [Security and sandbox](./security.md) for the `sandbox.*` keys in depth.
