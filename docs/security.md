# Security and sandbox

PasClaw's filesystem and shell tools are guarded by an opt-in workspace boundary plus a shell denylist that is on by default. With the local backend these are guard rails against mistakes, not a sandbox: they read shell commands, not what a Python script does ([What the shell rules read](#what-the-shell-rules-read)); the Docker backend is the boundary. Source: `src/pkg/tools/PasClaw.Tools.Sandbox.pas`.

This page is about PasClaw's own guard rails. For an agent that sweeps *your app* for security holes and fixes them, see the Security Engineer in [teams](./teams.md#security-a-sweep-that-stays-fixed). It works inside these rails, denylist included: its role searches for `eval(` with `grep_files` because the shell refuses any command with that word in it.

## Configuration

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

| Field | Default | Effect |
|---|---|---|
| `restrict_to_workspace` | `false` | When `true`, `fs_read` / `fs_write` / `fs_list` / `fs_edit_hashline` / `fs_grep` refuse paths outside `workspace`. `shell_exec` refuses absolute paths outside it AND tokens containing `..`, pins the shell's cwd to the workspace, and bans `cd` / `chdir` / `pushd` / `popd`. With the local backend, `execute_code` then writes shell by default, and a script in Python, node, PHP or Pascal, or a shell command that starts an interpreter, asks first ([What the shell rules read](#what-the-shell-rules-read)). |
| `allow_read_outside_workspace` | `false` | When `true`, reads are allowed anywhere even while writes stay restricted. Useful for letting the agent pull from `/usr/include/` while still locking down writes. |
| `workspace` | `""` (cwd at startup) | Absolute path the agent may operate inside. Empty means "use the current working directory at the time `pasclaw` was invoked". |
| `allow_read_paths` | `[]` | **PCRE regex** patterns that *also* count as readable. Same syntax picoclaw's `tools.allow_read_paths` accepts — anchors (`^` `$`), character classes, alternation. |
| `allow_write_paths` | `[]` | Same for writes. |
| `custom_shell_deny` | `[]` | Extra substrings appended to the built-in shell denylist. Case-insensitive. |
| `protected_paths` | `[]` | Glob patterns of files the agent must not change: `write_file`, `append_file`, `edit_file`, `fs_edit_hashline`, `apply_patch` (delete and move too) and the other file tools that write refuse them with *"…is protected by the operator; don't change it. If it conflicts with your task, say so in your reply."* A pattern without `/` matches the file name in any folder (`*.lock`); one with `/` matches the path from the workspace (`tests/p1_test.php`, `tests/**/*.php`), or the absolute path when it starts with `/` or a drive letter. `*` stays within a folder, `**` crosses folders, `?` is one character; case-insensitive on Windows. **File tools only:** `shell_exec` and `execute_code` can still change these files (`sed -i`, `>`, a script); for that, use the shell denylist or a read-only mount. |
| `shell_deny_enabled` | `true` | Master switch for the shell denylist. Set `false` only for trusted automation — doing so re-enables `sudo`, `rm`, `dd`, `mkfs`, `$( )`, `curl \| sh`, `format c:`, PowerShell `-EncodedCommand`, etc. |
| `block_private_networks` | `true` | `web_fetch` refuses URLs whose host resolves to a private / loopback / link-local IPv4 (RFC1918, `127.0.0.0/8`, `169.254.0.0/16` — including the cloud-metadata endpoint `169.254.169.254`, CGNAT, IETF-reserved). Initial URL and every redirect hop both checked. See `PasClaw.Net.SSRF`. |

`PasClaw.Tools.Regex` wraps FPC's `RegExpr` and Delphi's `System.RegularExpressions` behind one call so `allow_*_paths` patterns are full PCRE on either toolchain. Invalid patterns return `False` (the sandbox falls through to the workspace boundary) rather than crashing.

## Permissions (ordered rules)

The sandbox above says what is *possible*. The permissions list says what the agent may do *without asking*. It is one ordered list of rules, in `config.json`:

```json
"permissions": [
  {"tool": "shell_exec",  "effect": "ask"},
  {"tool": "shell_exec",  "resource": "git status*", "effect": "allow"},
  {"tool": "shell_exec",  "resource": "git diff*",   "effect": "allow"},
  {"tool": "shell_exec",  "resource": "git push*",   "effect": "deny"},
  {"tool": "fs_write",    "resource": "*/secrets/*", "effect": "deny"},
  {"tool": "github__*",   "effect": "ask"}
]
```

- `tool` is a case-insensitive glob over the tool name (`*` any run, `?` one character). `resource` is an optional glob over the call's primary resource: the **command** for `shell_exec` / `shell_background`, the **script** for `execute_code`, the **url** for `web_fetch` / `memory_fetch`. Every other tool yields its `path` argument, or failing that its `url`, or failing that its `command` — so a resource rule reaches the whole file family (`read_file`, `write_file`, `append_file`, `edit_file`, `list_dir`, `grep_files`, `find_files`, their `fs_*` aliases), `kb_get`, and an MCP server's tools, without PasClaw being taught their names. A tool with none of those three has no resource and matches on `tool` alone. `apply_patch` is the one deliberate gap: its paths are inside the patch body, several of them, so scope it by tool.
- **Last match wins.** Put the broad rule first and the exceptions after it. No matching rule means no opinion: the call goes through the gates that already existed (plan mode, the denylist, the family switches), so an empty list changes nothing.
- `deny` refuses the call. The model sees a result that names the rule and tells it not to retry.
- `ask` pauses the turn until a human answers: **allow once**, **allow for this session** (remembered per session for that tool + resource), or **deny**. The TUI asks in its footer (`Y` once, `S` session, anything else deny); the line REPL asks on stdin; the gateway shows it as a card in the web UI chat that is running the turn (Allow once / Allow for this chat / Deny) and publishes a `permission_request` desktop event, then waits for `POST /v1/permissions/<id>`; editors over ACP get `session/request_permission`; the `TPasClawAgent` component fires `OnAsk`. With nobody to ask (a cron run, a piped `pasclaw agent`, an API call with no web UI chat or desktop, a question nobody answered in time) an `ask` rule **refuses**, and the refusal says nobody answered rather than that the user declined. It never silently becomes allow. `permissions_ask_timeout_sec` (default 300) bounds the wait. A question belongs to the turn that raised it: when a streamed turn's client stops it or goes away (Stop, Esc twice, the window closed), a question that is up is **withdrawn** within a quarter of a second (`permission_resolved`, and `POST /v1/permissions/<id>` answers 404), and one that was about to go up is not asked -- the gateway watches the stream for a third of a second before showing a question, because a client told to stop acts on it when the call is announced. Nobody can then allow a tool for a turn that has ended. Covered by `make test-stop-before-ask-e2e`.
- **One prompt at a time** on the TUI and the CLI. Tool calls dispatch in parallel, so a single batch can contain two ask-gated calls; on a surface with one footer and one stdin they are presented in turn, and the second waits for the first to be answered. Only the web UI shows several at once — its requests carry ids and are answered individually. The answer you give always belongs to the request you were shown.
- `allow` is only an opinion. The shell denylist and the workspace boundary still run inside the tool.

