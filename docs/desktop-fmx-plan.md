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
| 3 | Steering | `/v1/steer` | |
| 4 | Shell command bar | `SHELL_ACTIONS` | |
| 5 | Agents, then Factory | `/v1/agents`, `/v1/teams` | |
| 6 | Console, open from a link, chat rewind | `openConsole`, `?open=`, rewind | |
| 7 | PasClaw style, light and dark | #674 | |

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
  reload. The web desktop also holds a reload while the app reports unsaved
  input; a native window has no such channel, so it reloads.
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
