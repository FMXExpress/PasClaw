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

**Thinking side-channel (SSE).** What the model thinks in each round of the
tool loop comes as comment lines of its own, before that round's tool events:

```
: pasclaw-thinking {"round":2,"first":true,"text":"..."}
```

(`TSSEStreamer.NoteThought`; `round` is the loop's round, `first` marks its
first piece. A `first` piece for a round that already has thinking starts the
round over -- a failed stream's thinking is taken back with an empty one
before a retry answers -- and `AddThinkingEvent` drops the round's entry then,
as the web UI does. One gap: when that leaves the turn with no tool events at
all, Studio's card for it stays until the next event or the turn's end.) Studio's `ExtractSseDeltas` folds the pieces of a round into one
`{"t":"thinking","round":N,"text":"..."}` entry among the turn's tool events
(`AddThinkingEvent`), shows the round's thinking on the thinking row's line as
it comes (`QueueLiveThinking`), and draws it as a **Thinking** card ahead of
the cards of the calls it led to, or after the last card for what was thought
before the answer (`RenderToolDetailBlocks`). On a reload the card comes from
the `thinking` field of the session's messages, or from what a client saved
in `tool_details`: a card record's own `thinking`, and a last record
`{"final":true,"thinking":"..."}` for the answer's (the web UI's shape; Studio
reads both and never draws that record as a tool card).

**Thinking level beside the model box.** The composer has the web UI's thinking
level button right after the model box: three bars (`efforttoolbutton`, from
`scripts/gen-studio-icons.py`) and the level in words. A click opens **As in
Settings**, **Default**, **Off**, **Low**, **Medium**, **High**; a pick is this
chat's level from the next message, sent as `"thinking"` in the request, and
**As in Settings** sends nothing. The icon is in the accent colour when the
chat has its own level and muted when it follows Settings (whose level it then
shows, read from `thinking_level` of `GET /v1/models`). It is one value
(`FChatThink`) with two views: the button and **Details › Parameters →
Thinking** change each other, and it is saved with the chat's other parameters
(`thinking` in `[chat_params.<session>]` of `pasclaw-studio.ini`). `/think`
cycles and `/think high` sets a level. With a model `GET /v1/models` marks
`"thinking": false`, the button is dimmed and a click says in the status line
that a level changes nothing with that model instead of opening the menu.
What the gateway says (the Settings level, the default model, which models
take a level) is asked again (`ThinkRefresh`) when Settings or config.json is
saved (`ThinkStaleAfter`), when the Chat tab is shown again, when setup is
closed and when the button is pressed, besides every connect; an answer that
a later question has overtaken is dropped (`ThinkAnswerApplies`).

The button takes its room from the model box, never from the rest of the bar
(`ThinkQuickFit` in `PasclawText.pas`, tested by `make test-studio-text`): icon
and word while the model box keeps 150 px, the icon alone while it keeps 64 px,
and the icon in the model box's place once the bar has dropped the box. Where
the bar has no room for the icon either, the level is still in Details ›
Parameters and `/think`.

Gaps against the web UI's Thinking blocks:

| Web UI | Studio |
|---|---|
| Each block opens and closes on its own; the toolbar state (expanded by default) sets them all; the text is rendered markdown | A Thinking card follows the thinking button (not **Tool details**), all cards at once, no per-card toggle; closed it shows the end of the thinking on its header line; its markdown is drawn as formatted text (`MarkdownReadingText`), not rich text |
| The live block streams the whole text inside the reply | The thinking row's line shows the newest of it; the card appears with the round's first piece and is filled in when the round's tool call or the answer arrives |
| Toolbar **Thinking** button cycles Hidden / Shown / Expanded (`pasclaw.thinking.v2`) | the same button after Tools (`[chat] thinking`) |
| Parameters → **Thinking**: a chat's own level (`"thinking"` in the request) | ✅ Details › Parameters → **Thinking**, and the thinking level button beside the model box (below) |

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

## HTTPS to the gateway

Studio talks to the gateway with `System.Net.HttpClient` (its own calls in
`MasterDetail.pas`) and, for the computer-use link, `PasClaw.Client.Api`,
which on a Delphi build also uses `System.Net.HttpClient`. So an `https://`
gateway works with Windows' own TLS (WinHTTP / SChannel): no OpenSSL DLLs
beside the exe, and no Indy linked into Studio or Desktop. The certificate is
checked against the system's trust store. Only FPC builds of
`PasClaw.Client.Api` use Indy (and TaurusTLS / OpenSSL for https).

## Persistence mapping (web localStorage → studio INI)

