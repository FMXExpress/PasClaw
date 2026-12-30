# Sessions

`pasclaw agent` serialises conversation history to `$PASCLAW_HOME/workspace/sessions/<id>.json` after every turn — messages + `tool_calls` + `tool_results` + model + provider + compaction summary. Persistence is **on by default**: every interactive `pasclaw agent` run auto-allocates a fresh id and the conversation survives Ctrl-C / crash without any flag.

## Session id

Format: `yyyymmddTHHMMSS-<8 hex>` (e.g. `20260601T093015-1a2b3c4d`). Sortable, collision-safe.

One store, several writers: the CLI, the TUI, the gateway's web UI and the desktop all read and write these files, and only the gateway serialises turns per session (its turn lock is in-process). When a gateway is running, `pasclaw agent --attach` / `pasclaw tui --attach` make the terminal a client of it instead of a second writer; see [Commands → `--attach`](./commands.md#--attach-the-terminal-as-a-gateway-client).

## Commands

```sh
pasclaw agent                                          # interactive; auto-allocates a fresh id
pasclaw agent --session 20260601T093015-1a2b3c4d       # resume by id
pasclaw resume 20260601T093015-1a2b3c4d                # shorthand for --session

pasclaw session list                                   # id, age, title, msg count
pasclaw session show <id>                              # metadata + last 8 messages (head trimmed)
pasclaw session export <id>                            # raw JSON to stdout (pipe through jq)
pasclaw session export <id> --full                     # the pre-prune original, if pruning removed turns
pasclaw session delete <id>                            # remove the session file
```

An id that doesn't yet exist starts a fresh session at that id — handy for scripts pre-seeding e.g. `daily-2026-06-01`:

```sh
pasclaw agent --session daily-2026-06-01 -m "what's on for today?"
```

With `-m`, `--session` makes the command one turn on that session, the same turn the interactive prompt would run:

- The model gets the conversation so far, then the new message.
- The message, any tool calls and results, and the reply are added to the saved transcript. Nothing already in it is replaced.
- The session's own prompt is used (after a compaction that is where the summary lives), and the turn works in the directory the session works in.
- A turn the provider refuses keeps the conversation and the question; the provider's error is printed, not saved as a reply.

```sh
pasclaw agent --session daily-2026-06-01 -m "and what did I say about the release?"
```

## Slash commands (interactive)

| Command | Effect |
|---|---|
| `/help` | List slash commands. |
| `/status` | Show model + provider + message count + thinking state. |
| `/new` | Start a fresh session (new id, history cleared, steering queue dropped). |
| `/reset` | Clear history in the current session (id preserved). |
| `/compact` | Force a summariser pass over the older portion of history. Persisted before returning to the prompt. |
| `/think` | Toggle extended-thinking mode for the next turn (Anthropic Claude). |
| `/tools` | List registered tools. |
| `/steer <msg>` | Push a steering message into the current session's queue (handy for testing). |
| `/quit` | Exit. |

## File shape

```json
{
  "meta": {
    "id":                       "20260601T093015-1a2b3c4d",
    "title":                    "summarise this repo",
    "model":                    "claude-opus-4-7",
    "provider":                 "anthropic",
    "location":                 "/home/me/proj",
    "system_prompt_override":   null,
    "working_state": {
      "recent_edits":       ["src/main.pas", "docs/getting-started.md"],
      "last_shell_command": "make smoke",
      "last_tool_error":    null
    },
    "stats": {
      "input_tokens":            12345,
      "output_tokens":            2345,
      "cache_read_tokens":        8000,
      "cache_created_tokens":      500,
      "turns":                      12,
      "tool_calls":                 23,
      "truncation_bytes_saved":  45678
    }
  },
  "messages": [
    { "role": "user",      "content": "summarise this repo",
      "clock": "Tue 2026-06-01 09:30:15 UTC+00:00 (2026-06-01T09:30:15Z)" },
    { "role": "assistant", "content": "Looking...",
      "tool_calls": [{ "id": "...", "function": {"name": "fs_list", "arguments": "{}"} }] },
    { "role": "tool",      "tool_call_id": "...", "content": "..." }
  ]
}
```