**Policies.** `<home>/policies.json` holds a second list of the same shape (`{"permissions": [...]}` or a bare array). It is evaluated **first**: a policy `deny` is final, a policy `ask` outranks a config `allow`, and a policy `allow` can still be tightened by the config list. The gateway's `PUT /v1/config` writes `config.json` only, so a web UI session can edit its own `permissions` but cannot touch the policies.

The file is re-read whenever its modification time **or size** changes, and a read that cannot be used — unreadable, truncated, not JSON, no `permissions` array — **keeps the rules already in force** rather than clearing them. That matters because the file a team gateway owns is the file that gets rewritten under a running agent: a non-atomic write must not open a window with no denies in it. `pasclaw permissions list` warns when what is in force is not what is on disk. The two ways to clear the rules are both explicit: an empty array, or deleting the file.

**Built in: a standing agent's tools ask.** The board tools (`task`,
`rule`), the `agent` tool and the desktop tool's `team_up` action are
a team's own (`project` is not: it is how any chat builds the user's apps,
it writes only their `projects/` folder through the same sandbox check as
the file tools, and the rules above apply to it as to them); on a turn that is not a standing agent's, a call to one that
no rule has an opinion on is treated as `ask`, with the reason saying what
the chat wants. `team_up` is asked on every turn, a standing agent's
included. An `allow` rule (or the old `desktop_tools_enabled` /
`agent_tools_enabled` switches) answers yes in advance; a `deny` refuses as
always. A standing agent's turn is never asked about its own tools. The
gate marks the call it passed, and the tools refuse a call that did not
come through it — PasClaw's MCP server runs tools directly and has nobody to
ask, so the board and agent tools are not exposed there and `team_up` is
refused. A subagent's copied registry keeps the question.

### Ask-before level

`permissions_ask_before` is one switch over all of the above for when a person is asked at all. It is in the web UI under Settings › Tools & sandbox › Permissions as **Ask before**.

