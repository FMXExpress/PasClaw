# PasClaw Desktop

A desktop-paradigm client for PasClaw: windows, icons, a taskbar and virtual
desktops instead of a chat log. Two frontends over one backend —
a **web UI** the gateway serves at `/desktop`, and a **FireMonkey app** in
[`desktop/`](../desktop/) built on
[Cross-Platform-Retro-OS-Styles](https://github.com/FMXExpress/Cross-Platform-Retro-OS-Styles).

![The web desktop: a project's chat, and three apps the agent built](./screenshots/web-desktop.png)

![PasClaw Desktop, the FireMonkey app, on the same workspace](./screenshots/fmx-desktop.png)

The web desktop above, the FireMonkey app below (the Windows build, captured
under Wine), both on the same demo workspace. More in
[screenshots](./screenshots/README.md#web-desktop-desktop).

The organizing idea: **PasClaw answers with software, not with text.** Ask it
to handle your email and the deliverable is a small app that runs in a window
on your desktop, not an essay about how you might do it.

The design rationale lives in [`desktop-plan.md`](desktop-plan.md); this page
is how to use what is built.

---

## Quick start

```sh
pasclaw gateway                 # http://127.0.0.1:8088
pasclaw project seed            # install the system suite
pasclaw mail sync               # optional: fill Mail from IMAP
```

Open <http://127.0.0.1:8088/desktop>. The full agent chat + configuration
surface is still at `/`, and opens inside the desktop as a window: Menu →
**Agent Console**.

Menu → **Set up PasClaw...** opens setup in a window: the web UI's wizard
(provider and key, model, profile, MCP servers, memory, safety; see
[Gateway → Setup](gateway.md#setup)). It opens by itself on a gateway with
no provider it can use where setup was never done, by this or any other
client or `pasclaw onboard`. Finishing it records setup done by `desktop`;
**Start chatting** opens Ask.

For the native client, see [`desktop/README.md`](../desktop/README.md).

---

## The hierarchy

| Level | What it is | Where it lives |
|---|---|---|
| **Workspace** | A separate set of projects, pages and desktop layout. Switching one is like switching virtual desktops. | `$PASCLAW_HOME/workspace`, `workspace2`, `workspace3`, … |
| **Project** | A thing being built, usually an app, plus its tasks. | `<workspace>/projects/<name>/` |
| **Task** | A unit of intent inside a project. | `.../tasks/T0001/` |
| **Job** | One agent run working a task. | `.../tasks/T0001/jobs/J0001/` |

Everything is a JSON manifest on disk — greppable, syncable, no database.

### Workspaces

The original `workspace/` directory **is** workspace #1; nothing moved when
this landed. New ones are siblings:

```sh
pasclaw workspace list
pasclaw workspace new "Home"     # creates workspace2
pasclaw workspace use workspace2
```

Or without a terminal: the **web UI**'s header shows the active workspace
and its menu switches to another or makes a new one, and **Settings ›
Workspaces** lists them all; **Studio** has the same list on **Settings ›
Workspace** and names the workspace in its window title. A switch from any
client asks first, then starts a new chat and shows the new workspace's
chats; it is refused (`409`, `"busy":"turn"`) while a chat turn runs,
because a chat follows the active workspace and its memory, files and
transcript would land half in each. Teams, board jobs and cron pin their
own workspace and carry on. If the workspace is bound to a profile the
running gateway did not start with, the switch says so (`warning`).
A Settings save keeps `active_workspace` and `workspace_profiles` as the
file has them (they are not TConfig fields; a save used to drop them and
move the gateway back to workspace 1).

`$PASCLAW_WORKSPACE` overrides the active workspace for a single process,
which is how a subagent or a second gateway runs against another set of
projects without editing your config.

**A workspace is a wall.** Memory (facts, notes, MEMORY.md), sessions,
skills, the knowledgebase, checkpoints, cron state, projects, pages and the
desktop layout are all per-workspace. Business A in workspace 1 and business
B in workspace 2 do not know each other: what the agent remembers, what it
has indexed, and what its sandbox can reach all switch together, and
`workspace_isolation_tests` proves it — including that with
`restrict_to_workspace` on, the sandbox *refuses* a read into the other
workspace rather than merely not finding anything.

Single-workspace installs are untouched: every path resolves byte-for-byte
to what it was before (also pinned by test). One caveat: **one gateway
serves one active workspace at a time** — for truly concurrent work in two
workspaces, run two gateways on different ports.
[`workspaces-plan.md`](workspaces-plan.md) has the full design story.

**Desktops live inside a workspace.** The taskbar pager `[1] [2] [+]`
(Ctrl+Alt+←/→) switches *desktops*: numbered window arrangements, cheap,
instant, invisible to the agent. Each keeps its own layout, saved on the
gateway. Switching *workspaces* moved to the menu (**Switch Workspace…**)
behind a confirmation that names what it does — because after the isolation
work it genuinely changes what PasClaw remembers, and the consequential
action should not have the one-click gesture.

**A workspace can name its profile:**

```sh
pasclaw workspace bind workspace2 security
```

Working in `workspace2` then applies the `security` profile's config —
per-business providers, keys or sandbox settings with no new mechanism.
Precedence: `--profile` / `$PASCLAW_PROFILE` still win; the binding beats
the global `profile` field.

**Cron fires as its workspace.** New entries are stamped with the workspace
they were created in, and the scheduler pins its thread there for the
firing — business B's nightly job runs with B's memory and notes even while
you are looking at A. Shell skills carry the pin across the process
boundary too: children are spawned with `PASCLAW_WORKSPACE` set to the
pinned workspace, so a script that asks PasClaw for its workspace gets the
right answer. Entries created before tagging keep the old behaviour
(whatever workspace is active).

### Projects, tasks and jobs

```sh
pasclaw project list
pasclaw project new "Spam Filter"
pasclaw project show spam-filter
```

Every chat has `project` -- it is how any conversation builds an app (see
[Making an app from any chat](#making-an-app-from-any-chat)). A standing
agent — a team's member — always has the board tools below as well. An
ordinary chat's model finds `task` and `rule` with `tool_search` and **asks
you** before using them, in Needs you
([teams](./teams.md#flags-none--it-asks)); the old switch below says yes for
every chat in advance:

```json
{ "desktop_tools_enabled": true }
```

| Tool | Actions |
|---|---|
| `project` | `list`, `create`, `get`, `update`, `app`, `errors` -- every chat's |
| `task` | `list`, `create`, `update`, `next`, `job`, `submit`, `verdict` |
| `rule` | `draft`, `list` -- a proven held-out check for a repeated reject cause |

The desktop does not need `task` and `rule` — both clients drive the board
over HTTP, and everything in this document works with the flag off. They
exist for when you want the *model* to open and close its own tasks. Off by
default on purpose: PasClaw's behaviour should not change for someone who
never opens a desktop. Same opt-in shape as `cron_tool_enabled`.

**Software Factory** (Start menu, or **Build with a team** in Ask PasClaw)
starts a team on a sentence and opens its factory window — the conversation
with the team's lead beside the live board; see
[teams](./teams.md#the-software-factory).

**New task…** and each row's **Edit** open one form: title, notes (the
brief), **owner**, **acceptance checks** (one per line — what the verdict is
given against) and **waits on** (the board's other tasks, ticked). The same
fields the `task` tool takes, so a task made by hand is not a lesser task.
On a board a [team](./teams.md) works, saving it is news to the team at once:
a task with an owner tells the owner (when it can start), one without tells
the team's lead — or the agents that take unassigned work — and either puts a
team the finished board had parked back on. Edits send only what changed;
checks are frozen once work starts, except to you, and changing them then is
recorded as yours. Titles too long for the pane end in "…"; the row's
tooltip has the whole line, the notes and the checks.

Jobs are opened by the runtime when a turn starts working a task, so the
model only has to close them. Opening a job marks its task **active**;
reporting a job **done** closes the task. The desktop tree shows this live.

**Needs you.** A taskbar button that appears only when something waits
on you, with the count: decisions an agent team asked for, permission
`ask` requests the gateway is holding a tool call on, and submitted tasks
no agent can review, and MCP servers waiting for you to sign in (OAuth).
Its window answers each — a decision's choices as
buttons (or a free-text answer), Allow once / Allow for this session /
Deny for a permission ask, Accept / Reject for a review, **Sign in** for
an MCP server: its login page opens in a new tab (the web desktop) or
your system browser (the FMX desktop), and once you sign in the server
connects and leaves the list ([MCP → Authorization](./mcp.md#authorization-oauth)). It repaints on
the `decision` and `permission_request` events. See
[teams](./teams.md#needs-you-one-queue-for-your-calls).

**Boards that require review.** An agent team's board requires a second
agent's verdict ([teams](./teams.md#review-the-board-holds-the-rule)):
there, a job reported done **submits** its task instead, and the task
waits in **review** until someone other than its builder gives the
verdict. The tree shows such a task in its own colour, "waiting for a
verdict", with **Accept** and **Reject** on the row — you are the
authority the review exists for, so your verdict needs no reviewer
list (a reject still asks for the reason its builder will read). A
project row carries `⚖ 1` for work waiting on a verdict. Expanding a task
shows its criteria, the submission's evidence, the verdict, its jobs, and
its history from the board's activity log. The checklist mirror (the
model's `todo_write` list reflected onto the board) only *adds* tasks on
such a board and never touches a task in review: its writes go out as
yours, and ticking an item must not close work past the review it is
held to.

**Finished work gets out of the way.** A board never forgets, which is
right for the record and wrong for a dock — after a team has worked a
project for a day the list is mostly history, and the two things you
still have to do are somewhere in the middle of it. So:

- **Done tasks fold** behind a single `3 done` row in the tree. Click it
  to put them back. Nothing is hidden that isn't one click away, and
  nothing is deleted.
- **A finished project says so.** A board whose tasks are *all done*
  gets a ✓ instead of an open-work count. Two qualifiers matter and the
  server sends `finished` so every client draws the line in the same
  place: a board with *no* tasks is not finished, it is empty; and it
  is **done** tasks that decide it, not the absence of open ones —
  `open_tasks` counts todo + active, so a board of nothing but
  **blocked** tasks has zero open and is the furthest thing from
  finished. A board like that shows `⊘ 2` instead, because work that is
  stuck is the last thing that should look quiet.
- **Archive** files a project away: it leaves the projects list and the
  desktop, and everything — tasks, jobs, the app, the conversation —
  stays exactly where it was. `show archived (2)` at the foot of the
  tree brings them back, and **Unarchive** in the project's own pane
  undoes it. This is the answer to a project that got *done*; **Delete**
  is still there for a half-built idea nobody wants, and still takes the
  work with it.

```
POST /v1/projects/<name>/archive   {"archived": true}   # or false
GET  /v1/projects                                       # archived excluded
GET  /v1/projects?archived=1                            # all of them
```

A project carries `tasks`, `open_tasks`, `done_tasks`, `blocked_tasks`,
`review_tasks` (also counted open), `review`, `reviewers` and `finished`. The list response carries `archived` (how many were
left out) and `names` (every project name, archived included) so a
client can offer "show archived (2)" without a second request, and can
still answer "does this project exist?" correctly about one that is
merely filed away.

An empty body on `/archive` means *archive it* — the common call.
Un-archiving says so explicitly. A body that was sent and could not be
parsed is a **400**, not the default: a truncated request must not
quietly change anything.

Archiving is deliberately **not** automatic when the last task closes. A
board that empties is very often about to get its next task, and a list
that hid work the moment it went green would have people chasing
projects that vanished under them. Finishing is the machine's
observation; filing away is your decision.

**Seeing it, and acting on it.** The **Projects** window is the whole chain
in one place — project → app / tasks → jobs — and every level is
double-clickable: a project opens its app or its chat, an app opens (or, for
a process app, opens its Run window), a task opens the project chat, a job
opens its log. Its buttons act on whatever is selected:

| Button | What it does |
|---|---|
| **Open** | The same as double-clicking the selected row |
| **New Task** | Add a task to the selected project |
| **Run Task** | Put PasClaw to work on the selected task — **this is what opens a job under it** |
| **Status** | Cycle the selected task: todo → active → done |
| **New Project** / **Edit App** | Create a project; edit the selected project's app source |
| **Rename** / **Delete** / **Refresh** | The selected project's title, the project itself, the board |

Run Task is the link that used to be missing from the desktop: without it a
task was a note to itself, and jobs only ever appeared because something
else happened to create one. The gateway answers as soon as the job is
*open* and runs the turn on its own thread, so the tree fills in through
live events rather than the window blocking for the length of the turn.

In the **web desktop** the same gesture is a **Run** button on the task row
itself, in the projects tree. It starts the job and opens its log in one
click — a job nobody can watch is the same silence as no job at all. A task
the agent is already working (`active`) is not offered the button; a
finished one is, since re-running a done task is an ordinary thing to want.
The row's own state arrives on the event feed, so it follows the job
without a reload.

The menu lists each project's **Tasks (n open of m)** under it, which opens
the Projects window with that project selected and expanded.

---

## Apps

A project's app lives in `projects/<name>/app/` and is described by
`app.json`:

```json
{
  "name": "Spam Filter",
  "kind": "page | html | python | fpc | delphi",
  "entry": "index.html",
  "window": { "width": 640, "height": 480, "icon": "Mail" },
  "permissions": { "network": ["imap.gmail.com:993"], "env": ["IMAP_PASSWORD"] }
}
```

Five kinds, cheapest first:

| Kind | What it is | How it opens |
|---|---|---|
| `page` | A static HTML document, **no scripts**. What an answer page is. | Served, opened in a window |
| `html` | A self-contained page **with** scripts, using the state store below. | Served, opened in a window |
| `python` | A script the runner spawns. | `POST /v1/apps/<p>/run` |
| `fpc` | `build` runs first (`fpc ...`), then the binary. | `POST /v1/apps/<p>/run` |
| `delphi` | `build` via a RAD Studio toolchain, then the binary. | `POST /v1/apps/<p>/run` |

`permissions.network` and `permissions.env` are **shown to the user before
the app opens**, not buried in a file nobody reads.

**The app a turn builds opens.** When a turn in a project's chat writes the
project's app -- the `project` tool's `action="app"`, a file tool writing
into `app/`, or anything else the feed's `app-updated` reports while the
turn runs -- the web desktop opens the app's window as the turn ends, with
the conversation in its left pane and the keyboard in its message box, and
reloads an app window that is already open (an app with unsaved work keeps
it and offers **Reload**). The FMX desktop opens the app after a turn that
leaves one ready. On the web desktop, if you are typing somewhere else when
the build ends -- another chat, the Ask window, a form, or inside another
app (its frame has the keyboard; the desktop cannot see further in, and
does not need to) -- the window still opens, but the keyboard and the front
window stay where you are. A turn that did not touch the app opens nothing.

### Making an app from any chat

Apps are not only the desktop's. Any conversation -- the web UI's chat, the
CLI, a channel -- can build one, because every chat has the `project` tool
and its **`action="app"`**:

```json
{"action": "app", "name": "packing-list", "kind": "html", "title": "Packing list",
 "files": [{"path": "index.html", "content": "<!doctype html>..."},
           {"path": "style.css", "content": "..."}],
 "window": {"width": 480, "height": 640}, "icon": "List",
 "permissions": {"network": ["api.example.com:443"], "env": ["API_KEY"]}}
```

`files` is a list of `{"path", "content"}`: a path relative to `app/` and its
full text. A list, because a model writes the keys of a free-form object as it
likes: Gemini sent `index.html` as `index_html` and the app was refused for
want of its entry. The older object form, `{"index.html": "..."}`, is still
taken, and a key spelled like `index_html` (no `.`, an extension after the
last `_`) is written as `index.html`, and so is the entry sent with no extension at all (`index` when the entry is `index.html` and is not sent too), the answer's `note` saying so. `name`
may be left out in a conversation that is one project's -- the desktop's
`desktop-<project>` chat, or one already linked to a project -- and `project`
is taken for it. `run` and `build`
are the process kinds' commands (`{port}` is the port the runner assigns).
The project is made when it does not exist yet. A later call **merges** into
`app.json`: send one changed file, or one window field, and everything else
-- a hand-written `build` line, the declared permissions -- stays. Refused,
and nothing written: a path that leaves `app/` (`..`, an absolute path, a
drive letter, a backslash, or a symbolic link inside the folder), `app.json`
itself (send the fields), `state.json` and `.env` (the user's), a kind that
is not one of the five, a new app with no kind, an entry that is not in the
folder after the write (the refusal lists the paths the call sent), a compiled app with no `run`, and a write the
sandbox refuses. The answer is the app's state as `GET /v1/apps/<p>`
reports it -- `servable`, `ready`, `url`, `runnable`, the planned command
-- plus the files written. One field differs on purpose: the tool's `url`
is the plain `/apps/<p>/`, where the route answers the
[keyed URL](#the-frame-key) the operator's UI frames the app from. The
model has no use for the key, a tool result goes to the model's provider
and into the saved transcript, and the key dies with the gateway process,
while `/apps/<p>/` stays a link the model can give the user.

The tool rides in every chat's tool list, so its description is kept to a
few lines (about 270 tokens with its schema). The rules an author needs
come back from the tool when they are needed:

- **`action="app"` with only `name`** answers with where the project and
  its app stand, then the rules, and writes nothing. The description tells
  the model to make this call before it writes a new app.
- **`action="create"`** adds them to its answer.
- **A new app's first write** adds them as `"rules"` to its answer, for a
  conversation that skipped the call above, so its next call can fix what
  breaks them.

A conversation is sent them once (the second create, or a write after the
rules call, comes back without them). A call that belongs to no
conversation (a one-shot, an MCP call) always gets them on a new app.

The rules cover every app field and these points: the kinds, lightest
first; that a served app runs in a sandboxed
frame under a CSP that loads nothing from another origin (no CDN scripts,
styles, fonts or images, no fetch elsewhere), lets no form post and leaves
it no `localStorage`; that its scripts may be classic or ES modules
(`<script type="module">`, `import "./game.js"`), and `fetch()` of its own
files works, all by relative URL; that it keeps data through `pasclaw.js`
(`pasclaw.getJSON` / `pasclaw.setJSON`) and never calls the API itself; and
that a process app declares its network and env and runs only when the
user confirms. They are one text (`AppAuthoringRules` in `PasClaw.Apps`),
which the desktop's **Run Task** jobs put in their prompt too.

The conversation that builds an app is **linked** to its project -- by
`project` `create` or `app`, or a file tool writing into `app/` -- and the
gateway reports the link (`"project"` on `/v1/sessions`) and announces it
on the feed (`session-project`, then `app-updated` whenever the app
changes); see [Gateway → Conversations linked to projects](./gateway.md#conversations-linked-to-projects).
The web UI's chat shows the linked project's app in its right column and
reloads it as the agent writes -- framed as soon as the pane shows it, or,
when **Start automatically** is off for that app or it was starting when the
page last stopped (a heavy app can take the tab down), behind a **Start**
button; its **New app** button makes a project from
a name and an idea and starts the agent on it in the project's own
conversation (`desktop-<slug>`, the one this desktop opens), and
**Projects** opens any project's conversation. A process app gets the Run
window there too: the exact command from the gateway's 409, the declared
permissions, Run / Stop / Open and the log.

### Apps made from a workflow

A saved [workflow](./workflows.md) becomes an app with one step: **Make
app** in the web UI's Workflow editor, `pasclaw workflow app <id> [--kind
html|python|fpc|delphi] [--project NAME]`, or `POST
/v1/workflows/<id>/app` with `{"kind": ..., "project": ...}` (answers
`{project, kind, open, app}`). Each makes a new project -- named after the
workflow, or the name given; a taken name gets `-2`, `-3`, ... and a suite
app's name (`notes`, `mail`, ...) is never used -- writes its app, and tells
open desktops, which show it at once. `/desktop?open=<project>` opens it.
Its `app.json` names the workflow in a `workflow` field. The four kinds and
how each one runs are in [Workflows → Make it an app](./workflows.md#make-it-an-app).

An `html` app is a page with a form for the workflow's inputs; Run calls
the action `workflow` through the SDK:

```js
await pasclaw.action("workflow", { inputs: { topic: "cats" } });
// {ok: true, workflow: "summ", outputs: {summary: "..."}, nodes: [...], output_dir: "..."}
await pasclaw.action("workflow", { describe: true });   // {id, name, description, inputs, outputs}
```

What that action can and cannot do:

- It runs **the workflow the app's own `app.json` names** -- the saved one,
  as it is now, so editing the workflow changes the app with no new app.
  Nothing in the request can name another workflow or send steps: the body
  is read for `inputs` (strings; a number or true/false as its text) or
  `describe`, and nothing else. Only making the app writes the `workflow`
  field; the `project` tool keeps it when it merges a manifest but cannot
  set it.
- It runs through the same dispatch and gates as `POST
  /v1/workflows/<id>/run`: every step under the [permission
  rules](./workflows.md#every-step-goes-through-the-same-gates), an `ask`
  refused (there is nobody to ask). Declared outputs are written to the
  workspace as `pasclaw workflow run` writes them.
- It is bounded: the answer comes within 10 minutes (else 504, and the run
  finishes in the background with its result dropped), and one run of a
  workflow from apps goes at a time (another is 429). A blank required
  input is 400, a workflow that is gone 404, and a gateway with workflows
  off answers 404.
- Like every action, on the shared `--apps-port` origin it is reachable by
  any app opened there standalone; inside a desktop window the broker sends
  it only for the window's own project.

The SDK waits up to 15 minutes for an action's answer (10 s for a state
call).

### Opening an app from a link

`/desktop?open=<project>` opens the desktop with that project's app on it:
once the desktop has loaded its workspace, projects and saved layout, it
opens the app the way a double-click on its icon does -- a web app's
window, or a process app's Run window -- and raises it instead if the
layout already brought it back. The web UI's App pane links here as
**Open in a window** when apps share the gateway's origin (with
`--apps-port` it opens the app's own URL instead). The parameter is taken
off the address as it is handled: the window is in the saved layout from
then on, so a reload brings it back by itself, and a reload after it was
closed does not reopen it. A desktop that cannot load yet -- a gateway
that wants its token -- keeps the parameter, so the reload after the
token is saved still opens the app.

The gateway answers for its active workspace, so a project that is not
in it -- a mistyped name, or one in another workspace -- gets a note
saying there is no such project in this workspace, naming it (and, with
more than one workspace, pointing at **Switch Workspace**); a project with
no app yet gets a note with a button to its conversation. Nothing opens in
silence, and nothing switches workspace on its own. A desktop already
open in another tab is not reused: the link opens a new one.

### Running the process kinds

```
POST /v1/apps/<project>/run     {"confirm": true}   -> {state, port, url, command}
POST /v1/apps/<project>/stop
GET  /v1/apps/<project>/runlog  -> combined stdout+stderr, capped
```

Running an agent-written `run` line is arbitrary code execution on your
machine. That is the deal the app factory makes — the same one `shell_exec`
already makes — and the runner is explicit about it:

- **Nothing starts without consent.** A `run` without `"confirm": true`
  answers **409** and hands back the exact command, so a client can show the
  user what they are approving. A confirmation that hides the command is
  theatre.
- The child's cwd is the project's `app/` directory.
- **Secrets never come from `app.json`.** An app declaring
  `permissions.env` gets those names filled from `projects/<n>/app/.env`, a
  file only you write. Nothing else from the parent environment is inherited,
  so an app cannot read your provider keys just by existing.
- A `{port}` in the `run` line gets a free port (8700+) and the app's URL
  comes back in the response; `$PORT` is also set.
- One child per project, tracked and killable. Every child is stopped when
  the gateway stops.

**Where it runs.** Set `shell_backend: docker` in config and the child runs
in a container instead of on your machine:

```
docker create --rm --name pasclaw-app-<project> \
  -v <project>/app:/app -w /app -p 127.0.0.1:<port>:<port> \
  [-e DECLARED_NAME=...] <image> sh -c "<the run line>"
docker start pasclaw-app-<project>
```

Only the app's own directory is mounted, and the port is published to
**loopback**, never `0.0.0.0` — a containerised app must not become reachable
from your network because Docker helpfully bound a wildcard. Nothing is
privileged and nothing is on the host network.

This deliberately drives the `docker` CLI rather than reusing the shell
backend's `Exec`, which is one-shot: a long-lived server started through it
would have no handle to stop. A created-then-started container has an id, so
`stop` and `runlog` have something to address.

**A remote daemon works, with one limit.** `docker context use` or
`DOCKER_HOST` points the CLI somewhere else, and PasClaw asks docker where it
is rather than reading the environment — a context switch repoints the CLI
without touching env vars, and guessing wrong here fails silently. When the
daemon is remote:

- the app directory is **copied in** with `docker cp` instead of bind-mounted,
  because a `-v` path resolves on the *daemon's* filesystem and would leave
  the app looking at an empty `/app`;
- an app that **serves a port is refused**, with the reason. A published port
  binds the daemon's loopback, which this gateway cannot reach, and publishing
  `0.0.0.0` instead would expose your app to that host's whole network.
  Console apps still run.

Every run record carries `backend: "host" | "docker" | "docker-remote"` and
the run window shows it, so you always know which side of which boundary your
app is on.

### Which machine is "local"

The two clients are not symmetric, and pretending otherwise would be the
kind of lie that costs you an afternoon:

| | FireMonkey client | Web client |
|---|---|---|
| `html` / `page` apps | in the app's own browser view — **your machine** | in the browser — **your machine** |
| `python` / `fpc` / `delphi` apps | spawned by the gateway it is talking to | spawned by the gateway it is talking to |

If you run `pasclaw gateway` on the same machine as the client, everything is
local and the distinction never comes up. Point either client at a gateway on
another box and it splits: HTML apps still run in front of you, because a web
page runs where it is rendered, while a process app runs where the gateway is,
because that is the machine with the filesystem, the ports and the compiler.

So the web UI cannot build you a *native* app that runs on your machine —
there is nowhere to put it. What it can build is HTML apps that run in your
browser, and console or server apps that run on the gateway host and show
their output (or their port) in a window. The FireMonkey client, run beside a
local gateway, is the configuration where "PasClaw builds software for this
computer" is literally true.

The run window names the host, and `GET /v1/desktop/config` reports it, so a
client never has to assume.

### Persistence without a backend

Most useful small apps need a little state — filter rules, a todo list, a
reading log — and spawning a Python process for that is absurd. Every project
gets a key/value store at `projects/<name>/app/state.json`, reachable at:

```
GET    /v1/apps/<project>/state           list keys
GET    /v1/apps/<project>/state/<key>     {"key","exists","value"}
PUT    /v1/apps/<project>/state/<key>     body is the value
DELETE /v1/apps/<project>/state/<key>
```

An unset key answers **200 with `exists: false`**, not 404 — every app's first
run reads keys it has never written.

Apps do **not** call that endpoint directly. They include the SDK the gateway
generates per project:

```html
<script src="pasclaw.js"></script>
<script>
  const books = await pasclaw.getJSON("books", []);
  await pasclaw.setJSON("books", books);
</script>
```

**Unsaved work.** A desktop reloads an app's window when the agent changes the
app, and a reload throws away whatever was typed into it and not saved. The
SDK reports it: the first `input` or `change` marks the app as having unsaved
work, and a successful `pasclaw.set` / `setJSON` marks it saved
(`pasclaw.markDirty()` and `pasclaw.markClean()` are there for an app that
saves some other way). While it has unsaved work, a desktop holds the reload
and offers it: **Reload** in the window. In a frame (the web desktop) the SDK
tells the frame's parent page. As the top-level page -- the native desktop's
app window, or a tab -- it has no parent, so it tells the gateway instead:

```
PUT    /v1/apps/<project>/dirty           body "1" (unsaved work) or "0" (saved)
```

Nothing is stored. The gateway passes it on to the desktops as an `app-dirty`
event. Like the state routes, it is open to the apps origin.

<a id="runtime-errors"></a>**Runtime errors.** When an app breaks, it breaks in its window: an
uncaught `TypeError` that stops a game loop, a rejected promise, a
`console.error`, a script that would not load. The model fixing it used to
see none of that -- it got the user's symptom ("the keys don't work") and
the source, and guessed. The SDK reports them now, for the agent: each
distinct error at once, with its file and line made relative to the app's
root, whatever folder the page is in (`game.js:901:14`, `views/list.js:2`),
and the top of its stack; repeats of it (a loop throws
sixty times a second) counted and sent as one report every two seconds; at
most 30 distinct errors per load. Every report names the load it came
from, and the gateway keeps the current load's only, so an error from code
the agent has since replaced goes with the reload that replaced it. With the
app open twice -- a tab left open while the desktop reloads it -- the window
whose load was replaced is not listened to: its reports would take the list
back to old code. Framed,
the SDK tells the page it sits in, which forwards it with its own bearer
(the web desktop, and the web UI's App pane, for their own frames only);
as the top-level page -- the native desktop's app window, a tab -- it tells
the gateway, on the apps origin like `dirty`:

```
POST   /v1/apps/<project>/errors   {"run","load":true} | {"run","kind","message","source","line","col","stack","count"}
GET    /v1/apps/<project>/errors   the current load's: {"run","errors":[...],"dropped"}
DELETE /v1/apps/<project>/errors
```

The agent gets them two ways. A **project chat** -- the session
`desktop-<project>`, which both desktops and the web UI give a project's
conversation -- carries them in its system prompt while there are any,
under "The app's runtime errors", so a turn starts from the exception, not
the symptom. And the `project` tool's **`action="errors"`** (with `name`)
reads them from any chat. An `html` app's pages are served with the SDK
added just inside `<head>` when they do not include it, so every app
reports, whether or not it keeps data; the generated `pasclaw.js` answers at
any depth, so a page in a folder finds it beside itself. In memory only: they describe a
running window. In the run that found the problem (a WebGPU game whose
"keys don't work" was a HUD method that did not exist, throwing at the
player's first hit and stopping the loop), the turn that had the error in
its prompt took three model calls; without it, nine.

It works as an ES module too (`<script type="module" src="pasclaw.js">`), so
an app written as modules -- a WebGPU game importing its own `./game.js` --
needs nothing special; see [The frame key](#the-frame-key).

The SDK also exposes a **narrow read window** onto the agent's own surfaces,
which is what the Calendar, Library and Cookbook suite apps are built on:

```js
const crons = await pasclaw.read("cron");
const hits  = await pasclaw.read("kb", "expenses");   // kb takes a query
```

| Surface | What it is |
|---|---|
| `cron` | scheduled agent jobs |
| `sessions` | the session list |
| `providers` | the model catalogue, `has_key` only — never the key |
| `pages` | answer-page history |
| `projects` | the board |
| `memory` | the distilled facts the model is primed with |
| `notes` | markdown notes under `memory/notes/` |
| `skills` | what can be scheduled |
| `tasks` | the calling project's tasks (scoped by the route, not the app) |
| `kb` | the knowledgebase — searched server-side; takes a query |
| `checkpoints` | how far undo reaches |

The allowlist is enforced **server-side** in `PasClaw.Gateway.Desktop`, so it
holds however the app is opened. There is no `config` surface and no write
side; a provider entry reports `has_key: true/false` and never the key.

Reading and writing cannot make anything *happen*, and some apps need that —
Mail has to be able to go and fetch. So there is a third verb, and it is an
allowlist too:

```js
const r = await pasclaw.action("mail-sync");             // {filed: 3}
await pasclaw.action("note-save", { title, body });      // args ride as JSON
```

`POST /v1/apps/<project>/action/<name>` runs only names the gateway
implements, and only for the project each one belongs to:

| Action | Whose | What it does |
|---|---|---|
| `memory-remember` / `memory-forget` | Brain | edit the facts the model is primed with |
| `note-save` / `note-delete` | Notes | write markdown under `memory/notes/` |
| `task-add` / `task-done` | To Do | edit the real project board |
| `cron-add` / `cron-remove` | Calendar | schedule an installed skill |
| `mail-sync` | Mail | fetch from IMAP |
| `mail-draft` | Mail | summarise a message and draft a reply |
| `workflow` | an app made from a workflow | run the workflow its `app.json` names ([below](#apps-made-from-a-workflow)) |

An unknown action and a real action asked for by the wrong project both
answer **404**. The pairing is the security property, not the name list:
without it any app could drive `memory-forget` and edit what the assistant
knows about you. For `workflow` the pairing is the app's own manifest: an
app whose `app.json` names no workflow has no such action.

**Why the indirection.** App frames are sandboxed *without*
`allow-same-origin`, so generated code cannot reach the desktop's DOM or the
operator's bearer token. That also puts them in an opaque origin, which blocks
their own network access. So the SDK posts a message to the desktop, which
makes the call **scoped to the project the frame actually belongs to** — an
app cannot name another project's store. Opened standalone (a plain tab, the
native client's browser window) the page is genuinely same-origin and the SDK
falls back to `fetch`. Same two calls either way.

#### The frame key

That opaque origin has one more consequence. A classic `<script src>` is
fetched without CORS and sends no `Origin`, but everything else an app loads
as a CORS request -- an ES module (`<script type="module" src>`, `import
"./x.js"`), a `<script crossorigin>`, a `fetch()` of its own `data.json` --
goes out with `Origin: null`. A gateway with no token refuses that origin
(any other site's sandboxed frame sends it too; see
[Gateway § Authentication](./gateway.md#authentication)), and the browser
would not hand such an answer to the frame without
`Access-Control-Allow-Origin` anyway. A model-written game built on modules
showed a black canvas: `pasclaw is not defined`.

So the operator's UI frames an app from a **keyed URL**,
`/apps/<project>/~<key>/`, where `<key>` is the hex of the first 16 bytes of
HMAC-SHA256(secret, project), the secret 32 random bytes made once per
gateway process. The route serves it exactly as `/apps/<project>/`, so the
app's relative URLs resolve under the key; a key that is not the project's
is a 404. A `GET` under a valid keyed path that comes with `Origin: null`
is the one request a token-less gateway does not refuse for its origin, and its answer carries `Access-Control-Allow-Origin: null` and
`Vary: Origin`. Nothing else is waived: the `Host` check still applies.

**On a gateway with a token** the key is the credential for those files. A
frame cannot send the bearer, so without `--apps-port` no client could show
an app -- and a gateway behind one proxied port, a hosted one, has no second
port to give. So on the main port of a gateway with no apps listener, a `GET` (or
`HEAD`) under a valid keyed path is served without the bearer, and only that: the plain
`/apps/<project>/`, a wrong key, one project's key on another, a `POST`, a
`..` out of the path and every API route still want the token. What the
token also guarded -- app code opened as a page of the gateway's origin
reading the token the UI stored, or calling the API -- is taken away by the
answer itself: it carries `Content-Security-Policy: sandbox allow-scripts
allow-forms allow-pointer-lock`, beside the app's own policy, so the page is
an opaque origin wherever it is opened, a tab of its own included. Checked
in Chromium: framed or in its own tab the page renders and its modules run,
`self.origin` is `null`, `localStorage` throws `SecurityError` and a
`fetch('/v1/sessions')` fails. The `--apps-port` listener serves keyed
paths like any other `/apps/*`.

The key is handed out only where the operator's UI reads it:
`GET /v1/apps/<project>` answers `"url": "/apps/<project>/~<key>/"` (and
`POST /v1/pages/<id>/promote` the same, plus `index.html`), a route behind
the token, or without one behind the refusal of other sites -- so another
site cannot build the URL. The web UI's App pane, its probe and **Open in a
new tab**, and the desktop's app windows all use that `url`. The plain
`/apps/<project>/` keeps working as before -- classic scripts, a link the
model wrote, the native client's browser window -- and a restart retires
every key, which the UIs read afresh when they load or reload an app.

### Containment

Generated apps are model-authored code, written from text that web pages may
have influenced. Four layers hold them:

1. **Path resolution** — `/apps/<project>/...` resolves only inside that
   project's `app/` directory, and only for an allowlisted extension set.
   Traversal (`..`, encoded, absolute, backslash, NUL) is rejected twice: on
   the raw request text and again on the resolved path.
2. **CSP** — `page` kind gets `script-src 'none'; connect-src 'none'`;
   `html` may run its own inline scripts and reach *only* this gateway.
   Neither may be framed by a foreign site.
3. **Sandbox** — the desktop frames apps with `sandbox="allow-scripts
   allow-forms allow-pointer-lock"`, no same-origin. Pointer lock is there
   for games: mouse-look asks for it, Esc gives it back.
4. **A second origin** — see below.

Running `python` / `fpc` / `delphi` apps is arbitrary code execution by
design, scoped the way `shell_exec` already is — configure the Docker shell
backend and they run containerized.

#### Serving apps from their own origin

Inside the desktop an app is sandboxed and harmless. Opened as a *top-level*
page — a plain browser tab, "Open in browser" — it is same-origin with the
gateway, which means it can call `/v1/*` and read whatever the desktop left in
`localStorage`, including your bearer token. Sandboxing cannot help there;
there is no frame.

The fix is a boundary the browser already enforces. Give apps a **second
port**, and they are a different origin:

```sh
pasclaw gateway --port 8080 --apps-port 8081
```

That second listener serves `/apps/*` and exactly three API paths —
`state`, `read` and `action`, each scoped to the app that asked. It refuses
`/v1/chat/completions`, `/v1/config`, the project board, `run`, and
everything else; the allowlist is a function (`IsAppScopedPath`) with tests
on both halves. An app that goes looking for the desktop's `localStorage`
now gets a `SecurityError`, because it is not the desktop's origin.

The desktop learns the arrangement rather than assuming it:

```
GET /v1/desktop/config -> {"apps_isolated": true, "apps_origin": "http://127.0.0.1:8081"}
```

and frames apps from there. The origin is the apps port under the name the
desktop was opened with: a desktop at `http://localhost:8080` frames
`http://localhost:8081`, one opened by LAN address frames that address, and
the apps listener allows exactly that desktop to frame its content
(`frame-ancestors`). So the desktop shows its apps whether it was opened as
`localhost`, `127.0.0.1`, `0.0.0.0` or a LAN address, whatever `--addr` was;
a page on any other origin still cannot frame them. Apps keep working when you *don't* pass
`--apps-port` — one origin, sandboxed frames, as before — so this is an
upgrade, not a requirement. If your gateway is token-gated and you open
generated apps standalone, use it.

**The apps port is not bearer-gated, by construction.** The whole point of
the second origin is that app code never sees the operator token: the
desktop frames apps without it, and the standalone SDK sends none. Gating
those routes on that token would mean handing the untrusted origin the very
credential the split exists to protect. So on the `--apps-port` listener the
app surface — `/apps/*`, `/pages/*`, and the per-app `state`/`read`/`action`
paths — answers without a bearer, and everything else on it still 401s. The
main port is unchanged: the same paths require the token there. Keep the
apps port on localhost, or behind your own proxy auth, if that origin needs
to be private.

---

## Live updates

```
GET /v1/desktop/events        Server-Sent Events
```

The board changes while you watch it, so the clients subscribe rather than
poll. Events are small JSON objects with a monotonic `seq`:

```json
{"seq":42,"ts":"...","type":"job","project":"spam-filter",
 "task":"T0001","id":"J0001","status":"running"}
```

Types: `projects`, `project`, `task`, `job`, `joblog`, `app`, `app-updated`
(the agent changed an app's files -- an open window of it reloads),
`app-dirty` (`"dirty":true|false`: an app that is not in a frame has unsaved
work, or saved it -- a reload of it waits),
`session-project` (a conversation is now linked to a project), `page`,
`workspace`, `turn-queued`, `agent`, plus `hello` on connect, `ping` on an idle
feed, and `gap` after an overflow.

`?passive=1` subscribes a reader that is not a desktop -- the web UI's chat.
It gets every event, but no client id, so it is never the screen a
`desktop-command` names to run its side effects, and it does not count as
someone who can answer a permission question.

**The feed proves it is alive, and the client checks.** After ~15s of
quiet the gateway sends `{"type":"ping"}` — a data frame, not an SSE
comment, because `EventSource` never surfaces comments to the page: a
connection that had died upstream was indistinguishable from a quiet one.
The desktop runs a watchdog on that: 45s without any message means
reconnect and re-read, rather than sit "live" showing a board that stopped
updating.

**Subscribe, then re-read — on the hello frame.** The client subscribes
only after its first load succeeds (subscribing behind an auth wall just
loops), which leaves a window where events published during those reads
reached nobody. Opening the desktop while an agent was mid-turn left the
board stale until the user happened to touch it.

The catch-up read is triggered by `hello`, and the ordering is the whole
point: the handler emits the response headers first (which is what fires
`EventSource`'s `open`), calls `DesktopSubscribe` second, and writes
`hello` third. So `hello` is the earliest frame that proves this reader is
on the publisher's list — a re-read fired on `open`, or right after
constructing the `EventSource`, can still race the handshake and land
before the server has anyone to publish to. Hooking it to the frame also
covers every way a feed begins: the first subscribe, the watchdog's
reconnect, and `EventSource`'s own automatic retry after a transient drop.

**Every terminal state reaches the stream.** Three of them used to be
missing, which meant the events a client would most want to act on were the
ones it never got:

- `{"type":"app","state":"exited"}` when a child ends on its own. Previously
  only recorded in a state field, so the Run window learned about a crashed
  app on its next tick and anything not polling never learned at all.
- `{"type":"app","state":"failed"}` when a launch cannot start. Only the
  caller saw the 400; a second desktop on the same workspace sat on
  "stopped" with no idea a start had been attempted.
- `{"type":"page"}` when a page is saved. `PublishPage` existed and nothing
  called it, so the end of the longest thing the gateway does — a research
  turn, minutes of it — was announced to nobody.

### Notifications (FireMonkey client)

Long work finishes while you are looking at something else, which is the
whole reason the FMX client turns these events into OS notifications
through `TNotificationCenter`:

| Event | Notification |
|---|---|
| a job reaching `done` / `failed` | **Job done** / **Job failed** — an agent turn on a task, minutes later |
| a `page` arriving | **Report ready**, titled with the question it answers |
| an app reaching `exited` / `failed` | **App stopped** / **App failed** |
| a `permission_request` | **Needs you**, with what the held call would do — it is refused after five minutes |
| a `decision` opening | **Needs you**, with the decision's id |

Terminal outcomes only. A job going from queued to running, a task turning
active, the board being refetched — those are the tree's business, and a
toast per step would train you to dismiss them without reading.

And **only when the desktop is not the active window**. If you are looking
at it, the tree updating in front of you *is* the notification. Anything
queued while it had focus is dropped rather than held, so alt-tabbing away
does not produce a burst about things you already watched.

**Menu → Notifications: on/off**, remembered in `~/PasClaw/desktop.ini` —
*not* in the desktop layout. The layout is shared: both clients read and
write one state document per workspace, and the web client's writer replaces
it wholesale, so a preference parked in there would survive exactly until
someone opened `/desktop`. It does not belong there anyway — a layout
follows you between clients, while whether *this machine's* notification
centre gets used is about this machine.

On a system with no notification centre the row says `unavailable` rather
than offering a switch that does nothing.

Each subscriber has a **bounded queue (256), oldest dropped**. A browser tab
that stops reading cannot grow the server's memory; when it overflows it gets
a `{"type":"gap"}` marker instead of the lost events, and the correct client
response to a gap is to refetch what it displays. There is no replay buffer —
the state is on disk and cheap to re-read.

---

## Answer pages

**Which model.** A search, data or report page runs on the *fast* model:
these are summarise-and-format jobs, and the flagship makes them slower and
dearer without making them better. The model is resolved as `fast_model`
from config, then the auto-router's easy tier when that router is on, then a
known small model for the provider in use, then the main model unchanged —
so it works out of the box and can be pinned. The easy tier moves its
**provider** along with its model: `easy_model` is an override on
`easy_provider`, so a Groq tier under an Anthropic primary switches both or
neither. **Research keeps the main
model**: it plans, reads several sources and synthesises, and downgrading
that would show.

**Follow-ups.** `POST /v1/pages` takes an optional `revise` naming a page
this question continues. The generator is handed that document and returns a
complete revised body — as a *new* page, because a page is the record of an
answer at a time and editing it in place would falsify it. An id naming no
page is treated as an ordinary new question rather than failing the request.
A revision runs on whichever model its *kind* calls for, so a follow-up on a
search page stays quick and one on a report stays thorough.


A search or a question about your own data ends as an HTML **document**, not
as chat text: sections, tables, comparison grids, citations as real links —
the layout chosen to fit the answer.

```
POST   /v1/pages                {"query": "...", "kind": "search|data|report|research"}
GET    /v1/pages                history
GET    /pages/<id>/             the rendered document
POST   /v1/pages/<id>/promote   turn it into an app
```

Pages live in `<workspace>/pages/`, so browsing history is part of the
workspace.

**Two guarantees are enforced in Pascal, not asked of the model:**

- **The sources strip.** The model writes the page *body*; PasClaw writes the
  frame, which always ends with the list of sources and the generation time.
  A page with no sources renders an explicit "could not be grounded" notice
  rather than looking authoritative.
- **No scripts.** Bodies are stripped of `<script>`, `<iframe>`, event-handler
  attributes and `javascript:` URLs before framing, and served under a
  script-free CSP.

Generation runs the real agent loop: the gateway registers its page
generator at startup (`InstallDesktopCallbacks`), so `POST /v1/pages` with a
`query` researches and renders. A gateway with **no provider configured**
answers 503 and says so; a caller may also POST a rendered `body` directly.

### Deep research

`kind: "research"` (the Browser's **Research** button) is not a longer
search — it is a named three-phase shape the model is told to follow:

1. **Plan.** Break the request into sub-questions *before* searching, so the
   reading is directed rather than opportunistic.
2. **Read.** Search each sub-question separately and fetch the promising
   results — a snippet is not a source. Several *independent* sources, and
   where they disagree, enough reading to say why.
3. **Synthesise.** Structure the page by sub-question rather than by source,
   keeping what was found separate from what it means.

It runs for minutes, so it narrates: each tool call becomes a
`page-progress` event on `/v1/desktop/events`, and the Browser shows a
progress dialog with what the agent is doing right now. The bar creeps
toward but never reaches done — nobody knows how many sources a question
needs, and a fake 100% is worse than an honest "still going". The phases
tell the run's actual story in order: **Planning** the sub-questions,
**Drafting** the first full report, **Deepening** it round by round (each
round rewrites the draft with what it found), **Saturated** when a round
stops finding new ground, and **Writing** the final report.

### Make this interactive

`POST /v1/pages/<id>/promote` copies a page into a new project as an `html`
app. The **Make interactive** button in the Browser does it in one click,
opens the app, and puts its icon on the desktop.

The copy is the design. A page is the record of an answer at a time, so
editing it in place would falsify the history; the app is the part that
changes. Two things travel with it: the sources footer (provenance does not
stop mattering because a document became editable) and a `pasclaw.js` tag,
so the first "now make it sort by date" has an SDK to reach for.

**Near-duplicates are named out loud.** `CreateProject` is idempotent, so
every caller that means "a NEW project" first reserves a free slug —
`timer`, then `timer-2`, `timer-3`. Reserving quietly is how a workspace
fills up with seventeen variations of one idea, each build stepping over
the last without a word. So the step-over is now reported: building from
the shell names the projects that already match and offers to continue in
the newest one instead (the default), and promotion says in its status bar
how many neighbours the new app has. The disambiguation was always right;
doing it silently was not.

The same wiring backs `POST /v1/projects/<n>/tasks/<t>/run`, which opens a
job, runs a turn on its own thread (the HTTP call returns the job id
immediately), streams output into the job log, and closes the job. A task
whose **last** job finishes is closed automatically — `done` when the job
succeeded, back to `todo` when it failed. A task you marked `blocked` is
never quietly reopened.

---

## Blueprints

A project exports as a blueprint — its app files and task *titles*, and
explicitly **not** its state store, task notes, job history, or environment:

```sh
pasclaw project export notes > notes.json
pasclaw project import notes.json
```

```
GET  /v1/projects/<name>/blueprint
POST /v1/projects/import      {"blueprint": "...", "name": "optional"}
```

Importing never overwrites: a name that exists gets `-2` appended, because the
point of a blueprint is that the recipient gets their **own** copy to remake.

---

## The system suite

```sh
pasclaw project seed
```

Installs seven apps into the active workspace:

| App | What it shows | Built on |
|---|---|---|
| **Notes** | A notepad whose notes PasClaw can read | markdown in `memory/notes/` |
| **To Do** | Your list and the agent's board, unified | the real task store |
| **Brain** | What PasClaw remembers, as cards you can tear up | the fact store the model is primed from |
| **Calendar** | Your month, the agent's scheduled jobs, and a way to add one | `read("cron")` + `cron-add` |
| **Library** | Every page, session, project and indexed document | `read("pages"/"sessions"/"projects"/"kb"/"checkpoints")` |
| **Cookbook** | Which model answers, in plain language | `read("providers")` |
| **Mail** | An inbox the agent triages, summarises and drafts replies for | IMAP + `mail-draft` |

**They are not toys over private state.** Brain reads the same fact store the
model is primed from, so tearing up a card genuinely makes the next turn not
know it. A note is a markdown file in the directory the memory index walks,
so writing one is the cheapest way to tell PasClaw something durable -- and
every `.md` file in `memory/notes/` is a note, whoever put it there: Notes
names the ones it makes with a slug (`tram-times.md`), and lists, opens,
saves and deletes one you or the agent wrote under its own name (`Gift
list.md`), titled by the `# heading` it opens with or else by its file name.
A name that is not a slug only ever means a file already there. A to-do
is an ordinary task on the project board — the agent can see it and close it.
Calendar writes real `crons[]` entries. That equivalence is the point; a
suite over its own copies would have been easier and would have meant
nothing.

Each is an ordinary project with an ordinary
`app.json`, using the same `html` kind and the same surfaces your own apps
use — so you can open Notes, read its source, and ask PasClaw to add a word
count, and it is not a special case when you do. Seeding never overwrites an
existing project, so a suite app you have remade survives an upgrade.

### Filling Mail from your inbox

Mail starts as a list you can type into. Point it at IMAP — the same
credentials the email channel uses — and it fills itself:

```sh
export PASCLAW_EMAIL_IMAP_HOST=imap.example.com   # _PORT defaults to 993
export PASCLAW_EMAIL_IMAP_USER=you@example.com
export PASCLAW_EMAIL_IMAP_PASS=...

pasclaw mail sync          # or press Sync in the app
```

Each subject gets a category — **Risk**, **Deadline**, **Decision**,
**Request**, **FYI** — from a keyword pass, and you can cycle it with a
click. The rules are deliberately dumb and there is no model call: this runs
on a timer, and paying for a guess you can correct in one click is a bad
trade. Ask the agent to re-tag them properly when it matters.

Two properties are worth knowing about, because they are what make it safe to
leave running:

- **It never marks anything read.** Fetches use `BODY.PEEK[]`, not
  `RFC822.HEADER` — which RFC 3501 says sets `\Seen`. Listing your inbox must
  not mark it read, and it must not drain the email channel's unseen set out
  from under it. The cost is that a peek pulls the whole message, so it takes
  the newest 25 rather than the mailbox.
- **It files each message once.** A UID ledger means re-syncing the same
  window changes nothing, and a message you *deleted* from the list stays
  deleted. Deleting is a decision; a sync that quietly overruled it would be
  worse than missing mail.

This is not the email channel. That one routes each message **through the
agent loop and replies over SMTP** — a bot answering your mail. This only
reads headers and files them: no agent, no reply, nothing sent. They share
credentials and can run side by side.

For a hands-off inbox, put it on the cron:

```sh
pasclaw cron add "*/15 * * * *" "pasclaw mail sync"
```

---

## Period-native output

The desktop renders structured agent output as **real UI**, not markdown.
When a reply contains a fenced block:

````
```pasclaw-ui
{"ui":"wizard","title":"Plan","steps":[{"title":"...","body":"..."}]}
```
````

…the user gets a wizard whose **Next** button approves each step and whose
**Finish** turns the steps into real tasks on the board. A decision arrives
as a message box with buttons, and the chosen label comes back as the user's
next chat turn:

````
```pasclaw-ui
{"ui":"ask","text":"IMAP or the Gmail API?",
 "buttons":[{"label":"IMAP","value":"IMAP"},{"label":"Gmail API","value":"Gmail API"}]}
```
````

The convention is optional and fail-safe: text outside the block stays
visible, and a malformed block degrades to raw text rather than vanishing.
The builder prompt teaches it, so no model change is needed.

Each style also carries a short **voice** appended to the system prompt —
Apple System answers like a 1984 Macintosh, Win95 like a wizard, Synthwave
with a little neon. It costs one sentence and is what makes the style picker
feel like it changes the machine rather than the paint. The default PasClaw style has none.

---

## How chats render

The desktop's chats — project chats, the **Ask** window, and agent chat
windows — render the way the web UI's chat does, restyled for whichever
retro skin is on.

**Replies are markdown.** Headings, bold and italics, inline code,
bullet and numbered lists, blockquotes, links, tables (a row of pipes
over a `|---|` row: a ruled box that scrolls sideways when it is wider than
the pane, cells formatted and escaped like any other text), and code fences
with a language label and a **copy** button. What you typed stays plain text.
The renderer is safe by construction: everything is HTML-escaped first
and formatting added back after, links are http(s)-only and images
http(s)/data:image-only, so a reply cannot smuggle script into the page.
A bare URL is a link too, and `[1](url)` a numbered citation with the
reply's **Sources** under it; an image shows inline only when a tool in
that turn returned its URL (else it waits behind **Show**) -- the same
renderer as the web UI's chat ([Gateway → Chat](gateway.md)).
While a reply streams it repaints at most once per frame; the finished
turn gets one final paint (done synchronously, because a background tab
never gets an animation frame).

**Tool calls are collapsible cards.** The `⏺ tool(...)` summary the
gateway weaves into the stream becomes the card's clickable header, and
the body opens to the **full arguments** and the **full result** — or
the error, marked red — from the `pasclaw-tool` side-channel the stream
already carries. Cards are collapsed by default, so a ten-tool turn
reads as an answer with ten small receipts, not a wall of JSON. Parallel
batches pair call to result by index, the same rule the web UI uses,
because the loop announces every call before any result.

**Reopened chats look the same.** The stored transcript carries each
turn's calls (name + arguments, on the assistant turn) and results (tool
turns, joined by `tool_call_id`), and the session routes now serialise
them — so a conversation reopened tomorrow rebuilds the same cards from
the record, with no separate blob to keep in step. Agent chat windows
get this too: live narration while the agent works, and full cards of
everything it did once the turn is filed.

**A subagent can go to the background.** While a turn waits on a
subagent (a `spawn` call), a command or a script, **Send to background**
(an icon button; its hint says what it does) shows beside **Stop**. It
shows for as long as the gateway says the turn waits on such a job, and a
press that comes too late gets a plain line ("That subagent has already
finished.") rather than an error. The desktop hears that on the event
feed and reads the job list each time the feed connects or reconnects, so
a job that started while it was not connected still gets its button.
The turn stops waiting and carries on; the subagent runs on as a
background job, and when it is done the chat carries on by itself with
its result (`POST /v1/background/detach`; see
[Tools → spawn](tools.md#spawnagent-prompt-synchronous)).

**Files go with a message.** The project chats and the **Ask** window
have an attach button (a paperclip) beside the box, and take a file
dropped anywhere on the chat or pasted into the box. Each file waits above
the composer as a chip: its type's icon, or a small thumbnail for an
image -- a video or audio file gets an icon, never a player -- with its
name, size and type, and a × to remove it. A text file (by its type or
extension, checked against its first 8 KB for NUL bytes and invalid
UTF-8) of up to 256 KB goes into the message inline, as the web UI sends
it. Anything else -- an image, a video, a PDF, an archive, a text file too
big to inline -- is never read as text: it is uploaded into the workspace
(`POST /v1/uploads`, a progress bar on its chip) at
`uploads/desktop-<project>/<name>` for a project chat or
`uploads/desktop-shell/<name>` for the shell, and the message names that
path, so the agent opens it with its file and shell tools. Send waits for
an upload still running; one that failed (over 64 MB, say) keeps the
message back, its chip saying why. The transcript shows a turn's files as
cards -- name, lines or type, size; **View** for a text file's contents,
**Download** for an uploaded one -- above what was typed, never a file's
body, and a conversation reopened from the server draws the same cards.
The logic is the web UI's own (`src/pkg/gateway/chat-attach.js`, written
into both pages by `scripts/gen-chat-attach.py`; `make lint-chat-attach`
fails if either copy drifts); each page styles it, so the chips and cards
reskin with the style.

The FireMonkey client's chat windows do the same: **Attach** beside the
box opens a file dialog (several files at once), and a file dropped from
Explorer on the window attaches too. Chips wait in a strip across the top
of the composer -- a badge with the type's letters (PNG, MP4, JS), the
name, the lines or size and type, and × -- and a text file goes in inline
while anything else uploads straight away, its chip counting the percent;
Send waits for an upload and is off while a chip says it failed. The
message is the web chats' to the byte: `PasClaw.Client.Attach` is
chat-attach.js's message half in Pascal, and `make test-client-attach`
runs both on the same cases (sizes, types, the text sniff, the blocks,
reading a stored turn back, and the inline-or-upload choice for files on
disk) and fails on any difference. So a turn sent from one desktop shows
as cards in the other, and the transcript draws a turn's files as cards
there too, with **View** opening a text file's contents in a window.

## Conversations live on the server

Every chat window in the desktop -- a project's chat, and the shell -- is a
view of a PasClaw session, not a transcript the browser owns.

The window holds what is on screen and nothing else. When you send a turn it
posts the one message you typed, with `X-PasClaw-Session` naming the
conversation and `session_context: true` asking the gateway to supply the
rest. The gateway loads the stored transcript, runs the turn against it, and
files the answer back before the stream closes. Reopening the window -- or
opening it in a different browser against the same gateway -- replays what
was filed.

This is how every other PasClaw surface already worked; the desktop was the
exception. It used to keep the conversation in a JS array, send that array as
the request context, and `PUT` it back afterwards, which cost the
conversation's full length in both directions on every single turn, let two
windows onto the same project overwrite each other's transcripts, and undid
the tool loop's compaction each turn because the browser still held the long
copy and sent it again.

Session ids are derived, not stored: `desktop-<project>` for a project chat,
`desktop-shell` for the shell. They are real sessions -- `pasclaw resume`,
`pasclaw learn` and the Library window all see them. See
[Gateway § `session_context`](./gateway.md#v1chatcompletions-with-session_context--server-held-conversations)
for the wire format.

Turns on one conversation run one at a time: the gateway serializes
same-session turns, so two screens submitting to the same project queue
rather than corrupt each other. The parked screen is told -- the gateway
publishes a `turn-queued` event addressed to the client id the request
carried in `X-PasClaw-Client`, and that screen's reply bubble reads
"waiting for another turn on this conversation to finish" instead of
sitting silent. The first streamed token of the real answer paints over
the notice; it never enters the transcript.

## HTTP reference

Every route below sits inside the gateway's existing bearer-auth gate.

| Method | Path | Purpose |
|---|---|---|
| GET/POST | `/v1/workspaces` | list / create |
| POST | `/v1/workspaces/activate` | switch active workspace (`{"name"}`); `409` `"busy":"turn"` while a chat turn runs; `warning` when the workspace's profile binding cannot apply until a restart |
| GET/POST | `/v1/projects` | list / create |
| GET/PATCH/DELETE | `/v1/projects/<name>` | inspect / edit / remove |
| GET | `/v1/projects/<name>/blueprint` | export |
| POST | `/v1/projects/import` | import |
| GET | `/v1/teams/status` | every team that is up: board, goal, leads, open tasks, parked or not |
| GET | `/v1/teams/<name>/feed` | the Software Factory's view of a team: members, open questions, and one timeline of what the operator told the lead, what it replied, and the board's events (`?limit=`) |
| GET | `/v1/decisions` | the operator's decisions (`?open=1` for the open ones) |
| GET | `/v1/decisions/<id>` | one decision |
| POST | `/v1/decisions/<id>/answer` | `{"answer":"yes"}` -- recorded as the operator's (409 when answered or not one of the choices) |
| GET | `/v1/needs-you` | open decisions, and tasks in review no agent can give the verdict on |
| GET/POST | `/v1/projects/<n>/rules` | the project's proven checks / the operator's own rule (`{"cause","script","name"}` -- proven, then installed; 422 when it cannot be proven) |
| POST | `/v1/projects/<n>/review` | `{"review":true,"reviewers":["qa"]}` -- require a verdict on this board |
| GET | `/v1/projects/<n>/activity` | the receipts, oldest first (`?task=T0004&limit=50`) |
| GET/POST | `/v1/projects/<n>/tasks` | list / create (`criteria`, `waits_on`, `assignee` optional; `cause` files it as a [finding](./teams.md#findings), and the task reads back with `finding_cause` and `found_by`) |
| GET/PATCH | `/v1/projects/<n>/tasks/<t>` | inspect / edit, as the operator (`criteria`, `waits_on` too -- a cycle is a 400; `status: review` is refused -- submit is how a task gets there). A task carries `waits_on`, the computed `waiting_on` and `ready`, and its lease (`lease_by`, `lease_until`) |
| POST | `/v1/projects/<n>/tasks/<t>/verdict` | the operator's verdict on a task in review: `{"verdict":"accept"}` or `{"verdict":"reject","reason":"..."}` (400 malformed, 409 not in review) |
| POST | `/v1/projects/<n>/tasks/<t>/run` | start an agent turn (503 without an agent) |
| GET/POST | `/v1/projects/<n>/tasks/<t>/jobs` | list / open |
| GET/PATCH | `/v1/projects/<n>/tasks/<t>/jobs/<j>` | inspect / report |
| GET | `/v1/projects/<n>/tasks/<t>/jobs/<j>/log` | tail |
| GET | `/v1/apps/<project>` | app manifest |
| GET/PUT/DELETE | `/v1/apps/<p>/state/<key>` | per-app state |
| POST | `/v1/apps/<p>/run` | start a process app (needs `confirm`) |
| POST | `/v1/apps/<p>/stop` | stop it |
| GET | `/v1/apps/<p>/runlog` | its captured output |
| GET | `/v1/apps/<p>/read/<surface>` | allowlisted read window |
| POST | `/v1/apps/<p>/action/<name>` | allowlisted side effect, scoped per app |
| PUT | `/v1/apps/<p>/entry` | put an earlier version of the app back |
| GET/POST | `/v1/agents` | the standing roster / create one |
| GET/DELETE | `/v1/agents/<name>` | inspect / retire |
| POST | `/v1/agents/<n>/send` | put a message in its mailbox |
| POST | `/v1/agents/<n>/run` | give it a turn now |
| GET | `/v1/agents/<n>/messages` | what it was told |
| POST | `/v1/agents/supervise` | one supervision pass |
| GET | `/v1/desktop/events` | SSE: board changes (`?passive=1`: a watcher, not a desktop; `?ui=1`: a desktop that answers the [screen tools](#the-agent-and-your-screen), with `&uicaps=point,numbers,takeover,changed` for what it does beyond the first three) |
| POST | `/v1/desktop/screen/<id>` | a desktop's answer to a screen tool: `{"ok":true,"text":"..."}` or `{"ok":false,"error":"..."}` (404 when nothing waits on that id) |
| POST | `/v1/desktop/screen-auto` | `{"client":"d1","on":true}` -- that desktop's **Agent clicks and typing** switch (404 for a desktop that does not offer its screen) |
| GET | `/v1/desktop/config` | how apps are served (origin, isolation) |
| GET/PUT | `/v1/desktop/state` | the workspace's window layout |
| POST | `/v1/pages/<id>/promote` | page -> app |
| GET | `/apps/<project>/…` | app assets (+ virtual `pasclaw.js`) |
| GET | `/apps/<project>/~<key>/…` | the same, under the [frame key](#the-frame-key) (CORS for the app's own frame) |
| GET/POST | `/v1/pages` | history / generate |
| GET/DELETE | `/v1/pages/<id>` | inspect / remove |
| GET | `/pages/<id>/` | rendered document |
| GET | `/desktop` | the web desktop client (`?open=<project>`: [open that project's app](#opening-an-app-from-a-link)) |

`/v1/fs` (already part of the gateway) backs the **File Manager** window.
Opening an `.html` file from it loads it in a **new Browser tab** rather than
over whatever you were reading, and the tab remembers the *path*, so coming
back to it re-reads the file. It is fetched through `/v1/fs`, not as a
`file://` URL: a remote gateway's files are not on this machine, and the
browser control cannot send the bearer token.

**A file opens as what it is.** Both clients now agree on three cases,
where the web one used to answer all of them with source text or a byte
count:

- An `.html` file **renders**, with a Source button beside it. The frame
  carries an *empty* `sandbox` attribute — no scripts, no forms, no
  navigation, no same-origin — because a document found in the workspace
  is not trusted code, and one that could reach this origin could read the
  desktop's bearer token out of `localStorage`. It is passed as `srcdoc`
  rather than pointed at a URL, so `/v1/fs` keeps serving workspace files
  as text.
- A **binary** file opens in a hex view: offset, hex, and the printable
  column that makes a header or an embedded string readable. It pages
  through `/v1/fs/peek`, 1 KiB at a time, which reports the true size in
  `X-File-Total` — so a gigabyte file is inspectable without downloading
  it, which is the case that matters against a remote gateway.
- Anything else is text, and a truncated read still says so.

---

## Styles

The web desktop opens in the **PasClaw** style: the web UI's own look — its
colours, font, corner radii, flat bordered panels and buttons, menus, list
rows, tool cards and code blocks — in a dark and a light theme. Its colours
are the web UI's design tokens, value for value.

Light or dark follows the web UI's rule, with the web UI's setting (the
browser's `pasclaw.theme.v1`, shared because both pages come from the same
gateway):

- the choice made with the web UI's theme button, or in the desktop's
  Menu → **Display Properties** → **Appearance** (Match the system, Light or
  Dark);
- without one, the operating system's setting, followed live.

A change made in either page shows in the other at once, the Agent Console
window included. **Match the system** clears the choice.

**Display Properties** switches the style: PasClaw first, then the 27 retro
styles. A pick is remembered in that browser (`pasclaw.desktop.style.v2`);
without one the desktop opens in PasClaw. A style picked before PasClaw was
the default is kept. The one exception is Synthwave: the old default, which
the desktop saved for every browser that opened it, so a saved Synthwave from
then means "never picked" and opens in PasClaw now. Pick it again to keep it.
The Appearance row shows only under PasClaw; each retro style is one palette.

The PasClaw style is written by hand in `desktop.html`, after the generated
palettes, and it is web-only: it is not in the styles repo, so the
FireMonkey client does not have it. It has no
[voice](#period-native-output) either: the builder prompt goes out as it is.

### Retro palettes

Both clients take their retro palettes from the **same source**: the `PALETTES`
table in the styles repo's `tools/generate_retro_styles.py`, which is what the
`.style` files themselves are generated from. The web client's CSS is
extracted from it, never hand-copied:

```sh
scripts/export-retro-palettes.py \
  --styles-repo ../Cross-Platform-Retro-OS-Styles --inject
```

That rewrites the block between the `BEGIN/END GENERATED PALETTES` markers in
`src/pkg/gateway/desktop.html`. Re-run it after changing a style's palette;
the committed page already contains all 27, so a fresh clone needs nothing.
The PasClaw style sits outside those markers, so a re-run leaves it alone.

### Project icons

A project's desktop icon, its row in Projects and its suite chip show the
drawing the FireMonkey client gives it: an envelope for Mail, a calendar
for Calendar, a pot for anything about recipes, a chart, a terminal, a game
pad, a robot for agents -- 22 in all, on a 32 x 32 grid. Which one:

1. the project's icon hint (`icon` in `project.json`, settable with
   `PATCH /v1/projects/<name>`), when it names a specific drawing;
2. else a word in its name or title (Cookbook, Budget, Chess, Agent...).
   The suite's hints say `page`, `disk` or `gear`, which is why a word
   comes first: Calendar is a calendar, not a page;
3. else the hint's generic drawing (app, folder, page, disk or gear);
4. else an app if the project has one, or a folder.

The fills are fixed colours; outlines are the style's `--darkshadow`, so
they still change with the style. Each icon names its drawing in a
`data-glyph` attribute.

The drawings and the word table are written down once, in
[`desktop/uDesktopGlyphs.pas`](../desktop/uDesktopGlyphs.pas).
`desktop.html` carries a generated copy between the
`BEGIN/END GENERATED DESKTOP ICONS` markers:

```sh
scripts/gen-desktop-icons.py      # rewrite the block from the Pascal unit
make lint-desktop-icons           # fail if the block is out of date
```

Re-run it after changing a drawing or a word; `make test-desktop` runs the
check.

---

## Tests

```sh
make test-desktop
```

Covers the workspace layer (including the back-compat path), the project
store and tools, the app factory (with the full path-traversal suite at both
the resolver and the routing layer), the `docker run` argv the runner builds,
the HTTP surface including the action allowlist, the mail bridge's triage
rules and its idempotent merge, and blueprint data hygiene -- and
`test-project-app`, the `project` tool's action `app` (its writes, the
merge, every refusal) and the conversation link. It also runs as part of
plain `make test`, with `test-app-link-e2e` (the link and its events over
HTTP, against the binary), `test-webui-app-builder-e2e` (New app,
Projects, the App pane and a process app's Run, in Chromium),
`test-webui-desktop-open-e2e` (the App pane's **Open in a window**, followed
into the desktop, and `/desktop?open=` for a process app, a missing
project and a project with no app) and
`test-desktop-style-e2e` (the PasClaw style: the default, saved picks, the
web UI's colours on the desktop in both themes, and the light/dark setting
shared with the web UI, in Chromium; and the [project icons](#project-icons)
each project and suite chip gets), and `test-webui-attach-e2e` (file
attachments in a project chat and the shell, as in the web UI's chat: chips,
text inline, a binary as a workspace path, cards live and after a reload).
`test-desktop-chat-apps-e2e` covers, in Chromium, a table in a reply (a
project's chat, Ask PasClaw, reopened from the record, and the same HTML as
the web UI's), the app a turn builds opening by itself, and Notes listing
notes whose files were named by hand.
`lint-desktop-icons` checks that the page's icons are the FMX client's, and
`lint-chat-attach` that both pages carry the same attachment logic. `test-client-api` additionally exercises the
shared native-client library against a live gateway when
`PASCLAW_TEST_GATEWAY` is set, and skips itself otherwise.

Two things are asserted rather than executed here, on purpose, because the
alternative is that nobody checks them at all: the `docker run` argv (the
isolation policy in executable form — which directory is mounted, where the
port is published, what is *not* passed) is pinned as a string on machines
with no Docker, and the IMAP bridge is split so the merge half — where the
idempotence lives — is testable without a mail server.

The FireMonkey client needs Delphi and is not part of `make`.

## The chat transcript is not a browser (FireMonkey client)

It was, and that is what made the window a white square. A `TWebBrowser` is
a native control: it paints above all FMX content, so it needs a
snapshot-swap to coexist with overlapping windows, and its Edge engine
initialises **asynchronously** — hand it a document in the same turn you
create it and the document is dropped. Under the legacy IE engine that
worked by accident, which is why the failure only appeared once the
`WindowsEngine` ordering was fixed and WebView2 actually engaged.

The transcript is a `TVertScrollBox` of ordinary controls now — one per
markdown block, not one per turn:

| Block | Control |
|---|---|
| heading | a bold label, sized by level |
| paragraph | a wrapped label (consecutive prose lines join, so a hard-wrapped reply is not a column of one-liners) |
| bullet / numbered | an indented label carrying its own marker |
| quote | an indented, dimmed label |
| code fence | a read-only monospace `TMemo`, sized to its content — a fence is the one place the exact characters and line breaks *are* the content |
| rule | a `TLine` |

No native control, no snapshot, no engine, nothing that can be blank. The
parsing lives in `PasClaw.Client.Markdown` (`MarkdownToBlocks`,
`FlattenInline`) where FPC compiles it and `client_markdown_tests` asserts
it; the FMX side is left with "make a label, make a memo", which matters in
a file that has no compiler in CI.

The cost, stated plainly: an FMX `TLabel` has no rich text, so **bold and
links are flattened** — `**bold**` loses its asterisks and `[text](url)`
becomes `text (url)`, because dropping where something points is worse than
showing it. Structure survives; typography does not. PasClaw Studio's chat
reached the same trade.

Streaming still uses a memo, but it now sits *below* the transcript instead
of replacing it: with both as ordinary controls they can coexist, so the
settled conversation stays readable while the next reply arrives.

---

## Off the UI thread (FireMonkey client)

Every call into `TPasClawClient` is a blocking HTTP round trip, and most of
them used to run on the UI thread from a button handler. Locally that is a
stutter; against a gateway on another machine it is a frozen window.

One helper carries all of them:

```pascal
Async('Files',
  procedure begin  { the blocking call, results into captured locals }  end,
  procedure begin  { paint them, on the UI thread }                     end);
```

It enforces the three rules no call site should have to remember:

- **The client context is set inside the worker.** It is per-thread, so
  tagging it on the caller would attribute the call to whatever the main
  thread happened to be doing when the button was pressed.
- **An exception in the work half cannot vanish or kill the process** — it
  lands in the Log window, named with its context.
- **The done half never runs after teardown**, and `FormDestroy` releases
  in-flight work before freeing the client. Waiting alone is not enough: a
  research turn is minutes *by design*, so any patience short enough to
  close a window promptly is short enough to expire while one is still out —
  and then free the client under it anyway. So the sockets are **cut** first
  (`TPasClawClient.CancelAll`, which every request registers itself with for
  the length of its call), and the bounded wait after that is expected to
  succeed rather than hoped to.

Two rules for the call sites themselves:

- A completion that paints into a window it did not create asks
  `WindowAlive` first. A window can be closed while its answer is in flight,
  and *reading a field of one of its controls to find out* is already the
  bug — the check compares pointer values against the window manager's live
  list and never dereferences.
- Anything polled or event-driven is **coalesced**: the board refresh and
  the Run-window poll each keep one request in flight, because an agent
  writing files produces a burst of events and a fixed timer beat can be
  shorter than the round trip it starts. Coalescing is not dropping — a
  request that arrives while one is out is remembered and run afterwards,
  since the answer already on the wire predates the change that prompted it.
- **Answers that can be overtaken are stamped and checked.** Directory
  listings carry a generation number, the hex pager checks its offset, the
  sources strip checks the page, and a file tab checks it is still the tab
  in front. Without that, navigating twice quickly lands you back where you
  came from when the slower answer arrives last.
- **Writes that must not reorder are serialised.** The layout save keeps one
  PUT in flight and the next one supersedes rather than queues, because the
  route has no ordering token and an older write finishing last would
  persist window positions the user had already moved away from.
- **Ordering against another call means sharing its worker.** Switching
  workspace captures the departing layout on the UI thread and sends it as
  the first act of the same worker that activates the new one — `/v1/desktop/state`
  is scoped to whichever workspace is active when it *arrives*, so two
  independent workers would race to write one workspace's windows into
  another.

Three things are still synchronous and are named here rather than left to be
discovered: the chat turn (`SendChat`), the tree rebuild — one call per
project for its tasks and one per task for its jobs — and the menu's
per-project manifest reads.

---

## The hotkey and the tray (FireMonkey client)

The FMX desktop (and Studio, which shares the code) can be reached from any
app on the computer, an idea taken from Opensky:

- **The Ask bar.** Press **Ctrl+Alt+Space** anywhere -- the desktop does not
  need focus, and it can be minimised or hidden in the tray -- and a small
  always-on-top bar with one text box appears on the screen the pointer is
  on. **Enter** sends, **Esc** hides it (keeping what was typed), and
  clicking elsewhere or pressing the chord again does too. The sentence goes
  where the Ask PasClaw window's **Send** sends it: a local command ("open
  files", "tile the windows", see `PasClaw.Client.LocalCommands`) runs at
  once with no model call, anything else is a chat turn in Ask PasClaw, and
  while a turn is running there it steers that turn. The desktop comes to
  the front with the Ask PasClaw window open, so the answer is in view.
- **The tray icon** (the Windows notification area). A left click shows the
  desktop; the right-click menu has **Show PasClaw**, **Ask...** (the same
  bar), **Stop** (every running chat turn, exactly as its Stop button does;
  greyed when nothing runs), **Start at login** and **Quit**.
- **Start at login** is a tick: on, it writes a value named `PasClaw Desktop`
  under `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` pointing at this
  exe; off, it removes that value (only when it points at this exe). The
  registry is the setting; nothing else stores it.
- **Closing the window** quits, as before, unless **Menu → Keep in tray on
  close** is on (the setting "Keep running in the tray when closed", off by
  default): then the window hides and the tray icon brings it back. **Quit**
  in the tray menu always quits.

**Menu → Ask hotkey** changes the chord: Ctrl, Alt, Shift or Win with a
letter, a digit, F1-F24 or Space (`Ctrl+Alt+K`, `Win+Shift+F9`), or `off`.
Shift alone is refused, since it would take a capital letter away from every
other app. Both settings are in `~/PasClaw/desktop.ini`:

```ini
[summon]
hotkey=Ctrl+Alt+Space
keep_in_tray=0
```

If another app already holds the chord, the status line says so once a
moment after start, and the Menu row reads "(taken by another app)"; pick
another chord. Windows only for now: elsewhere the Menu says the hotkey and
tray are not on this system yet (`PasClaw.Client.Summon` compiles there and
answers "not supported on this platform yet"; the default chord it names on
macOS is Cmd+Option+Space, for when it is built).

All of the Win32 -- `RegisterHotKey` and `WM_HOTKEY`, the bar (a plain
Win32 window with one edit box, so it can come up over another app without
bringing the desktop with it), `Shell_NotifyIcon` and the Run value -- is in
`src/pkg/component/PasClaw.Client.Summon.pas`, which Studio uses too. The
icon is put back if Explorer restarts, and if the taskbar is not up yet when
the app starts (as at login) it is retried for a minute.

Tested under Wine 9 on Xvfb, not on Windows: see the changelog entry for
what was exercised. Under Wine the tray icon's picture did not draw (its
place answered clicks and showed the tooltip), and after dismissing the tray
menu with Esc the first word typed into the bar was sometimes lost.

---

<a id="the-agent-and-your-screen-firemonkey-client"></a>

## The agent and your screen

The agent can read the desktop's screen and work it the way you do: by the names of the controls, not by pixels. Both desktops offer their screens, the FireMonkey one and the browser one at `/desktop`. Four tools, offered only while such a desktop is connected:

(These reach PasClaw's own windows only. For the real screen of the machine, by pixels, see [Computer use](computer-use.md); it is a separate switch, off by default.)

- **`ui_tree`** lists every open window, frontmost first, and the controls in each one, one per line: role, name in quotes, position and size, plus a text box's value and flags such as `focused`, `selected`, `checked` or `disabled`. After the windows come the desktop's icons and the taskbar. `window` narrows the list to one window; the others keep their one line.
- **`ui_click`** clicks a control by its name as `ui_tree` lists it. An exact name (ignoring case) wins over a part of one. `role` and `window` narrow the search, and `index` picks one of several matches; without it, several matches are an error that lists them. `double` double-clicks, which opens a desktop icon or a tree item. A window's title-bar buttons are listed as `titlebutton "Close"`, `"Minimize"` and `"Maximize"`, and clicking a window's own line brings it to the front.
- **`ui_type`** replaces the text in an edit or a memo, or picks a choice in a drop-down list by its text. `submit` presses Enter afterwards.
- **`ui_point`** highlights one control for a few seconds and clicks nothing. See [Pointing and picking by number](#pointing-and-picking-by-number).

`ui_click`, `ui_type` and `ui_point` find a control the same way: by `name` (with `role`, `window` and `index` to narrow it), or by `number` from a numbered `ui_tree`.

A click or typing answers with what it did, whether anything changed, and the screen a moment later, so the model sees the dialog its click opened:

```
Clicked button "New Project..." in "PasClaw".
The screen changed after it: 6 line(s) new or different, 1 gone. First: window "New Project" at 102,102 340x150 active

window "New Project" at 102,102 340x150 active
  titlebutton "Close" at 420,104 20x18
  button "Cancel" at 350,218 80x26
  button "OK" at 266,218 80x26
  text "What should this project be called?" at 114,170 316x26
  edit "What should this project be called?" at 114,140 316x22 value=""
window "Projects" at 50,50 380x460
...
```

A text box with no name of its own is named by its prompt, its hint, or the label just before it, as the edit above is. The chat window's message box is named `Message`.

**How a call travels.** The windows live in the desktop process and the agent's turn runs in the gateway, so each call is a round trip over the desktop's own event feed. The desktop subscribes with `?ui=1`. A tool call publishes a `screen_request` event naming that desktop and the turn that asked (`"run"`), and waits up to 20 seconds. The desktop walks its controls (FireMonkey's, on the main thread; the page's elements in the browser), acts if it was asked to, and posts the answer to `/v1/desktop/screen/<id>`, which becomes the tool result. When several desktops offer their screens, the oldest connection answers; that includes a browser tab left open in the background. The tools are a live source on the tool registry, so they are listed exactly while such a desktop is connected. Studio doesn't offer its screen.

**What a desktop says it can do.** Beside `?ui=1` a desktop lists what it does beyond the first three tools: `&uicaps=point,numbers,takeover,changed`. Both desktops in this repository send all four. For one that sends none (a desktop built before 2026-12-18), the tools say so instead of pretending: `ui_point` and a numbered `ui_tree` answer that the desktop cannot do that and it is not asked to, and a click's answer ends with *(Not checked: this desktop does not say whether that changed anything, and does not pause when the person takes over the mouse or keyboard.)*

### Pointing and picking by number

Two ways for the agent to show you which control it means, and for you to choose one.

**`ui_point`** draws a ring round one control for 3 seconds. Nothing is clicked and nobody is asked, because nothing changes. In the browser desktop its answer also says when something else is in front of the control.

**`ui_tree` with `numbered: true`** writes a number before each control that can be clicked or typed into, and the desktop draws the same number in a small badge on that control's corner:

```
window "Bench" at 420,120 380x220 active
  [1] titlebutton "Minimize" at 716,124 24x16
  [2] titlebutton "Maximize" at 742,124 24x16
  [3] titlebutton "Close" at 768,124 24x16
  text "Count: 0" at 433,165 354x19
  [4] button "Count" at 433,186 67x24
  [5] button "Dead" at 502,186 60x24
  [6] edit "Name" at 433,212 220x31 value=""
Numbered 1 to 6, and the same numbers are drawn on the desktop beside each control. ui_click, ui_type and ui_point take "number" in place of "name". A number holds while its control is still there.
```

So you can say "click 4", and the agent calls `ui_click` with `{"number": 4}`. Windows, areas, plain text, disabled controls, and what is yours alone (Needs you, the **Agent clicks and typing** row) get no number.

A number belongs to the control it was drawn on. It still works when other things on the screen move or change. It is refused, and nothing is clicked, once that control is gone, has been replaced by another (even one with the same name), or is listed under another name:

```
Number 5 is stale: the control it was drawn on (button "Dead" in "Bench") is gone, or is not that control any more. Nothing was done. Call ui_tree with "numbered": true again and use the new numbers.
```

A click by number answers with the screen numbered again, and the badges are redrawn to match. A click by name takes the badges down. Left alone, the badges go after two minutes; the numbers themselves stay good until the next numbering.

### When you take the mouse

While a turn is working the screen, your own mouse press or key on the desktop stops it: the turn's next `ui_click` or `ui_type` is not done, and answers

```
The person took control: they used the mouse or keyboard on the desktop 1 s ago, while you were working on it, so this was not done. Stop here. Tell them what you were about to do and ask whether to go on; the screen may no longer be as you read it. Clicks and typing stay paused until they have left the desktop alone for 4 s (about 3 s from now).
```

The rules, which both desktops share (`PasClaw.Client.Screen`):

- The pause lasts until you have left the mouse and keyboard alone for 4 seconds. Each press starts the 4 seconds again.
- The first click after your input is refused even when it comes later than that, once, so the model always hears that you were there.
- Only input *after the turn began working the screen* counts. The click or the Enter that sent your message is before the turn's first screen call, so it pauses nothing. A new message starts a new turn, which starts clean.
- Answering the question a click asks ([Asking first](#asking-first), below) is not taking over: from the lookup until that turn's next screen call, your input is not counted.
- Reading (`ui_tree`) and pointing are never paused.

How the desktop tells your input from the agent's:

- **Browser.** By `event.isTrusted`. The browser sets it only on events that came from a device; nothing a script dispatches can carry it, and a script's dispatch is all the tools ever do. Mouse presses, keys, wheel and touch are watched in the capture phase on `window`. A press inside an app's frame never reaches the page; the focus moving into the frame does, and counts.
- **FireMonkey.** By where the event comes in. Every real mouse press and key reaches the form's `MouseDown` and `KeyDown`. The tools never go through those: they call the control's own `Click` and `KeyDown`.

### Did the click do anything

After a click or typing the desktop waits 0.4 seconds, reads the screen again, and compares it with the screen from just before, line by line: windows, controls, values, check marks, selection and focus. The answer's second line says which it was:

```
The screen changed after it: 1 line(s) new or different, 1 gone. First: text "Count: 1" at 433,165 354x19
```

```
Nothing on the screen changed after it: no window, control, value or focus is different. It may have done nothing -- do not go on as if it worked.
```

Bringing the control's window to the front happens before the "before" is read, so it is not counted as the click's doing.

The browser desktop also watches the page itself during that wait, for text the list does not carry, and then says *The controls listed are the same, but the page changed after it*. It leaves out what repaints on its own (a chat's transcript while it streams, the Log window, the clock), so a reply arriving is not taken for the click's effect.

### Asking first

Reading the screen and pointing ask nobody. A click or typing changes something, so it asks you first with the gateway's usual permission question, which the desktop shows in **Needs you**. It looks before it asks:

1. The gateway asks the desktop to *find* the control, without touching it.
2. A name that finds nothing or several things goes straight back to the agent, and you're not asked.
3. Otherwise the question names the one control found, even when the agent typed only part of its name: *An agent wants to click button "OK" in "New Project" on your desktop.*
4. Allowed, the click carries that control's line, and the desktop refuses it if the name finds something else by then.

**Allow for this session** stops the questions for that chat. To stop them for good, set **Agent clicks and typing** in the desktop's Menu to **allowed**. It is off by default (**ask first**), saved in `desktop.ini` (in the browser, in that browser's local storage), and sent to the gateway each time the desktop connects. A permissions rule for `ui_click` or `ui_type` answers in advance: `allow` skips the question, and `ask` asks at the tool loop's gate, before the lookup.

What the desktop refuses, asked or not, whatever the switch says:

- **Your answers.** A decision, a held tool call, or a verdict on a task is yours to give. Every one of them goes out through one place in the desktop. A screen tool's click that reaches it is refused there, through whichever window or dialog it came: Needs you, or a task window's **Accept** and its **Yes**. No agent can approve its own request or accept its own work.
- **Anything in Needs you**, refused at the lookup, so you're not asked about a click that would be refused anyway.
- **The Agent clicks and typing row itself**, so only you can stop the asking.

The browser desktop keeps the same three. A click on anything in Needs you, on the taskbar's **Needs you** button or on the switch's row is refused at the lookup. And the page will not send a permission answer, a decision, a verdict or the switch while the last click or key on it was the agent's, whichever window the click came through; your next real click lifts that.

A call made outside the tool loop, for example through PasClaw's MCP server, has nobody to ask, so it is refused unless the switch says allowed.

**In a workflow.** The three tools are workflow steps like any other, and two steps of the workflow engine go with them: `wait_for` waits until a control is on the screen or gone, and `expect` fails the run when a control, its text or a value is not what it should be. See [UI steps](./workflows.md#ui-steps-wait-for-expect-and-replay-with-inputs).

**Data first.** The tools are for what only the screen has: a dialog, an app window, what you are looking at. Projects, tasks and apps are quicker and surer through their own tools, and the tool descriptions say so.

**Limits.** An app built as a web page runs in a browser view, and its contents are not FireMonkey controls, so it is listed as one `browser` line. A list or tree shows its rows, including ones scrolled out of view, and an answer stops at 300 lines. Use `window` to read one window in full.

**The browser desktop's list.** The same text, made from the page: buttons, links, fields, check boxes, drop-down lists, and any element something listens for clicks on (a row, a desktop icon, a menu entry), which the page notes as listeners are added. After the windows come the `Desktop`, `Projects` (the dock), `Menu` (while open) and `Taskbar` areas. Plain text is listed as `text`, at most 30 lines a window, so a long transcript does not crowd out the controls. A password field's value is never listed. An app's frame is one `frame` line: its page is another origin and the tools cannot reach inside it, and a click on it is refused. What the tools click is the element's `click`; they press no mouse button, so nothing is dragged.

**What is not covered.**

- The FireMonkey desktop's numbers and ring are drawn where the controls were when they were numbered; they do not follow a window that is then moved. The browser's do. In FireMonkey a `ui_point` also takes the numbers off the glass (the numbering itself stays good).
- FireMonkey's own pop-up forms (a drop-down list's, a menu's) are separate forms, and input there is not seen as yours.
- In the browser, further input inside an app's frame after the first press is not seen.
- The change check compares what the list carries (and, in the browser, the page). A click whose only effect is somewhere else — a file written, a request sent — reads as "nothing changed".

Tests: `make test-client-screen` checks the list text and find-by-name, the numbered list and when a number is stale (by control, and by list for a desktop that names no controls), the changed-or-not sentence, and the takeover rules with the clock passed in. `make test-desktop-screen-e2e` runs the real gateway, a scripted model and `/desktop` in headless Chromium, where Playwright's mouse is the person (Chromium marks its events trusted, as it does a device's). It checks that `ui_point` rings one control and clicks nothing; that a numbered `ui_tree`'s numbers are the badges on the page, each on the control the answer names; that a click by number clicks that control; that a number stays on its control when the list shifts and is refused once the control is replaced or renamed; that a click which changed nothing says so; that a real click during a turn refuses the turn's next two clicks and the one after the quiet period goes through; that a click from before the turn pauses nothing; that answering in Needs you neither pauses the click nor makes its number stale; that Needs you, the switch's row and your answers are refused; and that the tools' own Enter and clicks are not taken for yours. Needs node with Playwright, and skips without them. `make test-screen-tools-e2e` runs the real gateway with a scripted model and a fake desktop on the feed. It checks that the tools appear only while a desktop offers its screen, and the round trip. It checks that a click looks before it asks: a name that finds nothing is not asked about, and a found one is asked about by its line, then denied, then allowed and sent with that line. It also checks the switch, a desktop's error reaching the model, and that the tools go away when the desktop disconnects; that a desktop which lists no `uicaps` is not asked to point or number and has the *Not checked* line added to its click; and that one which lists them gets `ui_point`, `numbered`, `number` and each turn's `run`. The FireMonkey half was run under Wine against the real gateway:

- A scripted model read the screen, opened the Menu, clicked **New Project...**, typed a name and clicked **OK**. Each step was asked and allowed, and the project was made.
- The desktop refused the agent's click on **Agent clicks and typing**. After that row was set to allowed with the mouse, the next clicks asked nothing.
- With every question allowed, the agent opened a submitted task, clicked **Accept**, then **Yes**. The **Yes** was refused, the dialog closed, and the task stayed in review.
- A click on a name that wasn't there came back to the agent without a question.

The 2026-12-18 additions to the FireMonkey desktop were built for Win64 with Delphi 13 and run once the same way (Wine, Xvfb, a scripted model), by hand, with no test in the repository behind it: a numbered `ui_tree` drew 23 badges on the controls it numbered; `ui_point` drew its ring; a click by number closed the window it named and said what changed; number 999 was refused; and after a real X11 mouse click sent with `xdotool` the turn's next click answered *The person took control*, and the one 4.6 seconds later went through. Not run on the FireMonkey desktop: a stale number, a click that changes nothing, typing, the question-then-click path with numbers, a real key press, and anything on Windows itself or macOS.

## One command, many screens

`Tool_Desktop` publishes onto the event feed, and **every** connected desktop receives it. For window management that is the point — ask for the windows to be tiled and every screen you have open tidies.

It is wrong for the actions whose effect outlives the tab. With two tabs open, one `build_app` ran twice: two turns against the same project, racing on one app directory and one session file, with one turn's history lost.

So the server names one executor. Each SSE subscriber is assigned an id and told it in the feed's `hello` frame; `PublishDesktopCommand` stamps the oldest live subscriber's id as the command's `target`. Clients run **every** action they receive except `build_app`, `edit_app` and `open_page`, which they run only when they are the target. A command with no target at all (an older gateway) is executed in full, which is the single-desktop behaviour that was there before.

Oldest-subscriber is arbitrary but *stable*, and stability is the property that matters: every command in a session lands on the same screen rather than scattering builds across tabs. The consequence worth knowing is that asking in a second tab can have the app open in the first one.

### A search page drops its tools, when that is what buys it grounding

Search and Research could not search. Not "searched badly" — could not search at all, on every install without a Brave/Tavily key, which is the default.

Two things stacked up. `web_search` registers only when a search provider is configured, so usually it is absent. And Gemini's grounding was suppressed on every page: `RunDesktopTurn` shipped the **whole tool registry**, and `google_search` alongside `functionDeclarations` is a 400 below Gemini 3.x, so the provider dropped grounding to avoid it. Every page came back `source_count: 0` while the Browser showed a GROUNDED/UNGROUNDED badge implying grounding had been on the table.

So a search page now ships **no local tools**, and grounding goes through:

| | on the wire | sources |
|---|---|---|
| before | `functionDeclarations` | 0, always |
| after | `google_search` | 2 |

**Only when dropping them is what buys the grounding.** All three have to hold, or the registry stays:

| Condition | Why |
|---|---|
| the page wants the **web** (`search` / `research`) | a `data` page is told to read "files, memory notes, project manifests and session data *with the tools you have*" — take the registry away and it is prompted to do something it cannot do. `report` composes from what the turn already gathered. |
| **no `web_search` tool** | an operator who configured Brave or Tavily gets those tools, and they work on every provider rather than only where native grounding exists. Their explicit configuration outranks ours. |
| the provider **grounds natively** | no point paying the trade against a provider with no grounding to gain. |

Measured on the wire, one row per case:

| config | kind | sent to the provider |
|---|---|---|
| no search key | `search` / `research` | `google_search` only |
| no search key | `data` / `report` | 19 `functionDeclarations` (+ `google_search` on 3.x) |
| Tavily configured | `search` / `research` | 20 `functionDeclarations` incl. `web_search`, `web_fetch` |

On a pre-3.x model the provider still suppresses `google_search` whenever tools ship, which is correct for the kinds that need the tools — `data` sends `functionDeclarations` alone and never 400s.

**When the model cannot ground**, the turn is retried once with `DisableServerTools` and the page is written ungrounded rather than failing. Google answers a grounding request on a model without it with `400 Search Grounding is not supported for model …`; an error where a page should be is the wrong answer to "search this for me" when the page can still be written — it just cannot be grounded, and the badge already says so. Once only: a second refusal is a real failure.

The refusal is matched on the provider's **words**, not on a model list. Which models can ground is Google's matrix, it moves, and a blocklist compiled into a release is wrong the moment it does.

**Which flash-lite you pin matters.** The degrade path exists so a model that cannot ground still produces a page; it is not a substitute for picking one that can.

| fast model | grounds? | what a page gets |
|---|---|---|
| `gemini-3.5-flash-lite` | yes | one call, grounded, sources |
| `gemini-2.5-flash-lite` | yes | one call, grounded, sources |
| `gemini-3.1-flash-lite` | **no** | refused, retried, page written ungrounded |

`FastModelFor('gemini')` already defaults to `gemini-3.5-flash-lite`, so a fresh install grounds. An older config pinning `fast_model` to something else keeps whatever it was pinned to — worth checking if Search comes back UNGROUNDED. Being 3-series, it can also combine grounding with function calling, which is the restriction that caused the suppression in the first place.

`tools/fake-gemini.py` mirrors this matrix rather than refusing every flash-lite. A fake that refused them all would "prove" this fix while only demonstrating that the fake was wrong.

### A provider error is not a page

`RunToolLoop` reports **success** and hands back the provider's error text as the turn's content when the call itself failed. So

```
gemini error: status=-1 msg=Socket Error # 111 Connection refused.
```

was wrapped in the report chrome, saved to `workspace/pages/`, and served from `POST /v1/pages` with HTTP 200. The Browser closed its progress dialog and opened a document whose entire body was that one line — which is what "Research does a call and then nothing happens" looks like from the outside.

The page turn now checks `LastResp.StatusCode` and fails with the provider's own message. `StatusCode` rather than sniffing the text: providers set 200 on success, `-1` on socket/TLS/DNS failure, and the real code on an HTTP error; `0` means a provider that never sets it and is not treated as failure.

`tools/fake-gemini.py` is the harness this was found with — it speaks Gemini's wire format and is as picky as Google is (400 on grounding for a model without it, 400 on the `google_search` + `functionDeclarations` combo below Gemini 3, 400 on a malformed function schema), and records every request. The relay provider cannot stand in for this: it *replaces* the provider, so anything provider-shaped — a schema Google rejects, a 400 only one model returns — is invisible to it. Both this bug and the unparseable schema above got past a relay-only test pass.

### The schema has to parse

`desktop`'s schema shipped with `"e.g. [{""do"":""tile""}]"` — the Pascal doubling convention applied to double quotes, where JSON wanted `\"`. It did not parse.

That would be a footnote if it failed loudly. It does not: providers inject a schema with `PutRaw`, and `PutRaw` answers an unparseable string by substituting `{}` **without a word**. So every real provider was told `desktop` takes no arguments, and the model did exactly as it was told — `desktop()`, empty, every time. No error text can argue a model out of the schema it was given; the coercion below was treating a symptom.

`make test-tool-schema` now parses every registered tool's schema, and the `ToProviderDefs` output too. Registration is where the mistake is made, so registration is where it is caught.

### The near misses are accepted

`desktop` is the only one of four sibling tools that takes a plural `actions` **array**; `project`, `task` and `agent` all take a singular `action` **string**. That is a strong prior toward the wrong key and the wrong arity, and it cost a real turn: *"build a book comparison app where I can enter 4 amazon book urls"* produced `desktop()` with no arguments at all and an error where the app should have been.

So four shapes are read as what they plainly mean, rather than refused:

| What arrived | Read as |
|---|---|
| `{"actions":[{"do":"tile"}]}` | itself — the documented shape |
| `{"actions":{"do":"tile"}}` | a one-item list |
| `{"actions":"[{\"do\":\"tile\"}]"}` | the parsed array |
| `{"action":"build_app","title":…}` or `{"do":"tile"}` | one action, `action` renamed to `do` |

Same trade the app manifest makes when it reads `type` as a synonym for `kind`: a request should not fail over a word when what was meant is unambiguous.

The rename applies **wherever an action object can arrive** — inside the documented array, inside a singular object under `actions`, inside a stringified array, at the top level. `runShellActions` looks up `SHELL_ACTIONS[a.do]` and reads nothing else, so an action that reaches the feed still keyed `action` is published, reported to the model as *sent*, and then dropped by the screen as unknown. A success the caller never receives is worse than the refusal this coercion replaced, so the misspelt key is renamed — not merely tolerated, and not duplicated alongside `do`.

One exception, deliberately: if an item in an array cannot be read at all — not an object, or carrying no action name — the array is passed through exactly as it arrived. That is a malformed request rather than a near miss, and the screen naming it beats quietly reshaping the array around it.

A call that genuinely carries no action is still an error — coercion is for near misses, not for guessing. But the error now contains a **worked call** the model can copy, because that text is the whole of what it reads before its retry, and "missing required argument" is not something you can act on.

## Input history

Every chat composer has the web UI's Up-arrow history: a project's chat, Ask PasClaw, an agent's chat and the factory on the web desktop, and the FMX desktop's chat windows. **Up** recalls that chat's messages, newest first (the typed text, without attached files); **Down** walks forward, and past the newest puts back the draft that was in the box. While you are not walking the history only a one-line draft has its Up taken, so editing a multi-line message keeps its arrows; a recalled multi-line message moves the caret inside it and steps only at its first or last line. Any other key ends it, leaving the recalled text to edit. A reopened chat has its history from the record. Studio's composer does the same, after the slash palette, which keeps the arrows while it is open. Covered by `make test-desktop-input-history-e2e` and `make test-lineedit`.

## Next-prompt suggestions

When a chat's turn answers, its empty composer shows a grey guess at your next message, as the web UI's does (`POST /v1/suggest`; see [gateway](gateway.md#v1suggest--the-next-prompt-guess)). **Tab**, or **Right** in the empty box, puts it in the box to send or edit; **Enter** on an empty box still sends nothing; typing hides it (counted as not taken in `/v1/stats`); **Up** hides it and recalls history; a new turn hides it. A stopped or failed turn asks for no guess, and one that lands after you started typing or sent again is dropped. With `prompt_suggestions.enabled` off the gateway answers `skipped: "disabled"` and nothing is shown.

- **Web desktop:** a project's chat, Ask PasClaw and an agent's chat (`agent-<name>`, fetched once the agent's reply is in the record). The guess is the textarea's placeholder, in italics. The factory window asks for none: it has no session of its own, its messages go to the lead's mailbox.
- **FMX desktop:** each chat window's composer (project chats and the shell), drawn as the memo's `TextPrompt`, which the memo shows only while it is empty; the memo's `Hint`, the name the screen tools know it by, is left alone. Chats with no gateway session (an agent's window, the research window) ask for none.
- **Studio:** the composer memo's `TextPrompt` the same way, after the turn's reply is drawn; `prompt_suggestions.enabled` from the config Studio loads turns it off there too.

The rules are one unit, `PasClaw.Client.Suggest` (`TComposerSuggest`), shared by Studio and the FMX desktop; the calls are `TPasClawClient.Suggest` / `SuggestFeedback` (the FMX desktop) and Studio's own HTTP helper, both off the UI thread. Covered by `make test-desktop-suggest-e2e` (web desktop) and `make test-suggest-clients` (the shared rules).

## Steering a running turn

While a turn runs, the composer's button reads **Stop** — and pressing it stops. The Enter key carries the third meaning: **Enter with text in the box steers the running turn** instead of killing it. "Also make the header blue", typed mid-build, used to stop the build it was amending. The note goes to `/v1/steer` with the conversation's session id, the running loop picks it up at its next iteration, and the transcript shows it arrow-marked (`↳ also make the header blue`). Enter on an empty box still stops, so the keyboard-only path to Stop survives.

Both composers steer — the project chats and the shell.

## Narrow screens

The desktop metaphor assumes a screen with room to float windows on. Below **720px** of browser width it stops pretending:

- The **dock becomes a drawer** instead of a permanent left edge. At 390px it was taking 232 of them — 60% of the screen for a sidebar. It slides in over the stage when you open it (Start → Projects, or the tree button) and dismisses when you tap outside.
- **Windows open full.** There is no room to float in, and a saved arrangement from a laptop was designed for a screen this is not.
- **Desktop icons are hidden.** They are a pointer-and-big-screen affordance; the dock is the way around on a small one.

Independently of the breakpoint, **window geometry is clamped to the stage** whenever it arrives from outside `createWindow` — a layout restored on a different screen, the browser being resized, an agent placing a window. Before this a layout saved on a desktop and reopened on a phone put windows at 788px on a 390px viewport with no horizontal scroll, so most of every window was unreachable.

The breakpoint is on browser width, not device: a narrow window on a large monitor gets the same treatment, which is right, because the problem is width rather than what is holding it.

## Known limits

Stated plainly rather than left to be discovered:

- **A `run` line is arbitrary code execution.** With `shell_backend: docker`
  it happens in a container; otherwise it happens on your machine. That is
  the same deal `shell_exec` makes, and the run window tells you which one
  you got — but it is still the deal.
- **Docker mode is unverified end to end here.** The argv is pinned by test;
  no container has actually been started in this environment, local or
  remote.
- **The IMAP fetch half is unverified.** Triage, the merge and the excerpt
  capture are tested; the conversation with a real mailbox is not, because
  no account is configured in the build environment. PasClaw is an IMAP
  *client* -- there is no server component here and none is wanted.
- **Triage is keywords, not comprehension.** "Re: the thing" is FYI, and a
  politely-worded emergency will sort under Request. One click fixes it, and
  the pencil will re-read the message properly.
- **Mail never sends.** Drafts land in the app for you to send from your own
  client. Sending would need SMTP credentials, a consent gesture and an
  undo; the email channel is where "PasClaw answers your mail" lives,
  deliberately behind its own configuration.
- **Deep research holds the HTTP request open** for the length of the turn.
  The progress feed keeps the UI honest, but a proxy with a short timeout in
  front of the gateway will cut it off.
- **Artifact versions are per conversation.** A card captures what its turn
  produced, in that browser tab; closing the chat loses the history. The
  checkpoints package is the durable answer and is not wired to this yet.
- **Standalone apps from the plain path need `--apps-port`.** Without it,
  an app opened at `/apps/<project>/` as a top-level page is same-origin
  with the gateway. Inside the desktop it is sandboxed either way, and its
  keyed URL is sandboxed by its own answer on a gateway with a token
  ([the frame key](#the-frame-key)). The FMX client's app windows ARE
  top-level pages: with `--apps-port` they load from the apps origin;
  without it they load the keyed URL from the gateway, which a gateway with
  a token serves without it, sandboxed; an older gateway answers 401 and
  the client says to start it with `--apps-port`.
- **Facts are not workspace-scoped.** Brain deliberately reads the same
  `workspace/memory/facts.db` the agent does, which does not follow the
  active workspace. Showing workspace2's facts while the model is primed
  with workspace1's would be a prettier lie.
- **The FMX client is built, not tested in CI.** No CI in this repo has
  Delphi; the client builds for Win64 with RAD Studio 13 (through a build
  relay), and the library underneath it is compiled and live-tested here.
  What it still lacks next to the web desktop, and the order it is being
  closed in, is [desktop-fmx-plan.md](desktop-fmx-plan.md).
