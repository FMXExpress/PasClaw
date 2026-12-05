# Studio UI: professional upgrade plan

Written from live-use feedback ("buttons like + Session.. not professional")
plus a control-by-control audit of `studio/MasterDetail.pas`. Items marked ✅
are implemented in the PR that introduced this document; unmarked items are
the follow-on work, ordered inside each section.

## Chat speed and the thinking row (2026-12)

Studio's transcript is FMX controls -- a turn is a row, a card, labels, code
memos and tool cards -- and every streamed chunk used to rebuild all of
them, so a reply in a long chat crawled and got slower as it went.

- **Only the tail.** `RenderChatFrom(FromIndex)` keeps the rows before the
  turn that changed (each row is tagged with its turn) and builds that turn
  and the ones after it again; a streaming reply rebuilds one row.
  `RenderChat` (`-1`) is the full rebuild, for a new chat, a theme or a
  width.
- **One draw per burst.** `QueueAssistantUpdate` numbers each queued
  update; an update with a newer one behind it does nothing, since each
  carries all the text so far.
- **A window.** The most recent `CHAT_WINDOW_TURNS` (30) turns are drawn,
  starting at a user turn; "Show 30 earlier turns" above them draws as
  many again with the top in view.
- **The thinking row.** While a turn runs, the foot of the transcript shows
  three pulsing dots and `TurnStatusText` -- "Thinking…", or "Running
  <tool>…" while the turn's latest call has no result (`OpenToolName`), and
  the seconds so far -- in place of the empty reply's "(empty)". Above it
  the turn's latest `todo_write` checklist is pinned while it has an open
  step (`ParseChecklist`, `RenderThinkingTasks`). The row is one control
  for the turn, kept across rebuilds so its dots do not restart. The web
  UI, the web desktop and the FMX desktop show the same line and list.
- **Send on the first click.** Send is enabled only for a draft, and FMX
  raises the composer's `OnChange` when it loses the focus; it now follows
  `OnChangeTracking` too.

## Web look (2026-12)

Studio read as a different app from the web UI: a cyan accent, teal list
selections, warm beige light paper, an uppercase title over a boxed row of
tabs, a 28px "turn 3/8 · Copy" strip on every bubble. This pass gives it the
web UI's look, piece for piece:

- **Palette.** `PasclawDark.style` and the `UI_*` tokens take `webui.html`'s
  `:root` (bg, surface, surface-2/3, border, border-strong, text/text-2/3,
  accent `#7eaaff`, accent-solid `#2a66dd`); the light theme takes
  `html.lite`. `scripts/retone-light.py` owns the light book and now maps it
  onto the web's cool greys and blue, still a fixed point that `--check`
  enforces; `gen-studio-icons.py` draws the icons in `--text-2`. Every token
  keeps a distinct value, because `ChromeRoleOf` classifies by value and
  `StyleLabel` treats a colour equal to `UI_TEXT` as "the style's".
- **Header.** The web's app bar, 48px on `--surface`: the logo, the tabs as
  flat text with a 2px accent underline (`AddNavigationButton` /
  `RenderNavTab`; `FTabControl.TabPosition` is `None`), the status as a pill
  with a dot for the connection (`SetStatus`, `PaintStatusDot`).
- **Sessions.** The column on `--surface` with a right rule only, no list
  box frame, no leading glyph, the active row on `--surface-3`.
- **Transcript.** Replies at `TXT_CHAT` (15px); line estimates scale from
  it. The user's bubble is as wide as what was said (`MeasuredWidth`
  allows for a renderer that draws wider than the canvas measures). Copy
  floats in the corner on hover. A tool use is one card, a call paired with
  its result as the web's `pairToolDetails` does, and the `⏺`/`⎿` lines are
  dropped from the text where cards are drawn (`StripToolTraceLines`). A
  turn that only called tools shows its cards, not "(empty)".
