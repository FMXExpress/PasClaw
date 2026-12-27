# Computer use: the agent and your real screen

`ui_tree`, `ui_click` and `ui_type` ([Desktop](./desktop.md#the-agent-and-your-screen-firemonkey-client)) only reach PasClaw's own desktop windows. The tools on this page reach the **real screen, mouse and keyboard** of the machine PasClaw runs on: the agent takes a screenshot, looks at it, and clicks, types and presses keys in whatever application is there.

This is a first version. It is **off by default**, and you should read [the risks](#the-risks-plainly) before turning it on.

Source: `src/pkg/tools/PasClaw.Tools.ComputerUse.pas` (the tools: which computer, the switch, coordinates, results), `src/pkg/tools/PasClaw.ComputerUse.Act.pas` (the hard floors, the pause on takeover, the question and the action -- run in the gateway for its own screen and in Studio for Studio's), `src/pkg/platform/PasClaw.Platform.Screen.pas` (the screen itself, per platform), `src/pkg/providers/PasClaw.Providers.ToolImage.pas` (the screenshot as an image for the model); for a client's computer, `src/pkg/projects/PasClaw.Desktop.Computer.pas` (the round trip), `src/pkg/component/PasClaw.Client.Computer.pas` (the client side) and `studio/PasclawComputer.pas` (Studio's strip, question and Esc Esc).

## Turning it on

From a client, with no file to edit:

- **Web UI:** the monitor button in the message box, beside the model picker: **Off**, **See the screen**, or **See and use mouse and keyboard** (asked once in each browser before the first time), and **Computer use settings…**. It sets the same two switches as Settings › Tools & sandbox › Computer use (**See the screen** and **Use the mouse and keyboard**), applied at once; the button is tinted while looking, amber while it may use the mouse and keyboard.
- **Studio:** Settings › Tools & safety: the same two switches.

Both apply as soon as you save: the `screen_*` tools are added to, or taken out of, what the model is offered, with no restart.

Or in `config.json`:

```json
"computer_use": {
  "enabled": true,
  "control": false
}
```

| Key | Default | What it does |
| --- | --- | --- |
| `enabled` | `false` | Off, none of the `screen_*` tools is registered: the model is not offered them at all. On by itself, it is **read-only**: `screen_capture`, `screen_windows` (the list), `screen_read` and `screen_wait`. |
| `control` | `false` | With `enabled`, adds the tools that act: `screen_do`, `screen_move`, `screen_click`, `screen_scroll`, `screen_type`, `screen_key`, and bringing a window to the front. Without `enabled` it does nothing. |
| `takeover` | `true` | The pause when you move the mouse or press a key while the agent works (see [the pause](#what-stands-between-the-model-and-your-machine)). `false`: the agent goes on whatever you do; Esc Esc and the corner still stop it. |
| `quiet_ms` | `1500` | After you move the pointer, how long it must stay still before the agent acts again (0 to 60000). It was 3000. |
| `takeover_px` | `16` | How far the pointer has to be from where the agent left it before that counts as you taking over (0 to 200 pixels). A mouse on a desk trembles by a pixel or two; `0` or `1` makes any movement count. See [the pause](#what-stands-between-the-model-and-your-machine). |
| `max_image_edge` | `1568` | A screenshot whose longer side is over this many pixels is scaled down to it. `0` never scales. |
| `keep_images` | `2` | How many of a conversation's most recent screenshots are sent with each request (1 to 8). An older one is replaced by a line of text. See [screenshots in the conversation](#screenshots-in-the-conversation). |
| `attach_images` | `true` | Send the screenshot to the model as an image. Set `false` for a model that cannot take images: the result then only says where the file is and how large it is. |
| `pointer` | `true` | On a computer that Studio or the FMX Desktop offers: draw the agent's own blue pointer, gliding to each place just before it acts there (see [what the person sees](#what-the-person-sees-the-agents-pointer-marks-and-the-stops)). |
| `corner_stop` | `true` | On a computer that Studio or the FMX Desktop offers: pushing the pointer into a corner of any screen and holding it there a moment stops the agent, as Esc Esc does. |

These three, and `quiet_ms` and `takeover_px`, travel with each request to Studio or the Desktop, so a change applies from the agent's next action. Studio's Settings (Computer use) and the web UI's show them; the FMX Desktop's **This computer** panel has the three switches.

The tools are registered when `pasclaw gateway`, `pasclaw serve` or `pasclaw tui` starts. A change saved through the gateway's settings (`PUT /v1/config`, which both clients use) adds or removes them at once. A change made by editing the file by hand needs a restart to turn them **on**. Turning either **off** always takes effect at once: every call reads the setting again and is refused.

The one-shot `pasclaw agent` command and PasClaw's own MCP server do not offer these tools.

## From Studio on your own computer

PasClaw often runs on another machine -- a server, a box in a cupboard -- while you sit at your own PC with Studio. The settings above are about the **gateway's** screen. To have the agent work **the computer Studio runs on** instead, turn it on in Studio:

**Settings › Tools & safety › This computer:**

- **Let PasClaw use this computer** -- the agent may take screenshots of this screen and list its windows.
- **And its mouse and keyboard (not just look)** -- it may also move the pointer, click, scroll, type and press keys.

These are saved in Studio's own settings file (`pasclaw-studio.ini`, section `[computer]`), not in the gateway's `config.json`: they are about this PC, and each Studio decides for itself. They apply at once. The note under them says whether the gateway has taken the offer.

The same switch is in the message box: the **monitor button** beside the model picker opens **Off**, **See the screen**, **See and use mouse and keyboard** and **Computer use settings…**. It sets exactly these two (the Settings switches follow it, and it follows them), is in the accent while the agent can look and amber while it can use the mouse and keyboard, and asks once, naming the risk, the first time mouse and keyboard is picked (`[computer] control_confirmed`).

What happens:

- While this Studio is connected and the switch is on, the model is offered the `screen_*` tools **described as this computer's** (by its name), at the level you chose -- even when the gateway's own `computer_use.enabled` is off. When it disconnects or you turn the switch off, they go away again (unless the gateway's own computer use is on, in which case they are the gateway's again).
- **A client's computer is preferred** over the gateway's own screen: if you turned it on in Studio, you meant that computer. When several clients offer theirs (Studios, or Studio and [the FMX Desktop](#from-the-fmx-desktop) on one machine), the one that offered most recently wins. Every tool result on a client's computer says which one (`On "KIMS-PC", the computer whose PasClaw Studio or Desktop offers it.`).
- Each request travels over the gateway's desktop event feed to Studio, which does it and sends the result back ([on the wire](./gateway.md#a-clients-computer-computer_request)). A screenshot is taken and scaled (to the gateway's `computer_use.max_image_edge`) in Studio, sent back as a PNG, saved in the gateway's `screen-captures/` and handed to the model exactly like one of the gateway's own; coordinates work the same way.

What protects you, and where it runs:

| Check | Gateway | Studio |
| --- | --- | --- |
| The chords that close or quit (`alt+f4`, `ctrl+w`...) | refused before anything is sent | refused again |
| Typing that the call itself says goes into a password field (`into`), control characters, over 2000 characters | refused before anything is sent | refused again |
| A focused password box, a window titled like a sign-in prompt, a locked screen | -- | refused (only Studio can see them) |
| PasClaw's own windows: **Studio itself**, its mini bar, its strip (by the process they belong to); a PasClaw web page in a browser (by its title) | -- | refused (on this screen) |
| Look only: anything that acts | refused before anything is sent | refused again |
| The pause when you move the mouse (`quiet_ms` and `takeover_px` from the gateway's config) | -- | on this computer, where your hand is |
| The question | -- | asked **on this screen**, of you |

**The question.** Before each screenshot and each action, Studio shows a strip at the bottom of the screen: what the agent wants to do and where ("PasClaw wants to click the left button at (412, 300) on this computer."), with **Allow once**, **Allow for this chat** and **Deny**. Nobody answering within 120 s is a no. Once answered, the question is off the screen before the screenshot is taken, so the model never sees the buttons. A batch (`screen_do`, or an action with `window` or `capture_after`) is **one** question: the strip grows to list every step ("PasClaw wants to do these 4 steps, one after another: 1) bring window 197966 "RAD Studio" to the front; 2) press ctrl+f9; ..."), and your answer is for the whole list. "Allow for this chat" is per tool, as before: allowing `screen_do` once for the chat allows its later batches. The strip does not take the keyboard, so the window being typed into keeps it, and the agent cannot click it (it is a window of Studio's own process). A permissions rule on the gateway still applies first: a `deny` for `screen_*` refuses every call, and an `ask` rule (or the ask-before level `always`) asks the gateway's own question as well.

**The strip.** While the agent works this computer, and for 15 s after, a red-bordered strip reads *PasClaw is using this computer -- move the mouse to pause, Esc Esc or a screen corner to stop*.

### What the person sees: the agent's pointer, marks and the stops

Shared by Studio and the FMX Desktop: the Windows code is `src/pkg/component/PasClaw.Client.Overlay.pas` (no FMX), owned by the strip (`PasClaw.Client.ComputerStrip`); its rules are `src/pkg/tools/PasClaw.ComputerUse.Overlay.pas`, tested under Free Pascal.

- **The agent's pointer.** A blue arrow of its own, separate from yours: a layered, click-through, always-on-top tool window that never takes the focus (`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`, `HTTRANSPARENT`, `MA_NOACTIVATE`). Just before a click, a move or a scroll it glides to the point -- 90 ms plus a little per distance, never over 260 ms, eased out -- and the action waits for it; with Windows' animations off (`SPI_GETCLIENTAREAANIMATION`) it jumps. It is light blue and pulses gently while the agent is thinking (a turn is on, no action), grey while it is paused because you took over, red when stopped, and hidden when the agent is not working this computer. `pointer: false` turns it off.
- **Marks** (`screen_point`): a box, a circle, an arrow or a label in the same blue, on a click-through layer over every screen. They go after their seconds, at the agent's next action, or with `clear`.
- **The question's preview.** While the strip asks about a click, a move or a scroll, the agent's pointer goes to that exact spot and an amber ring and crosshair mark it, labelled ("Click", "Right-click", "Scroll down 3", "Step 2: Double-click" for a batch). It goes when the question is answered, before anything is done, so the click is never on the mark.
- **Out of the screenshots.** The pointer, the marks, the strip and Studio's mini bar are left out of PasClaw's own screenshots: on Windows 10 2004 (build 19041) and later by `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`; before that (where that flag would show them black) they are hidden for the moment of a capture and shown again. Other programs' screenshots and screen sharing are affected the same way on 2004 and later: those windows do not appear there either.
- **The pause, sooner.** `quiet_ms` is 1500 by default. Studio and the Desktop also watch the mouse with a low-level mouse hook while the strip shows: a button or the wheel of yours (an event without `LLMHF_INJECTED`) counts like a key, so a click of yours pauses the agent even if the pointer barely moved. Why the hook's flags and not `GetLastInputInfo`: `GetLastInputInfo` is also updated by the agent's own `SendInput`, so telling your input from the agent's would mean racing timestamps; the hook says it per event. Your mouse *movement* is still judged by the deadzone (`takeover_px`), so a trembling mouse does not pause it. `takeover: false` turns the pause off.
- **Corner stop.** Pushing the pointer into a corner of any screen -- a corner where it cannot go further (no other monitor beyond either edge) -- and holding it there 0.3 s stops the turn exactly as Esc Esc does. Only the pointer where **you** put it counts: the hook must have seen a movement of yours (not injected) ending there, so the agent moving the pointer into a corner stops nothing. `corner_stop: false` turns it off. Without the mouse hook (it could not be installed) there is no corner stop; Esc Esc remains.
- **Stopped.** A stop (Esc Esc or the corner) shows *Stopped (Esc pressed twice)* / *Stopped (the pointer was pushed into a corner of the screen)* on the strip, a red "Stopped" tag by the agent's pointer for 2.5 s, and the same in Studio's status line and the Desktop's notice.

**Esc twice to stop.** Pressing **Escape twice within a second** while the strip shows stops the turn that is using the computer: a question that is up is answered no, every further request of that turn is refused ("the person at this computer pressed Esc twice to stop the agent"), and if that turn is Studio's own chat it is stopped as **Stop** would. A batch that is running stops before its next step, and a `screen_wait` ends at once. The next turn may use the computer again.

**Turning it off, or closing Studio, while the agent works.** Switching "this computer" off, or down to look only, or closing Studio, ends whatever is running at its next look -- before a batch's next step, and within a twentieth of a second of a wait: an approved batch does not go on pressing keys on a computer that is no longer offered, and Studio does not wait out a minute-long `screen_wait` to close. (Text already being typed by the step in progress is finished: at most 2000 characters.) Escape keys the agent sends itself are not taken for yours. Studio watches for Escape with a low-level keyboard hook only while the strip shows, so a quick double tap counts. The gateway's turn itself is not cancelled from here when it came from another client: it keeps running, but gets nothing more from this computer.

**Studio out of the way.** While the agent works your screen, Studio's big window is in its way. **Ctrl+Shift+M** (or the header's Mini bar button, or the tray menu's **Mini bar**) shrinks Studio to a small always-on-top bar: the same chat, its latest reply and what the agent is doing, Send/Stop, Dictate and Voice. The agent cannot click or type in it (it is one of PasClaw's own windows), and it moves up out of the strip's way. See [the mini bar](./studio-parity.md#the-mini-bar-studio-only).

Not yet:

- **Windows only.** Studio on macOS and Linux shows the switches greyed out, with "not supported on this operating system yet".
- **An older Studio with a newer gateway.** A Studio from before `screen_do`, `window`, `capture_after`, `screen_wait` and `screen_read` goes on working with the plain tools; the new ones answer "the PasClaw Studio there is an older version" rather than act without the window they were meant for.
- **Private mode** for your own windows: only PasClaw's own windows (the overlay, the strip, the mini bar) are kept out of the screenshots; whatever else is on this screen is sent to the model provider.
- More than one display, display scaling, and the lock screen are as untested as for the gateway on Windows (see below).

## From the FMX Desktop

The FMX Desktop (`desktop/`, Windows) offers the computer it runs on in the same way, with the same code: `PasClaw.Client.Computer` does the work and `PasClaw.Client.ComputerStrip` is the strip, the question and the Escape hook (it was Studio's `PasclawComputer`, which is now a thin name for it). Everything under [From Studio on your own computer](#from-studio-on-your-own-computer) holds, with these differences in where things are:

- **The switch** is in each chat's voice row -- **This computer: Off / Look / Use** -- and under **Menu → This computer**. Both open the same small window: **Off**, **See the screen**, **See and use mouse and keyboard**, and a line saying whether the gateway took the offer. Mouse and keyboard is asked about once, naming the risk.
- **Saved** in the Desktop's own `desktop.ini`, section `[computer]` (`use`, `control`, `control_confirmed`), not in Studio's file and not in the gateway's `config.json`. The Desktop offers the computer again when it next starts and connects.
- **The Desktop's own window is never clicked or typed into**, as Studio's is not: the rule is by process, so it holds whatever the window is called. A turn sent from a Desktop chat that types "into whatever has the keyboard" is refused while the keyboard is still in the Desktop; name the `window` or click the target first.
- **Esc twice** stops the turn; when that turn is one of the Desktop's own chats -- a project's chat, the plain chat, Ask PasClaw, an agent's or a reopened conversation -- it is stopped as its **Stop** button would. Which chats stop is `ComputerStopTargets` in `PasClaw.Client.Computer`: every running chat whose session is the stopped turn's conversation, and none when the turn was another client's. The stop does not wait for the reply's next words: the chat stream asks at each tool line and a few times a second while nothing arrives, and the gateway refuses a tool call once the stream's client has gone, so a stopped turn runs no further tool.
- **A stop before the strip shows.** The strip, and its Escape hook, exist only once a turn has asked this computer for something. Pressed a moment earlier -- to head off the question that is about to come -- Esc twice used to be heard by nobody, and the question went up anyway. The Desktop now hears **Esc twice in its own window** (two presses within a second; a held key is one press) and stops the turn of the chat in front, or of the only chat with a turn running, exactly as **Stop** does; with several running and none in front it stops none and says so. Every stop of a Desktop chat (Stop, the tray's Stop, Esc twice) also tells this computer (`StopConversation` in `PasClaw.Client.Computer`): the turn already being served is stopped, and a request of that conversation's turn that arrives later is refused with the Esc-twice wording and **no question**. "Later" is not a few seconds from the key press: a stopped chat's connection is only let go when the gateway next sends something, and that is the model's reply -- possibly the very call that asks for this computer, half a minute on. So the stop holds until the chat's stream has ended and 30 seconds more (a request the gateway had already sent, on a feed that something buffers until its 15-second keep-alive), or until the Desktop sends that conversation's next turn. Each stopped conversation has its own stop, so stopping every running chat at once (the tray's Stop) leaves each of them refused, and one chat's stream ending or next turn lifts only its own (at most 64 are kept; ended ones past their time go first). Studio's **Stop** tells this computer the same way for Studio's own chat. A question on its way to the strip when a stop is handled is not drawn (`AskOpen`), and the strip counts the person's Escape even in the moment after the agent typed: its keyboard hook tells the two apart, so only the polled fallback still waits for the agent's keys to end.
- On macOS and Linux the button is greyed out and says computer use from the Desktop is Windows only.

**Studio and the Desktop on one machine, both offering.** The gateway uses **one** client's computer at a time: the one that offered **most recently** (the last to connect or to turn its switch on). Every request names that client, and only it acts and asks, so the two never both click, and you see one strip. When that program is closed or its switch is turned off, the next request goes to the other one, which is still offering. To choose, turn the switch off and on in the program you want to answer. The same holds for two machines: the most recent offer wins, and each result says whose computer it was (`On "KIMS-PC", ...`). The gateway learns that an offer is gone when its event feed closes, which it may only notice at its next write to that feed, so for some seconds after you switch off the tools can still be listed; a call made then is refused by the client ("this computer is no longer offered").

## The tools

Coordinates you see the model use are **pixels of the most recent screenshot**, `(0,0)` at its top-left corner. A scaled or cropped screenshot is converted back to screen pixels by the tool, and the result says which screen pixel was used.

**Which "screen pixels".** Everything the tools say and take in screen pixels -- the screen's size, the pointer, a window's rectangle, a region, a screenshot's extent -- is in one space: the screen **as the program with the screen sees it**. On Windows with display scaling, a program that is not DPI-aware (the `pasclaw` executable; Studio as it is built today) is given a smaller virtual screen: a 1920x1080 display at 125% is 1536x864 to it, and its screenshots are 1536x864. The one thing Windows reports in real pixels, the compositor's window bounds (used to leave a window's invisible resize border out of its rectangle), is converted into that space (`ScreenScaleRect`), and dropped in favour of `GetWindowRect` whenever the converted frame does not sit inside the window's own rectangle. So a rectangle from `screen_windows` can be clicked, captured and clipped against the screen size without a second look at the scale.

| Tool | Arguments | Result |
| --- | --- | --- |
| `screen_capture` | none for the whole screen; `window` (an id from `screen_windows`) for one window; or `x`, `y`, `width`, `height` (or a `region` object with those; screen pixels) for a region | The image, plus text: what it shows (the screen rectangle), the image's size in pixels, **how its pixels map to screen pixels** (`Mapping: image pixel (ix, iy) is screen pixel (40 + ix*520/260, 50 + iy*260/130).`), where the pointer is in the image, and the file it was saved to. |
| `screen_windows` | none; or `raise` (a window id from the list) | One line per named window: `id`, position, size, title, in screen pixels, and which one is in front. With `raise` (needs `control`), brings that window to the front **and says whether it got there**: "Brought window 197966 "RAD Studio" to the front: it has the keyboard. The foreground window is 197966 ..." or "Not done: ... did not come to the front. The foreground window is ...". |
| `screen_read` | `window` (default: the one in front), or `x`, `y` for the control at a point; `depth` (default 8), `roles` (only these kinds: `button`, `menuitem`, `statusbar`, `text`, `edit`, `listitem`, `treeitem` ...), `find` (only what contains this text), `max` (default 150, at most 400) | The window's controls as text, indented by depth, each with its rectangle in pixels of the last screenshot: `button "Compile" (300, 80 80x24) disabled`, `edit "Search" = "hello" (60, 80 200x24) focused`. Windows only (UI Automation). A password field's value is never read. |
| `screen_wait` | `window`, or a region (`x`, `y`, `width`, `height`), else the whole screen; `until`: `stable` (default: it has stopped changing for `stable_ms`, default 800), `change` (it changed at all) or `text` (the window's controls say `text`; Windows); `timeout_ms` (default 15000, at most 60000); `capture_after` | "Waited 2300 ms: window 197966 ... changed, then stopped changing (still for 800 ms)." -- or that it hit the limit. Nothing of the screen is sent to the model unless `capture_after` asks for one screenshot. |
| `screen_do` | `actions`: up to 10 steps, each `{"do": ...}`: `raise` (`window`), `key` (`keys`, `window`), `type` (`text`, `into`, `window`), `click` (`x`, `y`, `button`, `double`, `window`), `scroll`, `move`, `wait_ms` (`ms`, at most 2000), `wait_idle` (as `screen_wait`), and `capture` (`window` or a region), which may only be the last step; or `capture_after: true` for a last screenshot of the whole screen | "All 4 steps done." and a line for each step, which window is in front, and the one screenshot. It stops at the first step that is not done: "Did 2 of 4 steps, then stopped. ... 3. NOT DONE: ... Step 4 was not run. No screenshot was taken". |
| `screen_move` | `x`, `y` | "Pointer moved to screen pixel (x, y)." |
| `screen_click` | `x`, `y`, `button` (`left` / `middle` / `right`, default left), `double` (boolean); `window`, `capture_after` | "Clicked the left button at screen pixel (x, y)." and the window in front afterwards. |
| `screen_scroll` | `x`, `y`, `direction` (`up` / `down` / `left` / `right`, default down), `amount` (1 to 30 wheel notches, default 3); `window`, `capture_after` | "Scrolled down 3 notch(es) at screen pixel (x, y)." |
| `screen_type` | `text` (up to 2000 characters; a line break presses Enter), `into` (optional: what is being typed into); `window`, `capture_after` | "Typed N character(s)." and the title of the window that had the keyboard. |
| `screen_key` | `keys`: a key or chord (`enter`, `ctrl+s`, `alt+tab`, `shift+f10`), or up to eight separated by spaces (`ctrl+a ctrl+c`); `window`, `capture_after` | "Pressed ctrl+s." and the window in front afterwards. |

**`window`** on an action: that window (an id from `screen_windows`) is brought to the front first, in the same call, and the action is **not done unless it got there** ("... did not come to the front, so nothing was sent to it"). **`capture_after`**: a screenshot in the same result -- of `window` when one was named, else the whole screen -- taken only if the action was done.

### The fast way round

Every tool call is a round trip through the model, and every screenshot is uploaded and then paid for again on each later request. A build in an IDE used to take five calls and four full-screen pictures (list, raise, look, press, look). It takes one:

```json
{"actions": [
  {"do": "raise", "window": "197966"},
  {"do": "key", "keys": "ctrl+f9"},
  {"do": "wait_idle", "window": "197966", "stable_ms": 1500, "timeout_ms": 60000},
  {"do": "capture", "window": "197966"}
]}
```

- **One call, not five.** `screen_do`, or `window` / `capture_after` on a single action.
- **No screenshot just to check.** A raise says which window ended up in front; every action's result names the foreground window (id, title, rectangle).
- **Smaller pictures.** One window or a region instead of the whole screen. The result states the mapping, and coordinates stay "pixels of the last screenshot" whatever it showed.
- **No picture of nothing.** A `screen_capture` asked for in the same reply as an action that did not run (refused, failed, or you took over) is not taken; its result says "Skipped: no screenshot was taken, because the screen_key call before it in this same reply did not run (...)". A capture asked for in a later reply is taken as usual.
- **Text instead of pixels.** `screen_read` for what a menu, a status bar or a build's message list says.
- **Wait here, not there.** `screen_wait` (or a `wait_idle` step) watches the screen on the machine itself -- a small sample of it, compared a few times a second; a blinking caret is not taken for change -- instead of the model taking a screenshot every few seconds to see whether the build has finished.

Keys are `a`-`z`, `0`-`9`, `f1`-`f24` and a fixed list of names (`enter`, `tab`, `escape`, `space`, `backspace`, `delete`, `insert`, `home`, `end`, `pageup`, `pagedown`, the arrows, the punctuation keys by name, `printscreen`, `menu`). Modifiers are `ctrl`, `alt`, `shift` and `super` (also written `cmd` or `win`). Anything else is refused rather than passed on.

### Screenshots in the conversation

Screenshots are saved as PNG files in `<PasClaw home>/screen-captures/`; the newest 12 are kept. **A screenshot is sent to your model provider**, and the most recent ones (`keep_images`, default 2) are sent again with each following request of that conversation until newer ones replace them. An older screenshot's result stays in the conversation as text, with its picture replaced by one line: `[This screenshot is no longer attached: newer ones took its place. Take a new one if you need to see the screen.]` -- so the model does not take the words for a picture it can still see. Only Anthropic and OpenAI-compatible (Chat Completions) providers receive the image. With Gemini or a relay provider the model gets the text only, and cannot see the screen.

A larger `keep_images` costs each picture again on every request. A smaller one costs less, but each new screenshot changes the text of the one that drops out, so a provider's cache of the conversation so far is good only up to that message; that was already so with the fixed two.

## What stands between the model and your machine

In the order a call meets them:

1. **The switch.** `enabled` and `control`, above.
2. **The hard floors.** Below. No setting lifts them.
3. **The pause when you take over.** Before acting, the tool looks at the pointer. If it is not where the agent left it, you moved the mouse: the action is not performed, the result tells the agent you took over, and nothing is done until the pointer has been still for `quiet_ms`. "Not where the agent left it" means `takeover_px` (16) or more away, along the axis it moved furthest on: a mouse on a desk trembles, and a 1-pixel drift used to cost a whole refused call. A drift inside that still counts when a key or a mouse button of yours is seen with it (on Windows: one held down at that moment; in Studio also any key you pressed since the agent last acted, which its keyboard hook tells from the keys the agent sends), and small drifts add up, since they are measured from where the agent left the pointer. Movement the agent caused is never counted. Taking a screenshot counts as a look too, so the usual "screenshot, then act" works without a refused call once you have let go. Inside a batch the pointer is looked at before every step, and during every wait.
4. **Your say-so.** Each action, and each screenshot, asks you with the permission question PasClaw already uses for tools ([`permissions`](./commands.md#permissions)): allow once, allow for this session, or deny. The question says what will be done and where ("click the left button at (412, 300)", `type "hello"`, "press ctrl+s"). The window list is not asked about. A `permissions` rule answers in advance: `{"tool": "screen_*", "effect": "allow"}` stops the questions, `"deny"` refuses, and a deny in `policies.json` cannot be undone from the web UI. With nobody to ask (a cron job, a channel with no operator), the answer is no.

When you have just answered the question, your hand was on the mouse, so the pause in step 3 is not applied to that one action; the tool only waits for the pointer to come to rest.

Every action performed and every action refused is written to the log (`computer_use: screen_click left button x1 at screen (412, 300)`). Typed text is not logged, only its length and the window it went to.

### The hard floors

These are refused whatever `config.json`, a permissions rule, "allow for this session" or your own yes says. They are in one place in the source, marked as deliberately not configurable.

- **Chords that close or quit, or take the session away:** `alt+f4`, `ctrl+f4`, `ctrl+w`, `ctrl+q`, `cmd+q`, `cmd+w` (also as `super` / `win`), `ctrl+alt+delete`, `ctrl+alt+backspace`, `ctrl+alt+<function key>`, `super+l`. Adding modifiers does not get round it: `ctrl+shift+w` is refused too.
- **Typing into a password or sign-in prompt.** Refused when the focused window's title reads like one (password, passphrase, sudo, authentication, sign in, log in, keyring, unlock and similar), when the call itself says so in `into`, or, on Windows, when the focused control is a classic password box.
- **A locked screen.** Nothing is captured and nothing is done while the session is locked.
- **PasClaw's own windows.** The agent does not click, type or press keys in one of PasClaw's own windows. That is where its own permission questions are answered. Whose a window is goes by **the process that made it**, where the system says (Windows; X11 windows that carry `_NET_WM_PID`):
  - a window of the process running the tools (Studio's main window, its mini bar, its strip; the gateway's own), or one such a window owns: PasClaw's, whatever its title;
  - a window of another PasClaw program (its file name starts with `pasclaw`: Studio beside a gateway that works its own screen, the desktop app): PasClaw's;
  - a window of a browser or a terminal: by its title containing "PasClaw", as before -- a PasClaw page is the browser's window and `pasclaw tui` the terminal's, and the title is all that says so;
  - a window of any other program: **not** PasClaw's, whatever its title. RAD Studio with `PasclawStudio.dpr` open, or a notepad on `PasclawStudio.txt`, is worked like any other window;
  - a window whose process cannot be told: by its title, as before.

## The risks, plainly

- **The agent can do anything you can do with a mouse and keyboard.** Send mail, delete files, buy things, change settings in any application. The hard floors are a short list; everything else is allowed once you say yes.
- **The model reads the screen and can be misled by it.** A web page, a document or an email on screen can contain text written to steer the agent. Treat a session with `control` on like handing your keyboard to someone who believes what they read.
- **Screenshots leave your machine.** Whatever is visible, including other people's messages, account numbers and notifications that pop up, goes to the model provider.
- **The password check is a guess.** On Linux it only knows the focused window's title. A password box inside a browser tab whose title does not say so is **not** detected. Do not rely on it; type secrets yourself.
- **The lock check depends on the system.** On Linux it asks `loginctl` (systemd) and needs `XDG_SESSION_ID`. Where neither is there, a locked screen is not recognised.
- **It is mostly the mouse that shows you took over.** A key you press counts only together with a pointer that moved at all; typing with the mouse untouched is not noticed, and if you type while the agent types, the keystrokes mix.
- **The deadzone is a trade.** With `takeover_px` at 16, resting a hand on the mouse without moving it 16 pixels does not pause the agent. Set it to `0` to have any movement count, as it did before.
- **A batch is one yes for several things.** Read the list. The floors and the pause still apply to each step, but the question does not come again between them.
- **`screen_read` sends text.** The names and values of a window's controls go to the model provider like a screenshot would, in a form that is easier to search. A password field's value is left out; anything else in the window is not.
- **Closing things is still possible.** The floors stop the keyboard shortcuts, not a click on a window's close button or a menu's Quit.
- **A PasClaw page in a browser is known by the window's title.** A PasClaw page whose tab is not the active one, or a browser that hides page titles, is not recognised; neither is a browser whose program name is not one PasClaw knows as a browser.
- **"Allow for this session" and an `allow` rule remove the question** for every later action of that tool, not only the one you were shown.
- **Anyone who can change `config.json` can turn this on,** including through the gateway's settings API. To pin it off, put `{"tool": "screen_*", "effect": "deny"}` in `policies.json`.
- **Answering on the same screen takes the keyboard away.** If you answer each question in PasClaw's web UI on the screen being driven, the browser gets the keyboard and the agent's next `screen_type` is refused (PasClaw's own window). Use "allow for this session", or answer from another device.

Start with `enabled` only (read-only), on a machine or a user account with nothing you would mind losing, and watch. The same goes for Studio's **This computer**: start with look only.

## Platforms

| Platform | State |
| --- | --- |
| **Linux, X11** | Implemented and tested. Uses programs an X desktop usually has: `xdotool` (pointer, keys, window list, the active window, a window's process), `import` from ImageMagick or `scrot` (screenshots; `screen_wait` needs `import`), `loginctl` (lock state). A missing program is named in the error. `screen_read` is not supported (it says so). A key or button held down is not seen. |
| **Linux, Wayland** | Not supported yet. The tools say so. |
| **Windows** | Implemented with the Win32 API (SendInput, GetCursorPos / SetCursorPos, BitBlt and GetDIBits into a PNG, EnumWindows; GetForegroundWindow, GetWindowThreadProcessId and the program's file name for whose a window is; UI Automation for `screen_read`). Built with Delphi for 64-bit Windows and **run under Wine** (see below). Only the primary display is captured. Bringing a window to the front tries `SetForegroundWindow`, then joins the input queue of the thread that has the foreground (`AttachThreadInput`), then a press of Alt; whichever it took, the result says where the foreground ended up. |
| **macOS** | Not supported yet. The tools say so. |

## What was tested, and what was not

`make test-computer-use` runs:

- against a stand-in screen: the tools are absent when disabled, read-only refuses everything that acts, each hard floor refuses with an `allow` rule in force, the pause and the resume, the question to the operator, coordinate conversion, and the screenshot reaching the model in the Anthropic and OpenAI request bodies; and, as plain rules: the takeover deadzone, the mapping of a cropped and scaled picture, a batch's limits, the capture-skip rule, the own-window decision, the comparison of two screen samples, and older screenshots replaced by text; and through the tools: a batch with one question and one picture that stops at the first step not done (a floor, a password box, a takeover, a stop), `window` and `capture_after`, a raise that arrives and one that does not, `screen_wait` (still, changed, text, the limit, a takeover, a stop) and `screen_read` (with a password value the stand-in hands over, which must not come out);
- against the real Linux backend: the Wayland, no-display, no-`xdotool` and locked-session cases, and a round trip on an Xvfb the test starts: a capture of the right size, a click that moves the real pointer, text typed into an `xterm` and read back, a refused chord, a real pointer move by another program that pauses the agent, a 1-pixel nudge that does not and a 40-pixel one that does, a window's picture and a move through it, and `screen_wait` seeing a window appear and the screen come to rest;
- the same backend **under a window manager** (openbox, when it and `xclock` are installed; skipped otherwise): a raise seen to arrive through `_NET_ACTIVE_WINDOW` and one seen not to (a window that takes no keyboard), a click allowed on an `xclock` whose title says "PasclawStudio" (another process) while typing into a terminal titled "PasClaw" is still refused, and a `screen_do` that raises a terminal, types into it and returns one picture.

`make test-computer-use-win` runs the Windows backend: `src/tests/computer_use_win_tests.dpr`, built with Delphi (RAD Studio 13, Win64, from its `.dproj`), run under Wine 9.0 on an Xvfb of 1280x800 that the script starts. Point `CU_WIN_EXE` at the built exe; without it, wine or Xvfb the target says so and skips. The program starts itself again as **another process** that opens the windows (an edit control, a 200-line edit control, a password box, one titled "PasclawStudio.dpr - cu-editor", a red one), because a window of the process running the tools is one of PasClaw's own; it also runs two copies of itself named `chrome.exe` and `pasclawhelper.exe`, and has one window of its own. Through the tools as the agent calls them, it checks:

- a capture of the screen's size whose pixels have the right colours (the red window reads red, so red and blue are not swapped), a scaled capture and a region capture, and a move through each landing on the right screen pixel;
- `screen_windows` lists the windows with their rectangles and ids, and `raise` brings one to the front, gives it the keyboard, and names it as the foreground window in its result;
- a capture of one window (its size, its colour) and a move through it; `screen_do` raising the edit window, typing, pressing a key and returning one picture of it; a key with `window`;
- `screen_wait` on a window that is still, that flickers (a change), and that comes to rest;
- a click moves the real pointer and puts the keyboard in the edit control; a double click selects a word;
- typed text arrives in the edit control, read back with `WM_GETTEXT`: a line break, accented letters, a check mark, and an emoji (a character outside the BMP, sent as its two halves);
- keys go out as a keyboard sends them, seen by a low-level keyboard hook: `home` with its scan code and the extended flag, `shift` with its scan code; and they do what they do: `shift+home` selects, then `backspace`, the arrows and `end`;
- the wheel, down and back up, moves the edit control's first visible line;
- the hard floors on the real thing: `alt+f4` and `ctrl+w` refused with the window still open, typing refused in an `ES_PASSWORD` box whose title does not say so (nothing arrives);
- the own-window rule by process: a click, typing and a key refused in the test's **own** window though its title says nothing; a click and typing going through in the other process's window titled "PasclawStudio.dpr - cu-editor"; a click refused on `chrome.exe`'s window titled "PasClaw - Google Chrome" and on `pasclawhelper.exe`'s;
- the session reads as not locked;
- a takeover: a second process moves the pointer, the agent pauses, and resumes after the quiet period; a 1-pixel nudge by that process does not pause it, 40 pixels do.

`make test-computer-use` also runs `src/tests/computer_use_client_tests.pas`, the gateway's side of a client's computer against a stand-in Studio in the same process (subscribed to the event feed as Studio is, running the same `CUPerformJSON` against a stand-in screen): the tools come and go with the client and its level; a screenshot comes back as a PNG and converts a click to the client's screen pixels; the person there decides; the floors refused before sending and the client's own (a click on Studio's window, a password box, the strip); the takeover pause at the client; a client that does not answer and one that goes away mid-call; the newest client wins; a client is preferred over the gateway's screen; a batch as one request with one question and one picture, stopped between two steps by Esc Esc; the deadzone travelling with the request; and a stand-in for an **older** Studio, to which batches, `window`, `screen_wait` and `screen_read` are refused plainly while the plain tools work.

`make test-computer-use-client-e2e` runs the real gateway, a scripted model and `PasClaw.Client.Computer` -- the unit Studio runs -- in a stand-in program on an Xvfb with two xterms: the tools only while it offers; a capture of the client's 1024x768 screen reaching the model as an 800x600 PNG; a click through it landing the real pointer; typing and Enter reaching the xterm; a no, an unanswered question, allow for this chat; a click on a window titled "PasClaw Studio" refused there; `ctrl+w` never leaving the gateway; Esc twice stopping the rest of the turn unasked; a conversation the host stopped before its turn reached the client refused unasked however late the request arrives, the host's next turn working, another conversation's stop refusing nothing, and the stop forgotten a moment after its turn ended; three conversations stopped together each staying stopped, one's turn ending or beginning lifting only its own stop, and a stop made after eighty others holding; a question queued for the host behind an Esc twice never drawn; a `screen_do` asked once, typing into the window it raised and sending one picture of that window, with a click through the cropped picture landing on the right pixel; a real 1-pixel nudge of the pointer not pausing the agent and 40 pixels pausing it; a `screen_capture` in the same reply as a refused action skipped, and one in the next reply taken; `capture_after`; the mouse-and-keyboard switch turned off in the middle of an approved batch (the step after it is not done); the client closed while a batch waits 40 s for the screen (closed in 0.3 s, the next step not done); look only, with `screen_wait` asked and done at the client.

Not tested:

- **`screen_read` against real UI Automation.** Wine 9.0 hands out neither the control-view nor the raw-view walker; with a walker made from a condition (the third thing tried) it gives a window's root element, with no name, kind or children. So the calls are seen to work, and nothing else: menus, status bars and an IDE's message list were **not** seen being read. The reader was written against the documented interfaces.
- **A raised window coming in front of the others.** Under Wine a window raised from another process gets the keyboard (typing arrives in it, and the result says so) but, with a window manager on the X screen, stays behind the window that was in front. Windows itself puts the foreground window on top.
- **A scaled Windows display.** The conversion of the compositor's window bounds is tested as arithmetic (100, 125, 150 and 200%), and under Wine, which has no scaling, it changes nothing. That the current display mode really is unscaled for a program that is not DPI-aware, that window rectangles then line up with clicks at 125% and 150%, and what happens with two displays at different scales (there the bounds are expected to fail the "inside its own rectangle" check and fall back) need a real scaled desktop.
- **A real Windows desktop.** Wine stands in for the Win32 calls, so what Wine does not have was not tried: the three ways of bringing a window to the front when Windows refuses the first (Wine refuses none, so only `SetForegroundWindow` ran); the lock screen and UAC's secure desktop (the lock check, `OpenInputDesktop`, was only seen saying "not locked"); the foreground lock, which on Windows can stop `raise` from bringing a window to the front (Wine has none); display scaling above 100% (PasClaw's exe declares no DPI awareness, so on a scaled display Windows scales the coordinates and the picture it hands it; how well screenshots and clicks line up there is unknown, and Wine did not reproduce the scaling); windows of an elevated program, which Windows does not let `SendInput` reach; and a password box inside a browser or a toolkit that draws its own.
- **More than one display.** Only the primary one is captured, on Windows as on Linux.
- **On Linux, a real desktop with a window manager.** The X server in the test has none, so the focused-window title, `screen_windows` with `raise`, and the window under the pointer as a window manager reports it were not exercised there; the test takes the fallback path for each.
- **`scrot`** as the screenshot program (only `import` was installed).
- **A real model.** No provider was called with a screenshot. The request bodies are checked against the documented shapes only.
- **High-DPI scaling** on Linux.