`meta.stats` is populated only when `stats_collection_enabled: true`. It is written after every model call of a turn, not only when the turn ends. A turn that runs for half an hour shows its tokens, and so its cost, in the file (and `/v1/stats`, the web UI's and Studio's Stats) while it runs. This covers `pasclaw agent` with a session (one-shot, interactive and `pasclaw acp`), gateway turns on a named session (`X-PasClaw-Session`, `agent --attach`, the web UI) and team agent turns. Each running update reads the file as it is on disk, adds what the turn has spent since the last update, and saves it the usual atomic way. The end of the turn adds only the rest and counts the turn in `turns`, so every token is counted once. A session with no file yet gets one holding only its meta and stats, which the turn's own save replaces. A file that does not parse is never overwritten. The endpoint stats buckets (`_gateway_v1_*`, stateless requests) and the TUI are still written when the turn ends.

`clock` on a user message is the turn clock it was first sent with, kept beside the text so the transcript shows none. For a provider that takes the clock in a message (OpenAI-compatible, Gemini, relay) the message goes out as `content` + `\n\n[current date/time: <clock>]` on that request and on every later one, so a message once sent never changes and the history a provider sees only grows; a provider's prefix cache keeps matching from one turn to the next. Anthropic gets the clock in its call note instead and records none. Files written before the field have no `clock`; their latest user message is stamped with the current turn's time, as before.

`meta.location` is the directory the session worked in: the sandbox workspace at its first save (a project checkout, a git worktree). `session list` shows it after the title, `session show` prints it, and `pasclaw resume` makes it the workspace again when it still exists, so a session resumed from another directory keeps editing the tree it started in.

