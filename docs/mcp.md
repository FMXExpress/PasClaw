# MCP servers

PasClaw is both an **MCP client** (configured MCP servers expose tools to the model) and an **MCP server** (`/mcp` and `/v1/mcp/rpc` on the gateway, plus `pasclaw mcp stdio`).

Both transports supported on the client side:

- **Stdio MCP** — spawned subprocess + JSON-RPC over pipes. Format `pasclaw mcp add foo npx -y @org/server-foo arg1 arg2`.
- **Streamable HTTP MCP** — handles SSE-framed responses, Bearer-token auth. Format `pasclaw mcp add bar https://example.com/mcp`.

Both speak MCP 2026-07-28 and fall back to the `initialize` handshake for older servers; see [Protocol versions](#protocol-versions).

A command starting with `http://` or `https://` is dispatched to the HTTP client; everything else is spawned.

## Commands

```sh
pasclaw mcp list
pasclaw mcp add filesystem npx -y @modelcontextprotocol/server-filesystem /tmp
pasclaw mcp add remote https://example.com/mcp
pasclaw mcp show filesystem
pasclaw mcp test filesystem          # negotiate the protocol version + list_tools
pasclaw mcp remove filesystem
pasclaw mcp edit                     # open mcp_servers in $EDITOR
pasclaw mcp catalog                  # list curated public MCP servers
pasclaw mcp search <query>           # search the pasclaw.dev hub
pasclaw mcp install <slug>           # install from hub OR bundled catalog
```

## Storage

```json
"mcp_servers": [
  { "name": "filesystem",
    "cmd":  "npx",
    "args": "-y @modelcontextprotocol/server-filesystem /tmp",
    "env":  "",
    "enabled": true },
  { "name": "remote",
    "cmd":  "https://example.com/mcp",
    "args": "",
    "env":  "Authorization=Bearer abc123",
    "enabled": true }
]
```

`env` is `KEY=VALUE` pairs separated by `;`. For a command, the variables are added to the environment the server is started with (they win over the gateway's own). For the HTTP transport, `args` holds the Authorization header `pasclaw mcp install` writes; when `args` is empty, an `Authorization` variable here is sent as that header on every call. A `${VAR}` marker in a value is read from the gateway's environment when it starts, so a token need not be stored in `config.json` at all.

`GET /v1/config` masks each value on its own and keeps the names (`GITHUB_TOKEN=•••;DEBUG=•••`); a save that sends a masked value back keeps the saved value of the variable with that name, so a value can be set without ever being read.

## In the web UI

The **MCP** tab adds, edits and removes servers; **Settings › MCP servers** edits the same list as cards, with the same form. Both save `config.json` through `PUT /v1/config`.

- The form: name, transport (a command with its arguments, or a URL), environment variables as rows (values write-only), enabled, and tool exposure (follow `mcp_codemode_default`, Code Mode, or classic). It refuses a missing name, a name another server has (in any case), a name with anything but letters, digits, `-` and `_` (the name begins each tool's name), a missing command or URL, and a renamed server or variable whose saved value would be lost.
- **Start from the directory** (Add only) lists the pasclaw.dev MCP directory and fills the form from the server you pick; a token the entry needs becomes a `${VAR}` marker, for example `Authorization=Bearer ${HF_TOKEN}`.
- **Directory**, under the servers: the pasclaw.dev MCP directory, searchable, each server with its page on the site (**View**) and **Add**, which opens the form filled from its record. The gateway reads the directory once and keeps it for 6 hours, on disk too, so the page opens at once and offline; **Refresh** reads it again. When it can't be read, the last list is shown (or the bundled servers, with none) and the page says so.
- **Refresh tools** on a started server connects it again and lists its tools afresh. The gateway keeps each server's tools list for 12 hours rather than ask on every start (Replicate's runs to thousands); a server that changed its tools within that time is refreshed here.
- **Remove** asks first.
- **Try**, beside each tool in a server's list, calls it through the gateway's own [`/v1/mcp/rpc`](#http-mcp-endpoint) with the arguments you give (they start as the schema's required fields) and draws the server's whole result the way a chat's tool card does: text, JSON as a tree, images inline, embedded resources, resource links as links, `structuredContent`; a result with `isError` is marked as the tool's error. `/v1/mcp/rpc` serves only read-only tools unless the gateway runs with `--mcp-allow-write`, and every tool another MCP server gives counts as not read-only, so without it Try shows that refusal and what to do about it (a chat can use the tool either way). Tested by `make test-webui-mcp-try-e2e`.

Every MCP change applies while the gateway runs, with no restart, once no turn is running. A change made while a chat (or a subagent, a cron job, an `ask_agent` turn) is running waits, and the last turn to end applies it, so a turn never sees a server's tools change under it. Nothing polls `config.json`. The gateway takes up a change when a client tells it:

- **The MCP tab, Settings, Studio**: their save (`PUT /v1/config`) applies it.
- **`pasclaw mcp add`, `remove`, `install`, `auth`**: after writing `config.json`, they tell the gateway running from the same home (found through `run/gateway.json`) with `POST /v1/mcp/apply`, and print whether it applied the change or will once its running turns end. With no gateway running, the next start reads the file.
- **A hand edit of `config.json`**: the MCP tab's **Refresh** sends `POST /v1/mcp/apply`. Until then `GET /v1/mcp` marks the entry `apply: "pending"`, which the tab shows as **Not applied yet**.

| Change | What happens |
| --- | --- |
| A server added, or turned on | It connects the way the boot does (cached tools first, the live connect on its own thread), and shows Connecting, then Ready |
| A running server's command, URL, arguments, environment or code mode changed | It starts again with them: its tools are taken out of the registry and listed afresh from the new connection (not the cache), so tools the old one had and the new one does not are gone |
| A running server turned off or removed | It stops, and its tools are taken out of the registry |

A call that is not part of a turn (a workflow step) and is running on a server's client when it starts again or stops finishes there: the old client (a stdio server's process) is freed when the last call on it returns. A connect still running for a server's earlier settings throws its result away when it ends. `PUT /v1/config` answers `"mcp": {"connected": [...], "stopped": [...], "restart": [], "pending": false}`; `pending: true` means a turn was running and the change waits for it. Only a gateway started with `--no-mcp`, which connects nothing, lists MCP changes under `restart` and marks them **Restart to apply**.

The CLI (`pasclaw agent`, `pasclaw tui`) reads the MCP servers when it starts.

## Protocol versions

The client speaks MCP **2026-07-28** (the stateless revision) and the handshake revisions before it, and works out which one each server speaks when it connects:

1. It sends `server/discover` declaring `2026-07-28` in `_meta`. A server that answers with `supportedVersions` containing `2026-07-28` is **modern**: there is no `initialize` and no session, and every request carries `_meta` with `io.modelcontextprotocol/protocolVersion`, `io.modelcontextprotocol/clientInfo` (`pasclaw` and its version) and `io.modelcontextprotocol/clientCapabilities`. A result without `resultType` counts as complete.
2. Anything else means a **legacy** server: an error (method not found, an HTTP 4xx whose body is not a modern MCP error), or no answer within 5 seconds (less when the connect budget is shorter). PasClaw then sends `initialize` offering **2025-11-25**, the newest handshake revision it speaks in full, and uses whatever version the server answers (2024-11-05, 2025-03-26, 2025-06-18 and 2025-11-25 servers all connect).
3. `UnsupportedProtocolVersionError` (-32022) means a modern server that does not speak 2026-07-28: `initialize` offers the newest revision from the error's `supported` list that PasClaw knows. With none in common the connect fails and says which versions the server supports.

A stdio server that exits when it gets a request before `initialize` is started again for the handshake. If the probe timed out and `initialize` then fails, the server is asked again, in case it was a modern server that was still starting.

The result is recorded per server and shown where server status is shown:

- `pasclaw mcp test <name>` prints `protocol: 2026-07-28 (stateless, via server/discover)` or `protocol: 2025-06-18 (handshake, via initialize (probe: ...))`.
- The gateway's `GET /v1/mcp` gives each connected server `state` (`connecting` / `ready` / `failed`), `protocol_version`, `negotiation`, `server_name`, `server_version` and, on failure, `error`. It lists `config.json` as saved, so a server added since the gateway started is there too, with `apply: "pending"` until the gateway takes it up (`"restart"` under `--no-mcp`). The web UI's **MCP** tab shows the state and the version (hover for how it was settled).
- The live connect is logged: `mcp[name] live connect OK (12 tools, MCP 2026-07-28 via server/discover)`.

Over **Streamable HTTP** a modern request also carries `MCP-Protocol-Version: 2026-07-28`, `Mcp-Method`, and `Mcp-Name` (the tool name for `tools/call`, the `taskId` for `tasks/*`), with the `=?base64?...?=` form for values that are not plain ASCII. Arguments whose schema property has `x-mcp-header` are mirrored into `Mcp-Param-<Name>` headers; a tool whose `x-mcp-header` annotations break the spec's rules is left out of `tools/list` with a warning, and a `HeaderMismatch` error re-reads the tool list and retries once. No `Mcp-Session-Id` is sent. A legacy HTTP server gets the old shape: `Mcp-Session-Id` echoed back, and from 2025-06-18 on the negotiated `MCP-Protocol-Version`. Both eras send one `Accept: application/json, text/event-stream`, and an SSE reply's notifications are skipped to find the response to the request.

`tools/list` follows `nextCursor` pages. `ping` is never sent (2026-07-28 removed it). Sampling, roots and logging are deprecated in 2026-07-28 and are not offered.

## Elicitation (a server asking the user)

A server can ask the user to fill in a form (form mode) or to go to a URL (URL mode). On a modern server the request comes back from `tools/call` as `resultType: "input_required"` with `inputRequests`; PasClaw answers each one and calls the tool again with `inputResponses` and the server's `requestState` echoed unchanged, under a new request id, for at most 8 rounds. A legacy server sends its own `elicitation/create` request while the call is in flight (over stdio); a 2025-11-25 server's `URLElicitationRequiredError` (-32042) is handled too: the URLs are shown, and the call is retried once after the user is done.

Who answers depends on where the tool call came from:

| Context | Form mode | URL mode | Capability declared |
| --- | --- | --- | --- |
| `pasclaw agent` (interactive REPL) | one prompt per field, typed per the schema (text, integer, number, yes/no, a choice by value, title or number, a comma-separated multi-select), with defaults, required fields re-asked, then a review: send / edit / decline / cancel | the full URL and its host are shown, with a warning for a punycode host; PasClaw does not open or fetch it; the user opens it and answers done / decline / cancel | `form` and `url` |
| `pasclaw tui` (FPC line REPL) | the same | the same | `form` and `url` |
| `pasclaw tui` (Delphi full-screen TUI), gateway, web UI, `pasclaw agent -m` one-shot, subagents, ACP, workflows | declined | declined | none |

At a form prompt, Enter keeps the default or skips an optional field, and `/decline` or `/cancel` stops. Prompts are taken one at a time, like permission asks.

Where nobody can answer, no elicitation capability is declared, so a modern server should not ask; if it needs to, it answers `MissingRequiredClientCapability` and the model is told the tool needs an interactive session. If a server asks anyway, the request is declined, a modern call is not retried, and the tool result tells the model what was asked: the message and field names for a form, and for URL mode the URL itself, to hand to the user with a note to call the tool again once they have finished. A legacy server's `elicitation/create` is answered `decline` and the same note is added to the tool result.

Over HTTP, legacy elicitation is not supported: a legacy server sends `elicitation/create` inside the SSE response and waits for a separate POST, and PasClaw's HTTP layer reads a response whole, so it could not answer in time. PasClaw therefore declares no elicitation on legacy HTTP connections. Modern elicitation arrives in the result itself and works over HTTP as over stdio.

Frontends set the handler through `TToolLoopConfig.Elicitor` (a `TMCPElicitationHandler` from `PasClaw.MCP.Elicit`), which the tool loop publishes on whichever thread dispatches the call. `SetMCPProcessElicitationHandler` decides what a legacy `initialize` declares, since that handshake happens once, before any tool loop.

## Tasks

PasClaw declares the tasks extension (`io.modelcontextprotocol/tasks`) on every modern request. When `tools/call` returns a task handle (`resultType: "task"`) instead of a result, PasClaw polls `tasks/get` at the server's `pollIntervalMs` (default 1 s, kept between 10 ms and 30 s) until the task is `completed` (its `result` is the tool result), `failed` (its error is the tool error) or `cancelled`. Polling stays within the tool call's timeout (30 s on stdio, 60 s on HTTP) and the task's `ttlMs`; a task still running when the time is up is cancelled with `tasks/cancel` and the model is told so. When a task asks for input (`input_required`), each new `inputRequests` key goes through the elicitation handler above and the answers go back with `tasks/update`; keys already answered are not asked again. Where nobody can answer, the task is told `decline` (so it is not left waiting) and the note is added to the result.

## Authorization (OAuth)

A server reached at a URL that answers `401` and publishes OAuth metadata (Pulado, Replicate, Notion and most hosted servers) is signed in to the way Claude and ChatGPT do it: its own login page opens in your browser, you sign in there, and PasClaw keeps the token and connects. No restart, and no terminal needed. Where you start a sign-in:

- **The web UI's MCP tab.** **Add server** with a URL opens a tab as you click. When the first connect asks for a sign-in, that tab goes to the server's login page; otherwise it closes. A server waiting for a sign-in shows **Needs sign-in** and a **Sign in** button, not **Failed**.
- **Needs you on either desktop.** Its **Sign in to MCP servers** section lists the servers waiting, each with **Sign in**. The web desktop opens the login page in a new tab; the FMX desktop opens it in your system browser.
- **The agent.** While a server waits, a chat's system text names it, and the `mcp_sign_in` tool (the gateway registers it once a URL server with no Authorization of its own is configured) returns the login link for the agent to give you. A chat asked to use the server hands you the link instead of not knowing the server.
- **The terminal.** `pasclaw mcp auth <name>` prints the link, opens the browser and waits.

Your browser comes back to PasClaw on a loopback address (`http://127.0.0.1:<port>/cb`) that the gateway listens on for 10 minutes. The gateway checks the answer, stores the tokens in `<home>/oauth/<name>.json`, and connects the server again: its tools register beside any the cache put there, and a chat finds them on its next request. A browser on another computer than the gateway cannot reach that address, and its tab ends on a page that does not load. Paste that page's address into the MCP tab (**Browser on another computer?** under the waiting server) and the sign-in finishes. An address from another sign-in is refused, and the sign-in keeps waiting.

The endpoints come from the MCP server's side, so PasClaw takes only web addresses: the authorization server and its authorization, token and registration endpoints must be `https` URLs (plain `http` only on `127.0.0.1`, `localhost` or `[::1]`) made of URL characters alone. A `javascript:` or `file:` endpoint, a space, a quote or a backtick is refused before anything is registered or any link handed out, because a login tab is opened from PasClaw's own page. The web UI and the web desktop also check again before sending a tab anywhere. The terminal's `mcp auth` hands the link to `xdg-open` or `open` as an argument, with no shell. The FMX desktop opens it with `ShellExecute` on Windows, and on macOS and Linux as one single-quoted word, so `$(...)` and backticks in it are never run.

A server with an `Authorization` of its own (in `args`, or `Authorization=` in `env`) never signs in: a `401` from it means a wrong key. A server signed in to from the terminal while the gateway runs reconnects with `POST /v1/mcp/reconnect`.

The sign-in follows MCP 2026-07-28:

- **Finding the metadata.** PasClaw sends the server an `initialize` without a token and reads the `resource_metadata` its `401` names in `WWW-Authenticate` (RFC 9728 §5.1). That address is tried first, then the path-scoped `/.well-known/oauth-protected-resource/<path>`, then the origin's `/.well-known/oauth-protected-resource`; the first that answers `2xx` with `authorization_servers` is used, and anything else (a `404`, Pulado's `406` on the path-scoped address, a page that is not JSON, no answer) moves on to the next. The authorization server's metadata is looked for the same way: RFC 8414's `/.well-known/oauth-authorization-server/<issuer path>`, the issuer with `/.well-known/oauth-authorization-server` appended, then OpenID Connect's two `openid-configuration` addresses. When none answers, the error lists every address tried and what it got.
- **Issuer check (RFC 9207).** The issuer from the authorization server's metadata is recorded with the state and PKCE verifier. A redirect that carries `iss` must name that issuer exactly (no case folding, port or trailing-slash normalisation), or it is refused before the code is used, and its error text is neither shown nor acted on. When the metadata says `authorization_response_iss_parameter_supported`, a redirect without `iss` is refused too.
- **Client ID Metadata Documents.** When the authorization server advertises `client_id_metadata_document_supported` and `mcp_oauth_client_metadata_url` is set, that HTTPS URL is the `client_id` and nothing is registered. PasClaw hosts no such document, so the key has no default; the document you host must list `http://127.0.0.1/cb` in `redirect_uris` (PasClaw listens on a free loopback port, and authorization servers accept any port on a loopback redirect).
- **Dynamic Client Registration** (deprecated in 2026-07-28, used when CIMD is not available) registers a public client with `application_type: "native"`, so an OpenID Connect server does not apply web-app redirect rules to the loopback redirect.
- **Credentials bound to the issuer.** The registration is stored in `<home>/oauth/<name>.json` with the issuer that made it and its redirect URI. The next `mcp auth` reuses it only with the same issuer, listening on the same redirect port again; if the protected resource now names another authorization server, the old client is not used and a new one is registered. A refresh is refused when the stored client belongs to a different issuer than the tokens. A reused registration the server rejects (`invalid_client`) is dropped, so the next run registers afresh.

## Skills over MCP

Not implemented. A written specification exists (SEP-2640, `io.modelcontextprotocol/skills`: `skills/list`, `skills/get`, skill files through `resources/read`), but its full text is still labelled beta in the ext-skills repository, and it asks the host for a loading path with per-skill approval, digest and size checks against a manifest, and an origin-tagged cache. PasClaw's MCP client reads no resources today, so this is left for a separate change.

## Tool bridging

Every tool a configured (and enabled) MCP server exports becomes available to the model on every turn, prefixed by the server name so collisions don't shadow each other. For an MCP server named `filesystem` that exports a `read_file` tool, the model sees `filesystem.read_file`.

What the model reads of a tool's result: every text block as the server sent it, and for each other block a line that says what it was, so it is never silently dropped: `[image: image/png, 3.1 KB; not shown as text]` (audio the same), an embedded resource as `[resource: <uri>]` followed by its text (a binary one by its URI, type and size), a resource link as `[link: <name> <uri>] <description>`. The picture itself does not go to the model (only [computer use](./computer-use.md)'s screenshots do). A result with `isError: true` is the call's **error**, its text the message, as any failed call is; it used to come back as an ordinary answer, so the model and a [workflow](./workflows.md) step read "the backend is down" as data. Workflows and the gateway's `/mcp` keep the server's whole result object as well (`structuredContent`, every block).

