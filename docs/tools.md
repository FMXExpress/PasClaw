# Tools

PasClaw exposes a fixed set of tools to the model on every turn (plus MCP-bridged tools when MCP servers are configured, plus `skill_<name>` tools from registered skills). Source: `src/pkg/tools/`.

## Catalog

| Tool | What it does |
|---|---|
| `fs_read` | Read a file, return hashline-formatted text (`¶path#hash` header + LINENO-prefixed body). |
| `fs_write` | Write a file. Refuses missing `content` (truncated tool-call signal). |
| `fs_list` | List a directory. |
| `fs_grep` | Recursive substring search. Returns hashline-formatted matches. |
| `fs_edit_hashline` | Apply a hashline patch (line-anchor + file-hash header). Race-safe: stale patches abort without writing. |
| `shell_exec` | Run a shell command. Output capped at 1 MiB (the command runs on; the rest is dropped and the result says so); stdin is empty; denylist-gated. |
| `shell_processes` | List or stop the processes the agent started (`shell_exec`, `shell_background`, `execute_code`, and what they launched: a `php -S` left running with `&`). `{"action":"list"}`, `{"action":"stop","pid":N}`, `{"action":"stop","match":"php -S"}`. They outlive the turn and are stopped when the gateway stops. See [Security](./security.md#the-agents-processes-shell_processes). |
| `execute_code` | Run a multi-line script: bash, PowerShell, Python or JavaScript (node); the default comes from `execute_code.default_lang`. Same sandbox as `shell_exec`. |
| `web_search` | DuckDuckGo / Brave / Tavily / SearXNG / Perplexity / Gemini-grounding (6 providers). |
| `web_fetch` | HTTP GET → readable plain text. SSRF-guarded. Off by default. |
| `memory_search` | SQLite FTS5 BM25 (+ optional hybrid vector) over `workspace/memory/*.md` and `MEMORY.md`, plus the distilled fact store. |
| `memory_write` | Record one durable fact in the distilled-memory store. Mutating: refused in plan mode, and off the MCP surface unless `--mcp-allow-write`. |
| `memory_fetch` | Fetch a URL and write it to `workspace/memory/fetched-*.md` (URL auto-dedup within 24h). |
| `session_search` | FTS5 over every saved session under `workspace/sessions/`, one row per message of its record (the transcript log, so a compacted conversation's earlier turns too). A hit names the session, the message's number and a snippet; `session_read` opens it there. |
| `kb_search` | FTS5 + optional vector over the operator-curated knowledgebase. |
| `kb_get` | Expand a `kb_search` citation into full chunk text ± neighbouring chunks. |
| `vault_search` / `vault_get` | Search + read pasclaw.dev Code Vault entries (Object Pascal samples). Opt-in. |
| `send_message` | Post to a named operator-configured channel (Discord / Slack / Teams / generic webhook / LINE / WhatsApp). |
| `tool_output_get` | Retrieve the verbatim bytes of a previously condensed or truncated tool result by handle. |
| `spawn` | Run a focused subagent (filtered tool registry + specialist system prompt). Returns its report, and a handle, when the subagent's loop returns. Optional `mode` and `context`. |
| `spawn_background` | Same, asynchronous. Returns a handle; parent loop keeps working. |
| `spawn_send` | Send a subagent a follow-up message. Finished, it runs again with its conversation intact (saved, so after a restart too); still running, the message is queued for its next step. |
| `spawn_list` | The subagents this chat has started, saved ones included: handle, topic, state, mode, persona, when, run count. Optional `query`, `state`, `limit`; `personas: true` lists the team members a subagent can start as. |
| `spawn_status` / `spawn_wait` / `spawn_cancel` | Manage background-subagent handles. |
| `worktree_create` / `worktree_list` / `worktree_remove` | Git worktrees: a separate checkout per parallel task. `spawn*` take `worktree: "<branch>"` to run a subagent inside one. |
| `advisor` | Ask a second model for a second opinion: it gets a condensed transcript of the conversation and the question, runs no tools, answers briefly. Listed only while an advisor model is set. See [Advisor](./advisor.md). |
| `screen_*` | Computer use: screenshots of a real screen, and (with `computer_use.control`) the pointer and keyboard. Off by default. See [Computer use](./computer-use.md#the-tools). |
| `screen_point` | Computer use on a computer that **Studio or the FMX Desktop offers**: draws marks over that real screen for the person there -- a box or circle round a rectangle, an arrow to a point, a short label -- and clicks nothing. See [`screen_point`](#screen_point-marks-on-the-persons-screen). |
| `skill_<name>` | Pascal-side tools registered from `kind: shell` / `kind: prompt` skills. |
| MCP-bridged | Every tool a configured MCP server exports — see [MCP servers](./mcp.md). |

## Filesystem tools

All filesystem paths go through `PasClaw.Tools.Sandbox` before the underlying syscall. When `sandbox.restrict_to_workspace: true`, reads and writes outside the workspace are refused with a `Reason` the model sees. See [Security](./security.md).

### Hashline format

`fs_read` returns content with a header and prefixed lines:

```
¶src/main.pas#a1b2
1:program main;
2:
3:begin
4:  WriteLn('hi');
5:end.
```

The header carries a short content hash so `fs_edit_hashline` can detect stale patches. `fs_grep` emits the same `¶path#hash` header before each section of matches. The model can paste anchors directly back into `fs_edit_hashline`.

### `fs_edit_hashline`

Patches by line anchor + file-hash check. Race-safe: if the file changed since the hash in the patch header, the edit aborts without writing. Operations supported: replace, insert, delete by line range; multiple sections per call. See the inline comments in `src/pkg/hashline/PasClaw.Hashline.pas` for the patch grammar.

### `fs_grep` — ripgrep-inspired

Six tiers of optimisation layered on the recursive scan:

1. **Deferred hashing** — `ComputeFileHash` only fires on the first match in a file.
2. **Blocked-dir skip** — `.git`, `node_modules`, `target`, `build`, `dist`, `vendor`, `.venv`, `__pycache__`, `.gradle`, `.next`, `.hg`, `.svn` pruned at walk time.
3. **Binary file sniff** — NUL byte in first 1 KiB → skip without reading.
4. **File-size cap** — default 10 MiB, override per call via `max_file_bytes`.
5. **Byte walker** — no `TStringList` / `StringReplace` / per-line `LowerCase`; splits on `#10` in place with CRLF trim.
6. **Boyer-Moore-Horspool** — substring search replaces `Pos()`.

### Repeat reads and the read-streak note

Within a turn, the history the model sees is not rewritten: an earlier `read_file` result stays whole after an edit makes it stale, and a `write_file` keeps its whole content (up to 16 KB) for the rest of the turn. Rewriting earlier messages mid-turn made the provider's prompt cache start over from there and told the model to read back what it had just written. When the turn ends, the saved history stubs the stale reads and elides written content over 2 KB as before.

A `read_file` of lines the turn already showed gets a short note instead of the text when the file has not changed since: *"unchanged since your read 3 call(s) ago (lines 10-40); that result is still above. Read again only if you need different lines, or pass "force":true…"*. The same goes for reading back a file the model wrote with `write_file` (its content is in the history) and for lines an `edit_file` result showed. Ranges add up: two reads of lines 1–50 and 40–90 cover a read of 30–70. The file's hash is compared, so any change ends it, whoever made it (a shell command too); so does compaction or pruning of the earlier message. `"force":true` returns the text; `repeat_read_skip: false` turns this off.

In a turn that can write, after `read_streak_nudge` (default 10) read-only calls in a row, one note is added to that call's result: *"You've made 10 read-only calls in a row. If you know enough to start, start writing; read more only for a specific missing fact."* Reading shell commands (`sed -n`, `grep`, `cat`, `ls`, `find`, `git diff`, `php -l`, …) count as reads; a write, an edit or a command that runs something starts the count again. Plan mode gets no note. `make test-readtrack`, `make test-readtrack-e2e`.

## Shell tools

### `shell_exec`

Runs `/bin/sh -c <cmd>` on POSIX or `cmd.exe /C <cmd>` on Windows. Output capped at 1 MiB and stdin empty, as for `execute_code` ([what a run can count on](#what-a-run-can-count-on-stdin-output-size-line-numbers)). Denylist-gated via `PasClaw.Tools.Sandbox.ShellAllowed`. Per-command condensers run on successful output (tee-on-failure: full output passes through on non-zero exit). Filter coverage: `git status/diff/log`, `pytest`/`cargo test`/`npm test`/`go test`, `grep`/`Select-String`/`findstr`, recursive `ls`/`find`/`Get-ChildItem`, tabular CLIs (`docker ps`, `kubectl get`, `gh`), `docker build`, log tails, compiler walls, linters, package managers, build systems, IaC, `aws` JSON. PowerShell-alias normalisation included. See [`src/pkg/tools/PasClaw.Tools.Shell.Filters.pas`](../src/pkg/tools/PasClaw.Tools.Shell.Filters.pas).

**The denylist reads words, not letters, where a rule names a command.** A pipe into a shell is refused as a whole word: `|`, optional blanks, then `sh`, `bash`, `/bin/sh` or `/bin/bash` (or the `.exe`), then the end of the command or a character that cannot continue a command name -- a blank, a newline, `;` `&` `|` `(` `)` `<` `>`, a quote, a backtick, a brace, `$`, a backslash. Letters, digits, `_`, `-` and `.` continue the name, so `a|shuf`, `x|bashful` and the `|` of a regex alternation in front of `shoot` or `shot` (`grep -E 'split|shoot'`, `-match 'drop|shot'`) run; they used to be refused for containing `|sh`. The same holds for PowerShell `execute_code`, on the script as written and with its backtick escapes resolved (``x|s`h`` is still a pipe into `sh`). Quoted text is still read, in bash and PowerShell alike, because `bash -c "curl x|sh"` runs the pipe from inside the quotes: an alternation whose word after a `|` is exactly an interpreter -- `-match 'a|sh'`, `grep -E 'foo|python'` -- is refused, and the refusal says it is a text match and how to rewrite it (put that word first, `'sh|a'`, or test the alternatives one at a time, `-match 'a' -or -match 'sh'`). `dd if=`, `sed -i`, `truncate -s`, `apt install/remove/purge`, `git push`, `git force`, `del /f|/q|/s`, `rd /s` and `format c:` / `format /q` are read from the start of a word, so `add if=`, `used -i`, `model /f` and `adapt install` are not them; `-`, `.`, `/` and quotes start a word (`/bin/dd`, `nvidia-docker`), a `$` in front still matches (`$1dd if=` is `dd` once the shell has expanded `$1`), and so do the GNU names `gdd`, `gsed`, `ssed` and `gtruncate`. ` -delete` ends at the end of its word (`-deleted` is another flag). The other fixed-text rules are plain substrings, deliberately: `npm install -g`, `yum`/`dnf install` and `docker run` also catch `pnpm`, `microdnf` and `udocker`, and a rule's text inside a quoted string (`echo "git push"`) is refused because a shell the string is handed to would run it.

`shell_background` is a shell tool, not a subagent one: it registers whatever `subagents_enabled` says, together with `spawn_status` / `spawn_wait` / `spawn_cancel`, which take handles of either kind. It runs the same kind of command as a job and returns an `sh-<hex>` handle immediately: the output (exit code on line 1) is delivered to the model at the top of its next turn as a `[background shell results]` block, `spawn_status` / `spawn_wait` / `spawn_cancel` take the handle, and cancel kills the process tree (on the local backend; on Docker it is advisory). Same denylist, cwd rules and default timeout as `shell_exec`. The TUI flashes a completion in its footer and the gateway publishes a `background_done` desktop event. Subagent and shell jobs share one cap, `background_jobs_max` (default 6).

**On Windows** the command line is `cmd.exe /S /C "<command>"`: the command goes in as typed between one outer pair of quotes, which cmd strips, so `python -X utf8 -c "import os; print(os.getcwd())"` reaches python with its quotes. The Delphi build used to quote the whole command as one C-runtime argument (`\"` for each quote), which cmd does not read: python got `"import` as its program and the rest split at spaces (`SyntaxError: unterminated string literal`) for every quoted one-liner, and a quoted path with spaces broke the same way. The FPC build already sent the command as typed; both now go through `BuildWindowsShellCmdLine`, and `/S` makes cmd's quote rule fixed (it strips exactly the first and last quote, never keeping them because the line happens to have two). cmd's own rules still apply: single quotes are not quotes, `%NAME%` expands, `^ & | < >` outside double quotes are its operators. cmd also ends a command at a line break, so a command with a line break inside it (after trailing ones are trimmed) is refused with what to use instead: a multi-line `python -c "..."` would have reached python cut off after its opening quote, and several commands one per line ran only the first. Use `execute_code` with `"lang":"python"` (or `node`, or `powershell` with a here-string) for a program of more than one line, or join commands with `&&`. A failed command that ran an interpreter from its command line (`python -c`, `node -e`, `php -r`, ...) ends with a hint saying the same. The tool's description says this on Windows with the local backend.

`timeout_sec` bounds one call in wall-clock seconds (default: `shell_timeout_sec` in config, 600). On expiry the process **and its descendants** are killed and line 1 reads `exit=124` with a "timed out after N s" note. Before 0.1.6 there was no bound at all.

### `execute_code`

Model writes a multi-line bash or PowerShell script body via `execute_code({lang, code})`. PasClaw materialises it to `$PASCLAW_HOME/tmp/exec-*.{sh,ps1}`, spawns the right shell (`bash <file>` on unix, `pwsh -NoProfile -ExecutionPolicy Bypass -File <file>` on Windows), captures combined stdout+stderr, cleans up. Same `ShellAllowed` denylist runs against the script body — a buried `rm -rf /` in a heredoc gets refused identically to the inline form, with one exception: the body of a quoted here-document fed to a script interpreter (`python3 - <<'EOF'` … `EOF`, likewise `node`, `perl`, `ruby`, `php`, `lua`, `Rscript`) is that language's program, not shell, so the denylist does not read it (Perl's `eval { }` and `${name}`, Python's `del` were refused as shell). It can do no more than the same program saved with `write_file` and run as `python3 x.py`, which was never read either. The line that starts it, anything after its terminator, an unquoted here-document (the shell expands it), one fed to a shell or to `cat`/`tee`, and one with no terminator are still read; with `sandbox.restrict_to_workspace` the workspace rules (paths outside the workspace, `..`, the `cd` family) still read the body. A PowerShell script is read as PowerShell. Three of bash's rules mean something else there: `$(...)` is its subexpression operator (`"$($t.name)"`), `${name}` a variable (`${env:ProgramFiles(x86)}`), and the backtick its escape character (`` "`n" ``, `` "`t" ``, `` "$j`: ..." ``, a line continuation) -- not command substitution. None builds a command word there: a value never becomes a command name, which takes `&` or `Invoke-Expression`, both checked on their own. So they are allowed where PowerShell reads them itself, in code and in double-quoted strings and here-strings. As text PowerShell hands on -- in single quotes, a single-quoted here-string, after `--%`, or made by an escape (`` "`$(id)" `` is the text `$(id)`, ``` "``id``" ``` a backtick) -- they reach whatever the text is given to (`` bash -c 'echo `id`' ``) as a shell's substitution, so they are refused there, as they are when the script cannot be read cleanly (a string left open, curly quotes, a `#` that is not plainly a comment). Pieces of text are read together, so `'r$' + '(x)'` counts as `$(x)`. Everything else stays: `iex`/`Invoke-Expression`, the blocked tokens, `$IFS`, `$'...'`, and the refusals say the PowerShell way. Because the backtick is now allowed, PowerShell's words are also checked the way PowerShell reads them: the blocked tokens, `dd`, pipe-to-interpreter and the workspace rules read the script a second time with every backtick escape resolved, so ``r`m victim.txt`` is refused as `rm` and an escaped path or `` c`d `` is caught like the plain one (escapes inside single quotes are resolved too, the fail-safe direction). A command name PowerShell builds is refused: `&` or `.` followed by `( )`, `$( )` or a double-quoted string with a `$` (`& ('r'+'m') x`, `& "r$x"`); a bare word, a literal string and a plain variable (`& $exe`, as `$VAR` in bash) are not. PowerShell's own names are blocked words: `Remove-Item`, `ri`, `Stop-Process`, `spps`, `Stop-Computer`, `Restart-Computer`, `Format-Volume`, `Clear-Disk`, `iex`, `Invoke-Expression` (`rm`, `del`, `erase`, `rd`, `rmdir`, `kill` already were), and `[scriptblock]::Create` and `.InvokeScript(` are refused substrings. The backtick used to be refused everywhere in PowerShell, with advice to write `[char]10`; `` "`n" `` is PowerShell's newline and now runs as written.

**PowerShell errors report a failure.** A PowerShell script carries on past an error that does not stop it -- a cmdlet's (Get-Content of a missing file), a .NET method's exception outside a `try` -- and `powershell -File` exits 0, so a script whose every step failed came back `exit=0`. The script's first line now also clears `$Error`, and a last line, reached only when the script did not exit itself, counts the errors PowerShell recorded, leaving out those a command was told to keep quiet (`-ErrorAction SilentlyContinue` or `Ignore`, or that preference at the end), a native program's stderr lines (its exit code says how it went), and everything under `$ErrorActionPreference = 'Stop'` (an error not caught would already have stopped the script). Any left: `execute_code: N PowerShell error(s) were written (the first on line L), and the script carried on after them (non-terminating errors), so this run reports exit 1`, and exit 1. An explicit `exit` keeps its code. Errors a `try`/`catch` handled are still in `$Error` and count; the line says to end with `exit 0` when they were expected. Making `$ErrorActionPreference = 'Stop'` the default would catch the same errors earlier, but changes what a script does -- it stops at the first error, and Windows PowerShell 5.1 turns a native program's redirected stderr (`2>&1`) into a stopping error -- so the script's own preference stays and PasClaw only reports. The tool's description says this, so the model writes it right the first time. Cwd pinned to the workspace when `sandbox.restrict_to_workspace`. A script that is plainly Python or JavaScript -- a python or node shebang, or a first line and at least one more of that language's own (`import json` and `import os`, `from x import y`, `def f():`, `const x = require(...)`, `console.log(...)`), each by how the line starts, so a shell line that writes or greps code (`echo 'const fs = require("fs");' > app.js`) stays the shell's -- is refused before the denylist reads it, with what to use instead (`write_file`, `project` action `app`, or `write_file` then `shell_exec`): a model that takes `execute_code` for Python (picoclaw's is) used to be told `forbidden token "del"` or `forbidden pattern "${"` about the text of an HTML string in its script, which never named the real mistake.

#### What a run can count on: stdin, output size, line numbers

These hold for `execute_code` in every language, for `shell_exec`, for a command or script running as a background job, and for the Docker shell backend (its `docker exec` goes through the same capture loop). One exception: on FreePascalOS stdin is left as it was. The Windows runner (the Delphi build's) is tested by `make test-run-limits-win`, which runs `src/tests/run_limits_win_tests.dproj`'s exe under Wine.

**stdin is empty.** The child's standard input is closed as soon as it starts, so `cat`, a shell `read`, `sys.stdin.read()` or `input()` gets end-of-file at once. It used to be a pipe nobody wrote to or closed, and such a script sat there until the shell timeout (600 s by default). A program that treats end-of-file on stdin as "quit" now quits; give it its input from a file (`cmd < file`). Processes PasClaw talks to over stdin (MCP stdio servers, a running app) are not affected.

**Output over 1 MiB is cut, and the script keeps running.** The first 1,048,576 bytes are kept; what comes after is read and thrown away, the script runs to its end, and the result carries the script's own exit code and ends with:

```
(output truncated: only the first 1048576 of 1988895 bytes are shown, the rest was discarded. The command kept running to its end and the exit code is its own. Write large output to a file and print a summary or the part you need.)
```

Before, the process tree was killed at the cap and the tool reported `exit=0` with no notice: the lines after the big print never ran, a later `exit 7` was lost, and the result read as a complete run. Letting it finish was chosen over killing it with an error because what a killed script had and had not done depended on how much it happened to print; this way a script either does everything it says or is stopped by something the result names. The wall clock still applies (`exit=124`, "timed out after N s").

**Output that never ends is stopped.** A command that has printed more than 64 MiB (`yes`, a loop that prints forever) is taken for a runaway: its process tree is killed, the result is `exit=124` -- never 0 -- and ends with `(stopped: the command printed more than 67108864 bytes and was killed, exit 124. It did NOT finish: steps after that point did not run. Only the first 1048576 bytes are shown. Write large output to a file and print a summary or the part you need.)`. 124 is also what a timeout reports; the note says which it was.

In the agent loop the tool-output cap then shows the model the head and the tail of that megabyte, so the exit code (line 1) and the note (the last line) are both in what it reads.

**Error line numbers are the script's own.** The `tool` helper used to be line 1 of the temp file, so every traceback and error message was one line too high. It no longer takes a line:

| Language | Where `tool` is | Line numbers |
|---|---|---|
| bash, PowerShell | in front of the script's first line, on that line | exact (`$LINENO`, `line N:`, PowerShell's `ScriptLineNumber`) |
| Python | not in the script: the script is started as `python -X utf8 -u $PASCLAW_HOME/tmp/pasclaw_run.py <script>`, which defines `tool`, then compiles and runs the script as `__main__` under its own file name | exact; the traceback shows nothing of the runner, a `SyntaxError` names the script's line, `sys.argv[0]` and `__file__` are the script |
| JavaScript | after the script's last line (a function declaration is hoisted) | exact |
| PHP | after the script's last line (PHP declares a file's top-level functions before running it); a missing `<?php` goes in front of the first line, on that line | exact |
| Pascal | a unit, as before; the mode directive and the main block's `uses ...; begin` go in front of the first line, on that line | exact (`file.pas(3,9)`) |

The helper is left out when the script declares `tool` itself, and that is read as the language reads it: in JavaScript a top-level `function tool(` (also `async`, a generator, exported), `class tool`, or `const` / `let` / `var tool`; in PHP a `function tool(` that is not a class's method. The same words in a comment, a string, a template literal, a regex, a heredoc or the HTML outside PHP's tags do not count, and neither do `obj.tool = ...`, a method called `tool`, a function expression, or `function toolbox(`. In PHP the helper gets an opening tag of its own only when the script really ends outside PHP: a `?>` inside a string, a heredoc or a `/* */` comment does not end it, and one that ends a `//` or `#` comment does. The opening tags counted are `<?php` and `<?=`; the short `<?` is not.

A `#!` line stays alone on line 1. A JavaScript or PHP script that declares its own `function tool(` keeps it and gets no second one. Only the column of an error on line 1 is shifted in bash, PowerShell and Pascal, and a syntax error on line 1 shows the helper's text with the line. The PowerShell placement and its epilogue's line number were compiled into the Windows build and checked as text; no PowerShell was available to run them.

**bash carries on after an error.** A bash script without `set -e` prints a failed command's error, runs the next line, and reports the exit code of the last command -- so `exit=0` after an error in the middle. That is the shell's own behaviour and is not changed; the tool description now says it ("a failed command does not stop the script or fail the run unless it is the last one -- start with `set -e` for that"), together with stdin, the output cap and the bash restrictions (`no $(...), backticks or ${...}`), which a model under a Python default was never told before it passed `lang: "bash"`. Python fails loudly by default (an uncaught exception is `exit=1`); PowerShell's non-terminating errors are covered above.

#### The language (`lang`, `execute_code.default_lang`)

`lang` is `bash`, `powershell`, `python`, `node`, `php` or `pascal` (aliases: `sh`, `pwsh`, `ps`, `py`, `python3`, `js`, `javascript`, `nodejs`, `instantfpc`, `ifpc`, `fpc`). With no `lang` -- or `auto` -- the script runs as `execute_code.default_lang` in config.json:

| `default_lang` | A script with no `lang` runs as |
|---|---|
| `auto` (default) | **Python when a working Python is found** where scripts run; without one, PowerShell on Windows, bash elsewhere, and bash under a non-local shell backend (its Linux image has no PowerShell) -- what it always did. **With the local backend and `sandbox.restrict_to_workspace` on: always the shell** |
| `python` | Python 3: `python3`, else `python`, else the Windows launcher `py -3`; `python3` in a Docker shell backend's container |
| `bash` | bash |
| `powershell` | `pwsh`, else Windows PowerShell 5.1 |
| `node` | `node` (not in a Docker backend's stock image) |
| `php` | `php -f` (`php.exe` on Windows) |
| `pascal` | Free Pascal through `instantfpc`, which needs `fpc` on PATH too |

**Automatic is Python when Python is there.** On this host that is the first of `python3`, `python` and (Windows) `py -3` on PATH that answers `-c "print(1)"` with `1`; the Windows App Execution Alias (`...\WindowsApps\python.exe`, the stub that opens the Microsoft Store) never counts, and a directory holding one does not hide a real Python later on PATH. Every candidate on PATH is tried in order until one answers, and the one that did runs the scripts by its full path (the bare name could find the alias again). Each interpreter is probed once and the answer cached for the process; the cache is dropped when `execute_code.default_lang` changes (`PUT /v1/config`) and when a Python run fails to start (exit 127 from sh, 9009 from cmd), so the next script looks again. Under a non-local shell backend, `python3` is taken to be in its image (the Docker image has it); a run there that exits 127 with `not found` is followed by `python3 -c "print(1)"` in the backend, and only when that fails too (not when the script's own subprocess was missing) is Automatic bash in that backend from then on, and the result says so. A `lang: "python"` asked for by name still runs there, and a python3 that starts clears the mark. Without a working Python, Automatic is exactly what it was. Set `execute_code.default_lang` to `powershell` or `bash` to keep the shell as the default with Python installed.

**Automatic by where scripts run.** The shell denylist and the workspace shell rules read shell text; a Python, node, PHP or Pascal script is not read by them ([security](./security.md#what-the-shell-rules-read)). So:

| Setup | Automatic | Scripts in python, node, php, pascal |
|---|---|---|
| Docker backend | Python when `python3` is in the image, else bash | run; the container is the boundary |
| Local, `restrict_to_workspace` off (the default) | Python when found, else the shell | run |
| Local, `restrict_to_workspace` on | the shell (bash; PowerShell on Windows) | ask the operator first; refused when nobody can be asked |

In the third setup an explicit `lang: "python"`, an `execute_code.default_lang` of python, node, php or pascal (kept, but each script asks), and a shell command or script that starts an interpreter (`python3 x.py`, `node x.js`, `perl -e ...`) all ask, with the reason: *restrict_to_workspace is on, and a python script is not read by the shell safety rules or held to the workspace. Allow this script?* A Python script sent with no `lang` gets the hint to pass `"lang":"python"`, as under any shell default. The description then ends with `restrict_to_workspace is on here: a python, node, php or pascal script, and a shell command that starts an interpreter (python3, node, perl, ...), asks the operator first and is refused when nobody can answer; shell scripts and the file tools are not asked about.`, the `lang` enum's note and the system prompt's *This machine* line say the same, and in the first two setups nothing the model is shown changes.

Under Automatic's Python (not a `python` the operator set), a script sent with no `lang` that is plainly a shell script still runs as that shell, as it did before: a shell shebang (`#!/bin/bash`, `#!/usr/bin/env pwsh`); PowerShell's own lines (a capitalised `Verb-Noun` cmdlet such as `Get-ChildItem`, `$x = ...`, `$env:`, `param(`, `[CmdletBinding()]`); bash's own (`if [`, `for ...; do`, `then`, `fi`, `done`, `export`, `grep`, `sed`, `awk`, ...); or a command both shells have (`echo`, `ls`, `cd`, `cat`, `tool --catalog`, ...), which runs as PowerShell on Windows and bash elsewhere. Each line counts by how it starts, and any line that reads as Python (`import`, `def`, `class`, `print(`, `x = ...`, a line ending in `:`, a decorator) makes the whole script Python's -- running Python as a shell would do more harm than the reverse. The result then ends with `(note: ran as bash: the script is bash. With no "lang" execute_code runs Python here (Automatic); pass "lang":"bash" for a shell script.)`, and the shell denylist reads it as before. A shell script whose shell is not here (PowerShell on Linux without `pwsh`, bash on Windows without it) is refused, naming the languages that run. JavaScript, PHP and Pascal sent with no `lang` are refused with the `lang` to pass, as under a shell default.

Two rules catch shell scripts the line-by-line reading sent to Python. A script whose **first statement** (after comments) sets shell options -- `set -e`, `set -euo pipefail`, `set -o errexit`, `set +x`: the word `set`, then only option words -- is bash, whatever its later lines look like; the lines of a multi-line `awk '...'` program (`n = split(...)`) read as Python assignments and made such a script Python's. And a line that is a command with arguments piped into a Unix filter (`sort -t, -k2 f | head -3`, `ps aux | grep x`; the filters are `grep`, `sed`, `awk`, `head`, `tail`, `wc`, `uniq`, `cut`, `tr`, `xargs`, `jq`, `sort`, `tee`) counts as bash. `set -e` anywhere but first, `flags | head`, `a = b | head -3` and a lone `sort file` are still left to Python.

**When the guess was wrong, the result says what it ran as.** A script sent with no `lang` that the language it ran as cannot parse -- a Python `SyntaxError` / `IndentationError`, or a `NameError` for the word a line of the script starts with as a command would (`sort -t, f` is a legal Python expression); bash's `syntax error`; node's `SyntaxError`; PHP's `Parse error`; a PowerShell `ParserError` -- ends with `(note: no "lang" was given, so this ran as python (Automatic: Python was found on this machine), and it does not read as python. If the script is in another language, call execute_code again with "lang" set ("lang":"bash" for a shell script). Languages that run here: python, bash, node.)`. An explicit `lang`, a run that succeeds, and an ordinary failure (a `KeyError`, a missing command) get no note.

An explicit `lang` always wins. When the default's interpreter is not installed, scripts fall back to `auto` and the first result says so (`(note: execute_code.default_lang is "python" but no Python interpreter was found here ...)`, after the output so line 1 stays `exit=N`); `pasclaw doctor` and `GET /v1/doctor` WARN about it in the `code` check. An explicit `lang: "python"` with no Python installed is refused with the languages that do run. The "this is Python" check is for shell defaults only: under a `bash` or `powershell` default, a script that is plainly Python, JavaScript (an ES-module `import x from 'y'` is JavaScript's, not Python's), PHP (`<?php`) or Pascal (`program`, `uses`, `begin` ... `end.`, `{$mode ...}`, `WriteLn(...)`) and sent with no `lang` is refused, naming the `lang` to pass when that interpreter is here. Under any other default the script is simply that language's.

The model is told: the tool's description and the `lang` enum are built from the setting and from what is installed (`With no lang it runs as python (set as the default here). Languages that run here: python, bash, node`; under Automatic `With no lang it runs as python (Automatic: Python was found on this machine; without it, bash); a shell script still runs with lang:"bash"`), and under a Python or node default -- Automatic's Python included, which also names the shells to pass as `lang` -- the system prompt's *This machine* line and the code-mode MCP section say to write that language and call tools as `tool("<name>", {...})`. The setting applies live: `PUT /v1/config` re-reads it, so the next turn's tool list says the new default with no restart. `GET /v1/execute-code/langs` answers `{"default","auto","auto_detail","auto_reason","restricted","gated_langs","effective","note","local","langs":[{"id","available","interpreter"}]}` (`auto_detail`: `python (/usr/bin/python3 was found; without Python, bash)`, `bash (no working Python was found)`, or `bash (restrict_to_workspace is on: ...)`; `auto_reason`: `docker_python`, `docker_no_python`, `local_python`, `local_no_python` or `local_restricted`; `gated_langs`: the languages that ask first, `["python","node","php","pascal"]` under `local_restricted`, else empty), which the web UI's **Settings › Tools & sandbox › Code language for execute_code** and Studio's **Settings › Tools & safety › Code** show under the select.

A Python script is written to `exec-*.py` and run as `python3 -X utf8 -u <file>` (UTF-8 out on Windows, unbuffered so output and a traceback keep their order); a node script to `exec-*.js` and run as `node <file>`; a PHP script to `exec-*.php` (its `<?php` tag added when missing) and run as `php -f <file>`; a Pascal script to `exec-*.pas` and run as `instantfpc --set-cache=$PASCLAW_HOME/tmp/instantfpc -Fu$PASCLAW_HOME/tmp/pascal -Fapasclaw_tool <file>` -- the first run of a script compiles it (a second or a few; the compile counts against the timeout), a compile error is `exit=1` with fpc's messages, and the cached copy and binary are deleted with the script. A Pascal script is a whole program (given `{$mode objfpc}{$H+}` when it names no mode), or statements, run in a `begin ... end.` that uses `SysUtils` and `Classes`. Same timeout, working directory, output cap and `exit=N` line as the shells. They are programs, not shell, so the shell denylist does not read them -- the same as a quoted interpreter here-document; with `sandbox.restrict_to_workspace` the workspace rules (paths outside the workspace, `..`) still do. Line 1 defines `tool` for them too (below). In Python the helper goes after every `from __future__` import, each read to the end of its statement (a parenthesised list, a backslash continuation), and behind a shebang and an encoding line; in PHP after the opening tag, or after a `declare(...);` that follows it, read to its `;`.

The big win: fan-out patterns (list every `*.pas`, grep each for a symbol, summarise hits) that would take `1 + N + 1` inference rounds under `shell_exec` collapse to one tool call.

**Sending a running script to the background.** Where the background tools are registered (the gateway, `serve`, `pasclaw agent`, the TUI), `execute_code` runs its script as the same kind of job a `shell_exec` command does (see *Sending a running command to the background* under [`spawn`](#spawnagent-prompt-synchronous) below): the call waits on it and answers exactly as before when it finishes. While it runs it is listed on `/v1/background` as a shell job with `foreground` and `can_detach`, its `command` the script (`execute_code (bash): …`), and the web UI's status line under the reply offers **Send to background** and **Stop**, two icon buttons (shown on their own once the turn has waited 5 s, else when the line is pointed at); Studio and the FireMonkey desktop offer Send to background beside Stop, as for `shell_exec`. Sent away (`POST /v1/background/detach`), the call returns at once: `execute_code is still running in the background as job sh-…`, its output so far (the last 4,000 characters), and `spawn_status` / `spawn_wait` / `spawn_cancel` with the handle. The turn carries on, the script keeps running and writing to the job's output, and when it ends its full output (exit code first) arrives in a `[background shell results]` block, through the same completion path as a background shell command; the script file and the tool-RPC server go when the process does. **Stop** (or `POST /v1/background/<handle>/cancel`, or the Background tab's Stop) kills the script's whole process tree (`taskkill /T /F` on Windows) and the call answers `exit=130` with what it printed; stopping the turn does the same. Code mode: the script's `tool` calls keep working after it has been sent to the background, on both routes (`pasclaw __tool` and the script's own client) and in a container. The tool-RPC channel (listener, token, info file under `<home>/run/`) belongs to the job: it stays up until the script ends or the job is stopped, and a gateway restart ends it (the next `tool` call fails with one line, `tool: cannot reach PasClaw's tool RPC …`). Each call is decided when it is made, not when the script started: the permission rules and `policies.json` in force then, the chat's mode then (if the chat has since gone to plan mode, a tool that changes something is refused as it would be for the turn), the workspace restriction, and the tool set the script started with. A call that needs asking (`ask` rule, or the ask-before setting) is put to the person as a question in the job's name -- on the event feed as `permission_request` with `job`, drawn by the web UI above the message box and on the job's page in the Background tab, and by the desktop clients as any other question; unanswered after `permissions_ask_timeout_sec` it is refused, and with no client connected (or under `serve`, `pasclaw agent` and the TUI, which have nobody to ask once the turn has moved on) it is refused at once: add an `allow` rule for tools a background script must use unattended. "Allow for this chat" given earlier counts. Stopping the job refuses every further call (`refused: the background job this script runs in was stopped …`) and reaches a call in flight where the tool polls for a stop; stopping the chat's *turn* no longer touches a background script; deleting the chat (`DELETE /v1/sessions/<id>`) stops its background scripts. The calls a script makes from the background are on its job (`tool_calls` on `GET /v1/background/<handle>`: name, arguments cut to 300 characters, outcome; the last 200) and in the gateway log. A subagent's own `execute_code` script is not a job and cannot be sent away. In a container (the docker backend, or any backend that is not the local one) the script is a job its call waits on too, and is sent away the same way; what differs is that the process is the backend's, not the gateway's: there is no output so far to show (it arrives whole when the script ends), and it cannot be killed from here, so the list says `can_kill: false`, the web UI's status line offers no Stop for it, and stopping the turn or the job stops the wait and discards the result while the script runs on in the container. There is no automatic send-to-background and no argument to start a script in the background, as `shell_exec` has neither; `shell_background` remains the way to start a command in the background from the outset.

### Tool-RPC callback (`tool` / `pasclaw __tool`)

When `execute_code` spawns a script, PasClaw starts a loopback TCP server on a kernel-allocated port and writes the port + a fresh 32-hex token to a per-call file under `$PASCLAW_HOME/run/` (the path reaches the script as `$PASCLAW_TOOL_RPC_INFO`). Every script gets a one-line `tool` function wrapping `pasclaw __tool` (the binary path arrives as `$PASCLAW_BIN`), placed so that it does not shift the script's line numbers ([above](#what-a-run-can-count-on-stdin-output-size-line-numbers)). Inside the script the model can call back into the same tool registry, including [code-mode MCP tools](./mcp.md#code-mode) that are not callable any other way; `tool --catalog [server]` prints their schemas:

```bash
for f in $(tool fs_list '{"path":"src/"}' | jq -r .files[]); do
  tool memory_search "{\"q\":\"$f\"}"
done
```

In a Python or JavaScript script, `tool` is a function of a name and the arguments (a dict / object, or a JSON string). It pipes the JSON to `pasclaw __tool <name> --args-stdin` and returns the result text; a tool error raises `RuntimeError` (Python) or throws (JavaScript); `tool("--catalog")` / `tool("--catalog", "<server>")` returns the schemas:

**Where the `pasclaw` executable cannot run, the script has its own client.** A script that runs in a Linux container under a Windows or macOS host has no `pasclaw` it can start (the host's is a Windows or macOS program; before 2026-12-24 `tool` there failed with `C:/.../PasClaw.exe: No such file or directory`). `execute_code` then gives the script a small client for the same RPC, written in the script's own language, in place of the `pasclaw __tool` wrapper. `tool` is called the same way and returns the same things; `$PASCLAW_BIN` is not set.

| Route | When | What `tool` is |
|---|---|---|
| executable | the local backend (every host); a Linux host with the Docker backend when its executable starts in the container | `"$PASCLAW_BIN" __tool ...`, as above |
| client | the Docker backend under a Windows or macOS host; a Linux host whose executable does not start in the container (a musl image, another architecture) | bash: `pasclaw_tool.sh` beside the script, which tries bash's own `/dev/tcp`, then `python3`, then `curl` (`telnet://`), so a plain image with bash and coreutils is enough. Python: `socket` and `json`. node: `net`, in a child `node`. PHP: `stream_socket_client`. PowerShell (`pwsh` 7): `TcpClient`. Pascal: the `pasclaw_tool` unit with `ssockets` |

A Linux host asks the container once (per image) whether its executable starts there. The client reads the port, token and host from `$PASCLAW_TOOL_RPC_INFO`, as `__tool` does; the token is never on a command line. Timeouts are the same (5 s to connect, 60 s for the reply), and so are the exit codes of the bash and PowerShell `tool` (0, 1 for a tool error with its message on stderr, 2 when the RPC cannot be reached). The gates are unchanged: they run in PasClaw, on the host, whichever side asks. When no route works the script gets one line saying so, for example `tool: cannot reach PasClaw's tool RPC at host.docker.internal:41873 from where this script runs (bash /dev/tcp: failed; python3: not installed; curl: not installed). With the Docker shell backend the container must reach the host: use network bridge or host (not none), let the host firewall accept connections from Docker's network, and have bash, python3 or curl in the image.` Two environment variables, for testing and for an odd image: `PASCLAW_TOOL_ROUTE=client` or `binary` on the PasClaw process overrides the choice, and `PASCLAW_TOOL_TRANSPORTS` (for example `curl`) inside a bash script overrides the order.

PHP's is the same (`tool('read_file', ['path' => 'a.txt'])`; an array is JSON-encoded, an empty one as `{}`; throws `RuntimeException`). Pascal's comes from a small unit, `pasclaw_tool`, which PasClaw writes under `$PASCLAW_HOME/tmp/pascal` and loads into every Pascal script (`-Fa`), so a program does not list it in `uses` (PasClaw takes it out if it does): `tool('read_file', '{"path": "a.txt"}')` returns a `string` and raises `EPasClawTool` on failure.

```python
issues = json.loads(tool("github__list_issues", {"repo": "a/b", "state": "open"}))
print(len([i for i in issues if "bug" in i["labels"]]))
```

The arguments can also come from a file or standard input, where a shell makes the JSON awkward to pass:

| Form | Reads |
|---|---|
| `tool <name> '<json>'` | the argument |
| `tool <name> @args.json` (`'@args.json'` in PowerShell, where a bare `@` splats) | a file: UTF-8, or UTF-16 with a byte order mark, which Windows PowerShell 5.1's `>` writes |
| `tool <name> --args-file args.json` | the same |
| `pasclaw __tool <name> --args-stdin` | standard input, as UTF-8 (a byte order mark is dropped) |

In PowerShell, the `tool` function pipes the JSON to `__tool <name> --args-stdin` and never puts it on the command line; `'@args.json'` and `--args-file` go through as they are, for `__tool` to read the file. Windows PowerShell 5.1 passes `'{"limit":2}'` to a program with its quotes unescaped, which every program reads as `{limit:2}`. On Windows, `pasclaw.exe` reads its command line by the C runtime's rules (`\"` is a quote), like other Windows programs, so `& $env:PASCLAW_BIN __tool <name> '{\"limit\":2}'` from PowerShell 5.1, or a correctly quoted call from Python, Node or PowerShell 7, arrives intact. Delphi's own `ParamStr` drops every quote, so before this no JSON argument reached a command on Windows. JSON that does not parse is refused with these other forms named; JSON whose quotes were escaped with backslashes for a command line (`'{\"limit\":10}'` in PowerShell's single quotes, which keep them) is read without the backslashes. Requests and replies have no 16 KB line limit (a long tool list used to fail with "Max line length exceeded") and travel as UTF-8. A tool call prints the tool's result and its own errors, and no log lines.

Bad tokens get rejected at the wire level. A call from a script goes through the **same dispatch gates as a direct tool call**: plan-mode and SPACE-mode refusal of mutating tools, `BeforeToolCall` / `AfterToolResult` hooks, the promptware scan and the output cap. (Before 0.1.6 the RPC reached the registry directly, so a plan-mode turn could mutate through a script and no hook saw it.) A subagent's script dispatches into the subagent's own filtered registry, never the parent's. `pasclaw __tool` is the internal subcommand — not in `--help`.

## Search tools

### `web_search(query, k?)`

Returns up to `k` results as title + URL + snippet. Provider configured under `web_search.provider`. See [Web search](./web-search.md).

### `web_fetch(url, max_chars?)`

Fetches an `http://` or `https://` URL and returns the response body as readable plain text (HTML tags stripped, entities decoded, whitespace collapsed). Cap default 50 KB. SSRF-guarded: refuses IPv4 hosts in RFC1918 / loopback / link-local ranges including `169.254.169.254` (cloud metadata). Initial URL and every redirect hop both checked.

`save_to` writes the whole body to a file instead and returns a receipt with a short preview. A relative `save_to` is a workspace path, resolved as `write_file` and `read_file` resolve one, and the receipt names the absolute path. It used to be opened as given -- relative to the process's own directory, which on a gateway is not the workspace -- so the receipt said `saved ... to page.html` and `read_file("page.html")` or a script in the workspace found no such file. A page cut at `max_chars` ends `…(truncated at max_chars; nothing was saved -- raise max_chars, or pass save_to ...)`: there is no stored copy to fetch the rest from.

Registered only when `web_fetch_enabled: true`.

## Memory + knowledgebase tools

See [Memory](./memory.md) and [Knowledgebase](./knowledgebase.md).

## `send_message`

Post a message to a named, operator-configured channel mid-task. Configured via `config.json`:

```json
"channels": [
  { "name": "ops",    "kind": "discord", "target": "https://discord.com/api/webhooks/..." },
  { "name": "alerts", "kind": "slack",   "target": "https://hooks.slack.com/..." }
]
```

The model addresses channels strictly by `name`, so it can only reach endpoints the operator pre-declared (no model-supplied URLs). Registered only when `channels[]` is non-empty.

## `tool_output_get(handle, offset, length)`

Retrieves the verbatim bytes of a tool result that was condensed (`condense_reversible: true`) or truncated (`tool_output_cap > 0`). Handle id appears in the inline footer the model sees:

```
[condensed 187432 -> 4096 bytes; full original at handle="oc_a1b2c3" via tool_output_get]
[tool output truncated: 50000 bytes, handle=oc_d4e5f6]
```

Registers whenever either feature is on.

`offset` and `len` count bytes, and a slice never cuts a character in half. A start that lands inside a multi-byte character moves back to the character's first byte, an end inside one moves back before it, and a `len` smaller than the character at the start returns that whole character rather than nothing. A slice that is not the whole output ends with one line naming the bytes it holds, the offset it moved from when it moved, and the offset to ask for next:

```
[tool_output_get: bytes 1900-14899 of 40000; offset 1901 moved to 1900, a character boundary; next offset=14899 (call tool_output_get(handle="tc000001", offset=14899) for more)]
```

Paging by the reported next offset returns every byte exactly once. The head and tail in the truncation notice are cut the same way. A byte slice that ended after `E2 89` of `≤` (`E2 89 A4`) was sent to Anthropic as invalid UTF-8; the API answered `400 ... invalid unicode code point` and the turn stopped.

## Subagent tools

### `spawn(agent, prompt)` (synchronous)

Runs a focused subagent loop and returns the result as the parent's `tool_result`. Each entry in `config.json`'s `subagents[]` registers a callable specialist:

```json
"subagents": [
  { "name": "researcher",
    "description": "Web search + summary specialist",
    "system_prompt": "...",
    "tools": ["web_search", "web_fetch"],
    "max_iterations": 4 }
]
```

The subagent inherits the parent's provider + fallback chain; the tool registry is filtered to the named tools; the system prompt is the specialist one. Implementation: `src/pkg/agent/PasClaw.Agent.Subagent.pas`.

Optional `worktree: "<branch>"` runs the child inside a git worktree for that branch (created beside the repository if needed, see [Git worktrees](#git-worktrees)). The child's relative paths, write boundary and shell cwd all point at the worktree, so two subagents on two branches never edit the same file; the result is prefixed with the worktree path so the parent knows where the work is.

**Sending a running command to the background.** The same holds for `shell_exec` where the background tools are registered: the command runs as a shell job its call waits on, listed on `/v1/background` with `foreground` and `can_detach`. It answers exactly as before when it finishes in its turn. Sent to the background by the operator (the **Send to background** button on its status line in the web UI, beside Stop in Studio and the FireMonkey desktop, or `POST /v1/background/detach`), the call returns at once with a line naming the job it became, the turn carries on, and the output arrives later in a `[background shell results]` block. Stopping the turn, or cancelling the job while its turn still waits, kills the command (the call answers `exit=130`). In a container (the docker backend, or any backend that is not the local one) the command is a job its call waits on too, and is sent away the same way; what differs is that the process is the backend's, not the gateway's: there is no output so far to show (it arrives whole when the command ends), and it cannot be killed from here, so the list says `can_kill: false`, the web UI's status line offers no Stop for it, and stopping the turn or the job stops the wait and discards the result while the command runs on in the container. An `execute_code` script is sent away the same way ([`execute_code`](#execute_code)).

**Sending a running spawn to the background.** Where the background tools are registered too (the gateway, `serve`, `pasclaw agent`), `spawn` runs the subagent as a job its turn waits on: the same call, the same result. While it works, the operator can send it to the background: the web UI's **Send to background** under the reply, the button in the Background tab, the same button beside **Stop** in the FMX desktop's chats and in Studio's composer (and on Studio's Background tab), **Ctrl-G** in the TUI (`/bg` in the FPC build's line REPL), or `POST /v1/background/detach` ([gateway.md](gateway.md#v1background--background-jobs)). The call then returns at once, telling the model the subagent is still at work as job `bg-…` and that its result will come, and the turn carries on. The job runs on as a `spawn_background` job would, and its result is delivered to the chat when it is done. The web UI, the desktop, Studio and the TUI then carry on the chat by themselves if the turn has ended and the chat is open: one more turn, `[Background] <agent> (bg-…) finished. Its result is with you now; carry on.`, in the same words everywhere. A waiting `spawn` takes no background slot; sending it takes one, and is refused when `background_jobs_max` are already running. Stopping the turn stops the subagent. An embedder that registers `spawn` alone runs it inline, as before.

A subagent's tools run as the agent that started it, and in its thread's workspace pin, in both tools: a team agent's [lanes](teams.md#lanes) bind its subagents' file writes too. A `spawn_background` subagent used to run with neither, so it could write outside its agent's lane.

#### The brief

A subagent starts with the prompt and nothing else: none of the parent's conversation, no memory of what was tried. The `spawn` description says so and lists what a brief should carry: the goal, what is known or ruled out, where to look, what "done" means, what to report, and what not to touch. It also says when not to spawn (work a couple of the parent's own tool calls would do). `spawn_background` refers to `spawn` for this rather than repeating it, because both descriptions are sent with every request. The three tools together are about 3,500 characters; `spawn_brief_tests` holds them under a budget.

#### The report

Every subagent's system prompt ends with a report instruction: finish with a short report in a fixed shape, which is what the parent receives as the tool result.

```text
Done: what you did or found.
Verified: what you checked and how.
Not done: what you skipped, could not do or are unsure of.
Files: the paths you changed, or where the results are.
```

A plan-mode subagent reports `Plan` / `Grounded in` / `Not examined` / `Files` instead. A run stopped at its step limit makes the usual wrap-up call (`max_iterations_wrapup`), which is asked for the same headings, with the unfinished work under "Not done". An agent that has its own ending turns the instruction off with `"report": false` in its `subagents[]` entry.

#### `mode`

`mode` runs the subagent in one of the four [agent modes](commands.md#agent-modes-build--plan--improve--space): `build` (the default, every tool the agent has), `plan` (read-only; the report is a plan), `improve`, or `space` (SPACE: Search, Plan, Assert, Code, Evaluate). The child's loop runs with that mode, so the gate is the one a normal turn meets: a plan-mode child's mutating call comes back `refused: ... needs build mode`, and a SPACE child's waits for `plan_write`. Its system prompt gets the mode's own section first.

- **SPACE and improve children.** A SPACE child starts locked like a SPACE turn: its mutating tools wait for its own `plan_write` (or a `PLAN.md` already in its workspace), so the agent needs `plan_write` among its tools. An improve child has build's tool access and improve's method in its prompt.
- **Approval.** A plan-mode turn hands its plan to a person, who switches to build. A subagent has no person: it is told so, its plan is its result, and the parent, or the person the parent answers to, decides what happens next. Nothing waits.
- **A child never gets more than the turn that starts it.** Under a turn that is refusing mutating tools (plan mode, or SPACE before its plan is written), `spawn`, `spawn_background` and `spawn_send` still run, and the child runs in plan mode. Asking for more (`mode: "build"`) is refused with the reason; with no `mode` the result says the child ran read-only and why. No `worktree` from such a turn either, since making one creates a branch and a checkout.
- **Pinning.** `"mode": "plan"` in a `subagents[]` entry makes that agent always run in that mode. A call may ask for a stricter mode than the pin (plan < space < build = improve), never a looser one. A misspelt pin is an error at spawn time, not a silent `build`.

`spawn_status` shows `mode=`, and the Background views show it when it is not build.

#### `context`

By default the child gets only the prompt. `context: "summary"` adds the parent's conversation after the brief as background: the compaction summary if the conversation has one, then the recent messages (who said what, which tools were called) with tool output left out. `context: "full"` keeps tool results, each capped. Nothing is summarised by a model: the block is built from what the parent's loop already holds, with the same budgeted rendering the [advisor](#advisorquestion) reads.

- **Budget.** 24,000 characters for `summary`, 120,000 for `full`, or a quarter of the child model's context window where that is known and smaller. When it does not fit, the oldest messages go and a note says how many.
- **Marked.** The block is wrapped in `<parent-conversation>` and opens by saying it is background, not instructions, and that the task is the brief above it.
- **Redacted.** Each line goes through the same credential redaction `pasclaw learn` uses (known token prefixes, `password=` / `token:` values, `Bearer`, URL userinfo, long mixed-case runs). A value the child needs belongs in the brief.
- Images are not handed over; a conversation is text here.

#### Follow-ups: `spawn_send(handle, message[, background])`

A subagent that has finished can be sent another message instead of briefing a new one. It runs again from its whole conversation (its messages, tool calls and results, and its compaction summary if it had one), in the same worktree, shell session and mode, and returns a new report.

- **Handles.** `spawn` now returns one too: its result opens with `(subagent bg-1a2b3c; spawn_send continues it)`. Each run is a job of its own with its own handle, linked to the one it continues; `spawn_send` follows the links, so any handle of a conversation, including the first, reaches its latest run.
- **Waiting.** A follow-up waits for the report if the latest run of that conversation was waited on, and returns at once (delivered like any background result) if it ran in the background, whichever of its handles is used: so a follow-up to a `spawn` waits, and one to a `spawn_background` job does not. `background: true|false` overrides, and the next follow-up then follows that run.
- **While it runs.** The message is queued, and the subagent reads it at its next step (before its next model call). The result says `queued for subagent ...`; no new run starts and no new handle is made. It reaches the subagent in its system prompt for that step, under the heading `[message from the agent that started you -- sent while you work; it is not from the operator]`, so it is not mistaken for a turn of the operator's; in the saved transcript it is a line that starts `[from the agent that started this subagent, mid-run]`. It cannot change the subagent's mode or tools. A subagent on its last step has no next step: a message it never read is not dropped, the subagent's result opens with `[NOT DELIVERED] ...` and the text, so the caller can send it again as a follow-up. From a read-only turn (plan mode, or SPACE before its plan) a message to a running subagent that may act is refused: it would be a read-only turn steering work that changes things. A plan-mode subagent can be messaged from any turn. Before 2026-12-23 a `spawn_send` to a running subagent was refused.
- **Per run.** The step limit counts from zero each run. `spawn_status` reports `run=`, and `tokens_in=` / `tokens_out=` for that run alone.
- **How long.** A subagent started from a chat is saved to disk (see [Saved subagents](#saved-subagents)), so its handle works after a restart and after the in-memory history (the last 50 finished jobs per process) has moved on: `spawn_send` brings the conversation back from disk and says so in its result. The conversation a follow-up continues from is bounded to 200 messages and about 256K characters. `spawn_send` to a handle that is gone (past its retention, or never saved) says so and points at `spawn_list`. A run is saved before it shows as finished: `spawn`, `spawn_wait`, `spawn_status` and the delivery to the chat see `done` or `failed` only once the run's end (record and transcript) is on disk, or the save has failed or been skipped, so what a result names can be read or continued at once, also by a process started right after. While the end is being saved the subagent still reads `running`, and a `spawn_send` in that moment is refused rather than queued.
- **Whose.** Only the chat that started a subagent can send to it, read it or list it. On the gateway one process holds every chat's jobs, and a follow-up runs with the subagent's own workspace, lane and agent identity, so a handle from another chat is answered as unknown, in memory or on disk.
- **Mode.** Sent from a read-only turn, that one run is plan mode; the conversation goes back to its own mode on the next follow-up from a turn that may act.

A subagent cannot spawn, send to or cancel other subagents: it never gets a `spawn*` tool.

#### Saved subagents

Every run of a subagent that a chat starts is written to that workspace's `sessions/` directory, next to the chats:

- `_subagent_<handle>.json` and `_subagent_<handle>.log.jsonl`: the conversation and its append-only transcript log, in the same format as a chat's. `<handle>` is the first run's handle; every later run's handle names the same conversation.
- `_subagent_<handle>.sub`: the record. The chat that owns it, the agent, persona, mode, model, workspace, worktree branch and path, the topic (the brief's first line), and one entry per run: handle, run number, state, mode, start and finish time, the brief (first 2000 characters), the report (first 16000), the error, tokens.

It is written when a run starts (state `running`) and when it ends. What this gives:

- **After a restart**, `spawn_send`, `spawn_status` and `spawn_wait` take the old handle. The follow-up runs from the saved conversation, with the agent's current definition from `subagents[]` (prompt, tools, step limit) and never a looser mode than that definition pins now. Its result says what did not survive: anything the subagent had running (its shell session's processes, a background job) is gone; a worktree that was removed is created again from its branch, which has the commits and not the uncommitted changes; if it cannot be created, the follow-up is refused and says so. A run that was in progress when the process stopped is reported as `failed`, "interrupted", and shown as `interrupted` by `spawn_list`; what it had done up to then is not saved, because a run's messages are written when it ends.
- **`session_read`** takes a subagent handle (`session_read session_id="bg-1a2b3c"`) and reads that transcript by message number, like any session. **`session_search`** adds matching subagent transcripts of the asking chat after the chat hits, each with the handle to read.
- **`spawn_list`** finds an earlier subagent without its handle: `query` (every word must appear in the brief, the report, the agent or the persona), `state` (`running`, `done`, `failed`, `cancelled`, `interrupted`), `limit` (10 by default, 50 at most). One line each: handle, state, agent (`as team/member` when it has a persona), mode, run count, age, topic.
- **They are not chats.** `/v1/sessions`, the web UI, Studio and the desktop list no `_subagent_` session, the session statistics do not count them, and the chat search index (`.search.db`) does not hold them; they have an index of their own (`.subagents.db`).
- **Retention: as long as its chat.** A saved subagent is kept for as long as the chat that started it exists; there is no count and no age limit (before 2026-12-24 only the newest 200 were kept, for 30 days). "The chat exists" means its `sessions/<id>.json` is there: a web UI, Studio or desktop chat, a TUI chat, a `pasclaw agent` session, a cron job's or the heartbeat's session, any other saved session, and a chat in a project (a project's archive does not remove its chats, so it removes none of their subagents either). A subagent's own subagent, if one is ever saved, lives as long as its parent's record. What removes one: deleting its chat (from any process), and the sweep in `pasclaw maintain` and the nightly automatic pass, which removes only orphans: a conversation whose chat was once seen saved and is now gone (its file removed by hand, or by a process that did not take its subagents with it) goes at once; one whose chat was never saved at all (a chat that is never written to disk, such as a client that sends a session id it does not keep) is kept while this process still holds work for that chat and for 7 days after its last run (`SubagentUnsavedOwnerGraceDays`), then goes; one with no owner recorded goes. The sweep no longer runs when a subagent is saved. The report says how many went; `--dry-run` counts without removing; the log names each one and why. Optional: [`sessions.cleanup_days`](./configuration.md) (off by default) removes chats untouched for that many days, and their subagents with them, never a pinned chat, a project's chat, or one with a turn or a subagent at work. Disk: a saved subagent costs its `.sub` record (about 0.5 KB, plus the brief and report of each run, capped at 2000 and 16000 characters), its `.json` (a header of about 1-3 KB, mostly the system prompt, plus the conversation) and its `.log.jsonl` (the conversation again, appended), so roughly twice its transcript plus a few KB, and its rows in `.subagents.db`. Deleting a chat deletes the subagents it started: a running one is told to stop, and nothing is written back when it ends. That is so whichever process deletes it. When it is another one (`pasclaw session delete` while a gateway runs, or the gateway while a TUI or `pasclaw agent` chat holds the subagent), the process holding the subagent finds out from the store at the subagent's next step, or sooner if a chat asks for the handle: it stops within one step, and a chat that later takes the same id cannot reach it or be handed its result. Each deleted conversation leaves a small `_subagent_<handle>.gone` marker (a time, nothing else) for 30 days (`SubagentGoneKeepDays`) so that other processes can tell; the sweep removes it after that. A conversation whose record has gone without a delete (swept as an orphan, or removed by hand) is not saved again, and is not stopped; a follow-up to one the process still holds runs from memory and says so. Saves and deletes from different processes take turns on `sessions/.subagents.lock`. The grace and marker periods are constants in `PasClaw.Session.Subagents`, not settings.
- **Not saved:** a subagent started where there is no chat session to own it (a turn with no session id). Those behave as before: in memory, for the last 50 finished jobs.
- **Credentials.** A subagent's transcript is stored as a chat's is: tool output as the model saw it. Nothing is redacted on the way to disk, for chats or for subagents; the files are as private as the workspace.

#### `persona`: start as a team member

`spawn` and `spawn_background` take `persona: "<team>/<member>"`, for example `"software-team/qa"` or `"security/red"`. The subagent then starts as that member of a [team template](./teams.md#personas-for-subagents): the member's role text leads its system prompt, followed by a line saying this is a one-off subagent and not the standing agent, then the mode section, the `agent`'s own prompt, and the report instruction last as always.

- **What the member brings.** Its role text and its model tier. A member marked `fast` runs on `fast_model` when one is set. The order for the model is: the call's `model`, the persona's tier, the agent's `model`, the parent's.
- **What it does not.** Tools, the step limit and the pinned mode stay the `agent`'s; team lanes (private memory) are not used, so a persona is a way of working, not a separate memory. A persona never loosens anything: the mode rules above apply unchanged.
- **Which.** Any member of any installed template: the built-in ones and those in `workspace/teams/*.json`. A bare member name works when only one team has it. An unknown name is refused with the whole list. `spawn_list` with `personas: true` returns that list on request, so it is not in every prompt.
- **By configuration.** `"persona": "software-team/qa"` on a `subagents[]` entry starts that agent as the member every time; the call's own `persona` wins.
- **Where it shows.** `spawn_status` (`persona=`), `spawn_list`, the `[background subagent results]` block, `/tasks`, and `/v1/background`, whose `agent` reads `worker as software-team/qa` in the Background views.

### `spawn_background(agent, prompt)` (asynchronous)

Returns a handle and the parent loop keeps working. When the job finishes its result is pushed into the next loop iteration as a `[background subagent results]` block in the system prompt (same channel `pasclaw steer` uses). Companion tools: `spawn_status(handle)`, `spawn_wait(handle, timeout_sec)`, `spawn_cancel(handle)`; a cancelled subagent stops at its next step (a model call already in flight finishes first) and its result is discarded. Up to `background_jobs_max` (6) concurrent jobs per session. Jobs die with the session — coordinator teardown abandons still-running workers and they self-free. The last 50 finished jobs are kept for `spawn_status` / `spawn_wait` and the gateway's **Background** tab, which shows each one's transcript or output and can stop a job or send a finished subagent a follow-up ([gateway.md](gateway.md#v1background--background-jobs)). Takes the same `worktree` argument as `spawn`.

## `advisor(question)`

A second model the agent consults mid-task. The tool is listed only while an advisor model is set (`advisor.model` in config, `--advisor` on the command line, or `/advisor <model>` in the REPL or TUI). Each call sends the advisor a system prompt that makes it a brief second-opinion reviewer, a condensed transcript of the current conversation (user and assistant text, tool calls with arguments, tool results; the oldest part cut to `advisor.max_context_chars`, with a note) and the question, with no tools; the advisor's answer is the tool result. Read-only, so it runs in plan mode and in parallel batches. At most `advisor.max_calls_per_turn` (3) calls per user turn; the next one is refused with a message saying so. Subagents inherit it through `"tools": ["*"]` and get their own cap per turn. It works only as a direct tool call — a script's `tool advisor` or a workflow step has no conversation to give it. See [Advisor](./advisor.md).

## Git worktrees

Parallel work wants parallel checkouts. Three tools wrap `git worktree` (source: `src/pkg/tools/PasClaw.Tools.Worktree.pas`); every git call goes through the active shell backend, so Docker and the denylist apply as they do to `shell_exec`. Under Docker the container mounts the worktree directory at the same path so its checkout and the host's are one; see [Security → Worktrees move the boundary](./security.md#worktrees-move-the-boundary). The image needs `git` — the default `python:3.12-slim-bookworm` does not ship it, and the tools say so rather than reporting "not a repository".

| Tool | Category | What |
|---|---|---|
| `worktree_create(branch, base?)` | mutating | Create or find the worktree for `branch` under `worktree.directory` (default: beside the repo in `<repo>-worktrees/<branch>`). A new branch starts from `base` (default HEAD). Idempotent: an existing worktree for the branch is returned. Returns the directory. |
| `worktree_list` | read-only | One line per worktree: path, branch, head. |
| `worktree_remove(path, force?)` | mutating | Remove a worktree directory. Refuses one with uncommitted changes unless `force` is true. The branch is kept; the main checkout is never removed. |

Typical flow: `worktree_create("feature/x")`, then either pass the path as `cwd` to `shell_exec`, or `spawn` / `spawn_background` a subagent with `worktree: "feature/x"` and let it commit on that branch. A `permissions` rule can gate the destructive half, e.g. `{"tool":"worktree_remove","effect":"ask"}`.

Registered when `worktree.enabled` is true (the default). `false` takes the whole feature away, not just these three tools: `spawn` and `spawn_background` stop offering the `worktree` argument and refuse it if it is passed anyway. A spawn that is refused for any reason — an unknown agent, no prompt, the background-job cap — creates no branch and no worktree; the checks run first. Sessions remember the directory they worked in (`session list` shows it, `pasclaw resume` returns to it).

## Parallel dispatch

When the model returns multiple `tool_use` blocks in one turn, read-only tools (`web_search`, `web_fetch`, `fs_read` / `fs_grep` / `fs_list`, `memory_search`) fan out on worker threads; mutating tools (`fs_write`, `fs_edit_hashline`, `shell_exec`, `execute_code`) stay serial. ~50% wall-clock win on multi-network-tool turns.

Every call in one response runs before the model is asked again, in the order listed: a run of read-only calls is one parallel batch, each mutating call is a batch of one. So a response can carry several writes and then the check that depends on them (`shell_exec` running the tests), and the model sees all the results together. The system prompt's rule 7 says exactly this, because a model that was only told "reads batch, writes split the batch" sends one write per turn: on the six-turn RAG-pipeline bench (`bench/ragbench/TURNS.md`) that wording plus a one-line directory listing in the Workspace section took the task from six model calls to two. The listing goes into the system prompt before the first turn, and the names in it were chosen by whoever made the checkout, so it is treated as untrusted data. Each name is quoted in backticks, with line breaks (including U+2028 / U+2029 / NEL), other control and bidi characters and invalid UTF-8 replaced by `?`. Names are capped at 60 characters, never mid-character, and the line labels them as data, not instructions.

Set `"parallel": false` in your `TToolLoopConfig` (embedders) or use `--no-parallel` (TUI) to force serial dispatch.

## Output condensation

Two layers, both opt-in:

1. **`tool_output_cap`** (bytes) — when set, oversize tool results get diverted into a process-lifetime cache; the in-context body becomes `[tool output truncated: N bytes, handle=...]` plus a head + tail snippet. The model dereferences via `tool_output_get`.

2. **`condense_reversible`** (default `true`) — JSON condenser and shell-output filters collapse structural output (e.g. a 200 KB MCP search response into a 4 KB structural summary); the original bytes get stashed under a `tool_output_get` handle named in the footer. The model defaults to the structural view and pulls the verbatim bytes when the shape isn't enough.

Both use the same `PasClaw.Tools.OutputCache` store. Errors stay verbatim regardless of cap (they're short, and a head/tail split would obscure the failure).

## Promptware defense

`PasClaw.Promptware` runs a substring-pattern scan on three indirect-input chokepoints:

1. **Tool output** — scanned in `RunToolLoop` after JSON condensation. Hits get a `[promptware-warning]` banner naming the matched rule and source prepended; the content still reaches the model intact (false positives — a security blog quoting an injection — survive).
2. **Recalled memory** — `memory_search` snippets, which re-enter the context looking like the agent's own notes.
3. **Stored skills** — SKILL.md descriptions advertised verbatim inside the system prompt. Flagged descriptions get suppressed outright (a banner inside the system prompt would sit in the model's most trusted real estate) and an operator pointer is logged.

Rules: instruction overrides (`ignore previous instructions`), fake system prompts (`<|im_start|>`), concealment (`do not tell the user`), system-prompt exfiltration probes, curl-pipe-to-shell droppers (two-substring rule: `curl` alone never fires).

On by default. `"promptware_enabled": false` opts out.

## `screen_point`: marks on the person's screen

Offered only while Studio or the FMX Desktop offers its computer (it is not offered for the gateway's own screen), with `computer_use.enabled`; it is read-only, so look-only is enough. It **asks nothing and does nothing** to the computer: Studio or the Desktop draws the marks on a click-through, always-on-top layer that never takes the keyboard or the mouse.

| Argument | |
|---|---|
| `marks` | Up to 8 objects. `kind`: `box` or `circle` round `x`, `y`, `width`, `height`; `arrow` pointing at `x`, `y` (from `from_x`, `from_y`, else from up and to the left, turned round at the screen's edge); `label`: `text` at `x`, `y`. `text` on the others is a caption. Words: at most 80 characters. |
| `seconds` | How long they stay: default 6, 1 to 30. They also go at the agent's next action (a click, a key...). |
| `clear` | `true` takes the marks already drawn away (first, when `marks` are given too). Alone, it only clears. |

Coordinates are pixels of the last screenshot, converted to screen pixels like a click's. The answer: "Drew 2 mark(s) on the screen for 6 s. The person sees them; they are not in your screenshots, and they go at your next action." The marks are kept out of screenshots (see [Computer use](./computer-use.md#what-the-person-sees-the-agents-pointer-marks-and-the-stops)). An older Studio or Desktop answers that it cannot draw marks on its screen.

## See also

- [Security and sandbox](./security.md) for `ShellAllowed`, the workspace boundary, and the SSRF guard.
- [Web search](./web-search.md) for `web_search` provider configuration.
- [Memory](./memory.md) for `memory_search` / `memory_fetch` / `session_search`.
- [Knowledgebase](./knowledgebase.md) for `kb_search` / `kb_get`.
- [MCP servers](./mcp.md) for bridged tools.
- [Embedding in your own app](./embedding.md) for `RegisterTool` + custom `TPasClawTool` subclasses.