| Web (localStorage)        | Studio (INI)                  | Status |
|---------------------------|-------------------------------|--------|
| `pasclaw.gw_token.v1`     | `[gateway] token` (+ url)     | ✅ |
| `pasclaw.model.v1`        | `[chat] model`                | ✅ |
| `pasclaw.mode.v1`         | `[chat] mode`                 | ✅ |
| `pasclaw.params.v1`       | `[chat] temperature/max_tokens/system` + per-session `SaveChatParams` | ✅ |
| `pasclaw.theme.v1`        | `[ui] dark_style`             | ✅ |
| `pasclaw.tooldetails.v1` (cards on/off) | —               | ❌ add `[chat] tool_details_visible` |
| `pasclaw.thinking.v2` (Thinking hidden / shown / expanded) | `[chat] thinking` | ✅ same three states |
| `pasclaw.presets.v1` (prompt presets)   | `[prompt_presets]` (+ `[prompt_presets_parts]` for a long one), through `PasclawPresets`: load, save, rename, delete in the Details column and `/preset` | ✅ not shared: the web keeps its own in the browser, and the gateway has no preset store |
| (sidebar width — web: none)| `[sidebar] width/visible`    | studio-only, fine |
| (window size and position — web: the browser's) | `[window] width/height/left/top` | studio-only, see [Window sizes](#window-sizes) |
| (global hotkey, tray — web: none) | `[summon] hotkey/keep_in_tray` | studio-only (Windows), see below |
| `pc.autoread` (Reply audio: Read aloud) | `[voice] read_aloud` | ✅ |
| `pasclaw.sounds.v1` (Reply audio: Tones, Droid) | `[voice] sounds` (off/tones/droid; an older `r2` is read as `droid`) | ✅ (written with `read_aloud`, never both on) |
| `pasclaw.cu.control.ok` (asked once about mouse and keyboard) | `[computer] control_confirmed` | ✅ |
| (speak on this device — web: the browser's own voice) | `[voice] local_speak/local_engine/local_voice` | studio-only, see below |
| (local models — web: none) | `[local_models] models_dir/dll_dir/n_ctx/gpu_layers/threads/chat_format/serve/previous_config` | studio-only (Win64), see [local-models.md](local-models.md) |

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

## Next-prompt suggestion in the composer

When a turn answers, the empty composer shows the web UI's grey guess at the next message (`POST /v1/suggest`, off the UI thread). It is drawn as the memo's `TextPrompt` (the original prompt is put back when it goes), not an overlay label: the memo shows its prompt exactly while it is empty, which is when a guess may be on show. **Tab**, or **Right** in the empty box, takes it; typing hides it (feedback: not taken); **Up** hides it and goes on to the input history; leaving the chat or a new turn hides it. `prompt_suggestions.enabled` in the config Studio loads turns it off. The key rules are `PasClaw.Client.Suggest`, shared with the FMX desktop ([desktop](desktop.md#next-prompt-suggestions)).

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
  menu: **Off**, **Tones**, **Droid** or **Read aloud**, one at a time, the
  current one checked, with "Volume and which events sound: Settings ›
  Voice" at the foot. Its glyph names the mode (a speaker with a cross, a
  note, beeps, waves); not Off it is in the accent and, with room, labelled
  "Tones", "Droid" or "Read aloud" with a caret. Leaving Read aloud stops a
  reading; leaving Tones or Droid cancels a sound still on its way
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
  Not ported: reading a long reply piece by piece.
- **Live conversation** (Gemini Live, Settings > Voice > Live conversation) --
  as the web's: when `GET /v1/tts` says `live.available`, Voice asks
  `POST /v1/voice/live` for a short-lived token and talks to Google's Live
  API itself over a WebSocket (setup first, then 16 kHz PCM from the
  microphone; 24 kHz PCM answers played as they come). What was said and
  what was answered are the transcripts, shown in the chat as they grow
  and kept as a typed turn is (PUT `/v1/sessions/<id>`, a new chat by
  POST). Speaking over an answer stops it (the barge-in); Voice while it
  speaks drops the rest of that answer; Voice while it listens ends it.
  If it cannot start, the normal conversation is used with the web's
  notice; if Google ends it, the web's notice says so. A turn said while
  another chat is open is saved in the chat it began in: if a typed turn
  is running there, into that turn's own copy (or its view, if the chat is
  open again), and the chat is saved again when that turn ends; otherwise
  after the turns the gateway holds for it now, read again (never the
  snapshot from when the Live turn began, and never a second chat made on
  a 409). The rule is `LiveEndPlace` in `PasclawTurns`
  (`make test-studio-turns`). The framing, the
  messages and the state machine are `PasClaw.Client.VoiceLive`, the
  socket and the speaker `PasClaw.Client.VoiceLiveWire`
  (`make test-client-voice-live`, against a stand-in server). Windows
  only: `wss://` goes through WinHTTP's WebSocket client (Windows 8 and
  later), the speaker is `waveOut`. Elsewhere Voice keeps the normal
  conversation. There is no echo cancelling on `waveIn`, so while an
  answer plays a quiet block is sent as silence and only speaking up
  interrupts it.
- **Read aloud** (a Reply audio mode) -- each reply of the open chat read
  out when it finishes, what it said after its last tool line, through that
  reply's own Speak (so it shows Stop); only if that chat is still open and
  no queued message goes next; quiet during a voice conversation; a new
  message stops it.
- **Tones** and **Droid** (Reply audio modes) -- on a turn's end
  `POST /v1/sounds/classify` (`failed`, `asking`) and then
  `GET /v1/sounds/<kind>?style=...` at the setting's volume; also when the
  stream announces a question card (`: pasclaw-ask`). Never during a voice
  conversation; a stopped turn plays nothing. The question itself is drawn
  as a card (see *Question cards* in the gap matrix).
- **Settings › Voice › This device** -- *Speak on this device*: Speak, Read
  aloud and Voice read with this computer's Windows voices
  (`PasClaw.TTS.Windows`, synthesised on a background thread) and the gateway
  is not asked. Kept in Studio's ini, never in the gateway's config; off by
  default. Other local engines join `LocalVoiceEngines`/`LocalSpeak` in
  `PasClaw.Client.Voice`.

**The FMX Desktop has these too.** Voice conversation, Reply audio (Off / Tones / Droid / Read aloud), reading with this device's Windows voices, and computer use from its own PC are in each Desktop chat's voice row and its Menu, saved in `desktop.ini`. They are not a second implementation: the phases and what a press does (`TVoiceTalk`, `VoicePhaseText`), the modes and what leaving one cancels (`ReplyAudioMode`, `ReplyAudioLeaving`), what a finished turn sounds like (`VoiceTurnSound`, `VoiceSoundsEvent`, `VoiceSoundsPath`), what a conversation says back (`VoiceTalkSays`) and what happens to words just heard (`VoiceHeardNext`) are in `PasClaw.Client.Voice`, checked by `make test-client-voice`; the strip, the question and the Escape hook are `PasClaw.Client.ComputerStrip`. The Desktop does not see question cards, so its tone for "needs you" comes only from the gateway's classification of the reply. See the [Desktop's README](../desktop/README.md#whats-on-screen) and [Computer use → From the FMX Desktop](./computer-use.md#from-the-fmx-desktop).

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
| Sessions | + Session, Delete, Import Dir, Import, Export, Pin | icon (`i-plus`, `i-trash`, `i-files-folder`, `i-upload`, `i-download`, `i-pin`) |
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
| Chat composer, Background | Send to background | icon (`i-bg-send`); the words when the style has no such glyph |

Still words, on purpose: the tab bar and the Settings nav (text on the web
too); the mode button (Build/Plan/..., text on the web); setup-wizard steps (Back, Skip, Continue) and dialog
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
**Shift+Enter** is a new line), **Reply audio** and **Computer use** (the
composer's two, below), **Dictate** (the microphone: the words go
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

**Reply audio and computer use.** The composer's two buttons, icon-only,
left of Dictate: the speaker in its four shapes (off, tones, the droid
one, read aloud; in the accent when not off) and the screen (in the accent
while the agent may look, amber with mouse and keyboard, each with the
same wash behind the icon). A click opens the composer's own menu at the
bar's button -- Off / Tones / the droid style / Read aloud, and Off / See
the screen / See and use mouse and keyboard / Computer use settings… --
with the current choice marked. Nothing about them lives in the bar: the
icon, hint and colour are read from the composer's buttons as
`ReplyAudioPaint` and `CuPaint` left them (`MiniState`), and the menu is a
copy of the composer's, item for item, whose items call the window's own
`ReplyAudioPick` and `CuPick` (`MiniMenu`). So a choice in the bar is saved
where the composer saves it (`[voice] read_aloud` / `sounds`,
`[computer] use` / `control`), asks the same once-only question before
mouse and keyboard is first turned on, and shows on the composer's buttons
and in Settings › Tools & safety › This computer; a choice made there
shows in the bar within a tick. **Computer use settings…** brings the
window back on that page. On macOS and Linux the screen button is disabled
with the composer's "not supported" hint. The menu opens over its button,
or under it when the bar is docked at the top or there is no room over it
(`MiniMenuTop`); FMX keeps its width on the screen.

**When the bar is narrow.** The bar is as wide as the screen's work area
lets it be, up to 640 px (never under 300). The message box keeps 200 px,
and the buttons give way to it one at a time: reply audio first, then
computer use, then Voice, then Dictate; Send and back to Studio always
stay (`MiniBarWidth`, `MiniBarParts`). At 640 all six fit with a 354 px
box; reply audio goes under 486 px, computer use under 446, Voice under
406, Dictate under 366. What is left out is still in the window's
composer. When the width changes under a draft (the bar dragged to a
narrower screen, or back), the box is measured again at its new width
(`MiniBoxWidth`, `MiniMemoLines`), so the bar grows or shrinks to keep the
whole draft in view, and a button that comes back takes its own place
again.

**The same chat.** The bar is a view of the window's chat, not a second
client: it sends through the composer's own path (`SendAside`, what the
Ask bar uses: a slash command works, the composer's draft and attachments
are left alone), stops through `StopTurn`, and Dictate and Voice are the
composer's Mic and Voice. What it shows is read from the window a few times
a second (`MiniState`: the turns since your last message). So a message
sent from the bar is in the transcript, one sent in the window shows in
the bar, and switching back and forth keeps the conversation.

**Where it sits.** 640 px wide (less on a screen narrower than that),
bottom-centre of the screen's work area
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