| Level | What is asked |
|---|---|
| `important` (default) | What the rules above ask about (`ask`), and the built-in consent questions. Everything else goes ahead. |
| `always` | Every call to a tool that is not read-only — file writes and edits, shell commands, messages, MCP tools — whatever an `allow` rule says. Reads and searches are not asked about. It is the line plan mode draws between tools. *Allow for this session* still covers a repeat of the same tool and resource in that session. |
| `never` | Nothing. A config `ask` rule and a built-in consent question (the desktop's click and type included) go ahead. For runs nobody watches. |

What the level cannot do:

- **`never` does not override a refusal.** A `deny` rule, plan and SPACE mode, the shell denylist, the workspace boundary and the SSRF guard refuse as before. An `ask` in `policies.json` is still asked: that file exists so that `config.json`, where this setting lives, cannot loosen it. `workflow_save` keeps its own switch (`workflows_auto_approve`) at `important` and `never`: an agent-saved workflow nobody approved is staged, not saved.
- **No answer means no**, at every level. An ask that times out (`permissions_ask_timeout_sec`), is declined, has its chat closed on it, or finds nobody to ask is a refusal; the tool does not run and the model is told. So `always` on a turn nobody is watching — a cron job or an API call with no web UI or desktop connected — refuses every change rather than making it.

**The exact action.** An ask shows what would run: the tool's name and every argument it was called with, one per line (`action` on `GET /v1/permissions`, the `permission_request` event and the chat stream). A multi-line string continues indented under its argument; a value over 4,000 characters is cut and says how many characters were left out. The web UI's card and the web desktop's Needs you list draw it as text; the CLI and the line-mode TUI print it under the prompt. The full-screen TUI footer shows the tool and its resource on one line.

Saved through `PUT /v1/config` (or Settings), the level applies to the next tool call with no restart; a word that is not one of the three is refused with a 400. In a hand-edited `config.json` a wrong word is logged and the level in force is kept. The rule list and the timeout still take effect on restart.

`pasclaw permissions list` prints both lists in evaluation order and the level; `pasclaw permissions test shell_exec "git push origin main"` prints the decision and the rule that made it.

**Subagents and the mode gates.** `spawn`, `spawn_background` and `spawn_send` are mutating by category, and are the three tools the plan and SPACE gates let through. They carry the gate instead of meeting it: under a turn that is refusing mutating tools, the child they start (or continue) runs in plan mode, where the same gate refuses its mutating calls; a call that asks for a looser mode, or for a worktree, is refused. Every other tool of the family (`spawn_cancel`, `shell_background`) is still refused in plan mode. The permission rules, ask-before level and hooks apply to these three as to any mutating tool. See [Tools → `mode`](./tools.md#mode).

**Saved subagents.** A subagent's conversation is saved in the workspace's `sessions/` directory and belongs to the chat that started it. `spawn_send`, `spawn_status`, `spawn_wait`, `spawn_list`, and `session_read` / `session_search` over subagent transcripts answer only that chat; from any other chat of the same gateway a handle, or the `_subagent_...` session id itself, reads as unknown. Every tool that takes a handle (`spawn_status`, `spawn_wait`, `spawn_cancel`, `spawn_send`) resolves it in one place that asks whose the job is, so the answer is the same wherever the job is found: on disk, in memory after its own chat brought it back, still running, or never saved. Another chat gets, word for word, the answer for a handle that does not exist, and cannot stop a job it does not own. This also closes a gap older than saved subagents: `spawn_status`, `spawn_wait` and `spawn_cancel` used to take any chat's handle. A turn with no session id reaches only what such turns started. **Deleting a chat deletes its subagents for good.** One still running is told to stop (it ends at its next step); its end, and the end of a follow-up run, write nothing back, because a run's end is saved only into a record that still exists, under the lock the delete takes. What the process still holds of them is out of reach of every tool, including a later chat that takes the same id, and their results are delivered to nobody. **The same holds when another process deletes the chat** (`pasclaw session delete`, a TUI, or a second gateway on the same workspace, while this one holds the subagent). No process is told directly; each learns it from the store. A chat's delete leaves a marker beside each conversation it removes (`_subagent_<handle>.gone`, holding only the time, written before the record goes and kept 30 days), and a process that holds a subagent looks at its record (one `stat`) at every step of the subagent's loop and wherever a chat's handle, list or result delivery finds the job. Record gone and marker there: the job is treated exactly as by the process's own delete. So a running subagent works on **until its next step at the latest** (the model call or tool round in flight finishes, no further one starts), and from the first lookup after the delete no chat reaches the copy in memory, the same id included. A job that ended more than 30 days ago and has lost its record is let go of without a marker, since none would be left. The check and the save are also safe between processes: a run's end and every delete (a chat's, the orphan sweep's from `pasclaw maintain`) hold `sessions/.subagents.lock` open exclusively for their duration, so a delete comes wholly before a save (nothing is written) or wholly after it (all of it goes); the operating system drops the lock when its holder dies. Not covered: a subagent the process holds with no record at all (never saved because its turn had no session id, or already swept as an orphan) is not told of another process's delete, only of its own; and a file removed by hand leaves no marker and reads as a sweep. The orphan sweep is deliberately not a delete: a record removed under a running job is not written again, the job is not stopped, and a follow-up to it says it is no longer saved. The check is the session id of the turn, so it is as strong as the gateway's own separation of chats: two clients that use the same session id are one chat. The files are stored like chat sessions, unredacted, and are kept for as long as the chat that started them (`sessions.cleanup_days`, off by default, can remove old chats and their subagents); see [Tools → Saved subagents](./tools.md#saved-subagents). A message queued for a running subagent (`spawn_send`) reaches it marked as its parent agent's, cannot change its mode or tools, and is refused from a read-only turn unless the subagent is itself in plan mode. **Over HTTP a subagent's conversation is not a session.** The gateway's HTTP API has one token and no notion of which chat a caller is, so a `_subagent_...` id cannot be scoped to its owner there; it is refused instead, in any letter case and percent-encoded. `GET`, `PUT`, `DELETE /v1/sessions/<id>`, `/export` and `/pin` answer 404, as for a session that does not exist. Any request that names one as its own session in `X-PasClaw-Session` (a chat turn on `/v1/chat` or `/v1/chat/completions`, `/v1/context`, `/v1/steer` and every other route) answers 400, and so does `/v1/steer` with the id in its body: nobody can chat into, rename, pin, overwrite or delete a subagent's file as if it were a chat. `/v1/sessions` and `/v1/sessions/search` never list one. The token holder still sees a subagent the process holds through `/v1/background/<handle>`, and can read the files on disk; a saved subagent goes when its chat is deleted, or when the sweep finds its chat gone. `make test-subagent-http-e2e`. A `persona` changes a subagent's role text and model tier only; modes, tools and the rule that a child never gets more than the turn that starts it are unchanged.

The permissions gate runs after the plan / SPACE mode gates and before the tool's own checks. Source: `src/pkg/config/PasClaw.Permissions.pas`, `PermissionGate` in `src/pkg/tools/PasClaw.Tools.ToolLoop.pas`.

## Built-in shell denylist

On unless `shell_deny_enabled: false`. It reads shell commands and shell scripts, and only those: see [What the shell rules read](#what-the-shell-rules-read).

### POSIX tokens

`sudo`, `su`, `rm`, `chmod`, `chown`, `pkill`, `killall`, `kill`, `shutdown`, `reboot`, `poweroff`, `halt`, `eval`, `mkfs`, `diskpart`.

Three of them have narrow exceptions, for the development work a model is asked to do (`src/tests/shell_process_rules_tests.pas` holds every allowed and refused case):

- **`chmod`** on files inside the workspace: `chmod +x run.sh`, `chmod -R u+w build`, `chmod 755 *.sh`. Only as a command of its own (not after `sudo`, `xargs`, `find -exec`, `env`, or inside `sh -c "..."`), with literal file names (no `$VAR`, `~` or substitution; a `*` / `?` pattern is expanded and every match checked), a mode that sets no setuid or setgid bit (`u+s`, `g+s`, `4755`, `2755` are refused; the sticky bit is fine), the options `-R` `-v` `-c` `-f` only (wherever they stand before a `--`: `chmod 755 f --reference=x` is refused), not in a command that changes directory anywhere (`cd`, `pushd`, `popd`, `chdir`, `source` or `.`: `cd /tmp && chmod 777 x` would run where the check did not look), and every path resolved through symlinks first: a link in the workspace that leads out is outside. A relative path is read against the command's `cwd`. Output redirected only to `/dev/null` or the other stream. Anything else is refused as before, and the refusal says what would pass.
- **`kill`** of a process the agent started: `kill 4242`, `kill -TERM 4242`, `kill -0 4242`, with literal pids only: the signal (`-SIG`, `-s SIG`, `-n N`) only in the first place, then an optional `--`, then pids above 1, so `kill -TERM -12345 4242` (a process group) is refused. A process counts as the agent's when it was started by this PasClaw process through `shell_exec`, `shell_background` or `execute_code` (they carry `PASCLAW_AGENT_PROC=<id>` in their environment, which is how one that left the shell's tree with `(cmd &)` or `setsid` is still found; `shell_background` jobs are also noted by pid, for systems without `/proc`). `kill -1`, `kill -- -<pgid>`, `kill %1`, `kill $PID`, `kill $(pgrep ...)` and `xargs kill` stay refused. **`pkill` and `killall` stay refused**: they match by name, and the name is everyone's. The refusal points to `shell_processes`.
- **`$'...'`** (ANSI-C quoting) is decoded the way bash decodes it, and the decoded command is what is checked: `curl --data-urlencode $'a=Red\nBlue'` runs, `$'\x72\x6d' -rf x` is refused as `rm`, and a decoded backtick, `$(`, `| sh` or `sudo` is refused like the plain one. `$'` inside other quotes with no backslash before the next quote is text (`grep -v '^$'`); one with a backslash after it, or a `$'` left open, cannot be decoded safely and is refused as before.

### The agent's processes: `shell_processes`

`shell_processes` lists the processes the agent started (`{"action":"list"}`: pid, parent, command line) and stops one or all of them (`{"action":"stop","pid":4242}`, `{"action":"stop","match":"php -S"}` for every one whose command line has that text): the process and every descendant are taken first, then each gets SIGTERM, children first, and whatever is left after up to 2 s gets SIGKILL (so `sh -c 'sleep 60 & wait'` does not leave its sleep behind when the `sh` dies first). It can stop nothing else: a pid that is not one of the agent's is refused. What the agent starts in the background -- a `shell_background` job, or a dev server left running with `&` -- **is kept across turns and sessions** (a server started in one turn is used by the next), and **is stopped when the gateway (or `pasclaw serve`) stops**, however it was started. A `shell_background` job is still bounded by its own timeout. With the Docker backend the processes are in the container, and these tools do not reach them.

### Descriptors a command inherits

A command the agent runs inherits stdin, stdout and stderr and nothing else. Before PasClaw starts a program it closes every other descriptor in the child (Linux `close_range`, else each up to the descriptor limit), and the gateway's listening and client sockets are marked close-on-exec (POSIX) or not inheritable (Windows). Before, a `php -S` started by `shell_exec` held the gateway's listening socket, so a restarted gateway could not listen on its own port while the server ran.

### Windows tokens

`del`, `erase`, `rd`, `rmdir`, `format`, `attrib`, `takeown`, `icacls`, `runas`.

### cwd-change tokens (when `restrict_to_workspace`)

`cd`, `chdir`, `pushd`, `popd`. Any token containing `..` is also rejected.

### Substrings

`dd if=`, `:(){:|`, `<<EOF`, `$( )`, `${ }`, `$'` (when it cannot be decoded: see above), backticks, `| sh`, `| bash`, `apt install/remove/purge`, `yum install/remove`, `dnf install/remove`, `npm install -g`, `pip install --user`, `docker run/exec`, `git push`, `git force`, `format c:`.

A pipe into `sh` / `bash` (also `/bin/sh`, `/bin/bash`, `.exe`) is matched as a whole word, so `a|shuf` or the `|shoot` of a regex alternation is not one; `dd if=`, `sed -i`, `truncate -s`, `apt …`, `git push/force`, `del /f|/q|/s`, `rd /s` and `format c:` are matched from the start of a word (`add if=`, `used -i` pass; `gdd`, `gsed`, `$1dd` do not). Quoted text is always read. Details in [tools.md](tools.md#shell_exec).

### PowerShell (matched lowercased)

`powershell -e/-en/-enc/-ec`, `-encodedcommand`, `iex (`, `invoke-expression`, `[convert]::frombase64`, `[text.encoding]`, `.getstring([byte[]`, `set-executionpolicy`.

### Device writes

`> /dev/sd*` / `/hd*` / `/vd*` / `/xvd*` / `/nvme*` / `/mmcblk*` / `/loop*` / `/md*`.

### Always-safe paths

`/dev/null`, `/dev/zero`, `/dev/{,u}random`, `/dev/std{in,out,err}` — picoclaw's `safePaths`.

## What the shell rules read

The denylist and the workspace shell rules (no `cd`, no `..`, no absolute path outside the workspace) read **shell text**: a `shell_exec` or `shell_background` command, a shell skill, and an `execute_code` script whose language is bash or PowerShell. They read nothing else:

- An `execute_code` script in Python, node, PHP or Pascal is not checked against the denylist at all. Its text is checked against the workspace rules, which a program gets round without trying (`os.chdir`, a path built from parts).
- A shell command that starts an interpreter (`python3 build.py`, `node x.js`, `perl -e ...`) is read; what the interpreter then does is not. bash can start any of them.

So with the **local** backend these rules are guard rails against mistakes (a model reaching for `rm -rf`, or wandering out of the project), not a sandbox. For work you do not trust, the boundary is `shell_backend: docker` ([below](#docker-shell-backend)): whatever a script does, it does in the container.

What PasClaw does about it depends on the setup:

| Setup | `execute_code` with no `lang` (Automatic) | Python, node, PHP and Pascal scripts; interpreters started from the shell |
|---|---|---|
| Docker backend | Python when `python3` is in the image, else bash | Run. The container is the boundary. |
| Local, `restrict_to_workspace` off (the default) | Python when a working Python is found, else the shell | Run. No boundary was asked for; the denylist still reads the shell. |
| Local, `restrict_to_workspace` on | The shell: bash, PowerShell on Windows | **Ask first.** |

Turning `restrict_to_workspace` on says the agent should stay in the workspace, and a Python script is not held to that. So in the third setup:

- **Automatic is the shell**, whether or not Python is installed, so the model is not sent round the rules as its normal path.
- **A script in another language asks first**: an `execute_code` call that would run as python, node, php or pascal, however the language was chosen (`lang`, or `execute_code.default_lang` set to one of them: the setting is kept, and each script asks).
- **A shell command that starts an interpreter asks first**, in `shell_exec`, `shell_background`, a shell skill, and a bash or PowerShell `execute_code` script: `python` / `python3` / `python3.11` / `pythonw` / `py` / `pypy` / `ipython`, `node` / `nodejs` / `deno` / `bun`, `perl`, `ruby`, `php`, `lua` / `luajit`, `instantfpc`, `tclsh`, `osascript`, `Rscript`. The name is matched as a whole word where a command stands. A mention is not a start: `grep python notes.txt`, `echo "python"`, `cat python-notes.txt`, `cat nodes.json`, `git log --grep=python`, `find . -name "*.py"`, `echo node > x` are not asked about, and neither is a question about one (`which python3`, `command -v python3`, `man python3`).

What the check resolves to find "where a command stands":

| Written as | Read as |
|---|---|
| `ls && python3 x.py`, `a; b`, `a \| b`, a new line, `( )`, `{ }`, `$( )`, backticks, `<( )` | each part is a command |
| `/usr/bin/python3`, `C:\Python312\python.exe`, `"python3"` | the name without its path, `.exe` and quotes |
| `PYTHONPATH=lib python3 x.py`, `if`, `then`, `do`, `while`, `!` | the command after the assignments or the keyword |
| `env`, `timeout`, `nice`, `ionice`, `chrt`, `taskset`, `stdbuf`, `nohup`, `setsid`, `time`, `command`, `exec`, `xargs`, `watch`, `parallel`, `busybox`, `doas`, `wsl`, in any order and by path | the command they run, past their own words: options, the word an option takes (`env -u NAME`, `timeout -s KILL`, `nice -n 5`, `ionice -c 2 -n 0`, `xargs -I {} -P 4`, `exec -a name`), `--opt=value`, `--`, `NAME=value` after `env`, and their own arguments (`timeout 5`, `chrt 10`, `taskset 0x3`). After an option the table does not know, the next word is read as the command if it is an interpreter, a shell or another wrapper, and otherwise the word after it is read as the command too |
| `env -S "python3 x.py"`, `--split-string=...` | the string is a command line |
| `find ... -exec` / `-execdir` / `-ok` | the command after it |
| `sh -c "..."`, `bash -lc '...'`, `env bash -c "..."`, `cmd /c ...`, `powershell -Command "..."` (any beginning of `-Command`), `powershell python x.py`, `watch "..."` | the string, or the rest of the line, is read as commands |
| `bash <<EOF`, `env bash <<'EOF'`, `timeout 5 sh <<EOF`, `VAR=1 bash -s <<EOF` | the here-document is commands, and is read. One fed to `cat`, `tee`, `grep`, `git` and other commands known to read data is text and is not read. One fed to a command the check does not know is read |
| `bash <<< "python3 x.py"` | the here-string is commands, by the same rule |
| `start [/b] [/wait] ["title"] [/d dir] cmd`, `call cmd`, `& cmd`, `Start-Process [-FilePath] cmd` | the command, past the title, the switches and the named arguments |

`sudo`, `eval`, `Invoke-Expression` and a pipe into a shell are refused by the denylist before any of this.

The question is the one a `permissions` `ask` rule asks ([above](#permissions-ordered-rules)), with its own reason: *restrict_to_workspace is on, and a python script is not read by the shell safety rules or held to the workspace. Allow this script?* **Allow once** runs that call; **allow for this session** also covers the same script or command again in that session; **deny** refuses it. How it meets the rest:

- **Nobody to ask means no.** A cron or heartbeat run, a piped `pasclaw agent`, an API call with no web UI chat or desktop, PasClaw's MCP server, a workflow step outside a turn, and a subagent (which has no asker of its own) are refused. The refusal gives the reason and what to do instead: write it as a shell script and use the file tools, set `shell_backend` to `docker`, or turn the restriction off.
- **An `allow` rule does not answer it.** The rule list is consulted before the tool runs; this question is asked inside the tool, once it knows what would run, like the desktop's click. A `deny` rule refuses before it.
- **Ask-before `never` lets it through**, as it does every built-in question; that level is for runs you have decided not to watch. With `always`, the one question that level asks about the call covers it.
- A command the denylist or the workspace rules refuse is refused as before, and is not asked about.

**It is still a guard rail.** The check reads the text of a command; it does not run it. It sees an interpreter started by its own name, through the forms in the table. It does not see one under another name (a copied or symlinked binary, a compiled helper, a `#!` script run as `./tool`), one whose name is built at run time (`$PY x.py`, `$(which python3) x.py`), a script file a shell is given (`bash build.sh`, `source x`), a program that runs code for you (`make`, `npm run`, `pytest`, `awk`'s `system()`, `ssh`), or a wrapper it has no table for. It errs toward asking: a here-document fed to an unknown command is read as commands, so a line of prose there that begins with `python` asks. If any of this matters, use the Docker backend: there the container holds whatever runs, and nothing needs to be recognised.

`GET /v1/execute-code/langs` says which case is in force: `auto_reason` is `docker_python`, `docker_no_python`, `local_python`, `local_no_python` or `local_restricted`, and `gated_langs` lists the languages that ask (empty unless `local_restricted`). The tool's description, the `lang` enum, the system prompt and Settings say the same. Both settings are read at start, so a change to `shell_backend` or `restrict_to_workspace` takes effect, on every one of these, at the next restart (a workspace switch re-reads the restriction at once).

## Scripts and skills go through the same gates

Three paths used to reach a shell or a tool around the gates above, and no longer do:

- **`execute_code` scripts calling tools.** `pasclaw __tool <name>` inside a script now dispatches through the loop's own gate chain: plan-mode and SPACE-mode refusal of mutating tools, hooks, preflight, the promptware scan, the output cap. A subagent's script dispatches into the subagent's filtered registry, not the parent's.
- **`execute_code` scripts in the background act after the turn has ended.** A script sent to the background (see [tools](tools.md)) keeps calling tools through the same RPC channel, so tools can run when no turn of that chat is running and nobody is watching it. What bounds that: every call goes through the same gate chain as a foreground script's call, evaluated at the moment of the call -- permission rules and `policies.json` as they are then (a rule added after the script was sent away applies to its next call), the chat's current mode (plan mode refuses mutating tools), the workspace restriction, the promptware scan, the output cap, and only the tools the script could reach when it started. Hooks that outlive a turn run; a hook that belongs to one turn (the gateway's disconnect hook) does not. A call that needs asking is asked in the job's name on the event feed and refused when the ask times out (`permissions_ask_timeout_sec`); with no client connected it is refused at once. Unanswered is never allowed. Stopping the job refuses all further calls, whether or not the script's process can be killed (in a container it cannot); stopping the chat's turn does not stop the script; deleting the chat does. The channel's token is in the script's environment and in `<home>/run/` for the life of the job, which can now be longer than the turn (bounded by `shell_timeout_sec`); both go when the job ends. There is no cap on the number of tool calls a script makes, in the foreground or the background. The job's record and the gateway log list each background call (tool, arguments cut short, outcome), never the token.
- **Shell skills.** A `kind: shell` skill's rendered command passes `ShellAllowed` (the denylist and, under `restrict_to_workspace`, the path rules) and runs through the active shell backend, so with the Docker backend it runs in the container like `shell_exec`. Shell skills are `tcMutating`, so plan mode refuses them; prompt skills are read-only.
- **Workflow steps.** Each step of a [workflow](./workflows.md) — `workflow_run`, a `wf_<id>` tool, the web UI's Run, `POST /v1/workflows/<id>/run`, an MCP client — goes through the same gates as a direct call: these permission rules, plan and space mode, hooks, the promptware scan. In a turn an `ask` reaches the operator; elsewhere it is refused. A refused step fails the run. Before, steps called tools directly and a `deny` did not stop them. Before the agent's `workflow_save` takes effect you are asked in the chat; with nobody to ask it waits in the web UI's approvals list. The file tools cannot write a spec around that (`shell_exec` can, as with skills).
- **Hung commands.** Every shell *tool* path (`shell_exec`, `execute_code`, shell skills) is bounded by `shell_timeout_sec` (default 600). On expiry the whole process tree is killed — SIGTERM then SIGKILL, deepest first — and the tool reports `exit=124`. The same applies when a command is cancelled or floods past the 1 MiB output cap. Signalling only the shell would leave the compiler or test runner under it running after PasClaw had already reported the timeout. Descendants are found from `/proc` where it exists and from `ps -axo pid=,ppid=` where it does not (macOS, the BSDs); on Windows the kill is `taskkill /T /F`.

## Workspace pin

When `restrict_to_workspace=true`, `Tool_Shell` invokes `RunOneShot` with `WorkingDir = workspace` so the child shell starts inside the boundary. Combined with the `cd` token ban and `..` traversal check, a shell command has no relative-path escape — even if a future denylist gap let a command through, the shell still starts in the workspace, not wherever `pasclaw` was launched from. A program the shell starts is not held by this: see [What the shell rules read](#what-the-shell-rules-read).

## Worktrees move the boundary

A subagent spawned with `worktree: "<branch>"` runs with its sandbox workspace set to that worktree directory (per thread, bracketed around each tool dispatch; the parent's threads are untouched). Under `restrict_to_workspace` the child's boundary is therefore the worktree, not the parent checkout: it can edit its own branch and nothing else. Worktrees are created under `worktree.directory`, which the operator sets; by default they sit beside the repository, outside the parent's workspace, which is why the child needs its own boundary at all. `worktree_remove` with `force` discards uncommitted work, so it is a natural target for an `ask` rule in `permissions`.

**Under the Docker backend, git stays in the container.** The worktree tools run every git command through the active shell backend, including `git worktree add`, and that is deliberate: `fs_write` runs on the host, so a model could plant a `.git/hooks/post-checkout` or a smudge filter in `.git/config`, and a host-side checkout would run it outside the container. For the container's checkout to be the host's checkout too, the container bind-mounts the worktree directory at the same path. With the default location, beside the repository, that means a Docker session in a git workspace **creates an empty `<repo>-worktrees/` next to the repository** when the container starts. Set `worktree.directory` to a path inside the workspace to keep everything under the existing mount, or `worktree.enabled: false` to have neither. If a worktree still ends up somewhere the host cannot see it (Windows, or an unusual mount layout), `worktree_create` refuses it and undoes the registration and any branch it created, rather than returning an empty path.

## Known limitation: symlinks

Path canonicalisation uses `ExpandFileName`, which resolves `..` but not symlinks. Picoclaw's equivalent (`os.OpenRoot` in Go 1.24+) enforces the boundary at the syscall layer; PasClaw runs on FPC and Delphi RTLs that have no equivalent.

**Do not place symlinks inside `workspace` that point outside it** — they would let the agent escape.

## Docker shell backend

For a stronger boundary, set `shell_backend: docker`:

```json
"shell_backend": "docker",
"shell_backend_docker": {
  "image":      "python:3.12-slim-bookworm",
  "network":    "none",
  "privileged": false,
  "user":       ""
}
```

PasClaw spawns a per-session container at session start, `docker exec`s into it for every `shell_exec` / `execute_code` call, and stops it at session end. The workspace is bind-mounted at the **same path** inside the container, so `fs_read`/`fs_write` from the host process and `cat`/`tee` from inside the container reference the same files — operators inspect from outside with `ls ~/.pasclaw/workspace/`, no path translation.

**The image.** The default is `python:3.12-slim-bookworm` (about 50 MB more to download than `debian:bookworm-slim`, the default until 2026-12-24): a model writes Python first, and `execute_code`'s Automatic language under this backend is Python. It has `bash`, coreutils, `perl` and `python3` (with the `sqlite3` module). It does **not** have `curl`, `wget`, `git`, `jq`, the `sqlite3` command, `node`, `php` or a Pascal compiler, and PasClaw installs nothing at run time. Before the first script of a session PasClaw asks that session's container which of these it has (one `command -v` loop). The first answer there is for an image is kept as the image's: from then on the `execute_code` description and the `lang` list, which every session shares, name only what the image has. Each session's own answer decides what runs for that session and is never another's: `node` installed in one session's container is accepted there (ask for it by name: `"lang": "node"` looks again) and still refused in the others, and `python3` removed from one is not gone from the rest. A session's answer is forgotten when its container is started or stopped. `"lang": "node"` where there is no node is refused in one line that names the image and says how to change it, instead of `node: not found` and exit 127. To use another image, set `shell_backend_docker.image` (any image with `sh`; `bash` for `execute_code`'s default shell) and restart PasClaw: for example `node:22-bookworm-slim`, or your own image built `FROM python:3.12-slim-bookworm` with `apt-get install -y git curl jq sqlite3`.

**Who an upgrade moves.** A config that does not name an image moves to the new default. A config that names one keeps it, and that includes `debian:bookworm-slim` written out explicitly: until 2026-12-24 saving the config from the web UI, Studio or `pasclaw onboard` with the Docker backend selected wrote the default image into the file, so most existing Docker configs name the old image and **stay on it** until you change the line (the missing-interpreter message says how). From now on a save leaves `image` out when it is the default. A container already running keeps its image until its session ends; restart PasClaw (or end the session) to get a container from the new one.

**The first run downloads the image.** If the image is not on the machine, PasClaw pulls it before the session's first command, with no time limit, says so in the log before and after (`image ... is not on this machine -- pulling it`), and adds one line to that first command's output saying the wait was a one-time download. A failed pull is reported as that, with Docker's message. Pull it ahead of time with `docker pull python:3.12-slim-bookworm` if you would rather not wait in a chat.

Hardening win: even a model that escapes the `ShellAllowed` denylist, or writes its script in a language the denylist does not read, can only touch the container, not the host filesystem. That is why `execute_code`'s Automatic language is Python here whatever `restrict_to_workspace` says, and nothing asks first. `~/.pasclaw/config.json` (provider keys) is deliberately **not** mounted in.

**The tool callback crosses the boundary on purpose.** An `execute_code` script calls back into the agent's tool registry (`tool <name> '<json>'`, and the only route to a [code-mode](./mcp.md#code-mode) MCP server). The container's loopback is its own, so on a bridge network the callback listener binds the host's docker-bridge gateway instead and the container gets `host.docker.internal` mapped to the host. What that widens, and what it does not:

- The listener is on a docker-bridge address, not `0.0.0.0` — reachable from containers on this host's docker networks and from the host, not from the LAN. Under Docker Desktop (Windows, macOS) there is no such address on the host, and the listener stays on `127.0.0.1`, which Docker Desktop forwards `host.docker.internal` to.
- **Under a Windows or macOS host the script speaks to that listener itself** (2026-12-24): the host's `pasclaw` cannot run in a Linux container, so `execute_code` gives the script a small client ([Tools](./tools.md#tool-rpc-callback-tool--pasclaw-__tool)). Before: the same listener, the same address, the same token file in the same mounted directory, and a `tool` that failed because it named the host's executable. After: the same listener, address and token file, and a client that reads the file. Nothing is bound more widely, no new port is opened, the token check is unchanged, and the token still appears on no command line, in no environment variable (only the file's path is passed to `docker exec`) and in no log. A script could always read that file; it is how the callback works. What a call may do is still decided on the host, by the loop's gates.
- Every request carries a per-call random token. The discovery file holding it is written under `~/.pasclaw/run/`, which is mounted only into PasClaw's own container.
- The listener exists only for the duration of one `execute_code` call, on a fresh port and token.
- `"network": "none"` keeps the container off the network entirely. The callback then cannot work — `tool` fails to connect and code-mode MCP servers are unreachable from a script — which is the right trade if that is the posture you picked.

Onboarding asks once. CLI override `--backend docker|local` doesn't persist. Phase 1 wires this for `pasclaw agent` (interactive + one-shot) and `pasclaw heartbeat`; `pasclaw tui` / `pasclaw serve` / `pasclaw gateway` refuse `docker` cleanly until per-session container handoff inside those long-running surfaces lands. SSH backend is Phase 2.

## SSRF guard

`web_fetch` runs every URL — initial request and every redirect hop — through `PasClaw.Net.SSRF.IsBlocked`. The blocklist:

- RFC1918: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`.
- Loopback: `127.0.0.0/8`.
- Link-local: `169.254.0.0/16` (includes `169.254.169.254`, the AWS / GCP / Azure metadata endpoint).
- CGNAT: `100.64.0.0/10`.
- IETF-reserved: `0.0.0.0/8`, `192.0.0.0/24`, `192.0.2.0/24`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, `240.0.0.0/4`.

Set `block_private_networks: false` only when you actually need the model to reach private addresses (local development, intranet scraping) and have weighed the credentials-leak risk.

The check happens after DNS resolution — a hostname that resolves to a private IP is still blocked, so `mc.internal.example.com` pointed at `10.0.0.5` doesn't bypass the guard.

## Hashline race-safety

`fs_edit_hashline` patches carry a `¶path#hash` header. The `hash` is computed over the file's current bytes. If the file changed since the model read it, the hash in the patch won't match and the edit aborts without writing — no torn patch, no partial-apply.

This is the "race-safe" property: when the agent reads, summarises, then writes, the writeback might race against another process editing the same file. Hashline catches the conflict and surfaces it as a tool error the model can react to (e.g. re-read and re-patch).

## Gateway bearer token

The HTTP gateway has no token by default, and the OpenAI-compatible endpoints ignore the `api_key` field. Its safety is binding to `127.0.0.1` (loopback). Loopback alone is not enough, because a web page the operator visits runs on the same machine. So a token-less gateway refuses the two things only a web page does: an `Origin` from another site, and a `Host` that is a domain name other than `localhost` or a configured one (DNS rebinding). Everything else, including IP addresses, gets in as before. One narrow exception: a generated app's sandboxed frame has an opaque origin, so its ES modules and fetches of its own files arrive with `Origin: null`; a `GET` under the app's keyed URL (`/apps/<project>/~<key>/`, a per-project HMAC under a per-process random secret that only `GET /v1/apps/<project>` hands out) is let through for that origin and answered with `Access-Control-Allow-Origin: null`, and nothing else is -- see [Desktop § The frame key](./desktop.md#the-frame-key). See [Gateway § Authentication](./gateway.md#authentication). A `gateway.token` that is a `${VAR}` marker whose variable is not set is no token, not the marker's text. Operators who use `--addr 0.0.0.0` without a token are exposing an agent loop, shell and files included, to anyone who can reach the port; the startup log says so.

For network-bound deployments, set `gateway.token` (or `$PASCLAW_GATEWAY_TOKEN`):

```json
"gateway": {
  "bind_addr": "0.0.0.0",
  "token":     "sk-pasclaw-<shared-secret>"
}
```

Every non-exempt route then requires `Authorization: Bearer <token>` (or `?token=<token>`). Exempt: `/`, `/v1/health`, `/v1/version`, `/webhooks/*`. See [Gateway](./gateway.md#authentication) for the full contract including the `gateway:authed` identity stamp `allow_senders` can gate on.

The check is constant-time. For higher-assurance auth, terminate TLS + mTLS at a reverse proxy and run PasClaw loopback-bound.

## TLS

All HTTPS provider and MCP calls go through `PasClaw.Providers.HTTP`. PasClaw refuses to connect to TLS endpoints when no TLS library loads — there's no plaintext fallback path that could be misconfigured into a downgrade.

**Linux (FPC builds).** At the first HTTPS request the process picks a TLS backend, once (`PasClaw.Net.TLS`): the system's OpenSSL 3 or 4 through [TaurusTLS](https://github.com/JPeterMugaas/TaurusTLS) (`openssl3`), else an OpenSSL 1.0.2 pair next to the binary or in `PASCLAW_OPENSSL_DIR` through Indy's own handler (`openssl10`), else the system's libcurl (`curl`, opened at run time; for everything that goes through `PasClaw.Providers.HTTP` — the relay worker, `agent --attach` and the email channel are Indy's own connections and use openssl3 or openssl10). `PASCLAW_TLS` names the backends to try and their order (default `openssl3,openssl10,curl`); `pasclaw doctor` reports the one in use.

- **openssl3 and curl**: TLS 1.2 or 1.3. The server's certificate chain is checked against the system's CA store (OpenSSL's default verify paths; libcurl's default), and its host name with it. `PASCLAW_CA_FILE` or `SSL_CERT_FILE` names a PEM file to trust **instead** of the system store (a private CA, a TLS-intercepting proxy). `PASCLAW_TLS_INSECURE=1` turns the checks off. A `PASCLAW_C2W` build has them off unless a CA file is named: its in-browser proxy re-signs every site.
- **openssl10**: TLS 1.2, and — as before — **no certificate check**: Indy's handler does not verify the server.

**Windows, macOS and Delphi builds** (every target, Delphi's Linux64 included), DOS, XP: Indy's handler on OpenSSL 1.0.2, TLS 1.2, no certificate check — unchanged. FreePascalOS: its `libtls`, with certificate checks (`SSL_CERT_FILE` / `PASCLAW_CA_FILE`, `PASCLAW_TLS_INSECURE`).

## Channel sender identity

Every channel tags inbound messages with a canonical `<platform>:<id>`:

- `slack:U12345`
- `telegram:5551234`
- `matrix:@eli:matrix.org`
- `email:eli@example.com`
- `irc:eli`
- `discord:9876543210`
- `cli:$USER`

Configure an allowlist:

```json
"allow_senders": ["slack:U-eli", "telegram:*", "cli:*"]
```

Patterns are exact ids or `<platform>:*` wildcards. `*` allows anyone (escape hatch). Empty array (default) = no gate.

Each channel calls `IsAllowedSender` before invoking the agent — non-matching senders are dropped at the boundary with a log line, the model never sees them. Identity rides on `TToolLoopConfig.Identity` from the channel boundary down through hooks and audit logs, so embedder hooks can gate behaviour per-sender.

## `--no-tools` (the strongest option)

Disables the tool registry entirely, so neither `fs_*` nor `shell_exec` is registered. The system prompt automatically reflects this (no SKILLS section, no "ALWAYS use tools" rule). Pair with `--no-mcp` and `--no-hashline` for the absolute minimum exposure.

```sh
pasclaw agent --no-tools --no-mcp --no-hashline -m "explain monads"
```

## See also

- [Tools](./tools.md) for the tool catalog and promptware defense.
- [Configuration](./configuration.md) for the broader config surface.
- [Channels](./channels.md) for `allow_senders` and per-channel identity formats.
