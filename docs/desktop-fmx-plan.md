# The FMX desktop, caught up with the web desktop

The FireMonkey client (`desktop/`) is the native twin of the browser desktop
at `/desktop`. Both drive the same HTTP surface through
`PasClaw.Client.Api`, but the web desktop moved on and the native one did
not. This is what it lacked, in the order it is being closed, one step per
commit on one PR. Each step adds what the client library needs first (so it
is compiled and live-tested under FPC in `make test-client-api`), then the
FMX side, built with RAD Studio and looked at under Wine.

| # | Step | Web desktop | Status |
|---|---|---|---|
| 1 | App windows | `appURL`, the token gate, `app-updated` | ✅ |
| 2 | Needs you | `/v1/needs-you`, `/v1/permissions` | ✅ |
| 3 | Steering | `/v1/steer` | ✅ |
| 4 | Shell command bar | `SHELL_ACTIONS` | ✅ |
| 5 | Agents, then Factory | `/v1/agents`, `/v1/teams` | ✅ |
| 6 | Console, open from a link, chat rewind | `openConsole`, `?open=`, rewind | ✅ |
| 7 | PasClaw style, light and dark | #674 | ✅ |
| 8 | The shell's intent picker | `ASK_KINDS`, `createAppFrom` | ✅ |
| 9 | Desktop pager | `[1] [2] [+]`, Ctrl+Alt+←/→ | ✅ |
| 10 | The board: archive, task window and form, verdicts | the dock's project pane | ✅ |
| 11 | Install the app suite | `/v1/suite` | ✅ |

## 1. App windows ✅

- **Where the page comes from.** The web desktop's `appURL`: the apps origin
  when the gateway has one (`--apps-port`, read once from
  `GET /v1/desktop/config`), the manifest's own url when it is one the
  gateway hands out (`/apps/<p>/` or `/apps/<p>/~<key>/`), else
  `/apps/<p>/` on the gateway. `AppPageURL` and `AppsOriginOk` in the client
  library; the window opens it under a fresh address so a changed app is not
  served from cache (`AppReloadURL`).
- **A gateway with a token and no apps origin.** An app window is a
  top-level page, and it has no token: the gateway answers its page with
  401. The token is never put in the address, where the app's own code
  could read it. Before opening, the client asks for the page without a
  token (`AppPageNeedsToken`); on a 401 it says to start the gateway with
  `--apps-port` instead of opening a window onto an error.
- **Live reload.** `app-updated` (the agent changed an app's files, in any
  conversation) reloads that app's open window once its project has been
  quiet for 400 ms -- one change writes several files, and a burst is one
  reload.
- **Not over unsaved work.** The web desktop holds a reload while the app
  reports unsaved input, which the SDK tells the frame's parent page. A
  native window has no parent page, so the SDK of a top-level app tells the
  gateway instead (`PUT /v1/apps/<p>/dirty`), which sends `app-dirty` on
  the feed. While an app has unsaved work, an update shows a bar in its
  window: "Rebuilt while you had unsaved changes. Reload shows the new
  version and discards them." **Reload** clears the flag, as a reload or a
  newly opened window does. `make test-app-dirty-e2e` types into an app
  opened top-level in headless Chromium, and sees the gateway send
  `app-dirty` true, then false after a save. Under Wine, the bar showed for
  a dirty app's update, Reload took it away, and a clean update showed
  none.
- Tests: `client_api_tests` checks the address rules offline, and against
  two live gateways -- one plain (its config has no apps origin; its pages
  need no token) and one started with `PASCLAW_GATEWAY_TOKEN` (its pages
  answer 401 to a request without it).

## 2. Needs you ✅

Three things wait on a person: a decision a team asked for, a tool call the
gateway is holding on a permissions "ask" rule, and a submitted task no
agent can give the verdict on. The web desktop gathers them in one window;
the native one had none of them.

