# PasClaw Studio (FMX) ↔ Web UI parity

Code-level evaluation of `studio/MasterDetail.pas` against `src/pkg/gateway/webui.html`,
with the exact gateway contracts the client must honor. Updated as parity work lands.

## Verified contracts (ground truth from the gateway source)

**Tool side-channel (SSE).** During `/v1/chat/completions` streaming the gateway
emits SSE *comment* lines:

```
: pasclaw-tool {"kind":"call","name":"<tool>","args":<argsJSON>}
: pasclaw-tool {"kind":"result","name":"<tool>","result":"...","error":"..."}
```

(`TSSEStreamer.NoteToolCall/NoteToolResult` → `WriteComment('pasclaw-tool ' + …)`).
Studio's `StreamChat` parser handles this correctly, including comment-only
events (`data:`-less blocks) and CRLF normalization — the structure is right;
what remains is the live soak test.

**tool_details persistence.** `PUT /v1/sessions/<id>` accepts a top-level
`tool_details` (bare JSON array, index-aligned to the flattened user/assistant
turn sequence); `GET` returns it. Studio writes it (`AddPair('tool_details', …)`)
and reads it on load — shape matches the store (`Session.Store` treats it as an
opaque blob).

**Steering.** `POST /v1/steer` body `{"text":"…"}` + `X-PasClaw-Session` header
(or `"session"` field). Queued server-side; folded into the running turn at the
next loop iteration as `[user steering]: …`. Bearer-gated.

**Import/export.** `POST /v1/sessions/import` (body = raw export file; server
auto-detects ChatGPT / Claude Code / Pi / OpenClaw / PasClaw; returns
`{imported, ids}`); `GET /v1/sessions/<id>/export[?format=md]` returns a
download. OpenCode is CLI-only (directory import).

## Endpoint coverage diff (grep-verified)

Studio already calls every `/v1/*` route the web UI does **except**, before this
pass: `/v1/steer`, `/v1/sessions/import`, `/v1/sessions/<id>/export`.
All three are added by the first parity PR (see below).

## Persistence mapping (web localStorage → studio INI)

