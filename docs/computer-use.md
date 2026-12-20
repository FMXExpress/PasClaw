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
| `enabled` | `false` | Off, none of the `screen_*` tools is registered: the model is not offered them at all. On by itself, it is **read-only**: `screen_capture` and `screen_windows` (the list). |
| `control` | `false` | With `enabled`, adds the tools that act: `screen_move`, `screen_click`, `screen_scroll`, `screen_type`, `screen_key`, and bringing a window to the front. Without `enabled` it does nothing. |
| `quiet_ms` | `3000` | After you move the pointer, how long it must stay still before the agent acts again (0 to 60000). |
| `max_image_edge` | `1568` | A screenshot whose longer side is over this many pixels is scaled down to it. `0` never scales. |
| `attach_images` | `true` | Send the screenshot to the model as an image. Set `false` for a model that cannot take images: the result then only says where the file is and how large it is. |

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
- **A client's computer is preferred** over the gateway's own screen: if you turned it on in Studio, you meant that computer. When several Studios offer theirs, the one that offered most recently wins. Every tool result on a client's computer says which one (`On "KIMS-PC", the computer whose PasClaw Studio offers it.`).
- Each request travels over the gateway's desktop event feed to Studio, which does it and sends the result back ([on the wire](./gateway.md#a-clients-computer-computer_request)). A screenshot is taken and scaled (to the gateway's `computer_use.max_image_edge`) in Studio, sent back as a PNG, saved in the gateway's `screen-captures/` and handed to the model exactly like one of the gateway's own; coordinates work the same way.

What protects you, and where it runs:

| Check | Gateway | Studio |
| --- | --- | --- |
| The chords that close or quit (`alt+f4`, `ctrl+w`...) | refused before anything is sent | refused again |
| Typing that the call itself says goes into a password field (`into`), control characters, over 2000 characters | refused before anything is sent | refused again |
| A focused password box, a window titled like a sign-in prompt, a locked screen | -- | refused (only Studio can see them) |
| PasClaw's own windows: **Studio itself**, its mini bar, its strip, a PasClaw web page | -- | refused (by window title, on this screen) |
| Look only: anything that acts | refused before anything is sent | refused again |
| The pause when you move the mouse (`quiet_ms` from the gateway's config) | -- | on this computer, where your hand is |
| The question | -- | asked **on this screen**, of you |

**The question.** Before each screenshot and each action, Studio shows a strip at the bottom of the screen: what the agent wants to do and where ("PasClaw wants to click the left button at (412, 300) on this computer."), with **Allow once**, **Allow for this chat** and **Deny**. Nobody answering within 120 s is a no. Once answered, the question is off the screen before the screenshot is taken, so the model never sees the buttons. The strip does not take the keyboard, so the window being typed into keeps it, and the agent cannot click it (its title says PasClaw). A permissions rule on the gateway still applies first: a `deny` for `screen_*` refuses every call, and an `ask` rule (or the ask-before level `always`) asks the gateway's own question as well.

**The strip.** While the agent works this computer, and for 15 s after, a red-bordered strip reads *PasClaw is using this computer -- move the mouse to pause, Esc Esc to stop*.

**Esc twice to stop.** Pressing **Escape twice within a second** while the strip shows stops the turn that is using the computer: a question that is up is answered no, every further request of that turn is refused ("the person at this computer pressed Esc twice to stop the agent"), and if that turn is Studio's own chat it is stopped as **Stop** would. The next turn may use the computer again. Escape keys the agent sends itself are not taken for yours. Studio watches for Escape with a low-level keyboard hook only while the strip shows, so a quick double tap counts. The gateway's turn itself is not cancelled from here when it came from another client: it keeps running, but gets nothing more from this computer.

**Studio out of the way.** While the agent works your screen, Studio's big window is in its way. **Ctrl+Shift+M** (or the header's Mini bar button, or the tray menu's **Mini bar**) shrinks Studio to a small always-on-top bar: the same chat, its latest reply and what the agent is doing, Send/Stop, Dictate and Voice. The agent cannot click or type in it (it is one of PasClaw's own windows), and it moves up out of the strip's way. See [the mini bar](./studio-parity.md#the-mini-bar-studio-only).