The held tool calls were the sharp edge. The gateway holds a call only
while some desktop is listening on its event feed, and the FMX desktop
listens -- so with only the native client open, a held call waited out its
five minutes with nothing on screen to answer it, and was then refused.

- **The taskbar button.** "Needs you (n)", at the far end of the bar, shown
  only when n > 0. The retro taskbar gained `AddTrayButton` for it, laid out
  under every bar kind (right of a horizontal bar inside the clock, the foot
  of a vertical one or of a corner panel).
- **The window.** Decisions with their choices as buttons, or a text box
  when the answer is free text; a proposed rule shows its check script
  before it can be approved. Held calls with Allow once, Allow for this
  session and Deny. Verdicts with Accept and Reject..., which asks for the
  reason the builder will act on. Also on the Menu, and kept in the saved
  layout like the other windows.
- **Staying current.** `decision`, `permission_request`,
  `permission_resolved` and `task` events re-read the queue on the next
  timer tick; a 30-second re-read covers an event missed while the feed
  reconnected. The window repaints only when the set of things waiting
  changes, so a re-read does not wipe an answer half typed.
- **Notifications.** With desktop notifications on, a held call or a new
  decision raises one while the desktop is in the background. A held call
  is refused after five minutes, so it is the one worth interrupting for.
- Client library: `NeedsYou`, `AnswerDecision`, `AnswerAsk`, `GiveVerdict`;
  `ParseNeedsYou`, `AskSummary` (what a held call would do, in one line, as
  the web desktop words it) and `ParseDesktopEvent` (the event decoder,
  pulled out of the stream so it can be tested; a held call's event now
  carries the ask's id and summary).
- Tests: offline, the queue's decoding, `AskSummary` (including a cut that
  never splits a UTF-8 character) and the events. Live, against two seeded
  decisions: the queue lists them, an answer outside the choices is refused
  with the choices, a choice and a free-text answer are taken once each,
  and the queue is then empty. A held call can't be made without a model,
  and a review can't be made over HTTP, so those answers are checked by the
  gateway's refusals.
- Under Wine: the button counted three seeded decisions; choosing "yes" and
  typing a free-text answer were both recorded as the operator's, and the
  count followed. Two decisions answered from outside, 10 s apart, each
  left the window within 2 s, so it is the event feed refreshing it, not the
  30-second timer.

## 3. Steering ✅

