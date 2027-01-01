# Commands

Top-level commands are dispatched by `src/cmd/PasClaw.Cmd.Root.pas`. Run `pasclaw --help` for the live listing; this page is the authoritative reference.

## Global flags

| Flag | Effect |
|---|---|
| `--no-color` (or `NO_COLOR=1`) | Disable ANSI colour output. |
| `--quiet` / `-q` | Suppress the banner, agent-loop decorations, and clamp the logger to `error`. Designed for Replicate / Lambda / curl pipelines that want only the model's reply on stdout. See [Getting started](./getting-started.md#first-chat). |
| `-h` / `--help` | Print help. After a command (`pasclaw gateway --help`) it prints that command's usage and runs nothing. |

## Command list

| Command | Purpose |
|---------|---------|
| [`config`](#config) | View or reset the JSON configuration. |
| [`onboard`](#onboard) | Initialise `$PASCLAW_HOME`, workspace folders, and provider settings. |
| [`agent`](#agent) | Chat with the assistant (interactive or one-shot). |
| [`acp`](#acp) | Run as an Agent Client Protocol agent over stdio, for Zed, JetBrains and other editors. |
| [`tui`](#tui) | Chat in the full-screen TUI. |
| [`auth`](#auth) | Store, clear, or inspect provider API keys. |
| [`gateway`](#gateway) | Start the HTTP gateway, embedded web UI, cron, and optional channels. |
| [`serve`](#serve) | Start a focused OpenAI-compatible API server. |
| [`status`](#status) | Show provider, model, gateway, MCP, cron, and skill status. |
| [`cron`](#cron) | Manage scheduled tasks. |
| [`mcp`](#mcp) | Manage MCP server entries. |
| [`migrate`](#migrate) | Run data migrations for older versions. |
| [`skills`](#skills) | List, install, search, or remove skills. |
| [`vault`](#vault) | Search / fetch / install pasclaw.dev Code Vault entries. |
| [`model`](#model) | Show, set, add, or refresh model entries. |
| [`post`](#post) | Send a one-shot message to a channel. |
| [`membench`](#membench) | Benchmark the memory log subsystem. |
| [`memory`](#memory) | Provision the hybrid `memory_search` runtime. |
| [`kb`](#kb) | Manage the knowledgebase (RAG corpus). |
| [`learn`](#learn) | Mine sessions for recurring tool failures. |
| [`export`](#export) | Render PasClaw state into agent-runtime rules files. |
| [`init`](#init) | Scan cwd + ask the model for a starter `AGENTS.md` (one-shot, no tool loop). |
| [`runbook`](#runbook) | Tool-driven variant of `init`: agent loop probes the repo via `execute_code`. |
| [`build`](#build) | One-shot multi-iteration agent run with `workspace.zip` handshake. For cog / CI / ephemeral GPU runners. |
| [`session`](#session) | List, show, delete, export saved sessions. |
| [`resume`](#resume) | Alias: `agent --session <id>`. |
| [`steer`](#steer) | Push a mid-loop follow-up into a running agent. |
| [`heartbeat`](#heartbeat) | Run the periodic wake-up daemon. |
| [`maintain`](#maintain) | The nightly pass: sweep facts, size the always-loaded memory, audit skills, review the day, back up. |
| [`backup`](#backup) | Zip the workspace, a redacted config and restore notes; rotate old archives. |
| [`restore`](#restore) | Put a backup's workspace back under `$PASCLAW_HOME`. |
| [`route`](#route) | Report which models the last N days of sessions ran on. |
| [`workflow`](#workflow) | List saved workflows; read, approve or reject the ones the agent saved. |
| [`bridge`](#bridge) | Carry the DOS client's model calls from a serial line (or a TCP port) to the gateway. |
| [`update`](#update) | Check or self-update from GitHub releases. |
| [`version`](#version) | Show version and build info. |

---

## config

```sh
pasclaw config                   # print the current JSON
pasclaw config path              # print the resolved config path
pasclaw config reset             # write a default config
```

See [Configuration](./configuration.md) for the full schema.

## onboard

```sh
pasclaw onboard
```

Interactive setup wizard. Idempotent: re-running preserves any keys you've set out of band.

## agent

```sh
pasclaw agent                                               # interactive
pasclaw agent -m "hello"                                    # one-shot
pasclaw agent --model claude-opus-4-7 --provider anthropic -m "..."
pasclaw agent --system "Be concise" --thinking medium \
              --max-tokens 2048 --max-iterations 25
pasclaw agent --no-tools --no-mcp --no-hashline
pasclaw agent --session 20260601T093015-1a2b3c4d            # resume by id
pasclaw agent --session 20260601T093015-1a2b3c4d -m "..."   # one turn on that session, saved to it
pasclaw agent --scenarios ./scenarios -m "..."              # held-out checks judge "done"
pasclaw agent --quiet -m "..."                              # machine-readable
pasclaw agent --backend docker -m "..."                     # per-run override
pasclaw agent --plan -m "review the gateway auth flow"      # read-only Plan mode
pasclaw agent --mode build -m "..."                         # full-access (default)
pasclaw agent --advisor anthropic:claude-opus-4-7 -m "..."  # a second model the agent may consult
pasclaw agent --no-advisor -m "..."                         # no advisor, whatever config says
pasclaw agent --attach                                      # client of the running gateway
pasclaw agent --attach --session <id> -m "..."              # one turn on a gateway session
```

At a terminal the prompt is a line editor: **Left/Right**, **Home/End** (Ctrl-A / Ctrl-E), **Backspace/Delete**, **Ctrl-U** / **Ctrl-K** (delete to the start / end), **Ctrl-W** (the word before the cursor), **Up/Down** through what you typed before (Down past the newest puts back what you were typing), **Enter** sends, **Ctrl-D** on an empty line quits, **Ctrl-C** does what it always did. The input history is `$PASCLAW_HOME/input_history` — the last 500 lines, shared with `pasclaw tui`. With stdin a pipe or a file, lines are read as they are and no history is kept.

After a turn answers, the next prompt shows a dim guess at what you will type, as the web UI's composer does: **Tab**, or **Right** at the end of the empty line, takes it; **Enter** on the empty line sends nothing and keeps the guess for the next prompt; typing replaces it. In the local REPL (and `pasclaw tui` line mode) it is one short call to the chat's own provider with the `recent` context only (the last reply and your last messages, `prompt_suggestions.history` of them), thinking off, at most 60 tokens, no tools, nothing saved. Attached (`--attach`), it is `POST /v1/suggest` on the gateway session, and whether you took it goes back as `/v1/suggest/feedback`. The prompt waits for it at most 8 seconds, and not at all once you press a key; a guess that comes later is dropped. None is asked for when `prompt_suggestions.enabled` is off, the provider is the relay, the call fails, or stdin is not a terminal. `--attach` now reads its prompt with the same line editor, so it has the Up/Down history too.

Persists conversation history to `$PASCLAW_HOME/workspace/sessions/<id>.json` after every turn by default. Interactive slash commands: `/help`, `/status`, `/new`, `/reset`, `/compact`, `/think`, `/tools`, `/mode [plan|build]`, `/steer <msg>`, `/advisor [off|on|[provider:]model]`, `/quit`, plus every installed prompt skill as `/<name> <args>` (see [Skills → Arguments and slash commands](./skills.md#arguments-and-slash-commands)). See [Sessions](./sessions.md).

### `--attach`: the terminal as a gateway client

When a gateway is already running (serving the web UI, the desktop, a channel), a second loop in another process means two writers on one session store. `--attach` makes this terminal a client of it instead: nothing runs locally, each line is one turn through `/v1/chat/completions` with `X-PasClaw-Session` and `session_context`, so the gateway holds the transcript and the turn lock, and the reply streams back with one-line tool traces. `/sessions`, `/new`, `/resume <id>`, `/delete <id>` go through `/v1/sessions`; `/quit` leaves. With `-m` it sends one turn and exits.

The gateway is found through `$PASCLAW_HOME/run/gateway.json`, which `pasclaw gateway` / `pasclaw serve` write on start and remove on stop (a file naming a dead pid is ignored). `--attach` with no running gateway is an error.

**Flags on an attached turn.** The turn runs on the gateway, so a flag only means something if the request can carry it. These are sent with every turn: `--plan` / `--build` / `--mode` (as `mode` — without it the gateway would run build mode), `--model`, `--system` (composed into the gateway's prompt, as it is locally), `--max-tokens`, `--no-tools`. These cannot be sent and are **refused** rather than silently dropped: `--provider`, `--thinking`, `--max-iterations`, `--no-mcp`, `--no-hashline`, `--no-plan`, `--orient` / `--no-orient`, `--goal-objective` / `--goal-max-iters`, `--backend`, `--profile`, `--advisor` / `--no-advisor` (on `tui`: `--provider`, `--no-mcp`, `--no-hashline`, `--backend`, `--profile`, `--advisor` / `--no-advisor`). Display flags (`-q`, `--verbose`, `--brief`, `--theme`) stay local.

`cli.attach` in config makes it the default: `auto` attaches when a gateway is up and runs locally otherwise, `on` always attaches, `off` (default) never. The bearer token comes from this config's `gateway.token`; a mismatch with the running gateway is warned about up front. The same flag exists on `pasclaw tui`, where v1 is this line client on both builds.

### `--advisor` and `/advisor`: a second model to consult

`--advisor <model>` or `--advisor <provider>:<model>` gives the agent the `advisor` tool for this run: it sends a second model a condensed transcript of the conversation and a question, and gets advice back as the tool result. A bare model runs on `advisor.provider` from config (else the default provider); the part before the first `:` counts as a provider only when it names a configured one, so `llama3:8b` stays a model id. `--no-advisor` turns it off whatever config says. The same two flags work on `tui`, `gateway`, `serve` and `acp`.

In the REPL (and the TUI), `/advisor` shows the status, `/advisor <[provider:]model>` switches the advisor for the rest of the run, `/advisor off` turns it off, and `/advisor on` goes back to config and `--advisor`. The change applies to the next request. See [Advisor](./advisor.md).

### Agent modes (build / plan / improve / space)

Operator-facing modes over the same tool surface:

- **`build`** (default) — full tool access; every registered tool dispatches normally. Historical behaviour.
- **`plan`** — read-only. Tools categorised as mutating (`fs_write`, `fs_edit_hashline`, `shell_exec`, `execute_code`, `delphi_build`, `send_message`, `web_fetch`, `memory_fetch`, `skills_manage`, `kb_upload`, …) are refused at the dispatch layer with a `refused: tool "X" needs build mode` message; read-only tools (`fs_read`, `fs_list`, `fs_grep`, `memory_search`, `kb_search`, `web_search`, `vault_search`, `vault_get`, `session_search`, `skills_list`, `skills_view`, …) work normally. Note: `web_fetch` and `memory_fetch` are mutating because their `save_to` path writes to the workspace; for a pure URL read, use the search tools or switch to Build. The model is also told it is in plan mode in the system prompt so it produces analysis rather than attempting refused tools.
- **`improve`** — build's tool access with a method imposed by the system prompt: benchmark first, profile, change one thing, re-run the same measurement, report before → after. Aliases: `research`, `auto`, `optimise`.
- **SPACE** (`space`) — an acronym: **S**earch, **P**lan, **A**ssert, **C**ode, **E**valuate ([design](./space-mode-plan.md)). It is written in capitals wherever it is shown (the web UI and Studio mode button, the TUI badge, the ACP mode list, tool descriptions); the value in `--mode`, `/mode`, config and the request body stays `space`, and `SPACE` or `Space` are read the same. Build's tool access plus one dispatch rule: mutating tools are **refused until `plan_write` has been called** (or `workspace/PLAN.md` already exists — the resume case). The prompt then demands each check be written first and shown failing before the code that turns it green, and an evaluate pass that re-runs the same check and states what it did *not* cover. Aliases: `tdd`, `spec`. Where **improve** optimises existing behaviour against a measurement taken first, **SPACE** builds new behaviour against an assertion written before the code exists.

A subagent can be started in any of these: `spawn` and `spawn_background` take a `mode`, and a `subagents[]` entry can pin one. A child never gets more than the turn that starts it, so a plan-mode turn (or a SPACE turn before its plan) can start only plan-mode children. In plan and SPACE mode `spawn`, `spawn_background` and `spawn_send` are the mutating tools that still run, for that reason: the gate goes down with the child. See [Tools → `mode`](./tools.md#mode).

Mode plumbing per surface:

| Surface | How to switch |
|---|---|
| CLI | `--mode plan\|build\|improve\|space`, or the short forms `--plan` / `--build`. In the interactive REPL: `/mode <name>`, or bare `/mode` to show the current value. |
| TUI | **Ctrl-B** cycles Plan ↔ Build (works in either pane). Tab still swaps focus between the session list and chat. A `[plan]` / `[build]` badge in the header bar shows the current value. Slash commands also work: `/mode`, `/mode plan`, `/mode build`. |
| Web UI | The **🛠 build / 📋 plan** toggle in the top nav; per-tab, persisted in `localStorage`. |
| `/v1/chat`, `/v1/chat/completions`, `/v1/responses` | Optional `"mode"` field in the JSON request body (`"plan"`, `"build"`, `"improve"`, `"space"`). Absent / unknown values default to `build` so existing OpenAI-compatible clients keep working unchanged. |

## tui

```sh
pasclaw tui
pasclaw tui --session 20260601T093015-1a2b3c4d
pasclaw tui --provider openai --model gpt-4o-mini
pasclaw tui --theme matrix
pasclaw tui --advisor gemini:gemini-3-pro    # or --no-advisor; /advisor in the chat
```

Full-screen terminal UI. **Delphi build**: positioned two-pane (`MVCFramework.Console`-backed) — session list on the left, chat history + input on the right. **Tab** swaps focus; in the session pane **Up/Down** navigates, **Enter** loads, **N** new session, **D** then **Y** deletes, **R** refreshes. Background-thread turn runs (UI keeps redrawing). `/theme`, `/model`, `/stats` modals. **FPC build** stays on the original line-based ANSI renderer (no session list pane yet).

The FPC build's line-mode REPL reads its prompt with the same line editor and input history as `pasclaw agent` (see [agent](#agent)).

While a turn waits on a subagent (a `spawn` call), the footer says so and **Ctrl-G** sends it to the background; in the FPC build the REPL prints the hint once and takes `/bg`, typed while the turn runs. The turn carries on without it, and when the job is done and no turn is running the TUI carries on the chat with its result. With `--attach` the turn runs on the gateway, so use the web UI, the desktop, Studio or `POST /v1/background/detach` there. See [Tools → spawn](./tools.md#spawnagent-prompt-synchronous).

## auth

```sh
pasclaw auth status
pasclaw auth login anthropic
pasclaw auth logout anthropic
```

The fallback provider chain is set by editing the `fallbacks` array in `config.json` directly (`"fallbacks": ["openai", "gemini"]`).

Prompts for an API key and stores it in the matching provider entry. See [Providers](./providers.md).

## gateway

```sh
pasclaw gateway
pasclaw gateway --addr 0.0.0.0 --port 8088
pasclaw gateway --telegram --token <BOT_TOKEN>
pasclaw gateway --line                              # also $PASCLAW_LINE_TOKEN + $PASCLAW_LINE_SECRET
pasclaw gateway --whatsapp                          # also $PASCLAW_WHATSAPP_{TOKEN,PHONE_ID,VERIFY_TOKEN,APP_SECRET}
pasclaw gateway --matrix                            # also $PASCLAW_MATRIX_HOMESERVER + $PASCLAW_MATRIX_TOKEN
pasclaw gateway --irc                               # also $PASCLAW_IRC_{SERVER,NICK,CHANNEL}
pasclaw gateway --email                             # SMTP send + IMAP poll
pasclaw gateway --mcp-port 9090                     # spawn a second MCP-only listener
pasclaw gateway --no-mcp-ask-agent                  # take ask_agent off /mcp (on by default; see mcp.md)
pasclaw gateway --advisor anthropic:claude-opus-4-7  # every chat may consult a second model
pasclaw gateway --no-advisor                        # none, whatever config says
pasclaw gateway --max-iter 40                       # step limit per turn; wins over max_iterations in config
pasclaw gateway --no-tools --no-mcp --no-hashline
```

Discord and Slack are currently outbound-only via `pasclaw post discord <url> "..."` / `pasclaw post slack <url> "..."` and the `send_message` model-facing tool — no `--discord` / `--slack` flag on the gateway yet.

Starts the full surface: HTTP server, embedded web UI, OpenAI-compatible endpoints, cron, optional chat-channel bots. See [Gateway and OpenAI-compatible API](./gateway.md) for the route table and [Channels](./channels.md) for channel wiring.

## serve

```sh
pasclaw serve
pasclaw serve --addr 0.0.0.0 --port 8088
pasclaw serve --debug
pasclaw serve --max-iter 40                         # step limit per turn; wins over max_iterations in config
pasclaw serve --advisor gemini:gemini-3-pro         # or --no-advisor, as on gateway
pasclaw serve --no-tools --no-mcp --no-hashline
```

Focused wrapper around the same `TGatewayServer` for OpenAI-compatible clients. Prints copy-pasteable client config on startup.

## status

```sh
pasclaw status
```

Prints provider + model + gateway + MCP + cron + skill counts, whether a gateway is running right now (from `$PASCLAW_HOME/run/gateway.json`: URL, pid, start time; a stale file from a dead pid is named as such) and the `cli.attach` setting. Read-only.

## cron

```sh
pasclaw cron list
pasclaw cron add daily-summary "0 9 * * *" summarize "workspace/memory"
pasclaw cron add ping-discord "*/15 * * * *" healthcheck "--channel discord:..."
pasclaw cron disable daily-summary
pasclaw cron enable  daily-summary
pasclaw cron remove  daily-summary
```

See [Cron](./cron.md).

## workspace

```sh
pasclaw workspace list
pasclaw workspace new "Home"      # creates workspace2
pasclaw workspace use workspace2
```

A workspace is an isolated agent world -- its own memory, sessions, skills and
projects. The original `workspace/` directory is #1; new ones are siblings
(`workspace2`, `workspace3`, ...). `$PASCLAW_WORKSPACE` overrides the active
one for a single process without touching config.json. `list`, `new` and
`use` are also in the web UI (the header's workspace menu, Settings ›
Workspaces) and Studio (Settings › Workspace); `bind` is command-line only.

See [Desktop](./desktop.md#workspaces).

## project

```sh
pasclaw project list
pasclaw project new "Spam Filter"
pasclaw project show spam-filter
pasclaw project rm  spam-filter
pasclaw project seed                    # install the system suite (7 apps)
pasclaw project export notes > notes.json
pasclaw project import notes.json
```

Projects hold the apps PasClaw builds for you plus the tasks and jobs it works
through; the desktop clients show the same board. `export` writes a blueprint
(the software, never the data or secrets) to stdout.

See [Desktop](./desktop.md).

## acp

```sh
pasclaw acp                          # an editor starts this; it speaks ACP on stdin/stdout
pasclaw acp --model claude-opus-4-7 --mode plan
```

Takes the `agent` flags (`--model`, `--provider`, `--mode`, `--max-iterations` (default 50 here, or `max_iterations` from config when that is set), `--system`, `--no-mcp`, `--profile`, `--backend`, `--advisor` / `--no-advisor`). See [Editors: the Agent Client Protocol](./acp.md).

## mcp

```sh
pasclaw mcp list
pasclaw mcp add filesystem npx -y @modelcontextprotocol/server-filesystem /tmp
pasclaw mcp add remote https://example.com/mcp
pasclaw mcp show filesystem
pasclaw mcp test filesystem
pasclaw mcp remove filesystem
pasclaw mcp edit

pasclaw mcp catalog                  # curated public MCP servers
pasclaw mcp search <query>           # search the pasclaw.dev hub
pasclaw mcp install <slug>           # install from hub or bundled catalog
```

See [MCP servers](./mcp.md).

## migrate

```sh
pasclaw migrate
```

Re-runs schema upgrades for the memory and session stores. Safe to run any time; idempotent.

## skills

```sh
pasclaw skills list
pasclaw skills install owner/repo                         # GitHub repo root
pasclaw skills install owner/repo/path/to/skill           # GitHub subdirectory
pasclaw skills install owner/repo/path/to/skill@v1.2.3    # GitHub at pinned ref
pasclaw skills install clawhub:code-review                # ClawHub
pasclaw skills install clawhub:code-review@1.2.3
pasclaw skills install my-skill                           # legacy: record name in config.json
pasclaw skills search "code review"                       # ClawHub + pasclaw.dev hub
pasclaw skills remove my-skill
```

See [Skills](./skills.md).

## vault

```sh
pasclaw vault search <query>
pasclaw vault show <slug>
pasclaw vault install <slug> [<dest>]    # git clone into workspace/vault/<slug>
```

`vault_search` and `vault_get` are model-facing tools, registered only when `vault_tools_enabled: true`. See [Tools](./tools.md).

## model

```sh
pasclaw model show
pasclaw model set claude-opus-4-7
pasclaw model add openai gpt-4o-mini
pasclaw model refresh anthropic              # GET /v1/models → cache
pasclaw model refresh --all
pasclaw model list openai
```

## post

```sh
pasclaw post discord  <webhook-url> "hello"
pasclaw post slack    <webhook-url> "hello"
pasclaw post teams    <webhook-url> "hello"
pasclaw post webhook  <url>         "hello"
pasclaw post line     <userId>      "hello"
pasclaw post whatsapp <phone>       "hello"
```

One-shot send to a channel, no agent loop.

## membench

```sh
pasclaw membench --records 1000 --content 128
pasclaw membench --records 1000 --content 128 --keep --out /tmp
```

Benchmark the FTS5 memory log subsystem. `--keep` keeps the generated db file for inspection.

## memory

```sh
pasclaw memory provision     # fetch sqlite-vec + ONNX Runtime + MiniLM into cache/localvector/
pasclaw memory status        # show provisioned artifact state
```

Enables hybrid keyword + vector ranking in `memory_search` and `kb_search`. Gated by `vector_search_enabled`. See [Memory](./memory.md).

## kb

```sh
pasclaw kb add ~/docs/delphi-book.md ~/projects/mylib/
pasclaw kb list
pasclaw kb search "constructor constraints in generics"
pasclaw kb sync
pasclaw kb status
pasclaw kb remove ~/projects/mylib/
```

See [Knowledgebase](./knowledgebase.md).

## learn

```sh
pasclaw learn --min 2 --since 30
pasclaw learn --write           # append a dated block to MEMORY.md
pasclaw learn --write-scars     # also emit SCARS.md with stable §ANCHOR ids
```

Mines `workspace/sessions/*.json` for recurring tool failures, and for misuses a tool pointed out in its own result, normalises into clustering signatures (paths/pids/hashes stripped), groups by pattern. The nightly `pasclaw maintain` does the same over 30 days and keeps `SCARS.md` current. See [Memory](./memory.md#pasclaw-learn--failure-mining).

## export

```sh
pasclaw export                  # writes AGENTS.md, CLAUDE.md, .cursor/rules/agent.mdc, GEMINI.md, .zed/agent.md
pasclaw export claude           # single target
pasclaw export agents
pasclaw export cursor
pasclaw export gemini
pasclaw export zed
pasclaw export --stdout         # print rendered body instead of writing
pasclaw export --to <dir>
```

Renders MEMORY.md + SCARS.md + skill manifests + sandbox policy into rules files Claude Code / Cursor / Gemini CLI / Zed AI / the cross-runtime AGENTS.md convention already look for. Files carry a `<!-- generated by: pasclaw export -->` marker on the first line — re-runs clobber.

## init

```sh
pasclaw init                    # writes ./AGENTS.md
pasclaw init path/to/proj
pasclaw init --force            # overwrite an existing AGENTS.md
pasclaw init --model gpt-5 --provider openai
```

Scans the working directory in-Pascal (file tree to depth 3, plus first 4 KB of well-known config files: README, package.json, Cargo.toml, Makefile, go.mod, ...), packages it as a digest, and asks the configured model in **one Chat() call** for a starter `AGENTS.md`. No tool loop, no shell exec — the only thing that touches disk is the final `AGENTS.md` write. Fast, trust-minimal, and works against any provider.

PasClaw reads the resulting `AGENTS.md` back into the system prompt at session start (see [`docs/getting-started.md`](getting-started.md#project-rules-agentsmd)). The file follows the cross-tool convention shared by **opencode, Codex, Cursor, Zed AI, and Claude Code** — committing it benefits any agent your collaborators use.

Inside the TUI: `/init` runs the same flow. Pass flags after the slash exactly as on the CLI (`/init --force`, `/init --model gpt-5`).

For a deeper, model-driven probe see [`runbook`](#runbook) below.

## runbook

```sh
pasclaw runbook                 # writes ./AGENTS.md
pasclaw runbook --to ./RUNBOOK.md
pasclaw runbook --force         # overwrite an existing AGENTS.md
```

Tool-driven variant of `init`. Spins the full agent loop with `execute_code` so the **model** runs the probe (`ls -la`, `cat Makefile`, parse package.json, `git log --oneline -10`, etc.) and writes the file via `fs_write`. Produces richer output than `init` because the model can chase whatever the project shape needs; takes longer and requires `shell_exec` to be allowed.

## build

```sh
pasclaw build -d "implement the X feature" \
              --max-iters 30 \
              --workspace-in /tmp/prev.zip \
              --workspace-out /tmp/next.zip \
              --provider openai --model gpt-4o
```

One-shot multi-iteration agent run with an optional `workspace.zip` handshake, designed for **unattended use** in ephemeral compute (Replicate cog, CI runners, k8s Jobs, …). The cog at [`cog-build/`](../cog-build/) wraps this as a Replicate predictor.

**Compared to `pasclaw agent`:**

| | `agent` | `build` |
|---|---|---|
| Default `--max-iterations` | 8 (interactive — converges fast with operator feedback) | 50 (unattended — needs headroom to finish) |
| Default output mode | interactive (TUI or REPL) | `-q` quiet (machine-friendly) |
| Workspace handshake | no | yes — `--workspace-in <zip>` and `--workspace-out <zip>` round-trip the entire `$PASCLAW_HOME` |
| `PASCLAW_HOME` | env var or `~/.pasclaw` | env, `--home`, or a fresh tempdir |

**Flags `build` adds:**
- `--workspace-in <zip>` — unpack into `$PASCLAW_HOME` first. Carries memory, KB, sessions, checkpoint archives, skills, and any project files from a previous run.
- `--workspace-out <zip>` — repack `$PASCLAW_HOME` after the run, ready to feed back next call.
- `--max-iters N` — defaults to 50.
- `--cwd <dir>` — cwd for the model's `fs_write` / `execute_code`. Defaults to `$PASCLAW_HOME/workspace`.
- `--home <dir>` — override `$PASCLAW_HOME` (otherwise: env var, otherwise: fresh tempdir).
- `--keep-home` — don't clean up the tempdir on exit. For local debugging.

**Flags forwarded as-is to `agent`:** `--provider`, `--model`, `--max-tokens`, `--thinking`, `--session`, `--profile`, `--mode {plan|build}`, `--no-tools`, `--no-mcp`, `--no-hashline`, `--system`.

**Output:** the model's final reply on stdout (same as `pasclaw agent -q`), progress + `workspace.zip` size on stderr.

**Input zip cap:** 4 GiB. Above that, fail fast with a clear error; split by session or skill.

**Exclusions from the output zip:** `.git`, `.DS_Store`, `Thumbs.db`, `kb.db-journal` (transient SQLite WAL). Everything else — logs, tmp/, kb-files binaries — ships back, since the point of the handshake is "preserve the entire brain".

See [`docs/checkpoints.md`](./checkpoints.md) for how the zpaq-backed `/undo` and `/redo` survive the round-trip, and [`cog-build/README.md`](../cog-build/README.md) for the matching Replicate predictor wiring.

## session

```sh
pasclaw session list                # id, age, title, msg count
pasclaw session show <id>           # metadata + last 8 messages
pasclaw session export <id>         # raw JSON to stdout
pasclaw session delete <id>
```

See [Sessions](./sessions.md).

## resume

```sh
pasclaw resume 20260601T093015-1a2b3c4d
```

Shorthand for `pasclaw agent --session 20260601T093015-1a2b3c4d`.

## steer

```sh
pasclaw steer <session-id> "actually skip X, focus on Y"
pasclaw steer <session-id> --list        # show pending count
pasclaw steer <session-id> --clear       # drop the queue
```

Push a mid-loop follow-up into a running agent. The running agent drains the queue at the top of its NEXT tool-loop iteration and folds each pending message into history as a `[user steering] ...` system note. Up to 4 messages per iteration (`MaxSteeringPerTurn`). Storage: `$PASCLAW_HOME/workspace/steering/<id>.jsonl`. See [Sessions](./sessions.md#mid-loop-steering).

## heartbeat

```sh
pasclaw heartbeat
pasclaw heartbeat --force        # bypass `heartbeat.enabled: false`
```

Polls `workspace/heartbeat.md` every `heartbeat.interval_mins` minutes, runs the agent loop on the body, posts to `heartbeat.channel` if set. Empty / missing file = skip the tick. Runs on `background_model` when one is configured.

## maintain

```sh
pasclaw maintain                          # today's pass, settings from config.json
pasclaw maintain --since 7 --review       # a week's sessions, plus the model's critique
pasclaw maintain --dry-run                # report only: delete nothing, call nothing
pasclaw cron add nightly "0 3 * * *" @maintain   # your own schedule, instead of the automatic one
```

`pasclaw gateway` runs the pass on its own every night at `maintenance.at` (default `03:00`, or at its first chance after that if it was off then); `maintenance.auto: false` turns that off. One pass: sweep expired facts and superseded facts older than `maintenance.keep_superseded_days`; size `SOUL.md` / `USER.md` / `MEMORY.md` / the two daily notes against `memory_core_budget_bytes`; walk the last N days of sessions (turns, tool calls, failures with samples, tokens); list what went wrong the same way in two or more sessions of the last 30 days and add the new patterns to `SCARS.md`; list callable skills nothing invoked in `maintenance.unused_skill_days` and pairs that look like the same skill twice; optionally ask `background_model` for a short critique; optionally back up. The report lands in `workspace/memory/maintenance/<date>.md`, in the searchable tier, never the always-loaded one. Exit code 2 when the report carries warnings. See [Maintenance](./maintenance.md).

## backup

```sh
pasclaw backup                            # -> $PASCLAW_HOME/backups/pasclaw-<workspace>-YYYYMMDD-HHMMSS.zip
pasclaw backup --to /mnt/nas/pasclaw      # anywhere; put it on a mount for off-machine copies
pasclaw backup list
```

The archive holds the active workspace (minus the WebView2 profile, SQLite journals, `.git`, and the backup directory itself if it sits inside the workspace), your real `config.json` so a restore brings every connected API back (which makes the archive a credential; `--redact` or `backup.include_secrets: false` writes `config.redacted.json` with every secret masked instead), and `RESTORE.md`, which names the PasClaw version and the restore command. After a successful write the directory is rotated: the newest archive of each of the last 7 days / 4 ISO weeks / 6 months that have one is kept (`backup.keep_*`), the rest of what this command wrote is deleted, files it did not name are never touched. See [Backup](./backup.md). The same is in the apps with no terminal: the web UI's Settings › Backup & transfer › Archives and Studio's Settings › Workspace › Backups (back up now, list, download, upload, restore, delete), over `/v1/backups`.

## restore

```sh
pasclaw restore pasclaw-workspace-20261017-030000.zip
pasclaw restore backup.zip --into /tmp/pc-home     # somewhere else
pasclaw restore backup.zip --force                 # overlay an existing workspace
```

Unpacks the workspace under `$PASCLAW_HOME` (or `--into`), refusing when that workspace already exists unless `--force`, which overlays it and keeps files not in the archive. An archive carrying `config.json` puts it in place when the home has none; with `--force` the existing one is kept as `config.json.bak` and replaced. A redacted archive never writes `config.json`: the redacted copy lands beside the workspace and the secrets to re-enter are printed. Then `pasclaw doctor`.

## doctor

```sh
pasclaw doctor          # PASS / WARN / FAIL per check, with the reason
pasclaw doctor --json   # [{"check","level","reason"}]
```

Checks `config.json` (parses, default provider resolves), the workspace (exists, writable), memory (`MEMORY.md`, `SCARS.md`), the profile, `fpc` on PATH, execute_code's language (`code`: what a script with no `lang` runs as, WARN when `execute_code.default_lang` names one that is not installed), saved sessions (the newest parses) and, on Linux FPC builds, the TLS backend. Exit code 1 when any check FAILs; a WARN never fails. The web UI's Settings › Diagnostics › Check this install and Studio's Settings › Workspace › Check this install run the same checks on the gateway's machine through `GET /v1/doctor`.

## route

```sh
pasclaw route report               # last 7 days
pasclaw route report --since 30
```

Token volume per provider/model over the saved sessions in the window, beside the cheap-tier settings (`background_model`, `fast_model`, the auto-router's easy tier), so the split between the flagship and the small model is visible. A session counts under the last model it used; turns the auto-router sent to the easy tier mid-session are attributed to the session's model, so the cheap share is a floor.

## decision-model

```sh
pasclaw decision-model status                    # each decision point: on or off, and why
pasclaw decision-model test gemini-decision      # one small live call to a backend
pasclaw decision-model bench rerank              # benchmark against today's reranker, record the verdict
pasclaw decision-model bench rerank --pace 4500 --out ranks.jsonl
```

Decision models (Gemini Decision 1, Jev, OpenJev) answer typed questions with probabilities instead of text. A backend selected for a decision point in `decision_models` is used there only after `bench` records a run in which it beat the exact implementation the point would otherwise use. `bench rerank` exits 0 when the backend passed, 3 when it ran and did not, 1 when it could not run; `--baseline`, `--provider`, `--model`, `--margin`, `--dataset`, `--limit` and `--no-save` are in `--help`. See [Decision models](./decision-models.md).

## permissions

```sh
pasclaw permissions list
pasclaw permissions test shell_exec "git push origin main"
pasclaw permissions test fs_write /home/me/secrets/key.pem
```

`list` prints the policy rules (`<home>/policies.json`) and the config rules (`config.json` → `permissions`) in evaluation order. `test` prints what the dispatch gate would decide for one call (`allow`, `deny`, `ask`, or no rule) and which rule decided it. See [Security → Permissions](./security.md#permissions-ordered-rules) for the rule shape.

## workflow

```sh
pasclaw workflow list                    # saved workflows and the wf_<id> tool each is
pasclaw workflow pending                 # what the agent saved, waiting for you
pasclaw workflow show digest             # every step: the tool and its arguments, and the sha256
pasclaw workflow approve digest          # save it: it runs, and is the tool wf_digest
pasclaw workflow approve digest --sha256 3f1c…   # refuse if it changed since `show`
pasclaw workflow reject digest
```

When the agent saves a workflow with `workflow_save` you are asked in the chat; these commands are for the ones saved when nobody could be asked (an MCP client, an API call, a team agent), which wait until approved. An approval from here reaches a running gateway without a restart. See [Workflows](./workflows.md#approval).

## bridge

```sh
pasclaw bridge                               # TCP 127.0.0.1:5150, for DOSBox-X's nullmodem
pasclaw bridge --serial /dev/ttyUSB0         # a null-modem cable, 115200 8N1
pasclaw bridge --serial COM3 --baud 38400    # Windows
pasclaw bridge --gateway https://gw.example --token $TOKEN --model some-model
```

The modern end of the line to `PCLAW.EXE`, the DOS client. It forwards `POST /v1/responses`, `GET /v1/health` and `GET /v1/models` to the gateway this config runs (with this config's token) or to `--gateway` (with `--token` / `$PASCLAW_GATEWAY_TOKEN`), and refuses everything else. Ctrl-C stops it. See [DOS](./dos.md).

## update

```sh
pasclaw update --check
pasclaw update                      # download + install
pasclaw update --repo owner/name    # override the source repo
```

Reads the latest GitHub release and, when it is newer than this build, installs it from the asset made for this platform:

| This build | Asset | What `update` does |
|---|---|---|
| Windows x64, Windows on ARM | `PasClaw-<ver>-x64-setup.zip` | unzips it and opens the installer, set to install into this `pasclaw.exe`'s folder; finish it there (it offers to close other running copies) |
| Windows x86 | `PasClaw-<ver>-x86-setup.zip` | the same |
| Linux x86_64 / aarch64 | `pasclaw-<ver>-linux-<arch>.tar.gz` | replaces this binary with the one in the tarball |
| [Windows XP build](windows-xp.md#updating) (Free Pascal, 32-bit Windows; `pasclaw version` says `winxp-x86 build`) | `pasclaw-<ver>-winxp-x86.zip` | puts the zip's `pasclaw.exe` in place of this one and keeps the old one as `pasclaw.exe.old`; restart PasClaw to run it. Never the installers above: a release without this zip gives "this release has no Windows XP build" |

**From the web UI:** Settings shows a banner when a newer release is out (it asks once, when Settings is first opened; **Check for updates** in its sidebar asks again), with **What's new** and **Update now**, which installs it on the PasClaw machine. On Linux **Restart now** then starts the new binary in the same process, and the page reloads once it answers; on Windows the installer opens on that machine. A PasClaw in a container -- Docker, containerd, podman, Kubernetes; `/.dockerenv`, `/run/.containerenv`, or a root filesystem that is an overlay of container layers -- is updated by its image, so the banner says that (`docker pull fmxexpress/pasclaw`, then recreate the container; on a hosted server, relaunch it) instead of offering a button, and `pasclaw update` refuses there too. `PASCLAW_IN_CONTAINER=1` or `0` overrides what is detected. The routes are [`/v1/update`](gateway.md).

When the release lists a sha256 digest for the asset (GitHub adds one to every upload), the download must match it. The download goes into a new, randomly named folder under the temp folder that only you can read. There is no macOS build to update from. `PASCLAW_UPDATE_API` points it at another API base than `https://api.github.com` (a mirror, or a test server).

## version

```sh
pasclaw version
```

Prints version + build commit + FPC/Delphi compiler info.

## Internal subcommands (not in `--help`)

- `pasclaw __tool <name> '<json-args>'` (or `@file`, `--args-file <file>`, `--args-stdin` for standard input) — loopback tool-RPC used by `execute_code` scripts. See [Tools](./tools.md#tool-rpc-callback).