**With computer use.** The bar is a window of Studio's own process, so the
agent's floor refuses a click, typing or a key in it, as for Studio's other
windows: whose a window is goes by the process that made it
([Computer use](./computer-use.md#the-hard-floors)). It is also titled
`PasClaw mini bar` (`STUDIO_MINI_BAR_TITLE` in `PasClaw.ComputerUse.Act`),
which is what refuses it where a window's process cannot be told
(`make test-computer-use` checks both). While the red "PasClaw is using this
computer" strip shows, the bar moves up out of its way (Windows), and goes
back when the strip has gone. The bar is kept out of PasClaw's own
screenshots (`CURegisterOwnWindow` in `PasClaw.Client.Overlay`:
`WDA_EXCLUDEFROMCAPTURE` on Windows 10 2004 and later, hidden for the
moment of a capture before that), as are the strip and the agent's pointer
and marks.

**The agent's pointer, marks and stops (Studio and the FMX Desktop).** One
implementation for both clients, `PasClaw.Client.Overlay` (Win32, no FMX),
owned by the strip: the agent's own click-through blue pointer gliding to
each point just before it acts, `screen_point`'s marks, the question's
preview of the exact spot a click lands, the pause on a mouse button or the
wheel of the person's (a low-level mouse hook, `LLMHF_INJECTED`), and the
corner stop (the pointer pushed into a corner of any screen and held 0.3 s
stops the turn as Esc Esc does), each shown as "Stopped (...)" on the strip,
by the pointer, in Studio's status line and in the Desktop's notice. Its
settings (`computer_use.pointer`, `takeover`, `corner_stop`, `quiet_ms`) are
in Studio's Settings from the schema and in the Desktop's **This computer**
panel (`PasClaw.Client.OverlaySettings`). The web UI has nothing to draw: it
does not offer a computer. Not yet compiled with Delphi nor run on Windows
(see
[Computer use](./computer-use.md#what-the-person-sees-the-agents-pointer-marks-and-the-stops)).

The text rules -- the reply's tool lines cut to one line, the running tool,
the status line, docking and keeping the bar on a screen, the bar's width
and which buttons give way, the side a menu opens on -- are in
`PasclawText` (`make test-studio-text`). Run under Wine (Win64 build, 1600x900,
dark and light, a stand-in model): sending, streaming, tool lines,
expand/collapse, docking at the top and back at the bottom, back to Studio,
the tray item, a restart; the reply-audio and computer-use menus docked at
the bottom, at the top and free at the right edge, each choice both ways
between the bar, the composer and Settings, the question before mouse and
keyboard; next to the computer-use strip, the bar moving up for the strip
and for the taller question, Esc Esc, and a click aimed at the bar refused;
on a 480 px wide screen, the bar at 460 px without reply audio; and, with
a build that re-reads the screens every tick (Wine does not tell FMX of a
resize), a draft in the bar while the screen went from 1600 to 480 px and
back: the bar grew to show it all, then shrank, the buttons in order. Not tried
on Windows itself, with display scaling or on more than one monitor.

Trouble with the microphone, Voice or dictation (no microphone, it would
not start, nothing was heard, the gateway could not write it down) is said
on the bar's status line, in red, for 8 s or until the next press; cut to
one line, the whole of it in the line's hint. A reply put away with the x
or Esc stays away while it streams and comes back with the next one.
Dictate and Voice are the composer's `mictoolbutton` and `voicetoolbutton`.

Still to come to the bar: the composer's reply-audio button and
computer-use switch.

## Window sizes

Studio lays itself out for the window it has, with the web UI's breakpoints
as the model (`webui.html` switches at 760 px; Studio's header and toolbars
are wider, so its numbers are a little higher). The rules are pure functions
in `studio/PasclawText.pas` ("Window sizes"), tested by `make
test-studio-text`; `MasterDetail.pas` applies them in one place
(`ApplyResponsiveLayout` and the "window sizes" section above
`PlaceLeftInOrder`). All sizes are FMX logical units, so they hold at any
display scaling.

| Client width | Class | What changes |
|---|---|---|
| 1100 and up | Wide | Everything side by side: sessions, chat, Details docked at the right. |
| 820 to 1099 | Medium | Details floats over the chat once the chat would keep less than its minimum beside it (`DetailsPlan`; it goes by the room, so with the sessions column closed it can still dock). Floating, here and in the narrower classes, it stops above the composer (`DetailsFloatH`). |
| 560 to 819 | Compact | The sessions column is a drawer over the chat (`SessionsPlan`). Opening Details closes the drawer and the other way round, so one pane is over the chat at a time. List-and-detail pages stack. |
| under 560 | Narrow | The chat's toolbar shows signs without words; Settings rows put the label above the control. |

The sessions column, while docked, is between 220 px and 34% of the window
(420 px at most); as a drawer it leaves at least 48 px of the chat showing.

Other rules, each from the room the part itself has rather than the class:

- **Header tabs** (`NavTabsShown`): the tabs that fit are shown, from the
  left; the rest are in a **More** menu after the last one. When the open
  page is one of the hidden, More carries its name and the underline, so
  the header always says where you are. More is a tab like the others: it
  takes the focus, and Enter or Space opens the menu.
  Its caret is placed from the tab's own size (`NavCaretPlace`), so it is
  in the same place idle, under the pointer, pressed and after a page is
  picked from the menu.
- **Buttons with words** (`ButtonFitW`): a button whose width is set for
  the window class (the header's Connect, Light/Dark, Show and Clear; the
  chat's Undo, Redo, Tools and Copy; Relay's worker buttons) is never
  narrower than its caption. With `[ui] icon_buttons=false`, or a style
  without the faces, the header's "Connected" keeps its whole word at 480
  px and the tabs beside it give way to More; with the signs on nothing
  changes, a sign needs no fitting.
- **Floating Details** (`DetailsFloatH`): where the column floats over the
  chat it covers the transcript's right side and the chat's toolbar, never
  the composer: it ends where the composer starts, so the message box,
  Send and Stop stay in reach, and follows the composer when that grows
  (an attachment, a queued message). The web UI's column is docked at
  these widths and its composer ends beside it; Studio's transcript does
  not narrow under its minimum, so the column gives up height instead of
  the composer giving up width. Docked, it is the tab's full height.
- **Chat toolbar** (`ChatBarFit`): Parameters and Context always show.
  As the chat column narrows the parameters' summary goes, then every
  button shows its sign alone, then Tools, Jobs, Undo and Redo, and Files
  go, in that order. The composer's own bar keeps Send (`VoiceBarFit`).
  A button gives up its words only for a sign it can show: with `[ui]
  icon_buttons=false`, or a style without the face (`IconFaceShown`), the
  two keep short words instead, "Params" and "Ctx 45%", and the rule counts
  those widths (`ChatBarShortW`).
- **List beside detail** (`SplitPlan`; Files, MCP, Memory, KB, Vault,
  config.json, Stats, Checkpoints, Skills, Relay, Cron, Background, Teams):
  side by side while the detail keeps its minimum (240 to 440 px by page),
  else the list above the detail at no more than 42% of the height. A page
  with under 420 px of height has none to stack in: there the two stay
  side by side while the detail keeps 240 px, the list at 42% of the width.
- **Toolbars** that need more than one line take a second one under the
  first when their row is too narrow (Logs' filter, Workflow's canvas
  buttons, Memory setup's buttons, Stats' and config.json's status line,
  the second model's switches). Logs' level boxes narrow and its line
  count goes (`LogsBarPlan`).
- **Settings**: under 760 px the section list is a choice box beside the
  search, above the page (`SettingsNavIsCombo`). A page under 560 px wide
  puts each label above its control (`SettingsRowsStacked`). An input with
  a width of its own never runs past its row (`FormInputW`).
- **Short windows** (under 520 px high, `ShortPlan`): each page's one-line
  introduction and the chat's turn count go, and the composer loses its
  spare line. Fixed blocks inside a pane (Skills' review list and preview,
  Relay's snippets, worker detail and log) take a share of the pane
  instead of a fixed height (`FlexBlockH`). The MCP server form and the
  Teams start form scroll instead of being cut off.
- **Minimum window**: 480 by 400 (`Constraints`).

The window's size and position are kept in the ini (`[window] width,
height, left, top`) and restored on the screen they were left on, moved
and cut down to that screen's work area (`PlaceWindow`): a monitor that is
gone, or a smaller one, never leaves the window out of reach. An ini from
before the position was kept has a size alone and opens centred. The
sessions column's width and whether it is open were already kept.

What is saved is the person's choice, not what a narrow window made of it
(`TSessionsState`, `SessionsSet`, `SessionsResized`). `[sidebar] visible`
changes only when the sessions toggle or Ctrl+B is used in a window with
room for a column. In a compact window the column is a drawer over the
chat: the toggle opens or closes it for the moment, and so do Details
opening over it and a chat being picked from it; none of those is saved,
and widening the window brings the column back as it was chosen.
`[sidebar] width` is the width the splitter was left at, never the width a
narrower window cut the column down to (`SessionsSaveW`). Details and the
parameters always start closed, and Settings' choice box follows the
window, so neither has anything to save.

Keyboard: **Ctrl+B** shows or hides the sessions column (or drawer),
**Ctrl+Shift+D** the chat's Details. A pane that closes with the keyboard
in it hands the focus to the composer; a header tab or the Settings list
that folds away hands it to More or to the choice box.

Not covered by a rule: at the minimum window, pages with two lists and two
details (Skills, Relay) show little of each.

## Gap matrix (operator's assessment, annotated)

| Area | Finding | Priority |
|------|---------|----------|
| Chat side-channel | Parser structurally correct (see contracts). Needs the live soak: long tool args crossing socket chunk boundaries, and reload-after-save alignment when system/tool turns are present (web aligns to the *flattened* user/assistant view — mirror exactly or cards shift by one). | **P1 — live test** |
| Question cards (ask before a tool runs) | **Added (2026-12-27)**. A chat turn goes with `X-PasClaw-Asks: inline`; a `: pasclaw-ask` comment in its stream becomes a card under the reply (`PasclawAskCards`, the web's `askCardHTML`): title, reason, the exact action or a workflow's steps, Allow once / Allow for this chat / Deny (Save / ... for `workflow_save`), answered with `POST /v1/permissions/<id>` off the UI thread. `: pasclaw-ask-resolved` (or the feed's `permission_resolved`) puts the outcome on the card: Allowed once, Allowed for this chat, Denied, *(answered elsewhere)*, No answer - not allowed; a turn stopped while it asks shows the question taken back. A background job's question (`permission_request` with `ask.job` on `/v1/desktop/events`) is shown above the message box and on the job's Background page with the same card, and goes once answered here or elsewhere (`jobAskAdd`/`jobAskGone`). The feed is always on while Studio is connected: PasClaw.Client.Computer's one connection, passive (`?passive=1`) with the computer off, back after a drop with a shorter wait once it had connected, and caught up with `GET /v1/permissions` on every connect (`jobAskSync`). State and parsing: `PasClaw.Client.Asks`, `make test-client-asks` and `test-client-asks-e2e`. Keys: Tab reaches the buttons and Enter/Space presses them; the web binds no keys of its own here. **Not verified:** not compiled with Delphi and not seen running for this change (build machine offline). | Done |
| Send to background | **Added**: beside Stop in the composer while the turn waits on a subagent ("Waiting on subagent X"), and in a Background-tab job's detail while the job is *in its turn*; the chat carries on with the result when the job is done (`/v1/background/detach`, then `GET /v1/background/<handle>`). The `spawn` call's side-channel event can sit undelivered: WinHTTP under Wine hands over a stream's last chunk only when the next one comes, and none comes while the subagent works. So during a turn the composer also asks `GET /v1/background` every 1.5 s for a job of this chat with `can_detach`, and that list alone decides whether the button shows. The button is an icon (`backgroundtoolbutton`, the web UI's `bg-send` glyph) with the hint "Send to background — the chat carries on and the result comes back when it is done"; a press that comes to nothing shows the gateway's reason as a plain line that clears itself. | **added** |
| Setup | The web UI's setup steps, in Studio's guide card: **Providers** (its form: provider, key, model, second model; saving brings the card back), a **profile** (in the card: the gateway's profiles from `/v1/profiles`, stock first and recommended, what the picked one sets, and config.json's own values for those cleared on request), **MCP servers** (the MCP tab and its directory), **Memory** (Memory › Setup), **Safety** (in the card: where commands run, workspace restriction, checkpoints, counters, heartbeat; each row as in effect), then **Done**, recorded for every client (`POST /v1/onboarding`, by `studio`). A step that sends you to a form leaves **Continue setup** in the header, which brings the card back at the next step. Opens by itself only when `GET /v1/onboarding` says setup was never done and no provider can be used, so setup done in the CLI, the web UI or a desktop is not offered again here; Settings › Onboard and `/onboard` open it any time. | **added** |
| Turns per chat | Was one turn for the whole app: opening another chat mid-turn showed the reply in it and renamed it to the turn's chat; typing there steered a chat with no turn. **Added** (`PasclawTurns`): a turn per chat as the web's `runs` — several at once, each streaming into its own chat on screen or off, the open chat's turn shown from its own copy, Send/Stop/steer/queue for the open chat only, a running dot in the sessions list, delete stops the turn and saves nothing. Differences: the dot does not pulse; a message queued in a chat left mid-turn goes out there with the parameters the turn was sent with; the tray's Stop and the mini bar follow the open chat. A Send waiting for its uploads belongs to the chat it was pressed in, as the web's submit does: opened elsewhere before they finish, it is not sent and the composer keeps it with the web's notice ("Not sent: another conversation was opened while the files were uploading. Press Send to send it here."); New chat empties the composer, so nothing is left to send (`TrayPendingNext` in `PasclawChatFiles`, `make test-studio-chat-files`). | **fixed** |
| Mid-turn steering | Was absent entirely (Send during streaming = abort only). **Added**: non-empty composer mid-turn → `/v1/steer`; empty → abort (Stop) as before. | **fixed in PR 1** |
| Sessions column | **Added**, as the web's chat list: an always-visible **Search chats** box (titles at once; Ctrl+K or `/` outside a text field goes to it, Esc clears, a count under it, the shortcuts put away while it filters), a **Shortcuts** block (Plugins → MCP tab, Scheduled jobs → Cron tab with the number switched on, Projects → the project picker over the chat; folds, remembered as `[sidebar] shortcuts`, folds on its own in a column under 420 px), and **Pinned** / **Recent** groups from `pinned_at`, latest pin first. A pin is set from the pin on a pinned row or on the open row, or the Pin button under the list (`PUT /v1/sessions/<id>/pin`). Search inside messages (`GET /v1/sessions/search`) is there too: after a 220 ms pause, from two characters, an **In messages** group lists the other chats with a snippet and the match count. Not carried over: the inline list of recent projects (the Projects entry opens Studio's picker instead), and pins on rows other than the open one. The mini bar is unchanged. | **fixed** |
| Attachments | **Added**, as the web's `ChatAttach`: any file by **Attach**, by dropping it on the chat or the composer, or by pasting (Ctrl+V / Shift+Insert: files copied in Explorer, a picture as `pasted-<n>.png`, a text over 1500 characters as `pasted-<n>.txt`). Text (UTF-8, no NUL in the first 8 KB, up to 256K characters) goes with the message in a fence; anything else up to 64 MB is uploaded off the UI thread to `POST /v1/uploads?session=<chat or "chat">&name=<name>` with the bearer token and named by its workspace path, as the web writes it. Chips show `Uploading N%`, lines and size, or the error in the warning colour, with remove (which cancels its upload). Send waits for uploads and goes by itself when they finish; a failed chip holds it until removed. Rules in `studio/PasclawChatFiles.pas` (`make test-studio-chat-files`, with an e2e of the upload route as Studio calls it). Like the web, no image parts go to the model: a picture is a file in the workspace. The paste of files from Explorer is Windows-only. | **fixed** |
| Projects / New app | **Added**, as the web chat's sheets, over the conversation under its toolbar: **New app** (App pane head; Name up to 80, "What should it do?") makes the project (`POST /v1/projects {title, description}`), opens `desktop-<slug>` with the App pane and sends the idea as the first message; **Projects** (App pane head, and the sessions column's Projects entry) lists `GET /v1/projects` (title, idea, app kind or "no app") and a row opens that project's conversation (`GET /v1/sessions/<id>?if_absent=empty`) and its app. A turn in a `desktop-<slug>` chat goes in the web's `rcProjectTurn` shape: the last question only, `session_context`, the project system text, `session_title` "Desktop: <p>", and `session_rewind` for a Retry or Edit (`studio/PasclawProjects.pas`). Not carried over: the web's empty-chat New app / Projects buttons. | **fixed** |
| App runtime errors | **Already worked, no Studio change**: the web chat forwards its iframe's errors because a framed app cannot post them; Studio shows the app in its own browser control, where the app SDK is standalone and posts to `/v1/apps/<p>/errors` itself, and the gateway adds them to the `desktop-<p>` chat's next turn. Not exercised in Studio here; the SDK path is covered by `make test-app-errors-e2e`. | **no gap** |
| Session import/export | Absent. **Added**: Import/Export buttons in the sessions sidebar → the gateway endpoints above. | **fixed in PR 1** |
| Chat markdown | Blocks (headings, lists, quotes, tables, rules, code) were already drawn. **Added** the web's inline rules for replies (`studio/PasclawInline.pas`, the web's `inline()` passes in its order): `[text](url)`, `<url>` and bare URLs are links (http, https, mailto; anything else stays text), drawn in the accent, underlined, a hand and the address on hover, opened in the default browser; `[n](url)` is a citation numbered by first use and the reply ends with **Sources**; `**bold**`, `*italic*`, `` `code` `` and `~~strike~~` are styled (strike is Studio's: the web leaves `~~` as typed); `![alt](url)` shows under its paragraph by the web's rule (data:, a URL the turn's tools returned, the gateway's host, an allowed host) or waits behind **Show** / **Always from host** (`[images] hosts` in the INI). Each paragraph keeps the label's height estimate, so the virtual transcript measures as before. Tool and thinking cards open and shut one at a time from their header (the toolbar toggles reset them). Not carried over: inline styling inside table cells and quotes (still plain text), and a picture drawn inside its line (it is drawn under the paragraph). | **added** |
| Generated-file affordances | Stale row. The web chat has no per-turn cards for files the agent wrote: it lists them under the chat toolbar's **Files** button (`chatFiles()`: `write_file`, `append_file`, `edit_file`, `apply_patch` arguments, else the ⏺ lines), and Studio's Files menu does the same with Preview, Save, Hex and Folder. The web's transcript cards are for files the *person attached* (`ChatAttach.renderCards`: icon, name, type and size, a thumbnail, View or Download); Studio shows those as one `[attached] name` line, which is the remaining gap. | P2 (attachment cards) |
| Workflow editor | **Present / fixed.** The web's derived INPUT/OUTPUT boxes with dashed wires, the loop editor (`max`/`until`/feedback lines, the web's own text format), the reserved IO gutter with free-slot placement, and a drop on the OUTPUT box declaring an output were already in Studio. Added: **Import...** (file or clipboard, staged for approval; Rename/Replace on a taken id), **Export...** (`.pasclaw-workflow.json`, `.py`, `.dpr`), **Make app** (html, python, fpc, delphi), Ctrl+S. Fixed: a save kept losing inputs' type/`required`, outputs' type and steps' `await`, invented a `prompt` input, and wrote unmoved box places to `ui`; it now sends the web editor's body (`studio/PasclawWorkflowEdit.pas`, `make test-studio-workflow`). Still different: Studio draws the dashed IO wires from the graph's roots and leaves, the web from the templates; a drag onto one OUTPUT field (rewriting that output's template) is not in Studio, which names the new output after the step; the run results do not list the declared outputs. | P3 |
| Updates | **Added**, as the web Settings' update banner: Settings › Workspace › **Updates** checks `GET /v1/update`, **Update now** asks the web's question and posts `POST /v1/update`, **Restart now** posts `POST /v1/update/restart` (202) and waits for `/v1/health` before reloading. Asked once when the page is first shown; says something then only when a release is out. | **added** |
| Relay/WebLLM | Web runs a WebLLM worker in-tab with a relay-scoped token (never the main token). FMX equivalent = LocalPal-backed worker; the **scoped-token rule must carry over** (worker gets `/v1/relay/*` only). | P2 |
| Local models | Studio-only (Win64): a GGUF model run in-process by llama.cpp (the user's own copy of release b11985, checked at load) and served to the gateway as a relay worker with the relay-scoped token, from the **Local models** tab. The web UI's counterpart is its in-tab WebLLM worker. Text chat only; no streaming, no tools. See [local-models.md](local-models.md). | Done |
| MCP tab | Add/edit/remove, enable, directory, live state as before. **Added:** the Tool page's form from the schema (`PasclawMcpForm`: nested objects, lists with Add/Remove, enums with "not set", `oneOf`/`anyOf` as a shape picker or folded when one branch or all constants, `$ref`, `allOf`, required, defaults, descriptions, checks before Invoke) with Raw JSON kept in step; results a `content[]` block a card (text, JSON, image, resource, link with Open, isError marked, Copy); OAuth sign-in (Sign in, the paste-the-address fallback, signed in / needs sign-in / expired); Refresh calls `/v1/mcp/apply` when `live_apply`; per-server tool list and tool search. Gateway limits, not Studio's: `/v1/mcp/rpc` hands an MCP server's answer on as its text blocks only (pictures, resources, links and `isError` do not come through), and exposes only read-only tools unless the gateway runs with `--mcp-allow-write`. | **fixed** |
| Files/KB/Memory | Memory: a hit or note opens on selection (the web's row click), and Enter opens it too. KB: the web's hits open nothing; Studio's show the chunk and **Open file** goes to it in the Files tab, and now Enter or a double click on a hit does that as well. Files: neither client has a search. | Done |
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

## Settings parity

Studio's Settings shows every config.json setting the web UI's Settings
shows. Both draw from the same table: `SET_SECTIONS` in
`src/pkg/gateway/webui.html`.

### How it works

- **The table.** `scripts/gen-studio-settings.py` reads `SET_SECTIONS` and
  writes it as Pascal constants to
  `src/pkg/component/PasClaw.Client.SettingsSchema.inc`. That covers sections,
  groups and fields, and for each field its config path, control, label,
  description, default, limits, unit and choices. The unit
  `PasClaw.Client.SettingsSchema` has no UI. It holds the table and the logic
  around it:
  - reading a value from config.json by dotted path, or the default when the
    file leaves it out;
  - turning an editor's text back into JSON, and refusing a number out of
    range or broken JSON with the reason;
  - merging only the changed keys into config.json as it is now (`TSsEdits`);
  - the line a save answers with;
  - the search.

  `make test-client-settings-schema` tests it under Free Pascal.
- **The renderer.** In `studio/MasterDetail.pas`, `SsBuildPage` builds a
  Settings page from the table. Each web section names the Studio page it
  lands on (`SECTION_PAGE` in the script). Each group becomes a card, with one
  row per field:

  | Field type | Control |
  |---|---|
  | bool | a switch |
  | num | an edit with its unit; the default is the prompt |
  | select | a drop-down |
  | provider, channel | a drop-down of config.json's own providers or channels |
  | model | an editable drop-down of the gateway's models |
  | secret | a masked edit |
  | text, path, url | an edit |
  | list | a memo, one item per line |
  | json, headers | a JSON memo, checked before save |

  The web's description wraps under each control. A value the field cannot
  take is named in red under it, and Save refuses it.
- **Saving.** Changes on every page go into one set. **Save** on any page
  reads `GET /v1/config?source=file` again and writes only the changed keys
  into it. A key no row shows goes back as it came, and a masked key goes back
  as its mask, which the gateway restores. It then sends the file with one
  `PUT /v1/config`. The note under Save comes from the answer's `applied_now`
  and `after_restart`, for example: "Saved. Applied now: Volume. After the
  gateway restarts: Port." **Revert** puts every changed row back.
  The editors stay live while a save is on its way. The save sends a
  snapshot of the changes (`TSsEdits.Snapshot`), and its answer settles only
  what it sent (`TSsEdits.Settle`). A change made in the meantime stays,
  shown over the file's value, as not saved yet. A save that fails keeps
  every change, and its reason comes first under Save (`SsBarText`).
- **Search.** The **Search settings** box over the page list works like the
  web's. A row stays when every word typed is in its label, its description,
  its key, its group or its section. Pages with no match leave the list, and
  the others show how many matches they have. A setting held by one of Studio's own cards
  (the Voice page's engines, the Providers page's models) keeps that card in
  view. Each covered field names its card (`Card`, from the script's
  `SPECIAL` table), and Studio registers the card under that key
  (`SsRegisterCard`). `SsCardsForQuery` is tested, and the lint fails when a
  card key is not registered.

### Pages

| Studio page | Its own cards (kept) | Drawn from the schema |
|---|---|---|
| Gateway | the connection (URL and token), the hotkey and tray (both Studio's own) | Gateway & security |
| Providers | Main model, Second model | the rest of Models & providers |
| Agent | (none) | Agent |
| Voice | Reading aloud, This device, Dictation, Try the voice | the rest of Voice: Gemini speech model, live conversation, Replicate address, reply sounds, Gemini transcription |
| Tools & safety | This computer (Studio's ini); the code language keeps its note on what Automatic is on the gateway's machine | Tools & sandbox |
| Memory & knowledge | (none) | Memory & knowledge |
| MCP servers | (none) | MCP servers |
| Channels | (none) | Channels |
| Scheduling | (none) | Scheduling |
| Diagnostics | (none) | Diagnostics |
| Workspace | Workspaces, Backups, Check this install, Workspace transfer, Setup | Backup & transfer's backup settings |
| Advanced | (none) | Advanced |
| config.json | the raw editor (was named Advanced) | (none) |

### What opens elsewhere

| Field | Button | Why |
|---|---|---|
| `crons` | Open Cron | The Cron tab adds, runs and removes jobs |
| `mcp_servers` | Open MCP | The MCP tab adds, signs in to and removes servers |
| `skills` | Open Skills | The Skills tab installs and removes them |

Nothing opens the browser any more (the generator refuses a `web:` target).
Four rows that did are Studio's own list editors now
(`studio/PasclawSettingsLists.pas`, their checks in
`PasClaw.Client.SettingsLists`, `make test-client-settings-schema`). Each one
is a row of its page and is saved with the page's other changes through
`TSsEdits`:

| Field | Studio editor | What it does, as the web's control does |
|---|---|---|
| `fallbacks` | one row per step: a provider from config.json's providers and a model picker; Add a fallback, Remove | writes `fallbacks` and `fallback_models` together. An empty chain is not written when the file had none, and `fallback_models` is written only when a model is set or the file already had it. "Choose a provider for every fallback." |
| `subagents` | a card per subagent: Name, Model, Description, System prompt, Tools (one per line), Iteration cap (0 is the default, 4) | a new or renamed one needs a name no other has ("Give the subagent a name.", "Another subagent is already called ..."). Keys the editor has no field for are kept |
| `channels` | a card per channel: Name, Kind (Discord, Slack, Teams, generic webhook, LINE, WhatsApp), Target (write-only) | the same name checks. A saved target shows as an empty box that keeps it, and goes back masked so the gateway restores it. A renamed channel cannot keep a masked target: the gateway matches it by name, so the editor asks for it again |
| `$sounds` | a button per sound: yes, no, done, error, needs you, warning, background | plays `GET /v1/sounds/<kind>` in Studio, in the style and at the volume the page shows now (saved or not), with Droid's sample sentence. It plays even when Reply audio is off |

### The drift guard

`make lint-studio-settings` is part of `make test`. It runs
`python3 scripts/gen-studio-settings.py --check`, which fails in any of these
cases:

- the `.inc` is not what the script makes from `webui.html` now, because a
  web field was added or changed and has not reached Studio;
- a web field has a type the renderer does not know, and has no entry in
  `SPECIAL` (covered by a Studio card), `EDITOR` (one of Studio's list
  editors) or `LINK` (a button to another Studio tab);
- a `LINK` sends Studio to the web UI (a `web:` target);
- an `EDITOR` entry's evidence string (`TSsListEditor`, `SoundsPreview`) is
  gone from `studio/MasterDetail.pas`;
- a `SPECIAL` or `LINK` entry names a path the web table no longer has;
- a `SPECIAL` entry's evidence string (for example `FVoTtsEngine` or
  `'replicate_via'`) is gone from `studio/MasterDetail.pas`. That means the
  card that covered the field was removed, and the field would disappear from
  Studio without anyone noticing.

The fix is usually `python3 scripts/gen-studio-settings.py`, then commit the
`.inc`. `--table` prints the table below.

### The table

When this table was first made, Studio's Settings had a control for 45 of the web's 195
fields. Now the web has 201, and Studio has a control for all of them.

| Web section | Web fields | In Studio before | In Studio now | Studio page | Drawn from the schema | Covered by a Studio card | Studio list editor | Button to another tab |
|---|---:|---:|---:|---|---:|---:|---:|---:|
| Models & providers | 30 | 7 | 30 | Providers | 23 | 6 | 1 | 0 |
| Agent | 30 | 1 | 30 | Agent | 29 | 0 | 1 | 0 |
| Voice | 33 | 21 | 33 | Voice | 11 | 21 | 1 | 0 |
| Tools & sandbox | 47 | 11 | 47 | Tools & safety | 46 | 0 | 0 | 1 |
| Memory & knowledge | 7 | 0 | 7 | Memory & knowledge | 7 | 0 | 0 | 0 |
| MCP servers | 5 | 0 | 5 | MCP servers | 4 | 0 | 0 | 1 |
| Gateway & security | 7 | 0 | 7 | Gateway | 7 | 0 | 0 | 0 |
| Channels | 2 | 0 | 2 | Channels | 1 | 0 | 1 | 0 |
| Scheduling | 12 | 0 | 12 | Scheduling | 11 | 0 | 0 | 1 |
| Diagnostics | 11 | 1 | 11 | Diagnostics | 10 | 1 | 0 | 0 |
| Workspaces | 1 | 1 | 1 | Workspace | 0 | 1 | 0 | 0 |
| Backup & transfer | 8 | 3 | 8 | Workspace | 5 | 3 | 0 | 0 |
| Advanced | 8 | 0 | 8 | Advanced | 8 | 0 | 0 | 0 |
| **All** | **201** | **45** | **201** | | **162** | **32** | **4** | **3** |

| Section | Group | Key | How Studio shows it |
|---|---|---|---|
| Models & providers | Default model | `default_provider` | card: Providers > Main model |
| Models & providers | Default model | `default_model` | card: Providers > Main model |
| Models & providers | Providers | `providers` | card: Providers > Main model and Second model |
| Models & providers | Fallbacks | `fallbacks` | Studio editor: fallbacks |
| Models & providers | Model tiers | `fast_model` | schema (model) |
| Models & providers | Model tiers | `plan_model` | schema (model) |
| Models & providers | Model tiers | `background_model` | schema (model) |
| Models & providers | Model tiers | `context_window` | schema (num) |
| Models & providers | Auto-router | `auto_router.enabled` | card: Providers > Second model (Route easy turns to it) |
| Models & providers | Auto-router | `auto_router.easy_provider` | card: Providers > Second model (Route easy turns to it) |
| Models & providers | Auto-router | `auto_router.easy_model` | card: Providers > Second model (Route easy turns to it) |
| Models & providers | Auto-router | `auto_router.easy_max_tokens` | schema (num) |
| Models & providers | Advisor | `advisor.model` | schema (model) |
| Models & providers | Advisor | `advisor.provider` | schema (provider) |
| Models & providers | Advisor | `advisor.max_calls_per_turn` | schema (num) |
| Models & providers | Advisor | `advisor.max_context_chars` | schema (num) |
| Models & providers | Thinking | `thinking` | schema (select) |
| Models & providers | Retries | `provider_retry_attempts` | schema (num) |
| Models & providers | Retries | `provider_retry_backoff_ms` | schema (num) |
| Models & providers | Retries | `provider_retry_max_wait_ms` | schema (num) |
| Models & providers | Prompt cache | `prompt_cache.enabled` | schema (bool) |
| Models & providers | Prompt cache | `prompt_cache.ttl` | schema (select) |
| Models & providers | Prompt cache | `prompt_cache.warm` | schema (bool) |
| Models & providers | Provider-side tools | `anthropic_server_tools.web_search` | schema (bool) |
| Models & providers | Provider-side tools | `anthropic_server_tools.web_search_max_uses` | schema (num) |
| Models & providers | Provider-side tools | `anthropic_server_tools.web_fetch` | schema (bool) |
| Models & providers | Provider-side tools | `anthropic_server_tools.web_fetch_max_uses` | schema (num) |
| Models & providers | Provider-side tools | `openai_server_tools.web_search` | schema (bool) |
| Models & providers | Provider-side tools | `gemini_server_tools.google_search` | schema (bool) |
| Models & providers | Provider-side tools | `relay_wait_timeout_ms` | schema (num) |
| Agent | Subagents | `subagents_enabled` | schema (bool) |
| Agent | Subagents | `subagents` | Studio editor: subagents |
| Agent | Subagents | `background_jobs_max` | schema (num) |
| Agent | Context | `compaction.enabled` | schema (bool) |
| Agent | Context | `compaction.threshold_tokens` | schema (num) |
| Agent | Context | `compaction.retain_budget_tokens` | schema (num) |
| Agent | Context | `compaction.recent_turns` | schema (num) |
| Agent | Context | `compaction.summary_budget` | schema (num) |
| Agent | Context | `prune.enabled` | schema (bool) |
| Agent | Context | `prune.threshold_tokens` | schema (num) |
| Agent | Context | `prune.protect_tail_tokens` | schema (num) |
| Agent | Context | `prune.min_candidate_tokens` | schema (num) |
| Agent | Context | `prune.preview_chars` | schema (num) |
| Agent | Context | `prune.min_iterations` | schema (num) |
| Agent | Context | `tool_output_cap` | schema (num) |
| Agent | Context | `condense_reversible` | schema (bool) |
| Agent | Instructions | `instructions` | schema (list) |
| Agent | Instructions | `orient_task_aware` | schema (bool) |
| Agent | Instructions | `hashline_enabled` | schema (bool) |
| Agent | Instructions | `promptware_enabled` | schema (bool) |
| Agent | Instructions | `render_markdown` | schema (bool) |
| Agent | Step limit | `max_iterations` | schema (num) |
| Agent | Step limit | `max_iterations_wrapup` | schema (bool) |
| Agent | Verification | `verification.scenarios` | schema (path) |
| Agent | Verification | `verification.max_rounds` | schema (num) |
| Agent | Teams and decisions | `teams.claim_lease_minutes` | schema (num) |
| Agent | Teams and decisions | `decisions.channel` | schema (channel) |
| Agent | Teams and decisions | `decisions.answer_from` | schema (list) |
| Agent | Checkpoints | `checkpoints_enabled` | schema (bool) |
| Agent | Checkpoints | `checkpoints_keep_last` | schema (num) |
| Voice | Set up | `$voice` | card: Voice (this page is the voice setup) |
| Voice | Reading aloud | `tts.engine` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.replicate_model` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.gemini_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.gemini_model` | schema (text) |
| Voice | Reading aloud | `tts.live` | schema (select) |
| Voice | Reading aloud | `tts.live_model` | schema (text) |
| Voice | Reading aloud | `tts.openai_base_url` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.openai_api_key` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.openai_model` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.openai_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.sherpa_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.wyoming` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.wyoming_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.darian_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.windows_voice` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.replicate_via` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.replicate_base_url` | schema (url) |
| Voice | Reading aloud | `tts.replicate_api_key` | card: Voice > Reading aloud |
| Voice | Reading aloud | `tts.voice` | card: Voice > Reading aloud |
| Voice | Reply sounds | `$sounds` | Studio editor: sounds |
| Voice | Reply sounds | `sounds.style` | schema (select) |
| Voice | Reply sounds | `sounds.volume` | schema (num) |
| Voice | Reply sounds | `sounds.on_reply` | schema (bool) |
| Voice | Reply sounds | `sounds.on_ask` | schema (bool) |
| Voice | Reply sounds | `sounds.on_failed` | schema (bool) |
| Voice | Reply sounds | `sounds.on_background` | schema (bool) |
| Voice | Dictation | `stt.engine` | card: Voice > Dictation |
| Voice | Dictation | `stt.gemini_model` | schema (text) |
| Voice | Dictation | `stt.sherpa_model` | card: Voice > Dictation |
| Voice | Dictation | `stt.wyoming` | card: Voice > Dictation |
| Voice | Dictation | `stt.model` | card: Voice > Dictation |
| Voice | Dictation | `stt.language` | card: Voice > Dictation |
| Tools & sandbox | Sandbox | `sandbox.restrict_to_workspace` | schema (bool) |
| Tools & sandbox | Sandbox | `sandbox.workspace` | schema (path) |
| Tools & sandbox | Sandbox | `sandbox.allow_read_outside_workspace` | schema (bool) |
| Tools & sandbox | Sandbox | `sandbox.allow_read_paths` | schema (list) |
| Tools & sandbox | Sandbox | `sandbox.allow_write_paths` | schema (list) |
| Tools & sandbox | Sandbox | `sandbox.shell_deny_enabled` | schema (bool) |
| Tools & sandbox | Sandbox | `sandbox.custom_shell_deny` | schema (list) |
| Tools & sandbox | Sandbox | `sandbox.block_private_networks` | schema (bool) |
| Tools & sandbox | Shell | `shell_backend` | schema (select) |
| Tools & sandbox | Shell | `execute_code.default_lang` | schema (select) |
| Tools & sandbox | Shell | `shell_timeout_sec` | schema (num) |
| Tools & sandbox | Shell | `shell_backend_docker.image` | schema (text) |
| Tools & sandbox | Shell | `shell_backend_docker.network` | schema (select) |
| Tools & sandbox | Shell | `shell_backend_docker.user` | schema (text) |
| Tools & sandbox | Shell | `shell_backend_docker.privileged` | schema (bool) |
| Tools & sandbox | Permissions | `permissions_ask_before` | schema (select) |
| Tools & sandbox | Permissions | `permissions` | schema (json) |
| Tools & sandbox | Permissions | `permissions_ask_timeout_sec` | schema (num) |
| Tools & sandbox | Computer use | `computer_use.enabled` | schema (bool) |
| Tools & sandbox | Computer use | `computer_use.control` | schema (bool) |
| Tools & sandbox | Computer use | `computer_use.takeover` | schema (bool) |
| Tools & sandbox | Computer use | `computer_use.quiet_ms` | schema (num) |
| Tools & sandbox | Computer use | `computer_use.takeover_px` | schema (num) |
| Tools & sandbox | Computer use | `computer_use.max_image_edge` | schema (num) |
| Tools & sandbox | Computer use | `computer_use.keep_images` | schema (num) |
| Tools & sandbox | Computer use | `computer_use.attach_images` | schema (bool) |
| Tools & sandbox | Computer use | `computer_use.pointer` | schema (bool) |
| Tools & sandbox | Computer use | `computer_use.corner_stop` | schema (bool) |
| Tools & sandbox | Web | `web_fetch_enabled` | schema (bool) |
| Tools & sandbox | Web | `web_search.provider` | schema (select) |
| Tools & sandbox | Web | `web_search.api_key` | schema (secret) |
| Tools & sandbox | Web | `web_search.base_url` | schema (url) |
| Tools & sandbox | Web | `web_search.max_results` | schema (num) |
| Tools & sandbox | Optional tools | `vault_tools_enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `cron_tool_enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `desktop_tools_enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `agent_tools_enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `builtin_progressive_disclosure` | schema (bool) |
| Tools & sandbox | Optional tools | `workflows_enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `workflows_auto_approve` | schema (bool) |
| Tools & sandbox | Optional tools | `worktree.enabled` | schema (bool) |
| Tools & sandbox | Optional tools | `worktree.directory` | schema (path) |
| Tools & sandbox | Skills | `skills` | button: tab:Skills |
| Tools & sandbox | Skills | `self_improving_skills.distiller.enabled` | schema (bool) |
| Tools & sandbox | Skills | `self_improving_skills.distiller.min_tool_calls` | schema (num) |
| Tools & sandbox | Skills | `self_improving_skills.distiller.model` | schema (model) |
| Tools & sandbox | Skills | `self_improving_skills.self_manage` | schema (bool) |
| Tools & sandbox | Skills | `self_improving_skills.progressive_disclosure` | schema (bool) |
| Tools & sandbox | Skills | `self_improving_skills.auto_approve` | schema (bool) |
| Tools & sandbox | Skills | `self_improving_skills.guard_deny` | schema (list) |
| Memory & knowledge | Search | `vector_search_enabled` | schema (bool) |
| Memory & knowledge | Search | `rerank_search_enabled` | schema (bool) |
| Memory & knowledge | Search | `rerank_backend` | schema (select) |
| Memory & knowledge | Search | `rerank_model` | schema (text) |
| Memory & knowledge | Facts and memory files | `memory_distill_enabled` | schema (bool) |
| Memory & knowledge | Facts and memory files | `memory_facts_budget` | schema (num) |
| Memory & knowledge | Facts and memory files | `memory_core_budget_bytes` | schema (num) |
| MCP servers | Servers | `mcp_servers` | button: tab:MCP |
| MCP servers | Tool exposure | `mcp_codemode_default` | schema (bool) |
| MCP servers | Tool exposure | `mcp_progressive_disclosure` | schema (bool) |
| MCP servers | Tool exposure | `mcp_compact_results` | schema (bool) |
| MCP servers | Tool exposure | `mcp_oauth_client_metadata_url` | schema (url) |
| Gateway & security | Listening | `gateway.bind_addr` | schema (text) |
| Gateway & security | Listening | `gateway.port` | schema (num) |
| Gateway & security | Listening | `gateway.log_level` | schema (select) |
| Gateway & security | Access | `gateway.token` | schema (secret) |
| Gateway & security | Access | `gateway.allowed_hosts` | schema (list) |
| Gateway & security | Access | `gateway.mcp_ask_agent` | schema (bool) |
| Gateway & security | Access | `cli.attach` | schema (select) |
| Channels | Outbound channels | `channels` | Studio editor: channels |
| Channels | Inbound | `allow_senders` | schema (list) |
| Scheduling | Cron jobs | `crons` | button: tab:Cron |
| Scheduling | Heartbeat | `heartbeat.enabled` | schema (bool) |
| Scheduling | Heartbeat | `heartbeat.interval_mins` | schema (num) |
| Scheduling | Heartbeat | `heartbeat.content_path` | schema (path) |
| Scheduling | Heartbeat | `heartbeat.channel` | schema (channel) |
| Scheduling | Maintenance pass | `maintenance.auto` | schema (bool) |
| Scheduling | Maintenance pass | `maintenance.at` | schema (text) |
| Scheduling | Maintenance pass | `maintenance.keep_superseded_days` | schema (num) |
| Scheduling | Maintenance pass | `maintenance.unused_skill_days` | schema (num) |
| Scheduling | Maintenance pass | `maintenance.review` | schema (bool) |
| Scheduling | Maintenance pass | `maintenance.backup` | schema (bool) |
| Scheduling | Old chats | `sessions.cleanup_days` | schema (num) |
| Diagnostics | Check this install | `$doctor` | card: Workspace > Check this install |
| Diagnostics | Usage | `stats_collection_enabled` | schema (bool) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.enabled` | schema (bool) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.endpoint` | schema (url) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.protocol` | schema (select) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.serviceName` | schema (text) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.sampleRate` | schema (num) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.traces` | schema (bool) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.metrics` | schema (bool) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.logs` | schema (bool) |
| Diagnostics | OpenTelemetry | `diagnostics.otel.headers` | schema (headers) |
| Workspaces | Workspaces | `$workspaces` | card: Workspace > Workspaces |
| Backup & transfer | Back up and restore | `$backups` | card: Workspace > Backups |
| Backup & transfer | Workspace transfer | `$export` | card: Workspace > Workspace transfer (Save ZIP) |
| Backup & transfer | Workspace transfer | `$import` | card: Workspace > Workspace transfer (Import ZIP) |
| Backup & transfer | Backups | `backup.dir` | schema (path) |
| Backup & transfer | Backups | `backup.keep_daily` | schema (num) |
| Backup & transfer | Backups | `backup.keep_weekly` | schema (num) |
| Backup & transfer | Backups | `backup.keep_monthly` | schema (num) |
| Backup & transfer | Backups | `backup.include_secrets` | schema (bool) |
| Advanced | Profile | `profile` | schema (text) |
| Advanced | Stream reliability | `stream_reliability.empty_retry_attempts` | schema (num) |
| Advanced | Stream reliability | `stream_reliability.empty_retry_backoff_ms` | schema (num) |
| Advanced | Stream reliability | `stream_reliability.stream_idle_timeout_ms` | schema (num) |
| Advanced | Stream reliability | `stream_reliability.tool_call_repair_enabled` | schema (bool) |
| Advanced | Edited as JSON | `auto_router.weights` | schema (json) |
| Advanced | Edited as JSON | `decision_models` | schema (json) |
| Advanced | Edited as JSON | `database` | schema (json) |
