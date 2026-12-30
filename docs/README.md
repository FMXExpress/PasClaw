# PasClaw documentation

PasClaw is an ultra-lightweight personal AI agent in Delphi Object Pascal — a CLI assistant, HTTP gateway, OpenAI-compatible API, embedded web UI, MCP integration, scheduled tasks, skills, and channel bots, all in one binary.

The main `README.md` at the repo root is the landing page. These docs go deeper.

## Getting started

- [Getting started](./getting-started.md) — install with FPC or Delphi, run `pasclaw onboard`, send your first message.
- [Configuration](./configuration.md) — `~/.pasclaw/config.json` shape, environment variables, `$PASCLAW_HOME` layout.
- [Commands](./commands.md) — the top-level commands, their flags, and what each one writes to disk.

## Capabilities

- [Providers](./providers.md) — the 19-entry catalog (Anthropic / OpenAI / Gemini / Groq / DeepSeek / OpenRouter / Ollama / vLLM / ...), fallback chain, prompt caching.
- [Tools](./tools.md) — built-in tools the model sees on every turn (`fs_read`, `fs_write`, `fs_grep`, `shell_exec`, `web_search`, `web_fetch`, `memory_search`, `session_search`, `kb_*`, `vault_*`, `send_message`, `execute_code`, `spawn`, `tool_output_get`).
- [Advisor](./advisor.md) — a second model the agent consults mid-task through the `advisor` tool: `advisor.*` config, `--advisor` / `--no-advisor`, `/advisor`, what it is sent, the per-turn cap.
- [Web search](./web-search.md) — `web_search` / `web_fetch` providers and configuration.
- [Memory](./memory.md) — the three tiers, the always-loaded budget, `workspace/memory/`, FTS5 + hybrid vector backend, `memory_fetch`.
- [Maintenance](./maintenance.md) — the nightly pass the gateway runs on its own (and `pasclaw maintain` by hand): sweeps facts, sizes the core memory, audits skills and reviews the day.
- [Backup](./backup.md) — `pasclaw backup` / `restore`: archives with a redacted config and restore notes inside, rotated 7 / 4 / 6.
- [Knowledgebase](./knowledgebase.md) — `pasclaw kb` for indexing reference documents (markdown / source code / HTML).
- [Skills](./skills.md) — `$PASCLAW_HOME/workspace/skills/`, GitHub + ClawHub install, SKILL.md format.
- [Sessions](./sessions.md) — persistence, resume, `/new` / `/reset` / `/compact`, mid-loop `pasclaw steer`.
- [Checkpoints](./checkpoints.md) — `/undo` / `/redo` for file-edit rewind via the zpaq-backed snapshot journal.
- [Workflows](./workflows.md) — saved tool chains: each one a tool (`wf_<id>`) for the agent and over `/mcp`, every step through the permission rules, the agent asks you in the chat before saving one, and an approvals list holds the ones saved while nobody could be asked.
- [MCP servers](./mcp.md) — stdio + streamable-HTTP transports, `pasclaw mcp catalog`, the bundled built-in list.
- [Cron](./cron.md) — scheduled tasks, at-least-once delivery, per-job channel sinks.
- [Agents](./agents.md) — standing agents: a durable roster, and the mailbox they reach each other through (including mid-turn).

## Interfaces

- [Gateway and OpenAI-compatible API](./gateway.md) — `/v1/chat/completions`, `/v1/responses`, `/v1/mcp`, embedded web UI, route table.
- [Editors: the Agent Client Protocol](./acp.md) — `pasclaw acp` for Zed, JetBrains and other ACP clients: tool calls with diffs, permission prompts, plans, modes, saved sessions.
- [Desktop](./desktop.md) — the desktop client: workspaces, projects/tasks/jobs, the app factory, answer pages, and the system suite.
- [Computer use](./computer-use.md) — the agent sees and works the real screen, mouse and keyboard (`screen_capture`, `screen_click`, `screen_type`, ...): off by default, read-only unless `control` is on, hard floors, the pause when you take over, the risks.
- [Relay provider](./providers-relay.md) — workers that connect in and serve the gateway's model calls: the wire protocol, `pasclaw relay`, and the file worker (`pasclaw relay --dir`), where an outside agent or a person answers request files and needs no API key.
- [Local models](./local-models.md) — a GGUF model run inside PasClaw Studio (64-bit Windows) by llama.cpp and served to the gateway as a relay worker: the DLLs to download, the catalog and downloads, the settings, *Use for chats*, and what a local model cannot do yet (tools, streaming).
- [Workspaces plan](./workspaces-plan.md) — making a workspace a real isolation boundary, and putting virtual desktops inside it.
- [Auto-router upgrade plan](./autoroute-upgrade-plan.md) — typed reasons, circuits, one cheap tier, and an offline tuning loop, borrowed at scale from experiential.
- [Agent teams](./teams.md) — ready-made team templates: pick one, point it at a goal or an existing project's task list, and it starts working.
- [Agent teams plan](./agent-teams-plan.md) — the design story behind them.
- [Team board plan](./team-board-plan.md) — rules the board holds instead of the prompts: a second agent's verdict, frozen criteria, dependencies, one queue for the human's calls, repeated causes turned into proven rules. Ideas from Pullboard.
- [Chat channels](./channels.md) — Telegram, Discord, Slack, Teams, LINE, WhatsApp, Matrix, IRC, Email.
- [DOS](./dos.md) — `PCLAW.EXE`, the agent on an MS-DOS PC, reaching the model over a serial line through `pasclaw bridge`.
- [Windows XP](./windows-xp.md) — the full `pasclaw.exe` built for 32-bit Windows with Free Pascal, made to load on XP; HTTPS through OpenSSL, no bridge.
- [FreePascalOS](./freepascalos.md) — `pasclaw` for the x86-64 UEFI OS written in Free Pascal, with its own compiler target; HTTPS through the system's `libhttp`; what is left out, and the GPLv3 note for binaries.
- [Embedding in your own app](./embedding.md) — `TPasClawAgent` / `TPasClawServer` `TComponent`s for VCL/FMX/CLI binaries.

## Operations

- [Security and sandbox](./security.md) — workspace boundary, shell denylist, ordered allow/deny/ask permissions + policies file, SSRF guard, hashline race-safety.
- [Observability](./observability.md) — OpenTelemetry tracing, `/v1/stats`, TUI `/stats` overlay.
- [Troubleshooting](./troubleshooting.md) — common errors and what to check.

## Inside PasClaw

- [Architecture](./architecture.md) — how the agent loop, tool dispatch, fallback walk, and hooks fit together.
- [Contributing](./contributing.md) — repo layout, build conventions, test conventions, PR style.
- [Changelog](./changelog.md) — feature-by-feature history.

## Specialised

- [container2wasm browser build](./c2w.md) — make PasClaw run in a browser tab via container2wasm.

---

*Looking for the high-level pitch?* See the root [`README.md`](../README.md).