Steering is a note for a turn already running ("also make the header
blue"), which the loop folds in at its next step. It is keyed by session,
and the FMX chat had none. Getting there changed how the chat runs.

- **Turns the gateway keeps.** A chat window used to send its whole
  history on every turn and name no session. Now it sends only the new
  message, with `session_context`, under a session:
  - `desktop-<project>` for a project, the name the web desktop uses, so
    both desktops show and continue one conversation;
  - the session itself, for one reopened from the Library;
  - a new one for each plain chat window.
  
  The window loads the stored conversation when it opens. Naming a
  session without `session_context` would have been worse than before:
  the gateway files a named turn by replacing the session's messages, so
  the FMX window's copy would have overwritten the web desktop's.
- **The builder rules in the `system` field.** They went as a system
  message, which the gateway takes for a third party's persona: it skipped
  its own prompt, and the FMX chat ran without the workspace, memory,
  AGENTS rules or skills. The field is composed into that prompt instead.
- **Off the UI thread.** The turn ran on the UI thread, kept alive by a
  `ProcessMessages` per chunk. While no chunks came the desktop froze --
  above all during a tool call held for a permission answer, which only
  the desktop's Needs you can give. The turn runs on a worker now and its
  stream is queued to the window.
- **The send button.** While a turn runs it reads Steer when there is text
  in the box (the note is sent, and shown in the transcript marked with »)
  and Stop when the box is empty (the stream is cut at its next piece).
- **UTF-8.** The Delphi build turned the stream's bytes into text through
  an `AnsiString`, so in the system code page: every accent, dash and
  emoji in a reply arrived as two or three wrong characters. The chat,
  event and log streams decode UTF-8 now, carrying a character split
  across two reads.
- Client library: `ChatTurn` and `SessionTurnBody`, `Steer`, and
  `UTF8WholeLength`. `ChatTurn` returns its own error rather than the
  shared `LastError`, which another thread's call may have overwritten.
- Tests: a fake model (`src/tests/client_api_fake_model.py`) behind a
  third gateway with an "ask" rule on `list_dir`:
  - a session turn's `system` field lands inside the gateway's prompt;
  - the second turn is given the first from the store, and both are filed;
  - accents, a dash and a euro sign arrive whole;
  - a `list_dir` call is held, shows in Needs you, and is allowed;
  - a steer sent while it waited reaches the model.
  
  Revert-checked: without `session_context`, the second turn lost the
  first and replaced the stored session; a steer for another session never
  arrived; the rules as a system message replaced the gateway's prompt.
- Under Wine:
  - a stored conversation loaded into the window;
  - a held call kept the desktop responsive, with Stop on the button;
  - a steer typed during it showed as »;
  - Allow once in Needs you let the turn finish, and the model's log has
    the steer in the request after the tool ran;
  - "café — naïve, 5 €" rendered.

## 4. The shell, and desktop commands ✅

The web desktop's shell is one conversation that operates the desktop. The
model routes screen work through the `desktop` tool, and the gateway sends
each command to every desktop on the event feed. It also names one desktop
(the first that connected) to carry out the actions with effects beyond
the screen, so that two desktops don't build the same app twice.

The FMX desktop listens on that feed and ignored the commands. With it
connected first, "build me a stopwatch" typed into the web desktop's shell
was assigned to it, and nothing was built.

- **Commands.** The FMX desktop runs them now:
  - tile, cascade, minimize_all and close_all;
  - open_app, open_chat, focus, close and place;
  - build_app, edit_app and open_page;
  - theme and refresh.
  
  Window keys are named as the web desktop names them (`app:<p>`,
  `proc:<p>`, `library`, `files`, `browser`, `log`, `needs`, `shell`),
  plus `chat:<p>` and `projects` for windows only this desktop has. The
  actions with effects run only when the gateway named this desktop, which
  it learns from the feed's hello. Each action is reported: in the shell
  when it is open, otherwise in the status line and the Log. `open_agent`
  and `team_up` come with step 5; until then they say so.
- **"Ask PasClaw".** The shell itself: the `desktop-shell` conversation
  the web desktop has. Its prompt holds this desktop's stage, open windows
  and their keys, projects, style and the actions, rebuilt every turn. It
  opens from the Menu, a taskbar button, or Ctrl+K. The web shell's intent
  picker (ask, research, plan, build, team) is not here yet.
- Client library: `ParseDesktopActions`, `DesktopActionHasEffects`, and
  the geometry as the web desktop does it: `TileRects`, `CascadeRects`,
  `PlaceRect`. The hello's client id and a command's target are in the
  event.
- Tests:
  - offline, the geometry: a grid of three columns for five windows, a
    cascade that never steps off the stage, regions, halves of a corner,
    pixels pulled back, a 200 x 110 minimum;
  - offline, parsing: numbers sent as strings, and an item that is not an
    object;
  - live, the fake model calls the `desktop` tool, and the command arrives
    naming the test's own reader.
- Under Wine:
  - Ctrl+K opened the shell;
  - "tile the windows" tiled five windows, and the shell said so;
  - a `place` for a window that was not open said that too;
  - "build a stopwatch", sent from outside as the web desktop's shell
    would, made the FMX desktop create the project and run the brief as
    its first turn.

## 5. Agents, and the Software Factory ✅

- **Agents.**
  - The roster, with each agent's reports listed under it and indented,
    so it reads as an org chart.
  - Each row gives the agent's state in the server's own words: working,
    or whatever its last run left. A FAILED row is never rounded to idle.
    The row also shows how many messages are waiting for the agent.
  - The buttons: New agent, Message, Wake, Retire, Pause all / Resume all
    (the brake), and Supervise.
    - Message says whether the agent saw it mid-turn or will see it on its
      next turn.
    - Retire says the agent's conversation is kept.
    - Supervise does a dry pass while paused.
- **An agent's conversation.** It is the agent's own session,
  `agent-<name>`, read as the other chats are. What you type goes to the
  agent's mailbox, and it answers on its own turn. While it works, its
  activity streams into the window, and the session replaces those lines
  when the turn ends.
- **The Software Factory.** A launcher (a goal, a team template, and the
  teams at work), and one window per team. The team window shows:
  - the team's status and members;
  - its open questions, with a way to Needs you;
  - one timeline of what the lead was told, what it said back, and what
    happened on the board;
  - the board, grouped by state;
  - Park / Resume and Open app;
  - a box that talks to the lead.
- **Live.** `agent`, `agent-activity` and `task` events refresh the
  roster, the agent windows and the factories.
- **The shell.** It gains `open_agent` and `team_up`, so a team asked for
  in either desktop's shell starts here too.
- Client library: the roster calls, the brake and supervise; team
  templates, status, up, down, and a team's feed. The event decoder now
  carries an agent's name and its activity.
- Tests, live against the fake-model gateway:
  - an agent is made and messaged, and the message is recorded as from
    the operator;
  - a wake is refused while the brake is on;
  - the agent is retired;
  - a software team goes up on a goal, on the project it made;
  - its kickoff is in the feed, and then it is parked.
  
  Revert-checked: the sender, and the feed's kinds.
- Under Wine:
  - a team started from outside showed in the roster (Foreman, with its
    five reports indented) and in its Factory window;
  - a message sent from the Factory reached the Foreman's mailbox, and its
    reply came into the timeline;
  - Park parked the team.

## 6. The Agent Console, and opening from a link ✅

- **The Agent Console.** The gateway's own web UI -- the full agent chat
  and every configuration page -- in a window, as the web desktop shows
  it (`openConsole`). It was reachable only by leaving the desktop for a
  browser. A gateway with a token asks for it there, once, as in any
  browser.
- **Opening from a link.** The web desktop's `/desktop?open=<project>`.
  The FMX desktop takes the same link as an argument, or
  `--open <project>`, `--open=<project>`, or `PASCLAW_OPEN`. Once it has
  loaded, it opens that project's app. If the project is not in this
  workspace, it says so, naming the workspace. If the project has no app
  yet, it offers the project's conversation. `OpenLinkTarget` reads the
  argument, and is tested offline (revert-checked: a parameter that only
  ends in "open=" is not one).
- **Chat rewind** turned out not to be a web desktop feature. It belongs
  to the web UI's chat, which the Console window now brings here.
- Under Wine, `PASCLAW_OPEN=notes` opened the Notes app at start, and the
  Console window opened. Its page is blank there, as every browser window
  is under Wine.

## 7. The PasClaw style, light and dark ✅

The web UI's own look, and the web desktop's default. The FireMonkey
client did not have it.

- **Two colour schemes** for the flat `synth`-family styles:
  `Skins/synth/pasclaw-dark.skin` and `pasclaw-light.skin`. They are
  built from the web style's design tokens, role for role, so keep them in
  step with `[data-style="PasClaw"]` in `desktop.html`.
- **The default.** PasClaw is now the default, on the ClaudeCodeDark base:
  - dark or light as the system is, read from
    `IFMXSystemAppearanceService` (`PASCLAW_THEME=dark|light` overrides);
  - following the system as it changes, until a style is picked by hand.
- **Remembering.** A picked style and colour scheme are saved in prefs;
  before this, they never were. "PasClaw" heads the Display Properties
  list and is the way back to following the system. The shell's `theme`
  action knows it by name.
- Under Wine, both schemes rendered. In light, the caption glyphs needed
  PasClaw's secondary text colour rather than white, or the title-bar
  buttons of inactive windows vanished. The desktop icons' labels stayed
  white in light, nearly invisible; §12 fixed them.

## 8. The shell's intent picker ✅

A row under the "Ask PasClaw" input says what a sentence is for, and
where its answer will land. It holds the web shell's `ASK_KINDS`:

| Entry | Where it goes |
|---|---|
| Auto (the default) | A shell turn. PasClaw reads what you meant. |
| Ask | The Browser answers it as a page. |
| Research | A sourced report in the Browser. |
| Plan an app | A new project, whose first turn plans and builds nothing. |
| Build an app | A new project, building straight away. |
| Build with a team | A team on a new project. A template picker shows for this entry. |
| Control the desktop | A shell turn, the same as Auto. |
| Tell the *X* team | That team's lead, through its mailbox. There is one entry per live team. |

- After **Build with a team**, the picker moves to that team. What is
  typed next goes to its lead, as on the web.
- **Free names.** The create is idempotent by design: a title that maps to
  an existing slug hands that project back. So `build_app` used to send
  "build me a calendar" into the suite's Calendar. New apps now pick a free
  name first: Title, then "Title 2" to "Title 20". When that steps over
  existing projects, a dialog names them and offers two choices:
  - **Make another**;
  - **Continue there**, which opens the last of them with the request in
    its box, unsent.
- `DeriveProjectTitle`, `ProjectSlugFor`, `FreeProjectName` and
  `TellTeamLabel` are in `PasClaw.Client.Api` and are tested offline. The
  first three port the web's `deriveProjectTitle`, `slugFor` and
  `freeProjectName`. They are revert-checked.
- `TeamUp` now also returns the team's title and its leads.
- `TellTeamLabel` fixes "Tell the Software Team team", in this desktop
  and the web one.
- Under Wine, all of this worked:
  - the picker and its "where" line;
  - "Build an app: build me a stopwatch", with a stopwatch project
    already there, raised the dialog;
  - **Make another** made `stopwatch-2` and ran its build turn;
  - **Build with a team** started the team, opened the factory, and moved
    the picker to the team;
  - a message to the team reached its lead.

## 9. The desktop pager ✅

Desktops are window arrangements inside a workspace: each keeps its own
windows, saved on the gateway, and switching is invisible to the agent.
The FMX desktop had the switching code, but the Menu rework took away
its only button (`Desk >`), so nothing reached it.

- **The pager.** `1 2 … +` on the taskbar, the current desktop pressed
  in, up to nine, as on the web. `+` makes a new one and goes there.
  The tray takes a per-button width (`TagFloat`) for it.
- **The keys.** Ctrl+Alt+Left/Right page desktops, as on the web. They
  used to move to the next *workspace*: the switch that changes what
  PasClaw remembers, on a two-key gesture. That is the Menu's **Switch
  Workspace…** now.
- **Two crashes this exposed, both older than the pager.**
  - **Desktop icons.** `TRetroDesktop` kept a list of its icons that
    freed icons never left, and the app frees and remakes them on every
    board change. So `ArrangeIcons` wrote positions into freed memory,
    and the heap corruption surfaced later as access violations
    elsewhere. An icon now leaves the list as it is freed, and
    `ClearIcons` frees only the project icons, not minimized windows'.
  - **Closing every window.** The retro desktop frees a window later
    than it closes it, so the window's `Notification` came after
    `CloseAllWindows` had emptied the dictionaries it matches against.
    Any field the hand-kept list missed was left pointing at a freed
    window: `FStatus`, so a desktop with no Projects window crashed on
    the next status line. `CloseAllWindows` now runs each window's
    `Notification` as it closes it.

## 10. The board ✅

The web desktop's project pane, in the Projects window:

- **Archive.** **Archive** files the selected project away, or brings it
  back. It is a flag: nothing is moved or deleted, and nothing is asked
  first. Archived projects leave the desktop icons and the Menu.
  **Archived (n)** lists them too, marked "-- archived".
- **Task rows** read as the web board's: the owner, a finding's cause,
  "-- waiting for a verdict" for a task in review, and "-- waits on
  T0001" for a todo task whose prerequisites are not done.
- **A task's window**, on double-click, shows:
  - the owner and what it waits on;
  - the brief and the acceptance checks;
  - the submission and its evidence, and the verdict with its note;
  - the history from the board's activity log;
  - the jobs (double-click one for its log).

  Its buttons are **Edit**, **Run**, and **Accept** / **Reject** while
  the task is in review. **Status** no longer cycles a task in review;
  it points to the verdict.
- **The task form**, for a new task and for an edit: the title, the
  brief, the owner (from the roster), the acceptance checks, and what it
  waits on (other tasks, as checkboxes). An edit sends only what
  changed. An owner or prerequisite the lookup could not confirm is kept
  and marked.
- **Client library.**
  - `TTaskRow` gains the owner, the checks, what it waits on, the
    submission, the verdict and the finding. `TProjectRow` gains
    `Archived`.
  - `Projects(IncludeArchived, out ArchivedCount)`, `ArchiveProject`,
    `Task`, `SaveTask` and `TaskActivity`.
  - Pure and tested offline: `ParseTasks`, `ParseActivity`,
    `TaskEditFrom`, `TaskEditJSON` and `TaskLine`.
  - `SaveTask` answers the id rather than writing an out parameter. An
    out string is cleared before the call starts, so a caller passing
    one variable as both would have sent its edit as a new task. The
    first version of the live test did exactly that.

## 11. The app suite ✅

**Menu → Install the App Suite…** (`POST /v1/suite`, `InstallSuite` in
the client): Notes, Calendar, Mail and the rest, as ordinary projects. It
says what it added, and what it skipped because a project already owns
the name.

## 12. Desktop icons that read, and say what they are ✅

- **Labels.** Every style hard-codes its icon labels' colour, and no skin
  changes it, so a skin that lightens the desktop leaves them unreadable.
  That was white on PasClaw light's near-white desktop; OS/2 Warp's
  near-black on navy and NeXTSTEP's black on dark grey were as bad. The
  desktop now reads its own colour from the style (`BackColor`), and each
  label keeps the style's colour while the contrast is at least 4.5:1
  (WCAG AA). Below that it takes the style's outline ink, and failing
  that black or white.
- **Drawings.** `TRetroDesktopIcon.Glyph` shows a drawing in place of the
  style's one generic glyph, and keeps it across style changes.
  `uDesktopGlyphs.pas` has 22, on a 32 x 32 grid:
  - folder, app, page, notes, chat, disk, globe, brain, gear;
  - mail, calendar, to-do, library, cookbook, terminal, chart, photo;
  - music, code, game, clock, robot.

  Fills are fixed colours. Outlines are drawn in the style's ink, so they
  still fit each style.
- **Two lines.** A label too wide for the icon breaks after the last word
  that fits; a single word too wide breaks inside it. A second line that
  still does not fit ends in "…", and the full name is the icon's hint.
  The break is made in code: left to the renderer's word wrap, a third
  line would run under the icon below. Icons are 78 tall now, the grid
  88, and the selection covers the label's lines, not the space under
  the glyph.
- **Which drawing.** The project's icon hint picks one when it names a
  specific drawing. Next comes a word in the name or title (Calendar,
  Cookbook, Budget, Chess, Agent...), because the suite's hints were
  chosen from the web desktop's eight and say "page" for Calendar. After
  that, the hint's generic drawing; then an app, or a folder.
- **The web desktop too.** `desktop.html` had its eight, and gave every
  project an app or a folder. It now has these 22 and picks one the same
  way, for desktop icons, Projects rows and suite chips. The paths, the
  palette and the word table are generated from `uDesktopGlyphs.pas` by
  `scripts/gen-desktop-icons.py`, so the unit stays the one place a drawing
  is written down; `make lint-desktop-icons` fails when the page is out of
  date. See [Desktop → Project icons](desktop.md#project-icons).