- **Composer.** One rounded card for the message, its bar and **Send**,
  which is the web's filled primary (`PaintSendButton` paints the style's
  background and its hover animations) and turns quiet as **Stop**.
- **Controls.** `buttonstyle` is a flat `--surface-2` with a
  `--border-strong` edge, so its hover animations show; tab pages sit on
  the page with no frame. The type scale steps up by one (`TXT_TITLE` 13,
  `TXT_BODY` 12, buttons 12).
- **Details column.** The chat's Context and Parameters were panels that
  dropped down over the transcript; they are now the web's right-hand
  Details column (`BuildChatDetails`, 336px on `--surface` with a left
  rule, the conversation narrowing beside it). Context shows the total, a
  bar with a block per part in the web's `--ctx-*` colours and a tick where
  compaction starts, a legend row per part (swatch, name, count, share) and
  the note; Parameters stacks system prompt, preset, temperature and max
  tokens top down. The toolbar's **Context** and **Params** buttons show
  each section, the column is open while either is, and × closes it.
- **Pages.** Sub-tab strips are flat text with the accent underline, and
  list boxes draw no frame of their own inside a panel (both books). Card
  rows are open rows with a hairline under each, a detail in the muted ink
  under its title, and a row that grows when its detail wraps. The light
  book's label ink is the web's text, not a pale grey, and an explicit
  label ink maps to its twin when the theme changes (`LabelInkFor`), so
  headers made while the window was dark no longer stay pale on the light
  page. A header tab clicked with the pointer lets the focus go, so the
  focus glow marks keyboard focus only; the status pill starts each page
  from the connection's state; MCP and Workflow no longer print their
  empty state twice.

## Web UI parity pass (2026-12)