Not yet:

- **Windows only.** Studio on macOS and Linux shows the switches greyed out, with "not supported on this operating system yet".
- **Private mode**: there is no way yet to keep a window out of the screenshots; whatever is on this screen is sent to the model provider.
- More than one display, display scaling, and the lock screen are as untested as for the gateway on Windows (see below).

## The tools

Coordinates you see the model use are **pixels of the most recent screenshot**, `(0,0)` at its top-left corner. A scaled or cropped screenshot is converted back to screen pixels by the tool, and the result says which screen pixel was used.

| Tool | Arguments | Result |
| --- | --- | --- |
| `screen_capture` | none for the whole screen; or `x`, `y`, `width`, `height` (screen pixels) for a region | The image, plus text: the screen's size, the image's size in pixels, where the pointer is in the image, and the file it was saved to. |
| `screen_windows` | none; or `raise` (a window id from the list) | One line per named window: `id`, position, size, title, in screen pixels. With `raise` (needs `control`), brings that window to the front. |
| `screen_move` | `x`, `y` | "Pointer moved to screen pixel (x, y)." |
| `screen_click` | `x`, `y`, `button` (`left` / `middle` / `right`, default left), `double` (boolean) | "Clicked the left button at screen pixel (x, y)." |
| `screen_scroll` | `x`, `y`, `direction` (`up` / `down` / `left` / `right`, default down), `amount` (1 to 30 wheel notches, default 3) | "Scrolled down 3 notch(es) at screen pixel (x, y)." |
| `screen_type` | `text` (up to 2000 characters; a line break presses Enter), `into` (optional: what is being typed into) | "Typed N character(s)." and the title of the window that had the keyboard. |
| `screen_key` | `keys`: a key or chord (`enter`, `ctrl+s`, `alt+tab`, `shift+f10`), or up to eight separated by spaces (`ctrl+a ctrl+c`) | "Pressed ctrl+s." |

Keys are `a`-`z`, `0`-`9`, `f1`-`f24` and a fixed list of names (`enter`, `tab`, `escape`, `space`, `backspace`, `delete`, `insert`, `home`, `end`, `pageup`, `pagedown`, the arrows, the punctuation keys by name, `printscreen`, `menu`). Modifiers are `ctrl`, `alt`, `shift` and `super` (also written `cmd` or `win`). Anything else is refused rather than passed on.

Screenshots are saved as PNG files in `<PasClaw home>/screen-captures/`; the newest 12 are kept. **A screenshot is sent to your model provider**, and the two most recent are sent again with each following request of that conversation until newer ones replace them. Only Anthropic and OpenAI-compatible (Chat Completions) providers receive the image. With Gemini or a relay provider the model gets the text only, and cannot see the screen.

## What stands between the model and your machine

In the order a call meets them:

