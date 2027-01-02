# Maintenance

The difference between an agent that gets worse with use and one that gets better is whether anything looks at the day's work after the fact. Facts outlive their expiry, skills accumulate that nothing calls, `MEMORY.md` swells past the always-loaded budget, and the operator notices when the prompt is mostly noise. The maintenance pass is what looks, and `pasclaw gateway` runs it on its own every night.

## When it runs

**Nightly, on its own.** While `pasclaw gateway` runs, its scheduler runs the pass once a day at `maintenance.at` (local time, default `03:00`). The scheduler checks every 30 seconds, so a gateway that was off or asleep at that time (a laptop overnight) runs the pass within 30 seconds of the first check after it, and never twice in one day. The pass runs in the scheduler's thread, off the request path. The log says when it runs (`maintain: nightly pass for workspace`), what it found, and when the day's pass had already happened. `pasclaw serve` does not run it, so a home with both running gets one pass.

- **Which workspaces:** the active workspace every night, and any other [workspace](./desktop.md#workspaces) that had a session saved in the last day. A workspace nobody used gets no report.
- **Once a day:** the day is recorded in `<workspace>/cron/maintain.last` before the pass starts, so a pass that fails is not retried every tick. A report for today from a `pasclaw maintain` run by hand also counts.
- **Turn it off:** `"maintenance": { "auto": false }`, or **Settings → Maintenance pass → Run nightly** in the web UI.
- **Move it:** `"maintenance": { "at": "22:30" }`. Both settings apply without a restart.
- **Under a profile:** a gateway started with `--profile <name>` runs the pass with that profile's settings, and re-reads `config.json` under it after a change.
- **With `--no-tools`:** the pass still runs. Cron entries that name a skill don't, and the log says so; an `@maintain` entry does.
- **Your own schedule:** a cron entry whose skill is `@maintain` takes the schedule over for the workspace it runs in, and the automatic pass stands aside. Its one-line summary goes to the daily note and to the entry's channel like any cron output; the full report is on disk.

**By hand,** any time:

```sh
pasclaw maintain                          # today's pass, settings from config.json
pasclaw maintain --since 7 --review       # a week's sessions, plus the model's critique
pasclaw maintain --backup                 # and a backup at the end
pasclaw maintain --dry-run                # report only: delete nothing, call nothing
pasclaw cron add nightly "0 3 * * *" @maintain   # your own schedule (and channel)
```

## What one pass does

1. **Facts.** `facts.db` rows whose `expires` is in the past are deleted (they have been invisible to every read since then), and superseded rows older than `maintenance.keep_superseded_days` (default 30; `0` keeps them forever). The report says how many went and how many are active.
2. **Always-loaded memory.** `SOUL.md`, `USER.md`, `MEMORY.md`, today's and yesterday's note are sized against `memory_core_budget_bytes`. A file over the cap is flagged with how far over it is and the [six-months test](./memory.md#tiers).
3. **Sessions.** The last `--since` days of saved sessions (default 1): sessions, user turns, tool calls, failed and misused tool results (with up to 12 failure lines), input and output tokens. A failure is what `pasclaw learn` calls one, so this count and the Recurring list agree. A failing command counts by its nonzero `exit=`, and its sample is the line that says how it failed.
   The same step removes saved [subagent conversations](./tools.md#saved-subagents) whose chat no longer exists and says how many; a subagent whose chat exists is kept however old it is (until 2026-12-24 only the newest 200 were kept, for 30 days). Chats themselves are not removed unless `sessions.cleanup_days` is set (`0`, off, by default): then this step first removes chats nobody has used in that many days, with their subagents, and lists them. It never removes a pinned chat, a chat in a project, a chat with a turn running, or one whose subagent is running, waiting in the background or ran within the window; each removal is logged. `--dry-run` lists what would go. Each chat is judged twice: from the session list, then again from its file just before it goes, while this process's lock on its turns is held, so a reply saved, a pin or a project set, or a subagent started after the list was read keeps it (`--dry-run` makes the same second check). Another process on the same workspace (a TUI, `pasclaw agent`, a second gateway) does not take that lock: a save it makes in the instant between that second read and the delete can still be lost, and if it still has the chat open its next save writes the chat again, without the subagents and the transcript log that went.
   The step then removes saved chat pictures nothing names any more: files `img-<sha-256>.<png|jpg|gif|webp>` directly in `<PasClaw home>/chat-images/` (see [Gateway → Pictures](./gateway.md#pictures-on-the-openai-routes)) that no file in any workspace's `sessions/` directory names (the live `<id>.json`, the `<id>.orig.json` copy and the `<id>.log.jsonl` transcript, so a turn compaction or pruning took out of the live file still keeps its picture; saved subagent conversations; everything else there), and that are older than `maintenance.chat_images_days` (default 1, so a request still in flight keeps the picture it just saved). A picture any kept conversation names is never removed, however old the conversation or the picture; it goes only once the conversations naming it are gone, so with `sessions.cleanup_days` off it stays as long as they do. If any file there cannot be read, or a `.json` / `.jsonl` file does not parse (damaged, half-written), no picture is removed that run and the report says which file. Other names, subdirectories and links in `chat-images/` are never touched, and a link is never followed. The report gives how many went and their size; `--dry-run` counts them.
4. **Recurring.** What went wrong the same way in two or more sessions of the last 30 days, mined the way [`pasclaw learn`](./memory.md#pasclaw-learn--failure-mining) mines it: failures, and the misuses a tool pointed out in its own result (`grep_files` given a regex, a definition hunted by keyword guesses). Each is listed with its count, its tool, a sample, and the `§ANCHOR` it has in `SCARS.md` (the operator's name for it if they renamed it). One that `SCARS.md` does not have yet gets an anchor there, so the file stays current without anyone running `learn --write-scars`. Anchors already in the file, and anything the operator wrote under them, are left alone. What a tool only quoted (a file it read, a memory search that found `SCARS.md`) is not counted, and credentials in a sample are masked before it is written; see [`pasclaw learn`](./memory.md#pasclaw-learn--failure-mining).
5. **Skills.** Installed skills, how many are callable, which callable ones no session invoked in `maintenance.unused_skill_days` (default 30), and pairs whose name and description overlap enough to be the same skill twice. Reported, never removed: `pasclaw skills remove` is the operator's call.
   **Guided runs.** When [guided runs](./guided-runs.md#which-models-get-it) are on, one line per model over the same 30 days: guided turns, in how many the guide did something (rule fires, gate nudges, failed reviews) and the review tokens. A model with 10 or more guided turns where it never did anything is called out, with how to leave it unguided (`"enabled": "auto"` or `"models"`). Lines of `workspace/guide/turns.jsonl` older than 30 days are dropped (not in a dry run).
6. **Review** (`--review`, or `maintenance.review: true`). One call to `background_model` with the report so far, asking for at most 200 words: what went wrong, one or two changes for tomorrow, what in the always-loaded files should move out. The "dream log". Off by default because it costs a call.
7. **Backup** (`--backup`, or `maintenance.backup: true`). [`pasclaw backup`](./backup.md) with rotation.
8. **Report.** Everything above as Markdown at `workspace/memory/maintenance/<date>.md`. That directory is under `memory/`, so `memory_search` reaches past reports, and it is not one of the always-loaded files, so they never cost prompt space.

`--dry-run` does steps 2 to 5 and counts for 1, deleting nothing, calling no model, writing no file: the recurring patterns are listed with how many new anchors a real run would add, and `SCARS.md` is not touched. The exit code is 2 when the report carries warnings (a fact store that would not open, a backup that failed), 0 otherwise.

## Config

```json
"maintenance": {
  "auto": true,
  "at": "03:00",
  "keep_superseded_days": 30,
  "unused_skill_days": 30,
  "chat_images_days": 1,
  "review": false,
  "backup": false
},
"background_model": "claude-haiku-4-5-20251001"
```

`auto` and `at` are when the gateway runs the pass on its own (see [When it runs](#when-it-runs)). The flags override the other keys for one run. `background_model` is what the review runs on; empty falls back to `fast_model`, then the main model (see [Configuration](./configuration.md)).

## What it will not do

- Rewrite `MEMORY.md`. It says which file is over budget and by how much; moving lines out is a judgement call the operator or the agent makes with the file open.
- Remove a skill. Same reason.
- Change an entry in `SCARS.md`. It adds anchors for patterns the file lacks; Root cause, Do and Do NOT are the operator's to fill in.
- Delete active facts, however old. Only expiry and supersession retire a fact.
- Spend money on its own. The nightly pass makes no model call and takes no backup unless `review` or `backup` is on.