| Web (localStorage)        | Studio (INI)                  | Status |
|---------------------------|-------------------------------|--------|
| `pasclaw.gw_token.v1`     | `[gateway] token` (+ url)     | ✅ |
| `pasclaw.model.v1`        | `[chat] model`                | ✅ |
| `pasclaw.mode.v1`         | `[chat] mode`                 | ✅ |
| `pasclaw.params.v1`       | `[chat] temperature/max_tokens/system` + per-session `SaveChatParams` | ✅ |
| `pasclaw.theme.v1`        | `[ui] dark_style`             | ✅ |
| `pasclaw.tooldetails.v1` (cards on/off) | —               | ❌ add `[chat] tool_details_visible` |
| `pasclaw.presets.v1` (prompt presets)   | `LoadPromptPresets` exists — verify save side | ⚠️ |
| (sidebar width — web: none)| `[sidebar] width/visible`    | studio-only, fine |
| (global hotkey, tray — web: none) | `[summon] hotkey/keep_in_tray` | studio-only (Windows), see below |
| `pc.autoread` (Reply audio: Read aloud) | `[voice] read_aloud` | ✅ |
| `pasclaw.sounds.v1` (Reply audio: Tones, R2) | `[voice] sounds` (off/tones/r2) | ✅ (written with `read_aloud`, never both on) |
| `pasclaw.cu.control.ok` (asked once about mouse and keyboard) | `[computer] control_confirmed` | ✅ |
| (speak on this device — web: the browser's own voice) | `[voice] local_speak/local_engine/local_voice` | studio-only, see below |

## Global hotkey and tray icon (Studio-only, Windows)

Studio shares the desktop's `PasClaw.Client.Summon` (see
[Desktop → The hotkey and the tray](desktop.md#the-hotkey-and-the-tray-firemonkey-client)).
**Ctrl+Alt+Space** in any app opens a one-line **Ask PasClaw** bar; Enter
sends the text as a message in the current chat, through the composer's own
Send (`SendClick`: slash commands work, and while a turn runs it steers
it), and Studio comes to the front on the Chat tab. Whatever was in the
composer, text and attached files, is put back after the send. The tray
icon's menu: **Show PasClaw** (also a left click), **Ask...**, **Stop** (what
the composer's Stop does: `FChatAbort`), **Start at login** (the
`PasClaw Studio` value under `HKCU\...\CurrentVersion\Run`) and **Quit**.

Settings → Gateway has a **Hotkey and tray** group: the chord (`off` turns
it off) with **Apply**, **Keep running in the tray when closed** (off by
default, so closing still quits) and **Start at login**, plus a line saying
whether the chord is registered. The chord and the close setting are saved
in `pasclaw-studio.ini`:

```ini
[summon]
hotkey=Ctrl+Alt+Space
keep_in_tray=0
```

A chord another app holds is said once in the status pill a moment after
start. On macOS and Linux the group is disabled and says "not supported on
this platform yet". Exercised under Wine, not on Windows; see the
2026-12-18 changelog entry.

## Voice in the composer

The message box's bar is the web UI's, in its order: **Build**, **Attach**,
**Reply audio** on the left; then **Computer use**, the model, **Dictate**,
**Voice** and **Send** on the right. Attach, Reply audio, Computer use,
Dictate and Voice are icons from the style books (below), named by their
hints; what they are doing shows in their colour. Send is the web's arrow
and word.

The bar is fitted to its own width (`ApplyComposerBarWidths`, which asks
`VoiceBarFit` in `PasClaw.Client.Voice`; `make test-client-voice` sweeps every
width from 0 to 1200 and checks the order things give way in). The icon
buttons never shrink. What gives way, in turn, as on the web: the model box
narrows (to 64 px), Reply audio drops its label, the gaps tighten and its
caret goes, Send and Build show their sign alone (an arrow, the mode's
initial), and the model box is left out. Only if even that does not fit are
Computer use, Reply audio and Attach left out; nothing is ever under or past
Send. Built with Delphi and run under Wine (not Windows); see the
changelog for what that covered.

- **Reply audio** -- one button for how a finished reply is heard, from its
  menu: **Off**, **Tones**, **R2** or **Read aloud**, one at a time, the
  current one checked, with "Volume and which events sound: Settings ›
  Voice" at the foot. Its glyph names the mode (a speaker with a cross, a
  note, beeps, waves); not Off it is in the accent and, with room, labelled
  "Tones", "R2" or "Read aloud" with a caret. Leaving Read aloud stops a
  reading; leaving Tones or R2 cancels a sound still on its way
  (`SoundsCancel`). Kept in `[voice] read_aloud` and `[voice] sounds`,
  always written agreeing; an older ini with both on reads as Read aloud.