The web UI went through a tab-by-tab pass that made every tab read alike: a
line on what the tab is, counts, rows with relative times (the exact time
on hover), filters, empty / loading / error states, deletes that ask first.
Studio gets the same pass, one PR per step, measured against
[gateway.md → Embedded web UI](./gateway.md#embedded-web-ui).

1. ✅ **Fixes and shared pieces.**
   - Every tab opens with a one-line intro (the label was built and hidden),
     and has a notice line under it.
   - A failed request in any tab says so in that tab: `FetchEndpoint`
     writes to the tab's notice. Before, results went only to the hidden
     response memo, so a failed Install / Remove / Approve / Reject / Save
     said nothing.
   - KB: the selected hit or source shows in a detail pane (it went only to
     the hidden memo).
   - Settings › Advanced: a **Save** that sends the edited config with
     `PUT /v1/config`. Apply / Add Item / Delete pointed at a Save that did
     not exist.
   - Workflow: opening the tab no longer reloads the open workflow from the
     gateway over unsaved edits.
   - Forget, Delete workflow, Remove cron job / MCP server / skill, Reject,
     Delete chat and Restore checkpoint ask first (`ConfirmAction`).
   - Memory notes, KB sources, Files, MCP, Skills and Vault show Loading…
     on a first load, and a failure in the list and the notice instead of
     leaving the old rows.
   - Detail and form titles in chrome ink, not accent (the run status keeps
     it: it is live state).
2. ✅ **Memory.**
   - Notes newest first (same time: by name, 2 before 10), each with its
     size and "modified 3h ago" (the exact time on hover); the count and
     total under the list; the count on the Notes tab.
   - The open note under its name and "workspace/memory · size · modified",
     formatted (headings, bullets, no Markdown markers) or, with
     **Source**, as saved. Copy copies it as saved. A note opened while
     another loads, or a list load overtaken by a search, is dropped. A
     refresh reads the open note again, and closes it when it is gone.
   - Search on Enter, Esc back to every note; hits by note name (a path
     with either slash), the snippet on one line; "3 matches for …" or
     what to try instead.
   - Facts: the fact first, then kind · scope · #id · event date · until;
     the count on the Facts tab; a line when distillation is off naming
     the setting (Studio has no switch for it); Export only with facts;
     Remember / Forget say how it went. Switching to Facts or Setup loads
     it.
   - The parts FPC can check are in `studio/PasclawText.pas`
     (`make test-studio-text`): note order, fact details, snippets, and
     Markdown as text.
3. ✅ **KB.**
   - A line under the search counts what is indexed: documents, chunks,
     sources, and Hybrid or Keyword search (what each means on hover).
   - **Documents** (the first 500, by path inside their source, 2 before
     10): each with its source (uploads read as `workspace/kb-files`),
     chunks and age; "Showing the first 500 of …" when there are more.
     **Sources** under them: documents, chunks, when added. Counts in both
     headers.
   - Hits: rank, the document inside its source, chunk, the score as a
     share of the best hit's, the folder, the snippet on one line with its
     matched words in guillemets. "3 results for …", or what to try.
   - Selecting a hit, a document or a source shows it under the results;
     **Open in Files** opens the file, or a source's folder.
   - Enter searches, Esc clears. An upload says what it indexed and is
     selected in Documents. Only the latest load or search fills a list.
4. ✅ **Files.**
   - Paths are built in the gateway's separator, not Studio's: joining and
     going up used `TPath.Combine` / `ExtractFileDir`, so a Studio on one
     OS browsing a gateway on another built paths the gateway could not
     open.
   - A breadcrumb over the list (Workspace / src / pkg inside the
     workspace or launch folder, the root elsewhere), each step opening
     its folder with the one we came from selected; too long, the middle
     gives way to an ellipsis.
   - Folders first, then by name (2 before 10); each row with its size or
     "folder" and its age, the exact time on hover; "3 folders, 12 files"
     under the list. The `../` row is gone (Up, Backspace and the crumb).
   - Keyboard: the arrows only move; Enter opens; Right opens a folder;
     Backspace or Left goes up. A click opens, as before.
   - Text opens with line numbers (Copy copies it without); a file cut at
     the preview cap says so in the tab. Opening a folder keeps the open
     file in the viewer. Only the latest folder load or file open lands.
5. ✅ **Skills.**
   - Installed rows: the name, then its kind (Knowledge, Prompt, Shell),
     where it came from and its version (when the install kept a record),
     and a warning when its files changed since install; then its
     description. A filter narrows them by name, id or description; the
     header counts ("Installed (3 of 12)").
   - Selecting one shows its description, its facts (kind and what that
     means, file, source, when installed, archive digest, whether its
     files still match), then its SKILL.md, read through the gateway.
   - Waiting for review: what the change is (New skill, Rewrite, Edit)
     and when it was staged; selecting one shows the SKILL.md it would
     save. Approve is the primary button.
   - Catalog hits: where from and the version, how each installs
     (`clawhub:` / `hub:`), the summary; one already installed says so,
     and Install doesn't fetch it again.
   - Enter searches the catalog or installs a typed name; Esc clears the
     search. Install, Remove, Approve and Reject say what happened (and
     that a restart loads it) in the tab; Remove and Reject ask in the
     web UI's words. Only the latest load or search fills a list.
6. ✅ **Cron.**
   - Each job: its id; its schedule and that schedule in words
     ("Weekdays at 09:00", the web UI's reading, word for word); what it
     runs and where it posts; its last run (the exact time on hover), or
     "not run yet"; disabled ones say so. "3 jobs · 2 enabled" above.
   - The selected job in words: schedule, what it runs, arguments, last
     run, and that its webhook URL is kept by the gateway.
   - The editor reads the schedule back as it is typed, and says when it
     doesn't have five fields; Save checks the id, the five fields and the
     skill, in the tab.
   - The list shows the jobs the gateway is running, so a save says it
     runs after a restart (and the list won't show it until then), and a
     refresh no longer puts the first job over the editor: the job being
     edited is selected again, a draft is left alone, and after a save the
     editor stays as saved.
   - Load, save and remove failures show in the tab; only the latest load
     fills the list.
7. ✅ **Checkpoints.**
   - Whose timeline it is ("For <chat>", or the workspace's own with no
     chat open), the backend, and "Redo available".
   - Turns newest first, the newest marked Latest: each with its file
     count, how long ago (the gateway machine's time, exact on hover), and
     its first files as Added / Changed (Edited on the legacy backend),
     inside the folder they all share; the count in the header; a foot
     that names that folder and says Undo leaves created files alone.
   - The selected turn: its time, every file, and what Restore does from
     here (how many turns back). Revert is Restore, and asks with the
     turn count.
   - Undo, Redo and Restore are enabled only when they can do something
     (Redo says it needs the zpaq backend on legacy), and report what they
     restored in the tab. The selected turn stays selected across a
     refresh.
   - Off and empty states say why and what to do; a failed load says so in
     the tab; only the latest load fills the list.
8. ✅ **Stats.**
   - **Reset** (POST /v1/stats/reset) asks first, says conversations are
     not touched, and reports sessions that kept their counters because a
     turn was running.
   - "Updated 14:05:09" says when the totals on screen were read. A
     failed refresh keeps them on screen and says they are from then (it
     used to clear every list).
   - Counts with the system's digit grouping; each provider's and model's
     tokens with its share ("<1%" for a sliver); the keep-warm pings the
     web UI counts.
   - Usage counters off: a notice naming the setting. Nothing counted
     yet: where totals come from. Only the latest refresh lands.
9. ✅ **Relay.**
   - A provider line: which provider of kind relay is configured and
     whether it is the default (so chats run on these workers), or that
     none is and workers get no requests (in warning ink).
   - Workers: Online or Stale (nothing heard for 30 s, as the web UI),
     "seen 12s ago", requests served, and their models ("Any model" when
     they name none); the worker this Studio started is marked.
     "2 workers online · 1 stale · 3 waiting · 1 in flight" above.
   - The five numbers are built once and rewritten in place, and worker
     rows are rebuilt only when a worker, its models or its count change:
     each poll otherwise rewrites ages in place (the old rebuild-per-poll
     freed rows under the pointer). The selected worker stays selected.
   - The worker token is fetched with the tab; Reveal / Hide is enabled
     only once there is one; a failed fetch says so. A relay that is off
     (503) says so instead of an error code.
10. ✅ **Logs.**
   - Lines are parsed (the route sends `data: "[level] message"` as JSON
     text), not pasted raw: "14:05:09  WARN   disk low", with the time
     Studio received a live line and a blank time for lines that were
     already in the gateway's buffer.
   - Error / Warn / Info / Debug toggles with their counts, and a filter
     that also matches the level; "12 of 120 lines shown".
   - Pause holds new lines (the state reads "Paused · 12 new"); Resume
     adds them in one redraw. Follow keeps the newest line in view; Latest
     jumps there and turns Follow back on. Copy copies the lines shown.
   - The newest 2,000 lines are kept (a ring trimmed 200 at a time, one
     redraw each), so a long tail no longer grows the memo without end.
   - Every connect replays the gateway's buffer: lines already shown or
     held are skipped, and a buffer with none of them (a restarted
     gateway) is added after a "reconnected" line instead of doubling
     the view.
   - A stream that fails or closes is opened again after 2, 4, 8, 16, then
     30 s, with the reason on the state line (a 401/403 names the token);
     Stop keeps it closed, and opening the tab doesn't reopen it, until
     Tail. A chunk from a stream since stopped is dropped.
11. ✅ **MCP.**
   - One Refresh loads the servers and their tools together (Load Servers
     and Load Tools took turns filling one list, and a tool's form worked
     only while that list held tools).
   - A card a server: name and state (Ready, Connecting, Failed, Disabled,
     Not connected; "Restart to apply" when config.json and the running
     server differ), then stdio or HTTP, its command (never a URL's
     header) and tool count, or why it couldn't connect. Above the list,
     "3 servers · 2 ready · 1 failed · 24 tools" and, in warning ink,
     which servers wait for a gateway restart.
   - The selected server's state, what it negotiated (protocol, server
     name and version) and what that means sit above its form. While one
     is connecting the tab looks again every 3 s.
   - The form is filled from config.json as saved, not from GET /v1/mcp,
     which leaves env and codemode out: saving a server from Studio used
     to wipe its environment variables. Variables are one a line (they
     were saved back with line breaks inside the env string); a saved
     value shows masked and is kept; a rename that would lose saved
     values is refused, as in the web UI. Tool exposure (Code Mode or
     classic) is on the form, and other keys of the entry are kept.
   - Name, command or URL and variables are checked before saving. The
     notice after a save says what connected at once and what waits for
     a restart.
   - A catalog list fills a new server's form, with a ${VAR} marker for
     its token rather than the token.
12. ✅ **Vault.**
   - Opening the tab no longer searches "delphi" (a request to pasclaw.dev
     on every visit, over the last search): the list says what the vault
     is and offers the web UI's five searches (JSON, REST client, SQLite,
     FireMonkey, Indy); a click runs one. Enter searches, Esc clears;
     /vault searches only what it is given.
   - A result's title carries its category and version, its line the
     summary (or the short repository address); "12 entries for "JSON"".
     Only the latest search or open lands.
   - The entry: name, "JSON · v1.2 · Flagged", a warning in warning ink
     for an entry pasclaw.dev blocked or flagged, then its text -- the
     summary, the facts (repository, homepage, license, Delphi versions,
     package manager, tags, views, slug), the install snippet as code and
     the description as readable text instead of Markdown source.
   - Build With and Copy Link sit with the entry and wait for it to load;
     Build With uses the entry already loaded (it fetched it again) and is
     off for a blocked entry (it was offered). The attachment and prompt
     are the web UI's.
13. ✅ **Workflow.**
   - A Workflows sub-tab, first: the saved workflows as rows ("Digest ·
     3 steps", then the tool agents call it by and what it does; the open
     one marked) with Open, Run, Delete, New and Refresh; the ones the
     agent saved that wait for approval below, each step and its
     arguments on hover, with Approve and Reject (sent with the sha256 it
     was listed with; Reject asks first). "4 workflows · 1 waiting for
     approval"; a turned-off feature says which setting turns it on.
   - Opening the tab no longer picks the first workflow by itself: the
     list load put its name in the box over whatever the canvas held, so
     a Save overwrote that workflow with the canvas. The picker opens what
     it picks, and the list leaves the editor alone.
   - Saved / Unsaved changes / New, not saved beside the name, kept up to
     date while the tab is open. Opening another workflow, New, Load and
     the picker ask before edits are thrown away.
   - Save says what it did ("Saved Digest. Agents can call it as
     wf_digest.") or why the gateway refused it, refreshes the list, and
     marks saved only what was sent. A workflow opened under its own name
     keeps its id when saved, and Run and Delete use the id, not the name
     typed in the box. Run saves first when there are unsaved changes (a
     run is of what the gateway has); Delete clears the editor when it
     deleted the workflow open.
14. ✅ **Settings** (the Advanced config editor).
   - Sections: the web UI's eleven (Models & providers, Agent, Tools &
     sandbox, Memory & knowledge, MCP servers, Gateway & security,
     Channels, Scheduling, Diagnostics, Backup & transfer, Advanced) and
     Other, each with its count of keys, in place of six quick-section
     buttons that each jumped to one key.
   - Search over keys (written with dots or slashes) and values; a match
     keeps its parents and what is inside it. "Config tree · 12 of 340
     entries".
   - A model value (default_model, fast/plan/background, the router's
     easy model, the advisor's, a provider's, a subagent's, a decision
     backend's) gets a picker of the models the gateway lists.
   - Apply keeps the selection (it jumped to the root) and the key's
     place in config.json (it moved to the end of its object). The panel
     fills its tab (it was 390 px with nothing below).
   - "Unsaved changes: Save sends them" until Save. A save from another
     tab (a provider, a cron job, an MCP server) no longer replaces edits
     not saved yet -- it says so instead; Refresh asks before throwing
     them away. Opening the tab loads config.json once instead of
     redrawing the tree every visit.
15. ✅ **Chat and Background** (the web UI's right column, as Studio
    lays it out).
   - A Background tab (GET /v1/background): every chat's jobs --
     subagents and commands -- as rows ("researcher · Running · 2m 05s",
     then what it was asked or what came of it), all chats or this one,
     "3 jobs · 1 running". The open job: its facts (its chat, started,
     finished, exit code, whether its chat has the result, continued
     from / by, worktree) and its transcript or output; Stop (asks first)
     while it runs, and a follow-up message for a finished subagent,
     which goes on as a new job and opens. While one runs the tab looks
     again every 3 s; the transcript is rewritten only when it changed.
   - Chat: a Context button whose caption is the next turn's size ("12k ·
     6%") and whose panel lists the parts (system prompt, tools,
     messages, free space) against the model's window, with how far
     compaction is -- POST /v1/context with the body the turn would send.
     It counts again after each turn, on opening a chat and on New. A
     Jobs button opens the Background tab on this chat's jobs and counts
     the ones running.
   - An App button, on a chat that belongs to a project (linked by the
     sessions list, or a desktop-<slug> conversation), opens the App pane
     at the right of the transcript, with a splitter; a turn that links
     the chat to a project opens it where the window has room. The page
     shows in a TWebBrowser made the first time it is needed (WebView2 on
     Windows where it is installed), hidden whenever the pane is or the
     Chat tab isn't showing, since a native control draws over
     everything. It loads from the apps origin when the gateway has one;
     from the gateway itself when there is no token. A token-gated gateway
     without an apps origin can't serve the page to a browser that has no
     token, and the token never goes into an app's address, where the
     app's own code could read it, so the pane says to start the gateway
     with --apps-port instead. A program app gets Run (it asks first,
     showing the command; the route needs that consent) and Stop (it asks
     too), what it prints, and the page it serves once it is up; while it
     builds the pane looks again every 2 s. After each turn the pane loads
     the app again, as the web UI does without its live feed; Reload does
     it by hand. The notes: no app yet, building while a turn runs, no
     entry page, nothing to run, failed, stopped.
   - Parameters already sit under Params.

## Principles (the rules every tab is judged against)

1. **The content is the interface.** Chrome (toolbars, headers, borders,
   captions) must be quieter than the data it frames. One accent color, used
   only for the primary action and live state — never for headers or borders
   at rest.
2. **One verb, one face.** A verb appears as the same icon everywhere
   (trash = remove, plus = create/attach, arrows = undo/redo). No verb
   appears as text in one tab and an icon in another.
3. **Buttons carry hints, always.** Icon-only is allowed exactly because
   hover explains it.
4. **No boxes around boxes.** A scroll area inside a bordered panel inside a
   bordered tab reads as scaffolding. Borders mark *interactive* or
   *elevated* surfaces only (inputs, popovers, user bubble, composer).
5. **State controls look like state, actions look like actions.** A toggle
   (`mode: build`, `Params +`) must not be styled identically to a
   destructive action (`Delete`).

## Global (affects every tab)

- ✅ Icon set halved in visual weight (8px glyphs in 34px buttons), flat
  faces — no border/gradient, hover wash + focus ring.
- ✅ Sun/moon icon for the theme toggle; `+ Session`, `Attach` → plus icon;
  attachment-clear trash appears only while attachments exist.
- ✅ Session list titles: regular weight, chrome ink.
- ✅ Light style: softened the two harsh strokes (`popupbuttonstyle`,
  `colorbuttonstyle` `$FF525252` → soft grey; combo popup `$FFACACAC`).
- ✅ Section headers de-accented: chrome ink instead of accent blue
  (accent-blue bold headers on 14 tabs was the single loudest global habit).
- ✅ Tab-body outline removed (the `UI_BG`+border chrome rect every endpoint
  tab wraps its whole body in) — same treatment the chat transcript got.
- ✅ Card-list titles (sessions, cron jobs, skills, MCP results…): regular
  weight.
- ✅ Sidebar footer: Delete Session → trash; Import / Export / Import Dir →
  tray and folder icons with hints.
- ✅ Hex viewer pager: First/Prev/Next/Last → chevrons and arrows.
- ✅ Settings: `Config` renamed `Advanced`; ZIP row labelled
  "Workspace backup".
- `Params +` / `Tools +` → disclosure chevron + label, not a button that
  looks like an action.
- `mode: build|plan` → segmented two-state control.
- Empty states: every list shows a one-line muted hint when empty (what this
  is, how to add one) instead of blank space.

## Tab by tab

**Chat** — ✅ measure + gutters, ✅ borderless assistant/scroll, ✅ muted
tool cards, ✅ auto-open newest session. Remaining: transcript-inline
generated-file cards (P2 from the parity doc); streaming status chip in the
composer instead of the status-bar text.

**Sessions sidebar** — ✅ softer titles. Remaining: relative timestamps
("2h ago" instead of ISO); footer row to icons (trash / import / export)
with hints; filter box full-width.

**Memory (Notes/Facts/Setup)** — sub-tab captions are fine; Facts list
needs the same card treatment as sessions; `Forget` → trash icon; Setup
form labels right-aligned at a fixed gutter so fields align.

**KB** — `Sources`, `Upload`, `Search`: Search is an icon already; keep
Upload as text+icon (it's the tab's primary action). Result cards: title
line + muted snippet, click-through already wired.

**Files** — `Hex`, `Download`, `Preview`, `Up`, `Go`: Up → arrow icon,
Go merges into the path edit (Enter submits, hidden button). Breadcrumb
instead of the raw path edit when not focused.

**MCP (Server/Tool/Result)** — `Save Server`, `New`, `Invoke`: fine as
text (infrequent, consequential). ✅ Result tab already renders MCP
`content[]` as typed cards (`McpRenderInvokeResult`) — the parity-doc gap
was stale.

**Cron** — `New`/`Save`/`Delete` already iconed where safe. The
detail memo's "New Cron Job ====" ASCII header → real section header.

**Skills** — `Load Catalog`, `Install Selected`, `Approve`: keep text
(consequential). Pending-approval rows need a warning tint, not plain cards.

**Workflow** — ✅ light canvas, ✅ AV fixes, ✅ Run/Pause icons. Remaining:
inspector form field alignment (labels right-aligned on a gutter); node
palette as icon chips with hints instead of combo + Add.

**Vault** — `Show`/`Hide` → eye toggle on the row, `X` → trash icon.

**Logs** — `Tail`/`Stop`/`Clear` are correct as text+icon (state verbs);
replace the O(n²) append with a ring buffer (perf, not looks).

**Stats** — ✅ idle-refresh discipline. Remaining: summary cards to a
fixed 3-up grid; token tables right-align numerics.

**Checkpoints** — `First/Last/Undo/Redo` arrows exist; group them as one
segmented cluster; detail memo → structured rows.

**Relay** — ✅ idle-refresh discipline. `Worker Token`, `Connect`,
`Disconnect`: Connect/Disconnect keep text (consequential); token row gets
the eye toggle treatment.

**Settings** — flip the frame: Gateway connection first, then Providers,
then Config (raw JSON demoted to an "Advanced" sub-tab); `Save ZIP` /
`Import ZIP` / `Onboard` get one "Workspace" section header.

## Sequencing

1. ✅ Global chrome quieting (this PR).
2. Sidebar footer icons + relative timestamps + empty states (small, visible).
3. Settings reframe + Files breadcrumb + segmented mode control.
4. Per-tab forms alignment pass (Memory setup, Workflow inspector).
5. Parity leftovers folded in where they intersect (MCP content[], file
   cards in transcript).