1. **The switch.** `enabled` and `control`, above.
2. **The hard floors.** Below. No setting lifts them.
3. **The pause when you take over.** Before acting, the tool looks at the pointer. If it is not where the agent left it, you moved the mouse: the action is not performed, the result tells the agent you took over, and nothing is done until the pointer has been still for `quiet_ms`. Taking a screenshot counts as a look too, so the usual "screenshot, then act" works without a refused call once you have let go.
4. **Your say-so.** Each action, and each screenshot, asks you with the permission question PasClaw already uses for tools ([`permissions`](./commands.md#permissions)): allow once, allow for this session, or deny. The question says what will be done and where ("click the left button at (412, 300)", `type "hello"`, "press ctrl+s"). The window list is not asked about. A `permissions` rule answers in advance: `{"tool": "screen_*", "effect": "allow"}` stops the questions, `"deny"` refuses, and a deny in `policies.json` cannot be undone from the web UI. With nobody to ask (a cron job, a channel with no operator), the answer is no.

When you have just answered the question, your hand was on the mouse, so the pause in step 3 is not applied to that one action; the tool only waits for the pointer to come to rest.

Every action performed and every action refused is written to the log (`computer_use: screen_click left button x1 at screen (412, 300)`). Typed text is not logged, only its length and the window it went to.

### The hard floors

These are refused whatever `config.json`, a permissions rule, "allow for this session" or your own yes says. They are in one place in the source, marked as deliberately not configurable.

- **Chords that close or quit, or take the session away:** `alt+f4`, `ctrl+f4`, `ctrl+w`, `ctrl+q`, `cmd+q`, `cmd+w` (also as `super` / `win`), `ctrl+alt+delete`, `ctrl+alt+backspace`, `ctrl+alt+<function key>`, `super+l`. Adding modifiers does not get round it: `ctrl+shift+w` is refused too.
- **Typing into a password or sign-in prompt.** Refused when the focused window's title reads like one (password, passphrase, sudo, authentication, sign in, log in, keyring, unlock and similar), when the call itself says so in `into`, or, on Windows, when the focused control is a classic password box.
- **A locked screen.** Nothing is captured and nothing is done while the session is locked.
- **PasClaw's own windows.** The agent does not click, type or press keys in a window whose title contains "PasClaw". That is where its own permission questions are answered.

## The risks, plainly

- **The agent can do anything you can do with a mouse and keyboard.** Send mail, delete files, buy things, change settings in any application. The hard floors are a short list; everything else is allowed once you say yes.
- **The model reads the screen and can be misled by it.** A web page, a document or an email on screen can contain text written to steer the agent. Treat a session with `control` on like handing your keyboard to someone who believes what they read.
- **Screenshots leave your machine.** Whatever is visible, including other people's messages, account numbers and notifications that pop up, goes to the model provider.
- **The password check is a guess.** On Linux it only knows the focused window's title. A password box inside a browser tab whose title does not say so is **not** detected. Do not rely on it; type secrets yourself.
- **The lock check depends on the system.** On Linux it asks `loginctl` (systemd) and needs `XDG_SESSION_ID`. Where neither is there, a locked screen is not recognised.
- **Only the mouse shows that you took over.** Keys you press are not noticed. If you type while the agent types, the keystrokes mix.
- **Closing things is still possible.** The floors stop the keyboard shortcuts, not a click on a window's close button or a menu's Quit.
- **The "PasClaw's own windows" check goes by window title.** A PasClaw page whose tab is not the active one, or a browser that hides page titles, is not recognised.
- **"Allow for this session" and an `allow` rule remove the question** for every later action of that tool, not only the one you were shown.
- **Anyone who can change `config.json` can turn this on,** including through the gateway's settings API. To pin it off, put `{"tool": "screen_*", "effect": "deny"}` in `policies.json`.
- **Answering on the same screen takes the keyboard away.** If you answer each question in PasClaw's web UI on the screen being driven, the browser gets the keyboard and the agent's next `screen_type` is refused (PasClaw's own window). Use "allow for this session", or answer from another device.

Start with `enabled` only (read-only), on a machine or a user account with nothing you would mind losing, and watch. The same goes for Studio's **This computer**: start with look only.

## Platforms

| Platform | State |
| --- | --- |
| **Linux, X11** | Implemented and tested. Uses programs an X desktop usually has: `xdotool` (pointer, keys, window list), `import` from ImageMagick or `scrot` (screenshots), `loginctl` (lock state). A missing program is named in the error. |
| **Linux, Wayland** | Not supported yet. The tools say so. |
| **Windows** | Implemented with the Win32 API (SendInput, GetCursorPos / SetCursorPos, BitBlt and GetDIBits into a PNG, EnumWindows). Built with Delphi for 64-bit Windows and **run under Wine**, not yet on a Windows desktop (see below). Only the primary display is captured. |
| **macOS** | Not supported yet. The tools say so. |

## What was tested, and what was not

`make test-computer-use` runs:

- against a stand-in screen: the tools are absent when disabled, read-only refuses everything that acts, each hard floor refuses with an `allow` rule in force, the pause and the resume, the question to the operator, coordinate conversion, and the screenshot reaching the model in the Anthropic and OpenAI request bodies;
- against the real Linux backend: the Wayland, no-display, no-`xdotool` and locked-session cases, and a round trip on an Xvfb the test starts: a capture of the right size, a click that moves the real pointer, text typed into an `xterm` and read back, a refused chord, and a real pointer move by another program that pauses the agent.

`make test-computer-use-win` runs the Windows backend: `src/tests/computer_use_win_tests.dpr`, built with Delphi (RAD Studio 13, Win64, from its `.dproj`), run under Wine 9.0 on an Xvfb of 1280x800 that the script starts. Point `CU_WIN_EXE` at the built exe; without it, wine or Xvfb the target says so and skips. The program opens its own windows (an edit control, a 200-line edit control, a password box, a window titled like PasClaw's, a red one) and, through the tools as the agent calls them, checks:

- a capture of the screen's size whose pixels have the right colours (the red window reads red, so red and blue are not swapped), a scaled capture and a region capture, and a move through each landing on the right screen pixel;
- `screen_windows` lists the windows with their rectangles and ids, and `raise` brings one to the front and gives it the keyboard;
- a click moves the real pointer and puts the keyboard in the edit control; a double click selects a word;
- typed text arrives in the edit control, read back with `WM_GETTEXT`: a line break, accented letters, a check mark, and an emoji (a character outside the BMP, sent as its two halves);
- keys go out as a keyboard sends them, seen by a low-level keyboard hook: `home` with its scan code and the extended flag, `shift` with its scan code; and they do what they do: `shift+home` selects, then `backspace`, the arrows and `end`;
- the wheel, down and back up, moves the edit control's first visible line;
- the hard floors on the real thing: `alt+f4` and `ctrl+w` refused with the window still open, typing refused in an `ES_PASSWORD` box whose title does not say so (nothing arrives), and a click, typing and a key refused in the PasClaw-titled window;
- the session reads as not locked;
- a takeover: a second process moves the pointer, the agent pauses, and resumes after the quiet period.

`make test-computer-use` also runs `src/tests/computer_use_client_tests.pas`, the gateway's side of a client's computer against a stand-in Studio in the same process (subscribed to the event feed as Studio is, running the same `CUPerformJSON` against a stand-in screen): the tools come and go with the client and its level; a screenshot comes back as a PNG and converts a click to the client's screen pixels; the person there decides; the floors refused before sending and the client's own (a click on Studio's window, a password box, the strip); the takeover pause at the client; a client that does not answer and one that goes away mid-call; the newest client wins; a client is preferred over the gateway's screen.

`make test-computer-use-client-e2e` runs the real gateway, a scripted model and `PasClaw.Client.Computer` -- the unit Studio runs -- in a stand-in program on an Xvfb with two xterms: the tools only while it offers; a capture of the client's 1024x768 screen reaching the model as an 800x600 PNG; a click through it landing the real pointer; typing and Enter reaching the xterm; a no, an unanswered question, allow for this chat; a click on a window titled "PasClaw Studio" refused there; `ctrl+w` never leaving the gateway; Esc twice stopping the rest of the turn unasked; look only.

Not tested:

- **A real Windows desktop.** Wine stands in for the Win32 calls, so what Wine does not have was not tried: the lock screen and UAC's secure desktop (the lock check, `OpenInputDesktop`, was only seen saying "not locked"); the foreground lock, which on Windows can stop `raise` from bringing a window to the front (Wine has none); display scaling above 100% (PasClaw's exe declares no DPI awareness, so on a scaled display Windows scales the coordinates and the picture it hands it; how well screenshots and clicks line up there is unknown, and Wine did not reproduce the scaling); windows of an elevated program, which Windows does not let `SendInput` reach; and a password box inside a browser or a toolkit that draws its own.
- **More than one display.** Only the primary one is captured, on Windows as on Linux.
- **On Linux, a real desktop with a window manager.** The X server in the test has none, so the focused-window title, `screen_windows` with `raise`, and the window under the pointer as a window manager reports it were not exercised there; the test takes the fallback path for each.
- **`scrot`** as the screenshot program (only `import` was installed).
- **A real model.** No provider was called with a screenshot. The request bodies are checked against the documented shapes only.
- **High-DPI scaling** on Linux.