- **Computer use** -- beside the model box: **Off**, **See the screen**, **See
  and use mouse and keyboard**, **Computer use settings…** (Settings › Tools
  & safety). It is *This computer* (below, and
  [Computer use](./computer-use.md#from-studio-on-your-own-computer)): the
  same `[computer] use/control`, applied the same way, and the Settings
  switches follow it both ways; the `screen_*` tools come and go with it.
  In the accent while looking, amber with mouse and keyboard; the first
  time mouse and keyboard is picked it asks, naming the risk. Greyed out on
  macOS and Linux. (The web UI's button switches the gateway's own
  `computer_use`; Studio's switches the computer Studio runs on.)
- **Dictate** -- a microphone: red while it records, amber while it is
  written down.
- **Voice** -- the hands-free conversation (web: `voiceOn/voiceOff/voiceToggle`).
  The microphone stays open; a pause of 900 ms after at least 250 ms of speech
  ends a message (the web's `VOICE_END_MS`/`VOICE_MIN_MS`, a minute at most);
  it is written down by `POST /v1/stt` and sent; the reply's last words are
  read aloud; then it listens again. Pressed while it reads: stops reading and
  listens. Pressed otherwise: ends. The phases show in the button's colour
  (listening and speaking in the accent, hearing you in green, writing it
  down and thinking in amber) and its hint says them in words. Failures are said in the
  composer's status ("The reply was not read aloud: ...", "Voice conversation
  ended: ...", the chat changed while writing it down). The ear, the WAV and
  `lastSaid` are `PasClaw.Client.Voice` (`make test-client-voice`). FMX's
  `TAudioCaptureDevice` only records to a file, so the conversation reads
  Windows' `waveIn` device itself (Windows only; dictation keeps FMX's
  capture). `PASCLAW_STUDIO_VOICE_WAV=<file.wav>` plays a WAV as the
  microphone, looped with 4 s between, for testing without one.
  Not ported: the Gemini Live mode, and reading a long reply piece by piece.
- **Read aloud** (a Reply audio mode) -- each reply of the open chat read
  out when it finishes, what it said after its last tool line, through that
  reply's own Speak (so it shows Stop); only if that chat is still open and
  no queued message goes next; quiet during a voice conversation; a new
  message stops it.
- **Tones** and **R2** (Reply audio modes) -- on a turn's end
  `POST /v1/sounds/classify` (`failed`, `asking`) and then
  `GET /v1/sounds/<kind>?style=...` at the setting's volume; also when the
  stream announces a question card (`: pasclaw-ask`). Never during a voice
  conversation; a stopped turn plays nothing. Studio draws no question cards
  itself yet, so the cue is the only sign of one.
- **Settings › Voice › This device** -- *Speak on this device*: Speak, Read
  aloud and Voice read with this computer's Windows voices
  (`PasClaw.TTS.Windows`, synthesised on a background thread) and the gateway
  is not asked. Kept in Studio's ini, never in the gateway's config; off by
  default. Other local engines join `LocalVoiceEngines`/`LocalSpeak` in
  `PasClaw.Client.Voice`.

### Icons from the style books

Studio's icons are `TButton.StyleLookup`s into the bundled
`PasclawDark.style` / `PasclawLight.style`, generated by
`scripts/gen-studio-icons.py` (`make lint-studio` checks the books are up to
date). Every glyph is read from the web UI's own `<symbol id="i-...">` set in
`webui.html` -- its path, rect and circle elements, outlined at the web's
1.5 stroke in its 16-unit box -- so a web icon changed fails `--check` until
the script runs again. A glyph is drawn in the whole 16 px box, not stretched
to its own extent, so icons keep the web's proportions to one another. The
generator joins each glyph's pieces into one outline (their union) before
writing it: a canvas that fills even-odd (GDI+, Studio under Wine) no longer
punches holes where a stem meets a frame or two strokes cross. The few
Studio draws itself (the solid speaker cone, the mini bar's glyph) use the
web's grid and stroke.

Two kinds of face:

- **Icon only** (`<name>toolbutton`): flat, a hover wash, a press wash, a
  focus ring, and a `tintwash` the code colours for a state (`SetIconTint`).
  Every one has a Hint, which is also its accessible name
  (`PasclawAccessibility*` reads `Hint` first).
- **Icon and label** (`<name>iconbutton`): the theme's own `buttonstyle`
  (face, border, hover, press and focus glow) with the glyph before the
  caption, the two centred together and the glyph in the caption's ink.
  Buttons laid out by their own width grow to hold both (`FitIconLabel`).

The names Embarcadero's platform table defines keep their names (a platform
style resolves them too); the rest exist only in Pasclaw's books
(`PASCLAW_ONLY_LOOKUPS`, and every `*iconbutton`), so with another style a
button keeps its caption instead of going blank.

Where they are, following the web's choices:

| Where | Button | Face (web icon) |
|---|---|---|
| Header | sessions drawer | icon (`i-sidebar`) |
| Header | Light / Dark | icon (`i-sun` / `i-moon`) |
| Header | Mini bar | icon (Studio's, the web's grid) |
| Sessions | Search, + Session, Delete, Import Dir, Import, Export | icon (`i-search`, `i-plus`, `i-trash`, `i-files-folder`, `i-upload`, `i-download`) |
| Chat header | Tool cards expand / collapse | icon (`i-wf-expand`, turned in) |
| Chat header | Undo, Redo | icon (`i-undo`, `i-redo`) |
| Chat header | Files, Jobs, Context, Params | icon + label (`i-file`, `i-list`, `i-context`, `i-sliders`) |
| Composer | Attach, Reply audio, Computer use, Dictate, Voice | icon (as before) |
| Composer | Send / Stop | icon + label (`i-chat-send` / `i-stop`); short of room the sign alone |
| Reply | Copy, Speak | icon (`i-copy`, `i-ra-read`; the stop square while it reads) |
| Attachment chip | remove | icon (`i-x`) |
| Panels | Refresh, Search, Copy, Delete/Remove/Clear, Edit, Preview, Up, Stop, pager | icon (`i-refresh`, `i-search`, `i-copy`, `i-trash`, `i-mcp-edit`, `i-eye`, `i-files-up`, `i-stop`, `i-back`) |
| Panels | New, Add, Add Node, Add Item, Remember, Start a team, New workspace | icon + label (`i-plus`) |
| Panels | Run, Run setup | icon + label (`i-play`) |
| Panels | Upload, Import ZIP; Download, Install, Install selected, Save ZIP | icon + label (`i-upload`; `i-download`) |
| Logs | Pause / Resume, Latest | icon + label (`i-lg-pause` / `i-play`, `i-chat-down`) |
| Workflow | Fit | icon + label (`i-wf-fit`) |
| MCP, Workflow | Refresh Tools, Refresh Inputs | icon + label (`i-refresh`) |
| Skills, Workflow | Approve, Reject | icon + label (`i-check`, `i-x`) |
| Setup wizard | Close | icon (`i-x`) |

Still words, on purpose: the tab bar and the Settings nav (text on the web
too); the mode button (Build/Plan/..., text on the web); Send to background
(a sentence); setup-wizard steps (Back, Skip, Continue) and dialog
OK/Cancel/Connect; Save, Apply, Test, Connect, Restore, Load, Load catalog,
Save provider (verbs with no glyph the web uses); toggles whose word is the
state (Show/Hide, Reveal, Hex, Source, Formatted, Tail, Park).

## The mini bar (Studio-only)

Studio made small: a floating bar over the screen for when the big window
is in the way -- above all while the agent is using this computer
(Settings › Tools & safety › This computer, [computer use](computer-use.md#from-studio-on-your-own-computer)).
`studio/PasclawMini.pas`.

**Getting there and back.** The header's **Mini bar** button (a screen with
a bar in it, left of the status pill), **Ctrl+Shift+M** in the window, or
**Mini bar** in the tray icon's menu (under Show PasClaw) hides the window
and shows the bar. The bar's **back to Studio** button (the expand arrows),
Ctrl+Shift+M in the bar, the tray's Mini bar or Show PasClaw (or a left
click on the icon), or Alt+F4 on the bar bring the window back. The global
hotkey's Ask bar keeps working in mini mode, and its answer shows in the
mini bar instead of bringing the window up.

**What it has**, left to right: the grip (drag the bar by it), the message
box (one line, growing to four as you type; **Enter** sends,
**Shift+Enter** is a new line), **Dictate** (the microphone: the words go
into the bar's box), **Voice** (the hands-free conversation), **Send** --
**Stop** while a turn runs (Enter with text in the box steers the running
turn, as the composer's Send does) -- and **back to Studio**. Above it a
status line: connected or disconnected (the dot), thinking, running
*tool*, replying, listening, voice. Above that the **latest reply**,
streaming as it comes: a line per tool call (`> read_file(path=a.txt)`, the
summary a tool card's header shows), then the text. Compact (about five
lines, with a scroll), or expanded to 320 px with the arrow in its corner;
the x puts it away until the next reply; it is gone while there is no
reply. Esc shrinks it, then puts it away.

**The same chat.** The bar is a view of the window's chat, not a second
client: it sends through the composer's own path (`SendAside`, what the
Ask bar uses: a slash command works, the composer's draft and attachments
are left alone), stops through `StopTurn`, and Dictate and Voice are the
composer's Mic and Voice. What it shows is read from the window a few times
a second (`MiniState`: the turns since your last message). So a message
sent from the bar is in the transcript, one sent in the window shows in
the bar, and switching back and forth keeps the conversation.

**Where it sits.** 640 px wide, bottom-centre of the screen's work area
the first time. Dragged within 28 px of the top or bottom edge it docks
there (10 px in); docked at the top, the reply opens below the bar instead
of above it. Borderless, always on top, rounded, with a shadow in the
theme's colours (dark and light follow the window's theme). Its place,
edge and whether the reply is expanded are kept in `pasclaw-studio.ini`
and put back next time on a screen that is there (off every screen, it
comes back on the main one):

```ini
[mini]
x=480
y=814
edge=bottom
expanded=0
```

**With computer use.** The bar's window is titled `PasClaw mini bar`
(`STUDIO_MINI_BAR_TITLE` in `PasClaw.ComputerUse.Act`), so the agent's floor
refuses a click, typing or a key in it, as for Studio's other windows
(`make test-computer-use` checks it). While the red "PasClaw is using this
computer" strip shows, the bar moves up out of its way (Windows), and goes
back when the strip has gone.

The text rules -- the reply's tool lines cut to one line, the running tool,
the status line, docking and keeping the bar on a screen -- are in
`PasclawText` (`make test-studio-text`). Run under Wine (Win64 build, 1600x900,
dark and light, a stand-in model): sending, streaming, tool lines,
expand/collapse, docking at the top and back at the bottom, back to Studio,
the tray item, a restart. Not tried on Windows itself, with display scaling,
on more than one monitor, or next to the computer-use strip.

Trouble with the microphone, Voice or dictation (no microphone, it would
not start, nothing was heard, the gateway could not write it down) is said
on the bar's status line, in red, for 8 s or until the next press; cut to
one line, the whole of it in the line's hint. A reply put away with the x
or Esc stays away while it streams and comes back with the next one.
Dictate and Voice are the composer's `mictoolbutton` and `voicetoolbutton`.

Still to come to the bar: the composer's reply-audio button and
computer-use switch.

## Gap matrix (operator's assessment, annotated)

| Area | Finding | Priority |
|------|---------|----------|
| Chat side-channel | Parser structurally correct (see contracts). Needs the live soak: long tool args crossing socket chunk boundaries, and reload-after-save alignment when system/tool turns are present (web aligns to the *flattened* user/assistant view — mirror exactly or cards shift by one). | **P1 — live test** |
| Send to background | **Added**: beside Stop in the composer while the turn waits on a subagent ("Waiting on subagent X"), and in a Background-tab job's detail while the job is *in its turn*; the chat carries on with the result when the job is done (`/v1/background/detach`, then `GET /v1/background/<handle>`). The `spawn` call's side-channel event can sit undelivered: WinHTTP under Wine hands over a stream's last chunk only when the next one comes, and none comes while the subagent works. So during a turn the composer also asks `GET /v1/background` every 1.5 s for a job of this chat with `can_detach`. | **added** |
| Setup | The web UI's setup steps, in Studio's guide card: **Providers** (its form: provider, key, model, second model; saving brings the card back), a **profile** (in the card: the gateway's profiles from `/v1/profiles`, stock first and recommended, what the picked one sets, and config.json's own values for those cleared on request), **MCP servers** (the MCP tab and its directory), **Memory** (Memory › Setup), **Safety** (in the card: where commands run, workspace restriction, checkpoints, counters, heartbeat; each row as in effect), then **Done**, recorded for every client (`POST /v1/onboarding`, by `studio`). A step that sends you to a form leaves **Continue setup** in the header, which brings the card back at the next step. Opens by itself only when `GET /v1/onboarding` says setup was never done and no provider can be used, so setup done in the CLI, the web UI or a desktop is not offered again here; Settings › Onboard and `/onboard` open it any time. | **added** |
| Mid-turn steering | Was absent entirely (Send during streaming = abort only). **Added**: non-empty composer mid-turn → `/v1/steer`; empty → abort (Stop) as before. | **fixed in PR 1** |
| Session import/export | Absent. **Added**: Import/Export buttons in the sessions sidebar → the gateway endpoints above. | **fixed in PR 1** |
| Chat markdown | Web renders tables/links/nested lists/inline+block code (`PasClaw.Markdown` renderer server-side + webui CSS). FMX rendering simpler. Needs an FMX markdown pass — biggest visual gap in chat. | P1 |
| Generated-file affordances | Web chat inlines produced-file cards w/ download; FMX has Files-tab discovery but not transcript-integrated cards. | P2 |
| Workflow editor | FMX has graph editing/inspectors/run. Web extras to port: derived INPUT/OUTPUT boxes with dashed wires, drag-node-output→output-field template authoring, loop editor (`max`/`until`/feedback), reserved IO gutter so nodes can't spawn under boxes. | P2 |
| Relay/WebLLM | Web runs a WebLLM worker in-tab with a relay-scoped token (never the main token). FMX equivalent = LocalPal-backed worker; the **scoped-token rule must carry over** (worker gets `/v1/relay/*` only). | P2 |
| MCP tab | CRUD + invoke exist; gaps are nested-schema form handling and result presentation. Web renders results as MCP `content[]` text blocks — mirror that. | P3 |
| Files/KB/Memory | Panels exist; wire click-throughs (memory/kb hit → file preview) like web's result cards. | P3 |
| Cron/Stats/Checkpoints/Logs | Native versions exist; polish + consistent auto-refresh cadence (web refreshes stats on tab focus + 30s). | P3 |
| Visual QA | Full tab-by-tab pass on PasclawDark.style + PasclawLight.style after IDE save/reload. | P3 |

## Button icons

`ApplyButtonIcon` maps a button's caption to its face (icon only, or icon and
label) and always gives it a hint; `SetIconButton` / `SetIconLabel` do the
same for buttons whose glyph follows their state. The table and the rules
are under [Icons from the style books](#icons-from-the-style-books).

A **custom style book replaces the platform style outright**: it does not
inherit from it, so a lookup the book does not define falls back to that
book's own `buttonstyle`, not to the platform glyph. PasclawDark/PasclawLight
therefore define every lookup Studio uses themselves. Run
`python3 scripts/gen-studio-icons.py` after editing either style file or the
web's icons, or `--check` to verify they are current.

`StyleLookupExists` is the backstop: it refuses to blank a caption for a
lookup the active book does not define, so a style without icon resources
degrades to plain text instead of blank buttons.

## Live parity test script (run against a real gateway)

1. sessions: create → chat → reload → delete (verify tool cards survive reload)
2. stream a multi-tool turn; confirm `: pasclaw-tool` cards render live and args
   > 8 KB don't tear across chunks
3. mid-turn: type + Send → gateway log shows `steer queued`; reply reflects it
4. Send with empty composer mid-turn → abort still works
5. import a ChatGPT `conversations.json` and a Claude Code `.jsonl`; verify
   list refresh + transcripts; export a session and re-import it
6. skills install/remove, MCP invoke, workflow create/run/save/load
7. relay connect; light/dark switch; restart app → all INI settings restored