At startup the tools come from the list each server sent last time (`$PASCLAW_HOME/mcp-cache/<server>.json`), so the model has them on its first turn while the servers connect in the background. A call to a server that is still connecting waits for the connect to finish (at most its 30 s connect timeout) and then runs; if the connect failed, the call reports why.

### Built-in long tail

The same lazy reveal applies to PasClaw's own tools (`builtin_progressive_disclosure`, default on). Tool schemas are re-sent on every request and dominate its size, so the families a turn rarely reaches for are withheld behind `tool_search` and listed by name in a "Deferred Tools" prompt section: `db_*`, `workflow_*`, `spawn*`, `session_*`, plus `desktop` (see below). The set is one predicate (`ToolIsLongTail` in `PasClaw.Tools.Types`) read both by the registration sweep and by the registry latch, so a tool registered later is deferred the same way. `memory_write`, `shell_background` and `memory_fetch` were tried in the set and stay visible. A hidden tool is one the model stops choosing, not one it searches for: without `shell_background` it runs a build in `shell_exec` and blocks on it, and nothing ever says the background path existed. Rule 5 of the prompt also recommends `memory_write`. Measured on a six-turn build task with identical model decisions (`bench/ragbench/README.md`): 18 of 36 schemas visible, 150,160 request bytes against 156,142 with `desktop` visible and 228,634 under the old `--no-mcp`. A deferred tool costs one extra `tool_search` turn the first time it is needed; calling one directly without searching still works.