The pin that keeps a chat at the top of the list (the web UI, Studio, [`PUT /v1/sessions/<id>/pin`](./gateway.md#pinning-put-v1sessionsidpin)) is not in this file. It is `<id>.pin` beside it, holding the unix time it was pinned, so that pinning never rewrites a transcript and a save never rewrites a pin. `pinned_at` appears in the meta the gateway returns and in an export, and an import turns it back into a pin file.

Atomicity: writes go through `.tmp` then `rename`, so killing the process mid-write can never leave a half-written JSON file.

## Working-state snapshot

Each session's `meta.working_state` records the last 8 file paths edited via `fs_write` / `fs_edit_hashline`, the most recent `shell_exec` command, and the most recent tool-call error. Persisted under `meta.working_state`; rebuilt after every successful tool loop and re-injected as a system-prompt prefix on the next turn.

Survives `/quit`-and-resume, compaction, and `pasclaw agent --session <id>` so the agent picks up with structured edit/shell/error context even when the conversation transcript no longer carries it.

## Compaction

When the running history — system prompt included — estimates above the compaction threshold, `RunToolLoop` summarises the older portion via the same provider and folds the result into the system prompt as a `[Conversation summary so far]` block, keeping the newest messages verbatim. Falls back to verbatim on summariser failure — no silent context loss.

The threshold **follows the model's context window**: the window less a fifth of it, at least 16K and at most half — 200K → 160K, 128K → 102.4K, 1M → 800K, 32K → 16K, 8K → 4K. The reserve is a fifth rather than the tenth a tokenizer-exact harness can afford because the trigger's measure is chars/4, which runs some 20–25% low on code and JSON, and on prose a little high, so the margin covers the estimate. The trigger counts what each call sends: the system prompt, the messages with their tool calls' arguments (a written file's whole text rides there), and the tool definitions, the same measure as the web UI's Context panel. The window comes from, in order:

1. `context_window` in the config — the operator's word;
2. what an overflow refusal from that provider stated for that model, once one has happened in this process (`maximum context length is 128000 tokens`, `prompt is too long: … > 200000 maximum`, Gemini's `maximum number of tokens allowed (…)`, and the Mistral, xAI, LM Studio and llama.cpp wordings) — the limit the server enforces, so it beats the config when it says less;
3. the provider's model list: Gemini's `inputTokenLimit`, OpenRouter's and Together's `context_length`, Groq's `context_window`, Mistral's `max_context_length`, vLLM's `max_model_len`, Anthropic's `max_input_tokens`. The list is the one cached under `cache/models/` whenever onboarding, the model picker or `pasclaw model refresh` fetches it. A cached list is kept for good, so one saved before lists recorded windows (2026-12-01; such a list has no `"windows"` mark), or before the model was released, gives it none: then the gateway fetches that provider's list again, once per provider per run — in the background when a turn starts (the turn does not wait; the loop reads the window again every iteration), waiting up to 5 s when the Context panel counts. A list that records windows and names the model with none is that provider's answer and is not fetched again, and nothing is fetched when `context_window` is set. Each provider's own list counts for it: two endpoints serving the same model id with different limits (two vLLM servers loaded with different `max_model_len`) each get their own, and a provider with no list naming the model takes the smallest window any cached list gives it. OpenAI's, Ollama's and LM Studio's `/v1/models` say nothing, so for those set `context_window` or let the first refusal teach it (Ollama truncates instead of refusing, so set it there);
4. none of these: `80000`, as before.

`threshold_tokens` set to a number is used as given. `retain_budget_tokens` is capped at half the threshold, so a small model is not left keeping all of it, and the summariser's input cap follows the summarising model's window when that is known, so a big window's older history is summarised whole instead of its oldest part being dropped by a cap made for 80K.

The summary is a **rolling record**: a later compaction replaces the block rather than appending a second one, and the old record is fed to the summariser as the head of its input, so one block always covers the whole dropped history. The summariser writes a sectioned handoff note — Goal, Progress, Key decisions, Errors encountered, Open questions.

Retention is a **token budget**, not a message count: `retain_budget_tokens` (default `20000`) decides how much recent history survives verbatim, walking back from the newest message. `recent_turns` (default `8`) is a floor — however large the recent messages are, at least that many are kept. The cut never splits a tool_call from its tool_results.

There is also a **reactive** pass: when a provider rejects a call because the context window overflowed (the token estimate ran low — dense content does that), the loop compacts with the threshold forced and retries the call once. If the retry still overflows, the error surfaces. When the refusal states the limit, it is remembered for that model on that provider for the rest of the process, so later turns compact before it; another provider serving the same model id is not affected.

`/compact` forces the pass manually. The resulting summary lands in `meta.system_prompt_override` so a `/quit`-and-resume picks up the compacted shape. A server-held gateway conversation (`session_context`) carries the summary into its next turn's prompt too, after the [working-state snapshot](#working-state-snapshot), so the next compaction rolls it up. Before, only the snapshot came back, and a later turn lost what the summary said.

**The summarised turns are still reachable.** Every message is also appended to the conversation's transcript log, `<id>.log.jsonl`, and compaction never touches that. The summary ends with a pointer to it, under `[Earlier turns, word for word]`. The pointer names the conversation's id and tells the model to use `session_search`, which covers this conversation too and says which message matched, or `session_read` on its id. After a compaction, and on any later turn of a compacted conversation (one whose prompt carries the summary, even after a restart), those two tools are loaded instead of waiting behind `tool_search`. So a detail the summary left out, such as an exact value, a path or an error message, can be looked up instead of guessed. A turn that keeps working after a mid-turn compaction keeps that work in the record as well: the end-of-turn write matches the live history's start against the record's end and appends only what came after. The pointer is written fresh by each compaction and is never fed to the summariser. A conversation with no saved session of its own (a gateway stats bucket, an unnamed loop) gets no pointer.

Configuration (all optional; these are the defaults):

```json
"compaction": {
  "enabled":              true,
  "threshold_tokens":     0,
  "retain_budget_tokens": 20000,
  "recent_turns":         8,
  "summary_budget":       800
}
```

Before the older history is dropped, the session's [working-state snapshot](#working-state-snapshot) is refreshed from it, so edited paths and shell commands in the dropped half survive in the cross-turn snapshot even though the transcript no longer carries them.

## Pruning

Compaction **rewrites**: it summarises the older half and discards the originals, so everything that survives is the summariser's prose. Pruning **deletes**: a strong model reads what the history contains, names the parts that no longer matter, and everything it does not name survives **byte for byte** — the file paths, the error text, the exact tool arguments are still the originals rather than a paraphrase.

The two are complements, and pruning runs **first**: a session is usually oversized because of a handful of enormous tool results, not because the conversation is long, and deleting those often brings the history back under the compaction threshold — so the turn keeps a real transcript instead of a summary of one.

**Off by default.** It spends a call to a strong model, so it is opt-in and gated three ways: `enabled`, a token threshold, and `min_iterations` between passes. Once a history is big it stays big, so without the last gate it would run on every loop iteration — and the second pass in a row has almost nothing left to find.

```json
"prune": {
  "enabled":              false,
  "threshold_tokens":     60000,
  "protect_tail_tokens":  20000,
  "min_candidate_tokens": 400,
  "preview_chars":        400,
  "min_iterations":       8
}
```

The pruner runs on [`plan_model`](./configuration.md) — deciding what a session still needs is judgement rather than transformation, which is the same reason plan mode exists. Empty falls back to the main model.

### What it returns, and what it cannot touch

The model answers with a *plan*, never an edited transcript:

```json
{"decisions":[{"id":3,"action":"drop"},
              {"id":7,"action":"marker","text":"[tests: 412 passed, 0 failed]"}]}
```

`drop` deletes; `marker` keeps the message and replaces its content with one line, for the case where the outcome matters and the volume does not. A model handed the transcript to rewrite would eventually "helpfully" correct a file path or drop a `tool_call_id`; deciding is a judgement, editing is a mechanism, and the mechanism stays in PasClaw.

Four guarantees are enforced in code, not by asking:

| | |
|---|---|
| **Omitted means kept** | A truncated, garbled or empty reply prunes *nothing*. Inaction is the default. |
| **Tool groups are atomic** | An assistant turn's `tool_calls` and the results answering it are one decision. Half a group is an orphaned `tool_use` — a 400 from Anthropic and OpenAI both. |
| **System and recent turns** | Leading system messages are never offered to the pruner at all; neither is the newest `protect_tail_tokens` of history, where the current task lives. |
| **Markers keep pairings** | A marker replaces content only — the message, its `tool_call_id` and any `tool_calls` survive. |

Candidates are shown as head+tail **previews**, not in full: sending the whole session to judge the whole session reproduces the problem being solved, and a preview is enough to tell a build log from a decision.

### The original is kept

Pruning **deletes from the session file** — the loop's history is what gets persisted, so a pruned turn leaves `workspace/sessions/<id>.json` and every ordinary export of it. That is correct for the live file: it is the resume state, and a resume that replayed the pruned messages would undo the prune.

But the record of what the agent actually saw should not be a casualty of context management, so the transcript is copied **once**, the first time a session is pruned, to `<id>.orig.json` beside it:

```sh
pasclaw session export <id>          # the live, pruned transcript
pasclaw session export <id> --full   # the pre-prune original, when there is one
```

Once, because the point is the *original*: a copy taken on the second prune would already be missing what the first one removed. Nothing reads the archive during a run — resume and context keep using the live file, so behaviour is unchanged — and `--full` on a session that was never pruned is a no-op rather than an error. Archives are excluded from `session list` and the Library; a failed archive logs a warning and the turn continues, since a lost record is not a lost turn.

Compaction does not archive: it leaves a summary standing where the detail was, so the session still says what happened. Pruning leaves nothing behind, which is why it gets the copy.

The cheap, always-on half of this already exists: [`tool_output_cap`](./configuration.md) truncates oversize tool results at dispatch, before they ever enter the history. Pruning is the judgement pass for what survives that.

## Mid-loop steering

Push a follow-up into a running agent without waiting for the current tool loop to finish. From another terminal:

```sh
pasclaw steer 20260601T093015-1a2b3c4d "actually skip X, focus on Y"
pasclaw steer <session-id> --list        # show pending count
pasclaw steer <session-id> --clear       # drop the queue
```

The running `pasclaw agent --session <id>` drains the queue at the top of its NEXT tool-loop iteration and folds each pending message into history as a `[user steering] ...` system note before the next LLM round-trip. Up to 4 messages per iteration are applied (`MaxSteeringPerTurn`, matching nanobot's `_MAX_INJECTIONS_PER_TURN`); extras are dropped with a warning so a runaway pusher can't grow history unbounded.

`/steer <msg>` inside an interactive session is the same mechanism (handy for testing). `/reset`, `/new`, and `pasclaw session delete` clear the queue.

### Storage

One append-only JSONL file per session under `$PASCLAW_HOME/workspace/steering/<id>.jsonl`. Atomic per-line POSIX appends + rename-to-tmp-on-drain so concurrent push/drain doesn't lose messages.

### Channel coverage

Currently only CLI sessions wire `SteeringKey`; channels can opt in by passing their own per-conversation key on `TToolLoopConfig.SteeringKey` once they restructure to non-blocking poll loops.

## Session search

`session_search(query, k?)` is a model-facing tool that searches every saved session under `workspace/sessions/`, **message by message**. Each hit is one message: the session id and title, the message's number, its role, a snippet and a BM25 score, plus the `session_read` call that opens it (`session_read session_id="<id>" start=<number>`).

What it searches is each session's **record**: its transcript log (`<id>.log.jsonl`) when it has one, else the live file. Every surface writes the log: the gateway, the TUI, and the CLI (`pasclaw agent`, `resume`, ACP), at each save and, through the compaction hook, just before a compaction drops anything. Live-file messages the log has not taken (past the session's `logged_count`, as a turn saved before the CLI logged would be) are added at the record's end. So a compacted conversation's earlier turns are found, its own included. `session_read` reads the same record, so a hit's number is the number `session_read` shows. Messages are numbered from 1 over the non-system messages from the start of the conversation, the title is row 0, and the numbering is stable across calls.

Index lives at `workspace/sessions/.search.db`, lazily rebuilt (a session is reindexed when its `UpdatedAt` advances or the live file's or the log's size changes). An index from before per-message rows is dropped and rebuilt on first use. Reuses `memory_search`'s FTS query normaliser so both tools treat a query identically. Gateway stat buckets (`_gateway_v1_chat.json`, etc.) are excluded.

**Subagents.** A subagent's conversation is saved beside the chats as `_subagent_<handle>.json` with its own log and a `.sub` record, and has its own index, `.subagents.db`. `session_search` adds the asking chat's own subagent transcripts after the chat hits, and `session_read` takes a subagent handle (`bg-...`) as `session_id`. No session list, statistic or the chat index includes them; another chat cannot read them. They are kept for as long as their chat is: no count or age limit, and `pasclaw maintain` removes only those whose chat is gone. Chats themselves are kept until you delete them, unless you set `sessions.cleanup_days` (off by default; Settings → Scheduling → Old chats), which lets each maintenance pass remove chats untouched for that many days, with their subagents, never a pinned chat, a project's chat or one with work under way. Deleting a chat deletes them, from any process: `pasclaw session delete <id>` while a gateway is running stops that chat's running subagents in the gateway at their next step and puts what the gateway holds of them out of reach, as `DELETE /v1/sessions/<id>` does. Two more files can appear in `sessions/`: `_subagent_<handle>.gone` (a marker left for 30 days by a chat's delete, so other processes on the workspace learn of it) and `.subagents.lock` (empty; held open while a subagent is saved or deleted, so two processes do not interleave). See [Tools → Saved subagents](./tools.md#saved-subagents).

## Auto-allocation defaults

- `pasclaw agent` (no args) — fresh id, persists.
- `pasclaw agent -m "..."` (one-shot `-m`) — does NOT persist. Single turns aren't worth a session file.
- `pasclaw agent --session <id>` — resume or create at that id.
- `pasclaw agent --session <id> -m "..."` — one turn on that session: resumes or creates it, sends the conversation so far, saves the turn.
- `pasclaw tui` — Delphi build reads `ListSessions` for the session pane and resumes the newest by default; pass `--session <id>` to pick a different one. FPC build of `tui` keeps history in-memory only.

## See also

- [Commands](./commands.md#agent) for the full `pasclaw agent` flag set.
- [Tools](./tools.md) for `session_search` and `memory_search`.
- [Configuration](./configuration.md) for `compaction.*` and `stats_collection_enabled`.
