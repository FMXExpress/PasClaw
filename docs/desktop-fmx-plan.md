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
| 2 | Needs you | `/v1/needs-you`, `/v1/permissions` | |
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