`desktop` is the one exception that tracks what is running. It does nothing without a desktop, so it is deferred for API callers, channels and plain chats. A desktop (the browser `/desktop` or the native app) needs it from its first turn, because the shell routes every screen request ("tile the windows") through it. Both desktops subscribe to `/v1/desktop/events`, and the gateway reveals `desktop` the moment one connects, so the model never spends a search turn finding it. Like any reveal, it is registry-wide and lasts until the gateway stops.

`--no-mcp` keeps this: `pasclaw agent`, the gateway, serve and the TUI register `tool_search` and the deferral even when MCP is off (the last three used to skip both, so every request carried all 36 schemas). With MCP off, the built-in long tail is the only reason for `tool_search`, so it is registered only when `builtin_progressive_disclosure` is on, whatever `mcp_progressive_disclosure` says. It also never mentions MCP servers: one listed in config does not start under `--no-mcp`, so a search that finds nothing says MCP is off rather than that the server is still connecting.

## Code Mode

By default an MCP server's tools are **not sent to the model as tool schemas at all** (`mcp_servers[].codemode`, default from `mcp_codemode_default: true`). The model calls them from an `execute_code` script, where a one-line `tool` function wraps the tool RPC:

```sh
tool --catalog github                                     # names, descriptions, argument schemas
tool github__list_issues '{"repo":"FMXExpress/PasClaw","state":"open"}' \
  | jq -r '.[] | select(.title | test("crash")) | .number' \
  | while read n; do tool github__get_issue "{\"number\":$n}" | jq .body; done
```

