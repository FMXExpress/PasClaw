# PasClaw Desktop (FireMonkey)

The native desktop client. Windows, icons, a taskbar and virtual desktops
instead of a chat log — see [`../docs/desktop-plan.md`](../docs/desktop-plan.md)
for what it is and why.

![PasClaw Desktop: a project's chat, the app the agent built, the File Manager, a task and the Agents window](../docs/screenshots/fmx-desktop.png)

The Windows build, captured under Wine (so the fonts are substitutes); the
Windows 98 style and a team at work are in
[docs/screenshots](../docs/screenshots/README.md#fmx-desktop-desktop).

It is the twin of the browser client the gateway serves at `/desktop`. Both
drive the same HTTP surface through
[`PasClaw.Client.Api`](../src/pkg/component/PasClaw.Client.Api.pas), so a
project you start in one appears in the other, and both take their colors from
the same generated palette table so a given style looks the same in each. What
the native client adds is a real style engine and **F11**, which makes the app
fill the screen and *be* the desktop.

## Requirements

- **RAD Studio / Delphi** with FireMonkey (Win64, macOS or Linux). This is a
  Delphi project; FPC has no FMX, so it is not part of `make`.

That is the whole list. Clone PasClaw, open the `.dproj`, build, run — on a
**local build** the 27 styles are there and the picker is populated on first
launch. (Remote macOS / Linux targets need one extra step; see below.)
Everything the project needs is in this repository:

| What | Where | From |
|---|---|---|
| Shared client library | `../src/pkg/{component,json,utils}` | this repo |
| Retro window manager | [`retro/`](retro/) | vendored, MIT |
| 27 styles + 221 skins | [`FMXStyles/Retro/`](FMXStyles/Retro) | vendored, MIT |

Both vendored pieces come from
[Cross-Platform-Retro-OS-Styles](https://github.com/FMXExpress/Cross-Platform-Retro-OS-Styles);
[`retro/README.md`](retro/README.md) says how to refresh either.

### HTTPS gateways: no OpenSSL DLLs

The Desktop reaches the gateway through `PasClaw.Client.Api`, which on a
Delphi build uses `System.Net.HttpClient` -- the platform's own HTTP and TLS
(WinHTTP and SChannel on Windows, NSURLSession on macOS). An `https://`
gateway (a tunnel, a remote box) needs nothing beside the exe: no
`libeay32.dll` / `ssleay32.dll`, and no Indy is linked in. The certificate
is checked against the system's trust store, so a self-signed gateway needs
its CA trusted on that machine first. FPC builds of the same unit (the tests,
`pasclaw agent --attach`) keep Indy and its TLS (TaurusTLS / OpenSSL).

### WebView2 on Windows

App windows and the Browser are `TWebBrowser`, and they ask for
`TWindowsEngine.EdgeIfAvailable` — because the legacy engine is
IE-era and renders a modern document (flexbox, grid, ES6, fetch) badly enough
to misrepresent the app the agent just wrote.

*If available* is the operative half. WebView2 is only available when
`WebView2Loader.dll` sits beside the exe; without it FMX falls back to the
legacy engine **silently**, and the app looks broken for reasons nothing
reports. So if the chat renders but an app window looks like 1998, that DLL
is the first thing to check.

The project does **not** copy it for you. A post-build event pulling it from
`$(BDS)\Redist\win32|win64` was tried and removed: that directory does not
carry `WebView2Loader.dll` on the RAD Studio installs we have looked at, so
the step was a guaranteed no-op that read like a solved problem. Put a copy
beside the exe yourself, from wherever your install actually keeps one —
usually under the `WebView2` NuGet package pulled in by a project that uses
it, and matching the platform: a 32-bit loader beside a 64-bit exe does not
load.

Shipping the app to a machine that has never run an Edge-based application
also needs the **WebView2 Evergreen Runtime** installed there; the loader DLL
finds the runtime, it is not the runtime.

### Using a different styles checkout

If you are working on the styles themselves, point the app at your copy and
it will use that instead of the vendored set:

```sh
export RETRO_STYLES_DIR=<styles-repo>/FMXStyles/Retro
```

Without the variable, `FindStyleDir` walks up from the exe looking for
`FMXStyles/Retro` — which finds the vendored copy — or
`Cross-Platform-Retro-OS-Styles/FMXStyles/Retro`, which finds a sibling
checkout.

### Remote targets (macOS / Linux over PAServer)

The walk-up finds the styles because the executable sits inside this
checkout. Build for a remote target and it does not: RAD Studio ships the
binary to the PAServer machine, which has no copy of the repository, so
`FindStyleDir` comes back empty and the picker says so. The styles are data
the project does not know it owns — nothing in `PasclawDesktop.dproj`
deploys them.

Either copy `FMXStyles/Retro` next to the deployed binary on that machine,
or set `RETRO_STYLES_DIR` there. Adding ~280 per-file deployment entries to
the `.dproj` would do it too, but hand-maintaining that list against an
upstream refresh is worse than the two-line workaround.

Only local Win64 has actually been run; the remote paths are reasoned from
how PAServer deployment works, not observed.

## Running

1. Start a gateway:

   ```sh
   pasclaw gateway              # http://127.0.0.1:8088
   ```

2. Open `desktop/PasclawDesktop.dproj` in RAD Studio and run it.

### Finding the gateway

The desktop tries these addresses in order and connects to the first that
answers:

1. `PASCLAW_GATEWAY`, when it is set. Only that address is tried.
2. The address saved by the **Connect to PasClaw** window (`[gateway] url`
   in `desktop.ini`).
3. The gateway this machine is running now, from `run/gateway.json` in
   PasClaw's home (`$PASCLAW_HOME`, else `~/.pasclaw`). This works whatever
   port it was started on (`pasclaw gateway --port 9000`).
4. `http://127.0.0.1:8088`, the gateway's default.

The token comes from `PASCLAW_TOKEN`. Without it, the desktop uses the saved
token if it connected to the saved address. For a gateway on this machine
with no token given, it uses `gateway.token` from this machine's
`config.json`, the same token `pasclaw agent --attach` uses.

When nothing answers, or the gateway answers but refuses the token, the
**Connect to PasClaw** window opens. It has the address and the token, and
says which addresses were tried. **Connect** tests the address (`/v1/health`,
then an authed call) before saving it, and then the desktop starts. The
window is also in the Menu (**Connect to PasClaw...**). There, a new address
is saved and used from the next start, since the open windows belong to the
gateway they came from. The token is saved in `desktop.ini` in plain text, as
Studio saves its own.

Environment:

| Variable | Meaning |
|---|---|
| `PASCLAW_GATEWAY` | Gateway base URL; when set, the only address tried |
| `PASCLAW_TOKEN` | Bearer token, when the gateway is token-gated |
| `RETRO_STYLES_DIR` | A styles directory to use instead of the vendored one |

## What's on screen

- **Menu** — the launcher, and the way into everything. Chat, Browser,
  Files, Library, Log, Projects, New Project, Install the App Suite,
  workspace switching and
  Display Properties, then every project in this workspace with its app
  listed underneath — click the app and it opens. That last part is how you
  reach the suite (Notes, Calendar, Mail and the rest): they are ordinary
  projects with ordinary apps, and the Menu saves you having to know that.
- **Set up PasClaw...** (Menu) — setup in a window: the web UI's own
  wizard (provider and key, model, profile, MCP servers, memory, safety;
  `/?setup=fmx-desktop`), as the web desktop shows it, so there is one setup
  to keep. It opens by itself on a gateway with no provider it can use
  where setup was never done, by this client, the web UI, the web desktop,
  Studio or `pasclaw onboard` (`GET /v1/onboarding`); finishing it records
  setup done by `fmx-desktop`. Closing it in the page, or **Start
  chatting**, closes the window (Start chatting opens Chat). It is a web
  view, so it needs WebView2 like the app windows (below).
- **Projects window** — the Projects → Tasks → Jobs tree. Double-click a
  project to open its app (or its chat, if it hasn't built one yet);
  double-click a task for its window: its owner, acceptance checks,
  submission, verdict, jobs and history, with **Edit**, **Run**, and
  **Accept** / **Reject** while it waits for a verdict; double-click a job
  to tail its log. **New Task** and **Edit** open the task form (title,
  brief, owner, acceptance checks, what it waits on). **Archive** files a
  project away (nothing is moved or deleted) and **Archived (n)** lists
  the archive. Opened from the Menu; it was a fixed
  left dock with no chrome, sitting on top of the desktop icons that name
  the same projects.
- **Desktop icons** — one per project, same double-click behavior. Each
  shows a drawing of what the project is (`uDesktopGlyphs.pas`): mail, a
  calendar, a to-do list, notes, books, a pot for recipes, a chart, a
  terminal, code, a game pad, music, a photo, a globe, a clock, a robot
  for agents, and more. The drawing comes from the project's icon hint, or
  else a word in its name or title, or else it is an app or a folder.
  Outlines are drawn in the style's ink, so the drawings fit every style.
  The web desktop shows the same drawings, generated from this unit by
  `scripts/gen-desktop-icons.py`: after changing a drawing or a word, re-run
  it, or `make test-desktop` fails.
  Labels take the style's colour when it reads on the desktop behind them,
  and dark or light text when it does not. A long name wraps onto a second
  line at a space; what still does not fit ends in "…", and the full name
  shows on hover.
- **Taskbar** — open windows, plus the pager `1 2 … +`: virtual desktops,
  window arrangements inside this workspace (also Ctrl+Alt+Left/Right).
  Switching closes this desktop's windows — the arrangement is saved
  against the desktop you are leaving and comes back when you return,
  geometry included. Workspaces are switched from the Menu (**Switch
  Workspace…**): that one changes what PasClaw remembers.
- **Chat window** — per project, streaming, with structure preserved
  (headings, bullets, numbered lists, quotes and code blocks each get their
  own control) and the model's tool use shown inline as it works: asking for
  an app should not look like a long silence followed by a sentence. While a
  turn runs, a row above the input says so: pulsing dots, *Thinking…* or
  *Running &lt;tool&gt;…*, and the time so far; above it, the turn's task
  list while the agent keeps one (`todo_write`) and it is not done — both as
  the web UI shows them. A **tool call** is one short line -- the tool's
  name and what it was pointed at, `* write_file(notes/todo.md)` -- with
  what came back indented under it (`! ...` when it failed): the line the
  gateway writes for the call, the same while the turn streams, once it
  has settled, and when the conversation is opened again from the
  Library. The call's arguments are never shown as JSON
  (`PasClaw.Client.Desk`, `make test-client-desk`).
  **Esc twice** (within a second, with the Desktop in front) stops the
  turn of the chat in front, or of the only chat that has one running, as
  its **Stop** button does. A stop takes back what the turn was about to
  ask: a question the gateway had up for it is withdrawn, one it was about
  to put up is not shown, and a request to use this computer that arrives
  after the stop is refused without its question.
  It is
  built from ordinary FMX controls, **not** a `TWebBrowser` — see the design
  note below. It sends the builder-mode system prompt, so the
  agent's deliverable is an app rather than an essay. **Chat** on the Menu
  opens the project-less one instead — no builder prompt, just a
  conversation. When a
  turn leaves a runnable app behind, the window opens it. **Versions** opens
  the app as an earlier turn produced it, and can put that version back.
  **Attach** (or a file dropped on the window) adds files as chips above
  the box, as the web chats do: a text file goes into the message, anything
  else is uploaded into the workspace (`uploads/desktop-<project>/`) and the
  message names it. The transcript shows a turn's files as cards, never
  their contents; **View** opens a text file's. The message format is
  `PasClaw.Client.Attach`, checked against the web chats' own by
  `make test-client-attach`.
  **Mic** records from the system microphone until it is pressed again,
  and the words are added to the box (the gateway's `POST /v1/stt`:
  Whisper on the PasClaw machine, or Replicate, as set up in Voice); one
  recording at a time across the desktop, and closing the window drops
  it.
  **Speak** reads the last reply aloud and becomes **Stop** while it
  plays; one reading at a time across the desktop. The audio comes from
  the gateway (`POST /v1/tts`), so the voice is the one chosen in
  **Set up PasClaw...** › Voice, the same for the web UI and Studio; with
  no voice engine set up, the chat says why.
  **The voice row**, under the message box of a project's chat, the plain
  chat and a reopened conversation (not Ask PasClaw, an agent's chat or
  Research), has what Studio's composer has, from the same code
  (`PasClaw.Client.Voice`, `PasClaw.Client.Computer`,
  `PasClaw.Client.ComputerStrip`):
  - **Voice** starts a voice conversation in that chat: say something,
    pause, and it is written down, sent, and the reply read back, then it
    listens again. The button names the phase (**Listening**, **Hearing
    you**, **Writing it down**, **Thinking**, **Speaking**), the lamp
    before it takes the phase's colour, and the line after the buttons
    says what a press does now (while it speaks: stop reading and listen;
    otherwise: end). One conversation at a time: **Voice** in another
    chat moves it there. **Mic** ends it, and closing the chat does.
    `PASCLAW_VOICE_WAV=<file.wav>` plays a WAV as the microphone, again
    and again, to try a conversation where there is no microphone.
  - **Reply audio: Off / Tones / Droid / Read aloud** -- what a finished
    reply sounds like: a short tone for yes, no, done, failed or needs
    you; the tone and droid-style chatter made from the reply's first
    words; or the reply's last text read out. One at a time, for every
    chat, saved in `desktop.ini` (`[voice] reply_audio`). Nothing sounds
    during a voice conversation, which reads its replies itself, and
    leaving a mode stops what it was playing or fetching. The tones'
    volume and which events sound are PasClaw's **sounds** setting. Where
    the PC has Windows voices, **Menu → Read aloud with** chooses between
    them and PasClaw's voice (`[voice] local_speak`).
  - **This computer: Off / Look / Use** -- computer use on the PC the
    Desktop runs on: **Off**, **See the screen**, or **See and use mouse
    and keyboard** (asked once before the first time). Saved in
    `desktop.ini` (`[computer] use`, `control`, `control_confirmed`), and
    also under **Menu → This computer**. While the agent works the PC a
    red-bordered strip at the bottom of the screen says so and asks before
    each action (**Allow once**, **Allow for this chat**, **Deny**);
    moving the mouse pauses it and Esc twice stops it -- pressed in the
    Desktop before the strip has appeared, too: see **Esc twice** below.
    It is the same
    strip, the same rules and the same code as Studio's: see
    [Computer use → From the FMX Desktop](../docs/computer-use.md#from-the-fmx-desktop).
    Windows only; elsewhere the button is greyed and says so.

  In a narrow chat window the three buttons shorten their captions
  (**Audio:**, **Screen:**) and then share the width, so the row never
  runs past the window's edge. This is not the
  [agent and your screen](../docs/desktop.md#the-agent-and-your-screen)
  feature, which lets the agent press the Desktop's **own** buttons:
  **This computer** is the whole PC's screen, outside the Desktop's
  window, which the agent can never click.
- **App window** — the app in a `TWebBrowser`. An app that declares network
  access asks before it opens.
- **Run window** — for `python` / `fpc` / `delphi` apps, which are programs
  rather than documents. It shows the exact command *before* asking, names
  which of the three places it will run in (this host, a container, a remote
  Docker host), and tails the output live.
- **Browser** — a question in, a page out, in **tabs**. Asking again with a
  page open *revises that page*; **New** opens an empty tab where a question
  starts a fresh one. **Search** is one pass. **Research** is the deep mode —
  it plans, reads several sources and synthesises — and opens a **chat
  window** rather than a progress box: it runs for minutes, narrates as it
  goes, and a follow-up there continues the report instead of starting over.
  **Make interactive** promotes the page you are looking at into an app you
  own.
- **File Manager** — the workspace directory, over `/v1/fs`. Read-only: that
  surface is already sandbox-checked and filters secret-bearing files, and a
  browse window is not the place to invent a delete button. Opening a file
  picks a viewer by what it is: `.html` renders in the Browser, a binary
  file opens a paged hex dump over `/v1/fs/peek` (a window of bytes at a
  time, so a huge file costs a window rather than a download), anything else
  opens as text.
- **Library** — what this workspace has accumulated: pages (what you looked
  up) and sessions (what you talked about). Double-click a page to read it
  in the Browser, a session to reopen that conversation with its history
  loaded.
- **Log** — the gateway's own log, replayed and then tailed live. Useful
  when the gateway is on another machine or was started by something that
  swallowed its output. It can only show what the gateway recorded: log
  level is a server-side filter applied before the buffer, so debug lines
  need `gateway.log_level` set to `"debug"` in `config.json` and a restart.
  No client-side switch can recover a line that was never emitted.
- **Display Properties** — every `.style` in the styles directory, plus that
  style's color schemes (skins). Switching reskins the whole shell, chrome
  included, at runtime. It opens from the Menu and only from there: it is
  not part of a start, first or later.

The **window layout is saved per workspace** on the gateway, not locally, so
it survives a restart and follows you between the two clients: arrange a
desktop in the browser and this app opens with it. A window you move or
resize is saved a moment after you let go of it, like one you open or
close. A restored window is moved onto the desktop there is now if it was
left on a larger one.

An **app's window** also remembers its own place: where you last left it,
and at what size, is where it opens next time -- reopened from its icon, or
after a restart. That is kept on this PC, in `desktop.ini` under
`[app_windows]` (`<project>=x,y,w,h`), and a saved layout that names the
app takes precedence over it.

**F11** toggles fullscreen — the shell mode.

## Instant commands

Ask PasClaw sends what you type to the model, which decides what it was.
For "tile the windows" that is a provider call and a wait to learn what
the sentence already said. So the desktop reads the sentence first: when
the **whole** of it is a command it knows, and any name in it fits exactly
one thing, it runs at once, with no model call. The reply says so: *done
here, no model call*.

| Type | What happens |
|---|---|
| `tile` · `cascade` · `minimize all` · `close all` · `refresh` | The whole screen. `show the desktop` minimizes too. |
| `open files` · `browser` · `library` · `log` · `projects` · `agents` · `needs you` · `display` · `console` · `setup` · `connect` · `chat` · `factory` | A built-in window. |
| `open notes` · `open notes chat` | A project's app, or its conversation (also what `open` does for a project with no app). By slug or title. |
| `switch to <window>` · `close <window>` · `maximize <window>` | A window that is up, by its title or key. |
| `put files on the left` · `move browser to the top right` | Left, right, top, bottom, the four corners, or center. |
| `theme <style name>` · `use the <name> style` | A style this desktop has. |
| `next desktop` · `previous desktop` · `desktop 2` · `new desktop` | Another desktop. |
| `help` | This list. |

"Hey PasClaw", "could you", "please" and "the" are fine around any of
them. Everything else goes to the model as before, and so does anything
the desktop cannot be sure of: a sentence with more in it ("tile the
windows and open the report"), a name that fits two things (two windows
called Notes; a project named like a built-in window) or none. It does
not guess. It runs in the **Auto** and **Control the desktop** modes of
the box; the other modes say where the sentence goes and are left alone.

A command run this way is shown in the conversation but not sent to the
gateway; the model's next turn reads the desktop's state, which is current
either way. The matcher is `PasClaw.Client.LocalCommands`, with no
FireMonkey in it. The idea of checking a phrase against built-in commands
before asking an AI is [Opensky](https://github.com/saadkamal/opensky)'s.
This is the FireMonkey desktop only; the web desktop still asks the model.

## Design notes

- **The window manager is not ours.** `TRetroDesktop` / `TRetroWindow` /
  `TRetroTaskbar` / `TRetroDesktopIcon` come from the styles repo and already
  handle dragging, 8-direction resize, activation, minimize-to-taskbar (or to
  desktop icons on Win 3.1 / CDE), windowshade collapse on the Apple styles,
  and taskbar docking per style. This unit builds a client on top of them.
  They are copied into `retro/`, not edited: a `..\..\` path to a sibling
  checkout meant the project only opened on a machine that happened to have
  one, and failed with `F1026 File not found` everywhere else. The styles
  are copied for the same reason in its runtime form — the app compiled but
  came up with no looks to switch between, which is not a working desktop.
- **Dialogs are `TRetroWindow`s**, not `InputQuery` / `MessageDlg`. They wear
  the current style like everything else, and they are the same furniture the
  agent's own questions will use when the period-native output work lands
  (§7 of the plan).
- **The chat transcript is not a browser.** It was, and that is what made
  the window a white square. A `TWebBrowser` is a native control that has to
  be swapped for a bitmap to coexist with overlapping windows, and its Edge
  engine initialises *asynchronously* — hand it a document in the same turn
  you create it and the document is dropped. Under the legacy IE engine that
  worked by accident, so the failure only appeared once WebView2 actually
  engaged. It is a `TVertScrollBox` of labels now: no native control, no
  snapshot, no engine, nothing to be blank. The markdown is parsed in
  `PasClaw.Client.Markdown` (`MarkdownToBlocks`), where FPC compiles it and
  `client_markdown_tests` asserts it, leaving this file with nothing but
  "make a label, make a memo". PasClaw Studio's chat has no browser either.
  The cost: an FMX `TLabel` has no rich text, so bold and links are
  flattened to plain text rather than styled.
- **The browser snapshot trick** is the demo's: `TWebBrowser` is a native
  control that paints above all FMX content, so an inactive window freezes
  its browser into a `TImage` and swaps the live control back on focus.
- **Windows report their own death** through `FreeNotification`, so closing
  one clears its dictionary entries rather than leaving a dangling pointer
  for the next Restore to walk. The `TWebBrowser`es do the same, and have
  to: `FBrowsers` holds them without owning them, so a closed window used
  to leave a freed pointer in the list. The activation handler only walked
  that list when a window was activated, which made it look like stability;
  the tick that asserts the live control walks it every 700 ms.
- **Logic lives in the client library, not here.** Everything with a rule in
  it — what a run record means, how a directory listing is shaped, which
  page kinds exist — is in `PasClaw.Client.Api`, which FPC compiles and CI
  tests against a live gateway. This unit is widget wiring. That split is
  deliberate: no CI here has Delphi, so the less that lives in this file, the
  less is written blind.
- **The page request runs off the UI thread.** The gateway holds the request
  open for the whole turn — minutes, for research — and Indy blocks. Doing it
  inline would freeze the form, which would mean the progress dialog the mode
  exists to show could never repaint.

## Tests

The UI needs Delphi and is not covered by `make test`. Two things cover what
can be covered without it:

```sh
make test-client-api      # the shared library, against a gateway it starts
make test-client-attach   # attachments: the message the web chats write, byte for byte
make lint-pascal-shape    # a method implemented but never declared
```

`test-client-api` starts its own gateway on a throwaway home and exercises
the routes this client depends on — projects, tasks, app state, files, pages
and promotion, desktop state, the run surface — then stops it again. It used
to skip itself unless you supplied a gateway, which meant the half that
matters most for the native client was never actually run.

`lint-pascal-shape` is a shape check, not a compiler. It catches a method
implemented but never declared — the mistake that survives review and dies
at the compiler — and it runs over the whole tree so it stays calibrated
against files that do compile. Two other checks were tried and removed for
crying wolf; the script says which and why.

**Neither is a substitute for building it.** The UI in this file has never
been through a compiler in this repo's CI. Expect a round of errors the first
time you open it in RAD Studio, and please push the fixes.
