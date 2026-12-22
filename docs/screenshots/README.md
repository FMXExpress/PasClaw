# Screenshots

PasClaw's two browser surfaces, both served by `pasclaw serve` / `pasclaw
gateway` on the same port, then the DOS client and the Windows XP build.

## Web UI — chat (`/`)

![The web UI's chat tab](./web-ui-chat.png)

The full operator console: the session list, the tab strip across every
subsystem (memory, KB, files, MCP, cron, skills, workflow, vault, logs,
stats, checkpoints, relay, settings), the chat toolbar, and a composer with
mode and model pickers. The status chip in the header reads
`<provider>/<model> · N tools · N MCP`.

## Web UI — light theme

![The chat tab in the light theme](./web-ui-chat-light.png)

The same page with the light tokens. The web UI follows the OS theme until
the theme button picks one.

## Web UI — context breakdown (chat → context button)

![The context panel open above the chat](./web-ui-context.png)

What the next turn puts in front of the model, part by part: system prompt,
memory, skills, tools, messages and free space, against the model's window or,
with no window set as here, the compaction point. Served by `POST /v1/context`.

## Web UI — background jobs (`/` → Background)

![A finished background subagent open in the Background tab](./web-ui-background.png)

The jobs the agent started with `spawn_background` and `shell_background`,
in every chat, under Running and Finished. The open job is a subagent's
transcript, drawn like the chat with its tool call as a tool card, and a box
for a follow-up message. Served by `GET /v1/background`. The other web UI
shots above and below were taken before this tab was added to the strip.

## Web UI — memory (`/` → Memory)

![The web UI's memory tab](./web-ui-memory.png)

`workspace/memory/*.md` with BM25 + vector search over it, alongside the
distilled fact store on its own tab.

## Web UI — workflow editor (`/` → Workflow)

![A two-node workflow in the editor](./web-ui-workflow.png)

A saved workflow: an input feeding `read_file`, whose result feeds
`memory_write`.

## Web UI — settings (`/` → Settings)

![The settings tab](./web-ui-settings.png)

`config.json` as an editor: sections down the side with a search box, a name, a
line on what it does and the config key for each setting, providers as cards,
and a bar along the bottom that counts unsaved changes. Saved keys are
write-only fields that say whether a value is set.

## Web UI — relay (`/` → Relay)

![The Relay tab with two workers connected](./web-ui-relay.png)

Workers that run models on their own hardware and pull the gateway's
requests ([providers-relay.md](../providers-relay.md)). The line under the
title says the default provider is a relay provider; the strip counts the
workers online and the queue; each worker is a row with its models as chips,
online, its request count and when it was last seen. Below, **Add a worker**:
the gateway URL and the masked worker token, then the options (this browser,
`pasclaw relay`, Python, Replicate). The two workers are the capture
script's own: each holds `/v1/relay/poll` open with the models it names, and
takes no job. The headless browser has no WebGPU, so the in-browser worker
says so.

## Web UI — phone width

![The chat tab at phone width](./web-ui-phone.png)

390 px wide: the tab strip scrolls sideways, the chat list opens over the
transcript and starts closed, and the toolbar keeps its icons.

## Web desktop (`/desktop`)

![The web desktop: a project's chat in the Projects panel, with the Trip Budget, Focus Timer and Star Catcher apps open](./web-desktop.png)

The browser desktop in use. The Projects panel on the left holds the Trip
Budget project's chat: the request, the tool calls the agent made, its reply
and a card for the app it wrote. That app is open beside it, next to two more
the agent built in other projects; the taskbar has a task for each, the pager
and the clock.

| Light theme | A team at work |
|---|---|
| ![The same desktop in the light theme](./web-desktop-light.png) | ![A two-agent team's Factory window with its timeline and task board, the project's tasks in the tree, and the Packing List app the team built](./web-desktop-team.png) |

The second picture is a `duo` team (Foreman and 10x Developer) part-way
through a packing list: one task done, one waiting for a verdict, one being
worked on, one to do, in the Factory window's board and in the project tree.

More of the web desktop (a turn in progress, attaching a file, the Menu, the
Win98 style, files, the setup wizard, phone width) is in
[screenshots/desktop](../../screenshots/README.md#desktop).

## FMX Desktop (`desktop/`)

![PasClaw Desktop, the FireMonkey app: the Trip Budget chat, the app, the File Manager, a task and the Agents window](./fmx-desktop.png)

The native desktop client against the same gateway and the same demo
workspace: the project's chat with its attachment card, the app the agent
built in an app window, the File Manager on the trip's folder, a team task
waiting for a verdict and the Agents window.

| Windows 98 style | A team at work |
|---|---|
| ![The same desktop in the Windows 98 style](./fmx-desktop-retro.png) | ![The Factory window for the Duo team, a task's detail, the Projects window, the File Manager and the Packing List app](./fmx-desktop-team.png) |

**These are captures of the Windows build running under Wine on Linux**, not
on Windows: the fonts are Wine's substitutes (Open Sans for Segoe UI), and app
windows are drawn by Wine's built-in browser engine instead of Edge WebView2.
Layout, styles and content are the program's own. Under Wine only the active
app window shows its page (the others come up blank), so each picture has one
app in front. The menu, the light theme, a running game and the Connect dialog
are in [screenshots/desktop](../../screenshots/README.md#desktop).

## MS-DOS — `PCLAW.EXE`

![PCLAW.EXE in DOSBox-X: the model reads C:\AUTOEXEC.BAT and explains it](./dos.png)

The DOS client ([dos.md](../dos.md)) in DOSBox-X, in an interactive session.
This one is a real run, not fixture data. The request was typed at the
`pclaw>` prompt. It went down COM1 (`serial1=nullmodem ... transparent:1`) to
`pasclaw bridge --listen`, then through a gateway to Gemini
(`gemini-3.5-flash`, with `gemini_server_tools.google_search` off). The
model's `read_file` ran on the DOS drive, a host folder mounted as C: that
holds a sample `AUTOEXEC.BAT` and `CONFIG.SYS`. Taken with ImageMagick
`import` from the DOSBox-X window under Xvfb (720 x 400 text mode), then
scaled 2x with nearest-neighbour. A model's answer differs from run to run,
so this one is not reproducible byte for byte.

## Windows XP — `pasclaw.exe`

![pasclaw version on Windows XP SP2, after ver](./windows-xp.png)

![pasclaw update on Windows XP SP2 with no network](./windows-xp-update.png)

The `make xp` build ([windows-xp.md](../windows-xp.md)) on Windows XP SP2:
[VirtualXP](https://lrusso.github.io/VirtualXP/VirtualXP.htm), a LiveXP disc
in the Halfix emulator, in headless Chromium (taken again on 2026-12-22 with
the 0.1.7 build). The page's files and its `VirtualXP.iso` were served from
a local folder. The disc image was unpacked with `xorriso`, and a `PASCLAW`
folder with the exe and a batch file added; a `Run` value was added to the
`SOFTWARE` hive (`python3-hivex`) to run `cmd.exe /k X:\PASCLAW\RUN.BAT`
at logon, and `HKCU\Console` in the `DEFAULT` hive given a 40-line window;
the image was rebuilt with `xorriso -as mkisofs` and the disc's own
2048-byte boot sector (`-no-emul-boot -boot-load-size 4`). The batch file
runs `ver`, `pasclaw version`, `status`, `doctor` and `update`, with the
exit code and a `pause` after each; Playwright pressed Enter between them
and moved the pointer off the window. The pictures are the emulator
canvas's own pixels at the guest's 800 x 600. That disc has no network
stack, so there is no agent turn to show, and `pasclaw update` stops at
the release list.

## Regenerating

The DOS and Windows XP shots above were taken by hand as described; this
section is about the web UI shots.

`capture.py` seeds a gateway and drives headless Chromium against it. Two
steps, because the gateway has to be running in between:

```sh
# 1. write the fixture PASCLAW_HOME (config + MEMORY.md)
python3 docs/screenshots/capture.py init /tmp/pasclaw-shots

# 2. start a gateway against it
PASCLAW_HOME=/tmp/pasclaw-shots build/pasclaw serve --addr 127.0.0.1 --port 8330 &

# 3. seed projects, a workflow and one conversation, then capture
python3 docs/screenshots/capture.py shoot docs/screenshots
```

Each shot names its colour scheme (dark unless it says light), because the
web UI follows the OS theme and Playwright's default scheme is light.

`shoot` exits non-zero if any page logs a JavaScript error, so an unattended
regeneration cannot quietly replace these with pictures of a broken UI.

Chromium comes from Playwright (`python3 -m playwright install chromium`).
Set `PASCLAW_SHOT_CHROME=/path/to/chrome` to use a browser Playwright did not
install — needed on hosts that ship a preinstalled revision Playwright will
not look for.

### The desktop pictures

The `web-desktop*.png` files have their own script, seed data and scripted
model in [`desktop/`](./desktop/):

```sh
node docs/screenshots/desktop/capture.js
```

One command: it writes a fixture `PASCLAW_HOME`, starts the scripted model
(`model.js`, a small local chat-completions server that plays back
`playbook.json`) and a gateway on port 32180, makes the demo workspace by
using the desktop — every request is typed into a chat, and the agent creates
each app through PasClaw's own `project` and `task` tools from the files in
`seed/apps/` — and writes the three pictures above here and the rest to
`screenshots/desktop/`. No real model is called and nothing leaves the
machine. It needs `build/pasclaw` (`make all`) and Playwright for Node
(`PASCLAW_SHOT_CHROME` picks the browser, as above); with `pngquant` installed
each picture is reduced to about a third of its size. It exits non-zero if the
page logs a JavaScript error.

The File Manager shows the fixture home's path, so pass `--home` to choose a
neutral one (the committed pictures used `--home /home/demo/pasclaw`). The
taskbar clock is frozen at 10:24; times inside the Factory timeline are the
run's own, so those bytes differ between runs.

`node docs/screenshots/desktop/capture.js serve` builds the same workspace and
leaves the gateway and the model running, which is how the FMX Desktop
pictures were made: `PasclawDesktop.exe` (Win64) started with
`PASCLAW_GATEWAY=http://127.0.0.1:32180` and `PASCLAW_THEME=dark` or `light`,
windows laid out with `PUT /v1/desktop/state`, the window captured at
1600x1000. The Windows 98 pictures have `style=Win98` under `[ui]` in
`desktop.ini`. That part is done by hand; on Windows the same steps give
pictures with the real fonts and Edge in the app windows. The demo apps are
written without canvas or newer JavaScript so that they also draw in an old
embedded browser.

### What "reproducible" means here

Run twice from a fresh fixture home at the same path, `web-ui-chat`,
`web-ui-context`, `web-ui-memory`, `web-ui-workflow`, `web-ui-settings` and
`web-ui-phone` come out **byte-identical**. Three do not:

- `web-ui-relay.png`: the queue counts come from when the fixture's own
  requests (the memory distiller's, which no capture worker serves) reach the
  queue, so a run can show one queued or none. It is taken after the shots
  above and before the Background seeding, with its two workers gone again
  before that, so the other shots are unchanged.
- `web-ui-background.png`: the job's start time, its handle and "just now"
  come from the run. It is taken last, after `shoot` starts one background
  subagent from a chat of its own, so the shots before it are unchanged.
- `web-ui-chat-light.png`: a few pixels of the header's status chip differ by
  one colour level between runs. Nothing you could see changes.

`web-ui-context.png` also depends on the fixture home's path, which is in the
system prompt it measures: init at a different path and the system prompt's
count moves by a token or two.

## The web UI content is fixture data

The web UI shots are deliberately taken against a gateway holding real content — a
finished conversation, a seeded `workspace/memory/MEMORY.md`, a saved
workflow, and three projects. An empty instance photographs the chrome and nothing else, which is
what the first attempt at these produced: a blank chat pane and "No projects
yet."

That content is created by `capture.py`, not recorded from a real session.
The projects and the workflow are invented, and the assistant reply is a string in the script
delivered through the relay provider rather than anything a model generated —
which is also why the recipe needs no API key and no network. Nothing here
should be read as a benchmark or a product claim.