Why: a chain of MCP calls becomes one tool round, and the intermediate results never enter the conversation. That is the cost win OpenCode 2.0 ships under the same name, without a second runtime: the script is bash or PowerShell, or Python or JavaScript when `execute_code.default_lang` says so (there `tool("<server>__<name>", {...})` returns the result; see [execute_code's language](./tools.md#the-language-lang-execute_codedefault_lang)). The system prompt lists each code-mode server with its tool count and the recipe above; `code_catalog(server?)` returns the same catalog without a script; `tool_search` tells the model when it asks for a code-mode tool the classic way.

A script's calls go through the same dispatch gates as direct tool calls (plan mode refuses mutating MCP tools from a script too, hooks see them, output is capped).

With the Docker shell backend, `tool` needs two things to reach back out of the container: something that speaks the tool RPC, and a route to the parent's RPC listener. On a Linux host the first is the `pasclaw` binary, bind-mounted read-only at the same path. Under a Windows or macOS host (Docker Desktop) that binary cannot run in a Linux container, so the script gets a small client in its own language instead, and code-mode tools work the same way ([Tools → Tool-RPC callback](./tools.md#tool-rpc-callback-tool--pasclaw-__tool)); there the listener stays on the host's loopback, which Docker Desktop's `host.docker.internal` reaches. A container on a bridge network has its own loopback, so the listener moves to the host's docker-bridge gateway and the container gets `host.docker.internal` mapped to the host (`--add-host`, which needs Docker >= 20.10); the discovery file in the mounted `run/` directory names the address to dial, and the per-call random token still authorises every request. With `"network": "host"` nothing moves — the namespace is shared. With `"network": "none"` there is no route at all, so `tool` cannot work and a code-mode server is unreachable from a script; PasClaw logs that at container start.

A subagent inherits a code-mode tool **as code mode**: its registry can dispatch the tool from a script, and the schema stays out of the child's prompt exactly as it is out of the parent's.

`"codemode": false` on a server exposes its tools the classic way: deferred behind `tool_search` when progressive disclosure is on, in the provider's tool list otherwise. `"mcp_codemode_default": false` makes classic the default for every server that does not say otherwise.

## `pasclaw mcp catalog` (built-in + hub)

`pasclaw mcp catalog` queries the pasclaw.dev MCP registry (`GET /api/public/v1/mcp`) with a 5-second timeout and falls back to the bundled 5-entry list when the hub is unreachable. Source attribution (`hub` / `built-in`) is shown in the output.

### Bundled built-in catalog

| name | env var | provider |
|---|---|---|
| `replicate` | `REPLICATE_API_TOKEN` | Run AI models (text/image/video/audio) on Replicate — 5000+ models. |
| `digitalocean-apps` | `DIGITALOCEAN_TOKEN` | Manage DigitalOcean App Platform. |
| `digitalocean-databases` | `DIGITALOCEAN_TOKEN` | Manage DigitalOcean Managed Databases. |
| `runpod-docs` | _(none)_ | Search RunPod documentation. |
| `huggingface` | `HF_TOKEN` | Search models / datasets / papers / Spaces. |

`pasclaw mcp search <query>` hits the hub directly with no fallback — the bundled list is too small to search.

The gateway serves the bundled list at `GET /v1/mcp/catalog`, and the hub at `GET /v1/mcp/directory` (cached 6 hours, `?refresh=1` to read it again) and `GET /v1/mcp/directory/<slug>` for the MCP pages' Directory and Add form; see [Gateway](gateway.md). `PASCLAW_MCP_HUB_URL` points the CLI and the gateway at another registry.

`pasclaw mcp install <slug>` tries the hub first so any registered server is installable, falls back to the bundled catalog when the hub doesn't have it. Auth is read from the env var the catalog entry names; installing with the env unset writes an empty Authorization header and a hint to re-run after setting it.

## `pasclaw mcp stdio` (server mode)

Run PasClaw as an MCP server for other agents to call:

```sh
pasclaw mcp stdio
```

Other agents (Claude Code, Cursor, etc.) can declare this in their MCP config and call PasClaw's tools — `fs_*`, `shell_exec`, `memory_search`, `kb_search`, etc. — through standard MCP.

**Important**: stdio MCP must keep stdout clean JSON-RPC. PasClaw's `IsStdioMCPInvocation` check in `PasClaw.dpr` automatically suppresses the banner and routes all logging to stderr when the binary is invoked as `pasclaw mcp stdio`. Same goes for the legacy `__tool` subprocess RPC.

The stdio server holds no model provider and runs no agent turns, so it does not offer [`ask_agent`](#ask_agent-asking-pasclaws-agent); that tool is served by the gateway's `/mcp`.

## HTTP MCP endpoint

When running `pasclaw gateway`, an MCP-over-HTTP endpoint is mounted at `/mcp` and `/v1/mcp/rpc`. Other agents can call PasClaw's tools over HTTP:

```sh
curl http://127.0.0.1:8088/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
```

A tool another MCP server gives (`server__tool`, served here under `--mcp-allow-write`) answers with that server's own `tools/call` result, passed on as it came: every block of `content` in order and unchanged (`text`, `image`, `audio`, `resource`, `resource_link`), `structuredContent`, `isError` and `_meta`; a caller that declared the 2026-07-28 revision also gets `resultType`. One limit: an image's or audio clip's `data`, or an embedded resource's `blob`, of more than 4 MiB of base64 (about 3 MB), or past 16 MiB of them in one result, is left out, its block replaced by a text block that says what was left out and why, for example `[image (image/png, 3.8 MB) left out: larger than the 3.0 MB this route passes on for one block]`, with `_meta: {"pasclaw/omitted": {"type", "mimeType", "uri", "bytes"}}`. Text is never cut. A call that failed before the server answered (it is unreachable, or answered a JSON-RPC error) is a tool error (`isError`, `[error] …`), as before. PasClaw's own tools answer with their text as one text block, as before.

Each saved [workflow](./workflows.md) is served here as its own tool, `wf_<id>`, with the workflow's inputs as its schema — read-only when every step is, so a workflow that writes needs `--mcp-allow-write` like any other mutating tool. A workflow saved or approved while the gateway runs is in the next `tools/list`. Its steps meet the gateway's permission rules; an `ask` rule is refused, there being no operator on an MCP call to ask.

### Allowlist + read-only mode

The gateway can be locked down for exposed MCP. By default the inbound MCP server refuses mutating tools (`fs_write`, `fs_edit_hashline`, `shell_exec`, `execute_code`, `memory_write`); `--mcp-allow-write` opts in to them. There is no per-tool allowlist flag — the allowlist is the read-only / read-write split.

`memory_write` is the one worth thinking about separately. `memory_search` has always let another agent **read** PasClaw's memory; `memory_write` lets it **contribute**, so a decision recorded in Cursor is in context the next time PasClaw runs. Each written fact stores its declared origin (`written:<source>`) for audit. That origin is a label, not an authentication — a client can claim any value — so treat an exposed writable MCP surface as trusted-caller-only.

A `tools/call` for a tool the endpoint does not serve is the JSON-RPC error `-32601`. Its message starts `tool not exposed: <name>`, as it always has, and now says why; `error.data` gives the reason for a client to act on:

```json
{"jsonrpc":"2.0","id":1,"error":{"code":-32601,
  "message":"tool not exposed: github__create_issue (it is not read-only, and this MCP server serves read-only tools only; the gateway serves the others when started with --mcp-allow-write (pasclaw mcp stdio: --allow-write))",
  "data":{"reason":"not_read_only","tool":"github__create_issue"}}}
```

| `reason` | Why |
|---|---|
| `not_read_only` | The tool is not read-only and the server runs read-only. Every tool another MCP server gives counts as not read-only (PasClaw cannot know what it does), so `server__tool` needs `--mcp-allow-write` (`pasclaw mcp stdio --allow-write`). |
| `unknown` | No tool of that name. |
| `needs_operator` | A [standing agent](./agents.md)'s tool, which asks the operator before each use; an MCP caller has nobody to ask. |
| `not_listed` | The operator's MCP allow-list leaves it out. |

The web UI's MCP tab (**Try**) and Studio show the `not_read_only` refusal as what to do. The policy itself is unchanged.

```sh
pasclaw gateway --mcp-port 9090                       # spawn a second MCP-only listener on port 9090
pasclaw gateway --mcp-port 9090 --mcp-allow-write     # second listener with mutating tools enabled
```

`--mcp-port <p>` spawns a second `TGatewayServer` instance on the named port that honours only the MCP routes (`/mcp`, `/v1/mcp/rpc`) plus `/v1/health`. The main gateway port keeps the full route table. Use the second listener to isolate MCP traffic from the human-facing routes (different firewall rules, different network).

### `ask_agent`: asking PasClaw's agent

Every other tool on `/mcp` is one call into the tool registry. `ask_agent` asks PasClaw's **agent** a question instead, and returns its final answer: a full turn with the agent's own tools, memory, workspace, `AGENTS.md` rules and skills, the turn a chat in the web UI would run. It is **on by default** in `pasclaw gateway` and `pasclaw serve`, and on the `--mcp-port` listener. To turn it off:

```sh
pasclaw gateway --no-mcp-ask-agent                  # not on /mcp for this run
pasclaw serve --no-mcp-ask-agent                    # the same on `pasclaw serve`
```

or set `"mcp_ask_agent": false` in the `gateway` section of `config.json`. `--mcp-ask-agent` turns it on for one run over that setting.

Arguments:

| argument | | |
|---|---|---|
| `question` | required | What to ask. |
| `session` | optional | Continue an earlier `ask_agent` conversation: pass the session id an earlier answer named. Without it each call starts a new conversation. |
| `agent` | optional | Ask a [standing agent](./agents.md) by name instead of the default agent. It answers with its own role, in its own conversation (`agent-<name>`). Not together with `session`. |
| `timeout_sec` | optional | How long to wait for the answer, in seconds. Default 120, at most 600. |

The result is the answer as text. A call to the default agent adds a second text block, `session: mcp-…`, naming the conversation it ran in, so the host can continue it. Every failure is a tool error (`isError`) with the reason, never a hang: a missing question, an unknown agent, a provider that refused, a conversation that already has a turn running, and a call whose time ran out.

**Safety.** `ask_agent` reaches exactly what `/v1/chat/completions` already reaches: the same agent turn, behind the same gate on the same listener. The agent may write files, run commands and send messages, whatever its tools do, but whoever can call `/mcp` can already run that turn through the chat endpoint, so `ask_agent` needs no protection of its own. Protect the gateway instead, which covers every route alike: set a token (`gateway.token` or `$PASCLAW_GATEWAY_TOKEN`; `/mcp` then answers only with `Authorization: Bearer <token>`), or keep it on loopback (the default `127.0.0.1`). A gateway with neither, on a network address, is open to its whole network, `/mcp` and the chat endpoint alike, and its startup line says so.

It has its own switch instead of riding on `--mcp-allow-write`, because the two are different grants. `--mcp-allow-write` hands the MCP host the raw mutating tools to call directly, past the agent, and stays off by default. `ask_agent` hands it a question for the agent, whose turn still goes through the operator's [permission rules](./security.md), sandbox and checkpoints, exactly as a chat turn does; the raw write tools stay hidden unless `--mcp-allow-write` is also given.

- **Asks.** A permission rule with `"effect": "ask"` goes to the desktop when one is watching the event feed, as it does for a chat turn; the MCP host is not the operator and gets no say. With no desktop connected the call is refused at once, and the agent is told nobody answered. The call's timeout still bounds any wait. A turn asked on the `--mcp-port` listener runs on the main gateway, so its asks are answered there too (`/v1/permissions/<id>` on the main port).
- **Time.** The call waits at most `timeout_sec`. When it runs out, a default-agent turn is told to stop and ends at its next step (a model call or tool already running finishes first); its conversation keeps what it did and says why it stopped, so a later call with `session` can pick it up. A standing agent's turn is not cut short: it is the same run the desktop's **Run** starts, bounded the same way (its iteration budget, **Pause all**), and its reply lands in its conversation and on the roster.
- **Shutdown.** Stopping the gateway (Ctrl-C, SIGTERM) refuses new `ask_agent` calls, tells every running turn to stop, a standing agent's included, and waits up to 30 s for them to reach their next step and save their conversation, even turns whose caller stopped waiting long ago. A turn still inside one long model call after that is left behind, and the log says so.
- **Sessions.** `ask_agent` conversations live in sessions named `mcp-*`. A `session` argument is put in that namespace (`proj-1` becomes `mcp-proj-1`), so a host can continue its own conversations but cannot write a turn into the operator's chats or a standing agent's conversation by naming them. They are ordinary sessions: listed in the Library, searchable with `session_search`, and their token use is counted in `/v1/stats` under the `_gateway_mcp_ask_agent` bucket.
- **Agents.** A standing agent asked by name runs only when it is idle and the agent system is not paused; otherwise the call is a tool error saying so. Its run is recorded on the roster like any other.

## See also

- [Tools](./tools.md) for the tools the model sees, including MCP-bridged.
- [Commands](./commands.md#mcp) for the full `pasclaw mcp` flag set.
- [Gateway](./gateway.md) for the route table.
